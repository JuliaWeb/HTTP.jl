# Shared HTTP server kernel for HTTP/1, TLS, and HTTP/2.

using Dates
using EnumX: @enumx
using Reseau.TCP
using Reseau.TLS
using Reseau.HostResolvers
using Reseau.IOPoll

@enumx _ServerState::UInt8 begin
    INITIAL = 0
    RUNNING = 1
    CLOSING = 2
    CLOSED = 3
end

@enumx _ConnState::UInt8 begin
    NEW = 0
    ACTIVE = 1
    IDLE = 2
    HIJACKED = 3
    CLOSED = 4
end

@enumx _ServerStreamWriteMode::UInt8 begin
    UNDECIDED = 0
    NONE = 1
    FIXED = 2
    CHUNKED = 3
    IDENTITY = 4
end

mutable struct _H2ServerConnControl
    @atomic shutdown_requested::Bool
    @atomic goaway_sent::Bool
    @atomic graceful_last_stream_id::UInt32
end

function _H2ServerConnControl()
    return _H2ServerConnControl(false, false, UInt32(0))
end

# HTTP/2 is the only protocol with a shutdown notification. Store its concrete
# state rather than a closure, so graceful shutdown is statically dispatched
# under juliac --trim.
struct _H2ShutdownHook
    write_lock::ReentrantLock
    control::_H2ServerConnControl
end

mutable struct _ServerConn
    conn::Union{TCP.Conn,TLS.Conn}
    lock::ReentrantLock
    shutdown_hook::Union{Nothing,_H2ShutdownHook}
    @atomic state::_ConnState.T
    const accepted_unix_sec::Int64
end

Base.hash(conn::_ServerConn, h::UInt) = hash(objectid(conn), h)
Base.:(==)(a::_ServerConn, b::_ServerConn) = a === b

# Default ceiling on the number of HTTP/2 streams a single connection may have
# open concurrently. RFC 9113 §6.5.2 recommends a value no smaller than 100 so
# that legitimate multiplexing keeps working; it is advertised to the peer via
# SETTINGS_MAX_CONCURRENT_STREAMS and enforced per connection in http2_server.jl.
# A value <= 0 disables the cap.
const _H2_DEFAULT_MAX_CONCURRENT_STREAMS = 100

# Default cap on request bodies that `serve!` buffers before calling a Request
# handler. `max_body_bytes=0` removes the cap; stream handlers (`listen!`) can
# manage large uploads themselves.
const _SERVER_DEFAULT_MAX_BODY_BYTES = Int64(64 * 1024 * 1024)

const _EVENT_LOOP_SUPPORTED = Sys.islinux() && Sys.ARCH in (:aarch64, :x86_64)

# server.lock protects wakeup descriptor publication and removal. The stop
# deadline is zero while running. A concurrent close may only shorten it.
mutable struct _LoopControl
    const wakeups::Vector{Cint}
    @atomic stop::Int64
    @atomic awake::Int
    const wake::Base.Event
end

function _check_event_loop(listener=nothing)
    _EVENT_LOOP_SUPPORTED || throw(ArgumentError("event_loop requires Linux on x86-64 or ARM64"))
    listener isa TLS.Listener && throw(ArgumentError("event_loop supports plain TCP only, not TLS"))
end

"""
    Server(; network="tcp", address="127.0.0.1:0", handler, stream=false, ...)

An HTTP server, returned by [`serve!`](@ref) and [`listen!`](@ref).
[`port`](@ref) returns its port. `close(server)` stops accepting connections and
waits for the requests in progress to finish, [`forceclose`](@ref) closes every
connection at once, and `wait(server)` returns when the server stops accepting
connections.

By default server tasks, including handlers, run on Julia's `:interactive` thread pool.
Start Julia with at least one interactive thread, such as `--threads=4,1`, so
that tasks on the default pool that never yield cannot stall the server.
Without an interactive thread, these tasks run on the default pool.

When accepting a connection fails with an OS error, such as when the process
has no file descriptors left, the server logs the error and tries again after
a wait that grows from 5 ms to 1 s.

On a plain TCP listener, a connection that starts with the HTTP/2 connection
preface is served as cleartext HTTP/2; `allow_h2c = false` turns that off. A
TLS listener offers HTTP/2 when its `TLS.Config` lists `"h2"` in
`alpn_protocols`.

The constructor takes the keywords of `serve!` except `event_loop`, with
timeouts in nanoseconds only; `stream = true` marks `handler` as a stream handler. Start the server with
`listen!(server)`.
"""
mutable struct Server{F}
    network::String
    address::String
    handler::F
    stream::Bool
    read_timeout_ns::Int64
    read_header_timeout_ns::Int64
    write_timeout_ns::Int64
    idle_timeout_ns::Int64
    max_header_bytes::Int
    max_body_bytes::Int64
    http2_settings::HTTP2Settings
    max_concurrent_streams::Int
    allow_h2c::Bool
    invokelatest::Bool
    listenany::Bool
    reuseaddr::Bool
    backlog::Int
    lock::ReentrantLock
    listener::Union{Nothing,TCP.Listener,TLS.Listener}
    serve_task::Union{Nothing,Task}
    active_conns::Set{_ServerConn}
    bound_address::Union{Nothing,String}
    bound_port::Int
    loop::Union{Nothing,_LoopControl}
    @atomic state::_ServerState.T
end

function Server(;
    network::AbstractString="tcp",
    address::AbstractString="127.0.0.1:0",
    handler::F,
    stream::Bool=false,
    read_timeout_ns::Integer=Int64(0),
    read_header_timeout_ns::Integer=Int64(0),
    write_timeout_ns::Integer=Int64(0),
    idle_timeout_ns::Integer=Int64(0),
    max_header_bytes::Integer=1 * 1024 * 1024,
    max_body_bytes::Integer=_SERVER_DEFAULT_MAX_BODY_BYTES,
    http2_settings::HTTP2Settings=HTTP2Settings(),
    max_concurrent_streams::Integer=_H2_DEFAULT_MAX_CONCURRENT_STREAMS,
    allow_h2c::Bool=true,
    invokelatest::Bool=false,
    listenany::Bool=false,
    reuseaddr::Bool=true,
    backlog::Integer=128,
) where {F}
    read_timeout_ns >= 0 || throw(ArgumentError("read_timeout_ns must be >= 0"))
    read_header_timeout_ns >= 0 || throw(ArgumentError("read_header_timeout_ns must be >= 0"))
    write_timeout_ns >= 0 || throw(ArgumentError("write_timeout_ns must be >= 0"))
    idle_timeout_ns >= 0 || throw(ArgumentError("idle_timeout_ns must be >= 0"))
    max_header_bytes > 0 || throw(ArgumentError("max_header_bytes must be > 0"))
    max_body_bytes >= 0 || throw(ArgumentError("max_body_bytes must be >= 0"))
    # No check on `max_concurrent_streams`: a value <= 0 disables the HTTP/2
    # stream cap.
    backlog > 0 || throw(ArgumentError("backlog must be > 0"))
    return Server{F}(
        String(network),
        String(address),
        handler,
        stream,
        Int64(read_timeout_ns),
        Int64(read_header_timeout_ns),
        Int64(write_timeout_ns),
        Int64(idle_timeout_ns),
        Int(max_header_bytes),
        Int64(max_body_bytes),
        http2_settings,
        Int(max_concurrent_streams),
        allow_h2c,
        invokelatest,
        listenany,
        reuseaddr,
        Int(backlog),
        ReentrantLock(),
        nothing,
        nothing,
        Set{_ServerConn}(),
        nothing,
        0,
        nothing,
        _ServerState.INITIAL,
    )
end

# Keep platform-specific calls unreachable in trimmed non-Linux binaries.
@inline _uses_event_loop(server::Server) = _EVENT_LOOP_SUPPORTED && server.loop !== nothing

# A connection task runs in the world age of the task that started the server,
# so methods defined later, such as a route registered on a running `Router`,
# are visible to the handler only through `Base.invokelatest`.
@inline _call_handler(server, x) =
    server.invokelatest ? Base.invokelatest(_LatestCall(server.handler), x) : server.handler(x)

# ScopedValues unwind with the dynamic extent of the handler, including
# exceptions. Task-local dictionaries instead live for the life of the task.
# Isolate them on reused runners and on connections handed to the HTTP/1 reader.
@inline function _call_request_handler(server::Server, x::Request)
    !_uses_event_loop(server) && return _call_handler(server, x)
    task = current_task()
    storage = task.storage
    task.storage = nothing
    try
        return _call_handler(server, x)
    finally
        task.storage = storage
    end
end

# `juliac --trim` replaces `Base.invokelatest` with a method that only passes its
# function on. Julia does not specialize such a method on an argument of type
# `Function`, so a closure handler would become an unresolved call. This wrapper
# is not a `Function`, so the call specializes on the handler's type.
struct _LatestCall{F}
    f::F
end
(c::_LatestCall)(x) = c.f(x)

@inline function _h2_max_header_block_bytes(server::Server)::Int
    limit = server.max_header_bytes
    limit > (typemax(Int) >>> 1) && return typemax(Int)
    return limit * 2
end

"""
    Stream

One HTTP exchange, read and written as an `IO`. A server passes one to each
stream handler, and the client's [`open`](@ref) returns one.

On a server stream, [`startread`](@ref) returns the request, reading the stream
reads the request body, and [`setstatus`](@ref), [`setheader`](@ref), and
writes build the response. On a client stream, writes send the request body,
and after [`startread`](@ref) reading the stream reads the response body.
"""
mutable struct Stream{ISCLIENT,Req<:Request} <: IO
    parsed::Union{Nothing,_URLParts}
    client::Union{Nothing,Client}
    owns_client::Bool
    proxy_config::ProxyConfig
    cookies::Union{Bool,Vector{Cookie}}
    cookiejar::Union{Nothing,CookieJar}
    redirect::Bool
    redirect_policy::Union{Nothing,_RedirectPolicy}
    protocol::Symbol
    decompress::Union{Nothing,Bool}
    request_timeout_ns::Int64
    timeout_config::Union{Nothing,_RequestTimeoutConfig}
    retry_controller::Union{Nothing,_RetryController}
    request_buffer::IOBuffer
    response::Union{Nothing,Response}
    reader::Union{Nothing,IO}
    producer::Union{Nothing,Task}
    server::Union{Nothing,Server}
    tracked::Union{Nothing,_ServerConn}
    message::Req
    request_body::AbstractBody
    request_body_content_length::Int64
    h2_conn::Union{Nothing,TCP.Conn,TLS.Conn}
    h2_write_lock::Union{Nothing,ReentrantLock}
    h2_send_state::Any
    h2_stream_id::UInt32
    @atomic started::Bool
    @atomic write_closed::Bool
    @atomic read_closed::Bool
    @atomic response_started::Bool
    # `response_started` flips when writing starts, even when the response head
    # is deferred (an h1 FIXED response whose body is still held).
    # `head_committed` means head bytes were sent or a failed transport write
    # may have sent them; a replacement response is then unsafe.
    @atomic head_committed::Bool
    @atomic continue_sent::Bool
    ignore_writes::Bool
    write_mode::_ServerStreamWriteMode.T
    written_bytes::Int64
    # Set by an explicit `startwrite`: an h1 FIXED body is sent as it is
    # written once it outgrows `_FIXED_BODY_COALESCE_BYTES`.
    stream_fixed_body::Bool
    # The last error the stream's own request reads or response writes raised:
    # a client or network failure, unlike anything else a handler throws.
    io_error::Any
end

# Rebuild through the positional internal constructor rather than the public
# keyword form: a `Core.kwcall` in this path is not statically resolvable
# under `juliac --trim`. Headers are copied, as the keyword constructor does.
# Trailers are shared instead: the body reader fills this collection when the
# body ends, so a handler sees them once it has read the body.
function _stream_request_metadata(request::Request)::Request{EmptyBody}
    return _request_nocopy(
        request.method,
        request.target,
        copy(request.headers),
        request.trailers,
        EmptyBody(),
        request.host,
        Int64(request.content_length),
        UInt8(request.proto_major),
        UInt8(request.proto_minor),
        request.close,
        get_request_context(request),
    )
end

function Stream(server::Server, tracked::_ServerConn, request::Req) where {Req<:Request}
    message = _stream_request_metadata(request)
    response = Response(
        200;
        proto_major=Int(message.proto_major),
        proto_minor=Int(message.proto_minor),
        request=message,
    )
    response.content_length = -1
    body = request.body
    return Stream{false,typeof(message)}(
        nothing,
        nothing,
        false,
        ProxyConfig(),
        true,
        nothing,
        false,
        nothing,
        :auto,
        nothing,
        Int64(0),
        nothing,
        nothing,
        IOBuffer(),
        response,
        nothing,
        nothing,
        server,
        tracked,
        message,
        body,
        request.content_length,
        nothing,
        nothing,
        nothing,
        UInt32(0),
        false,
        false,
        false,
        false,
        false,
        false,
        false,
        _ServerStreamWriteMode.UNDECIDED,
        Int64(0),
        false,
        nothing,
    )
end

function Stream(request::Req) where {Req<:Request}
    message = _stream_request_metadata(request)
    response = Response(
        200;
        proto_major=Int(message.proto_major),
        proto_minor=Int(message.proto_minor),
        request=message,
    )
    response.content_length = -1
    body = request.body
    return Stream{false,typeof(message)}(
        nothing,
        nothing,
        false,
        ProxyConfig(),
        true,
        nothing,
        false,
        nothing,
        :auto,
        nothing,
        Int64(0),
        nothing,
        nothing,
        IOBuffer(),
        response,
        nothing,
        nothing,
        nothing,
        nothing,
        message,
        body,
        request.content_length,
        nothing,
        nothing,
        nothing,
        UInt32(0),
        false,
        false,
        false,
        false,
        false,
        false,
        false,
        _ServerStreamWriteMode.UNDECIDED,
        Int64(0),
        false,
        nothing,
    )
end

function Stream(
    server::Server,
    tracked::_ServerConn,
    conn::Union{TCP.Conn,TLS.Conn},
    write_lock::ReentrantLock,
    send_state,
    stream_id::UInt32,
    request::Req,
) where {Req<:Request}
    message = _stream_request_metadata(request)
    response = Response(
        200;
        proto_major=2,
        proto_minor=0,
        request=message,
    )
    response.content_length = -1
    body = request.body
    return Stream{false,typeof(message)}(
        nothing,
        nothing,
        false,
        ProxyConfig(),
        true,
        nothing,
        false,
        nothing,
        :auto,
        nothing,
        Int64(0),
        nothing,
        nothing,
        IOBuffer(),
        response,
        nothing,
        nothing,
        server,
        tracked,
        message,
        body,
        request.content_length,
        conn,
        write_lock,
        send_state,
        stream_id,
        false,
        false,
        false,
        false,
        false,
        false,
        false,
        _ServerStreamWriteMode.UNDECIDED,
        Int64(0),
        false,
        nothing,
    )
end

@inline function _server_state(server::Server)::_ServerState.T
    return @atomic :acquire server.state
end

@inline function _set_server_state!(server::Server, state::_ServerState.T)::Nothing
    @atomic :release server.state = state
    return nothing
end

@inline function _conn_state(conn::_ServerConn)::_ConnState.T
    return @atomic :acquire conn.state
end

@inline function _set_conn_state!(conn::_ServerConn, state::_ConnState.T)::Nothing
    @atomic :release conn.state = state
    return nothing
end

function _set_conn_shutdown_hook!(conn::_ServerConn, hook::Union{Nothing,_H2ShutdownHook})::Nothing
    lock(conn.lock)
    try
        conn.shutdown_hook = hook
    finally
        unlock(conn.lock)
    end
    return nothing
end

function _notify_conn_shutdown!(conn::_ServerConn, write_deadline_ns::Int64)::Nothing
    hook = nothing
    lock(conn.lock)
    try
        hook = conn.shutdown_hook
    finally
        unlock(conn.lock)
    end
    hook === nothing && return nothing
    _request_h2_conn_shutdown!(conn.conn, hook.write_lock, hook.control, write_deadline_ns)
    return nothing
end

@inline function _server_shutting_down(server::Server)::Bool
    state = _server_state(server)
    return state == _ServerState.CLOSING || state == _ServerState.CLOSED
end

@inline _require_server_stream(::Stream{false}) = nothing
@inline _require_server_stream(::Stream{true}) = throw(ArgumentError("operation is only valid for server-side HTTP streams"))

@inline function _server_stream_buffered_h2(stream::Stream)::Bool
    _require_server_stream(stream)
    request = stream.message
    return stream.server === nothing && stream.tracked === nothing && request.proto_major == UInt8(2)
end

@inline function _server_stream_live_h2(stream::Stream)::Bool
    _require_server_stream(stream)
    return stream.h2_conn !== nothing && stream.h2_write_lock !== nothing && stream.h2_send_state !== nothing && stream.h2_stream_id != UInt32(0)
end

@inline function _server_stream_buffered_fixed_h1(stream::Stream)::Bool
    _require_server_stream(stream)
    return !(_server_stream_buffered_h2(stream) || _server_stream_live_h2(stream)) &&
           stream.write_mode == _ServerStreamWriteMode.FIXED &&
           !(@atomic :acquire stream.head_committed)
end

"""
    server_addr(server) -> String

Return the bound `host:port` address for a listening server.
"""
function server_addr(server::Server)::String
    lock(server.lock)
    try
        server.bound_address === nothing && throw(ProtocolError("server is not listening"))
        return server.bound_address::String
    finally
        unlock(server.lock)
    end
end

"""
    port(server) -> Int

Return the port `server` listens on, or the configured port before it starts
listening.
"""
function port(server::Server)::Int
    lock(server.lock)
    try
        if server.bound_port != 0
            return server.bound_port
        end
        try
            _, port_text = HostResolvers.split_host_port(server.address)
            port_num = tryparse(Int, port_text)
            return port_num === nothing ? 0 : port_num
        catch
            return 0
        end
    finally
        unlock(server.lock)
    end
end

"""
    isopen(server) -> Bool

Return `true` while `server` can still accept or finish serving connections.
"""
function Base.isopen(server::Server)::Bool
    state = _server_state(server)
    state == _ServerState.CLOSED && return false
    lock(server.lock)
    try
        listener = server.listener
        listener === nothing && return state == _ServerState.INITIAL
        return state == _ServerState.RUNNING
    finally
        unlock(server.lock)
    end
end

"""
    wait(server)

Block until the server task exits.
"""
function Base.wait(server::Server)::Nothing
    task = nothing
    lock(server.lock)
    try
        task = server.serve_task
    finally
        unlock(server.lock)
    end
    task === nothing && return nothing
    wait(task::Task)
    return nothing
end

function _listener_addr(listener::Union{TCP.Listener,TLS.Listener})
    if listener isa TLS.Listener
        return TLS.addr(listener::TLS.Listener)
    end
    return TCP.addr(listener::TCP.Listener)
end

function _listener_bound_address(listener::Union{TCP.Listener,TLS.Listener})::Tuple{String,Int}
    laddr = _listener_addr(listener)
    laddr === nothing && return ("", 0)
    if laddr isa TCP.SocketAddrV4
        addr = laddr::TCP.SocketAddrV4
        return (string(addr), Int(addr.port))
    end
    addr = laddr::TCP.SocketAddrV6
    return (string(addr), Int(addr.port))
end

function _mark_server_listening!(server::Server, listener::Union{TCP.Listener,TLS.Listener})::Nothing
    bound_address, bound_port = _listener_bound_address(listener)
    lock(server.lock)
    try
        server.listener = listener
        server.bound_address = bound_address
        server.bound_port = bound_port
    finally
        unlock(server.lock)
    end
    _set_server_state!(server, _ServerState.RUNNING)
    return nothing
end

function _accept_server_conn!(listener::Union{TCP.Listener,TLS.Listener})
    if listener isa TLS.Listener
        return TLS.accept(listener::TLS.Listener)
    end
    return TCP.accept(listener::TCP.Listener)
end

function _close_server_transport!(conn::Union{TCP.Conn,TLS.Conn})::Nothing
    if conn isa TLS.Conn
        TLS.close(conn::TLS.Conn)
    else
        TCP.close(conn::TCP.Conn)
    end
    return nothing
end

# A body without Content-Length or chunking ends when the connection closes,
# so after a clean close (FIN, TLS close_notify) the client takes a body that
# failed partway for the whole response (RFC 9112 §8). A reset tells it the
# response is incomplete: SO_LINGER 0 makes the close send RST, and closing the
# TCP connection directly skips close_notify.
function _reset_server_transport!(conn::Union{TCP.Conn,TLS.Conn})::Nothing
    tcp = conn isa TLS.Conn ? (conn::TLS.Conn).tcp : conn::TCP.Conn
    @try_ignore TCP.set_linger!(tcp, 0)
    @try_ignore TCP.close(tcp)
    return nothing
end

function _close_server_write!(conn::Union{TCP.Conn,TLS.Conn})::Nothing
    if conn isa TLS.Conn
        TLS.closewrite(conn::TLS.Conn)
    else
        TCP.closewrite(conn::TCP.Conn)
    end
    return nothing
end

function _close_server_listener!(listener::Union{TCP.Listener,TLS.Listener})::Nothing
    if listener isa TLS.Listener
        TLS.close(listener::TLS.Listener)
    else
        TCP.close(listener::TCP.Listener)
    end
    return nothing
end

function _set_read_deadline!(conn::Union{TCP.Conn,TLS.Conn}, deadline_ns::Int64)::Nothing
    if conn isa TLS.Conn
        TLS.set_read_deadline!(conn::TLS.Conn, deadline_ns)
    else
        TCP.set_read_deadline!(conn::TCP.Conn, deadline_ns)
    end
    return nothing
end

function _set_write_deadline!(conn::Union{TCP.Conn,TLS.Conn}, deadline_ns::Int64)::Nothing
    if conn isa TLS.Conn
        TLS.set_write_deadline!(conn::TLS.Conn, deadline_ns)
    else
        TCP.set_write_deadline!(conn::TCP.Conn, deadline_ns)
    end
    return nothing
end

function _set_deadline!(conn::Union{TCP.Conn,TLS.Conn}, deadline_ns::Int64)::Nothing
    if conn isa TLS.Conn
        TLS.set_deadline!(conn::TLS.Conn, deadline_ns)
    else
        TCP.set_deadline!(conn::TCP.Conn, deadline_ns)
    end
    return nothing
end

function _listen_address(server::Server)::String
    !server.listenany && return server.address
    host, _ = HostResolvers.split_host_port(server.address)
    return HostResolvers.join_host_port(host, 0)
end

function _track_conn!(server::Server, tracked::_ServerConn)::Nothing
    lock(server.lock)
    try
        push!(server.active_conns, tracked)
    finally
        unlock(server.lock)
    end
    return nothing
end

function _untrack_conn!(server::Server, tracked::_ServerConn)::Nothing
    lock(server.lock)
    try
        delete!(server.active_conns, tracked)
    finally
        unlock(server.lock)
    end
    return nothing
end

function _server_conns(server::Server)::Vector{_ServerConn}
    tracked = _ServerConn[]
    lock(server.lock)
    try
        append!(tracked, server.active_conns)
    finally
        unlock(server.lock)
    end
    return tracked
end

function _request_conn_shutdowns!(server::Server, deadline_ns::Int64=Int64(0))::Nothing
    for tracked in _server_conns(server)
        write_deadline = _server_write_deadline_ns(server)
        if deadline_ns > 0
            Int64(time_ns()) >= deadline_ns && break
            write_deadline = write_deadline == 0 ? deadline_ns : min(write_deadline, deadline_ns)
        end
        _notify_conn_shutdown!(tracked, write_deadline)
    end
    return nothing
end

function _close_server_conn!(tracked::_ServerConn)::Nothing
    _set_conn_state!(tracked, _ConnState.CLOSED)
    @try_ignore begin
        _close_server_transport!(tracked.conn)
    end
    return nothing
end

@inline function _finalize_server_conn!(server::Server, tracked::_ServerConn)::Nothing
    _clear_deadlines!(server, tracked.conn)
    _close_server_conn!(tracked)
    _untrack_conn!(server, tracked)
    return nothing
end

function _close_listener!(server::Server)::Nothing
    listener = nothing
    lock(server.lock)
    try
        listener = server.listener
        server.listener = nothing
    finally
        unlock(server.lock)
    end
    listener === nothing && return nothing
    @try_ignore begin
        _close_server_listener!(listener::Union{TCP.Listener,TLS.Listener})
    end
    return nothing
end

function _close_idle_conns!(server::Server)::Bool
    tracked_conns = _server_conns(server)
    isempty(tracked_conns) && return true
    now_sec = floor(Int64, time())
    for tracked in tracked_conns
        state = _conn_state(tracked)
        if state == _ConnState.IDLE
            _close_server_conn!(tracked)
            continue
        end
        if state == _ConnState.NEW
            state_sec = tracked.accepted_unix_sec
            if state_sec != 0 && state_sec < now_sec - 5
                _close_server_conn!(tracked)
            end
        end
    end
    return isempty(_server_conns(server))
end

function _begin_shutdown!(server::Server)::Bool
    lock(server.lock)
    try
        state = _server_state(server)
        if state == _ServerState.CLOSING || state == _ServerState.CLOSED
            return false
        end
        _set_server_state!(server, _ServerState.CLOSING)
        return true
    finally
        unlock(server.lock)
    end
end

"""
    forceclose(server)

Stop `server` at once: stop accepting connections and close every open
connection, including those with requests in progress.
"""
function forceclose(server::Server)::Nothing
    _begin_shutdown!(server)
    if _uses_event_loop(server)
        _stop_loops!(server, Int64(time_ns()))
        try
            # Wait for the last possible handoff before taking the snapshot.
            wait(server)
        finally
            # A handler can outlive its socket. A concurrent graceful close
            # should not wait for that handler after forceclose returns.
            for tracked in _server_conns(server)
                _close_server_conn!(tracked)
                _untrack_conn!(server, tracked)
            end
        end
    else
        _close_listener!(server)
        for tracked in _server_conns(server)
            _close_server_conn!(tracked)
        end
        wait(server)
    end
    _set_server_state!(server, _ServerState.CLOSED)
    return nothing
end

"""
    close(server; timeout=nothing)

Stop accepting connections and allow active requests to finish. With a finite,
nonnegative `timeout` in seconds, close the remaining connections when that
grace period ends. Zero gives no grace period. By default there is no deadline.

Closing a connection does not interrupt a handler performing unrelated work.
"""
function Base.close(server::Server; timeout::Union{Nothing,Real}=nothing)::Nothing
    deadline_ns = Int64(0)
    if timeout !== nothing
        isfinite(timeout) && timeout >= 0 || throw(ArgumentError("close timeout must be finite and nonnegative"))
        start_ns = Int64(time_ns())
        budget = Float64(timeout) * 1.0e9
        deadline_ns = budget >= typemax(Int64) - start_ns ? typemax(Int64) : start_ns + round(Int64, budget)
    end
    _server_state(server) == _ServerState.CLOSED && return nothing
    _begin_shutdown!(server)
    _uses_event_loop(server) ? _stop_loops!(server, deadline_ns) : _close_listener!(server)
    _request_conn_shutdowns!(server, deadline_ns)
    wait(server)
    poll_s = 0.001
    while true
        _request_conn_shutdowns!(server, deadline_ns)
        _close_idle_conns!(server) && break
        if deadline_ns > 0
            remaining_ns = deadline_ns - Int64(time_ns())
            remaining_ns <= 0 && return forceclose(server)
            poll_s = min(poll_s, remaining_ns * 1.0e-9)
        end
        IOPoll.sleep(poll_s)
        poll_s = min(poll_s * 2, 0.5)
    end
    _set_server_state!(server, _ServerState.CLOSED)
    return nothing
end

@inline function _deadline_after(timeout_ns::Int64)::Int64
    timeout_ns <= 0 && return Int64(0)
    return Int64(time_ns()) + timeout_ns
end

@inline function _server_write_deadline_ns(server::Server)::Int64
    return _deadline_after(server.write_timeout_ns)
end

function _set_read_deadline_for_header!(server::Server, conn::Union{TCP.Conn,TLS.Conn})::Nothing
    _server_has_any_timeouts(server) || return nothing
    timeout = server.read_header_timeout_ns > 0 ? server.read_header_timeout_ns : server.read_timeout_ns
    _set_read_deadline!(conn, _deadline_after(timeout))
    return nothing
end

function _set_read_deadline_for_body!(server::Server, conn::Union{TCP.Conn,TLS.Conn})::Nothing
    _server_has_any_timeouts(server) || return nothing
    _set_read_deadline!(conn, _deadline_after(server.read_timeout_ns))
    return nothing
end

function _set_idle_deadline!(server::Server, conn::Union{TCP.Conn,TLS.Conn})::Nothing
    timeout = server.idle_timeout_ns > 0 ? server.idle_timeout_ns : server.read_timeout_ns
    timeout <= 0 && return nothing
    _set_read_deadline!(conn, _deadline_after(timeout))
    return nothing
end

function _set_write_deadline!(server::Server, conn::Union{TCP.Conn,TLS.Conn})::Nothing
    server.write_timeout_ns > 0 || return nothing
    _set_write_deadline!(conn, _deadline_after(server.write_timeout_ns))
    return nothing
end

@inline function _server_has_any_timeouts(server::Server)::Bool
    return server.read_timeout_ns > 0 ||
           server.read_header_timeout_ns > 0 ||
           server.write_timeout_ns > 0 ||
           server.idle_timeout_ns > 0
end

function _clear_deadlines!(server::Server, conn::Union{TCP.Conn,TLS.Conn})::Nothing
    _server_has_any_timeouts(server) || return nothing
    @try_ignore begin
        _set_deadline!(conn, Int64(0))
    end
    return nothing
end

function _clear_deadlines!(conn::Union{TCP.Conn,TLS.Conn})::Nothing
    @try_ignore begin
        _set_deadline!(conn, Int64(0))
    end
    return nothing
end

@inline function _request_wants_close(request::Request)::Bool
    request.close && return true
    return headercontains(request.headers, "Connection", "close")
end

@inline function _response_wants_close(response::Response)::Bool
    response.close && return true
    return headercontains(response.headers, "Connection", "close")
end

@inline function _server_body_too_large_error(max_body_bytes::Integer)::ProtocolError
    return ProtocolError("HTTP request body exceeds configured max_body_bytes=$(Int64(max_body_bytes))", _PROTOCOL_ERROR_BODY_TOO_LARGE)
end

@inline function _check_server_body_size!(received::Int64, max_body_bytes::Int64)::Nothing
    max_body_bytes > 0 && received > max_body_bytes && throw(_server_body_too_large_error(max_body_bytes))
    return nothing
end

function _read_all_server_request_body(body::AbstractBody, max_body_bytes::Integer, content_length::Int64=Int64(-1))::Vector{UInt8}
    limit = Int64(max_body_bytes)
    limit >= 0 || throw(ArgumentError("max_body_bytes must be >= 0"))
    body isa EmptyBody && return UInt8[]
    if body isa BytesBody
        body_bytes = _remaining_bytes_body(body::BytesBody)
        _check_server_body_size!(Int64(length(body_bytes)), limit)
        return body_bytes
    end
    # Memory follows the bytes that arrive, not the declared length: the buffer
    # starts at 64 KiB at most and doubles as it fills, never past a declared
    # Content-Length.
    out = Vector{UInt8}(undef, content_length > 0 ? Int(min(content_length, 64 * 1024)) : 0)
    # A fixed-length body that fits `out` is read straight into it, with no
    # scratch buffer or copy: `body_read!` fills `out` with all the remaining
    # bytes, or throws if the connection ends first.
    if body isa FixedLengthBody && body.remaining <= length(out)
        n = body_read!(body, out)
        _check_server_body_size!(Int64(n), limit)
        return resize!(out, n)
    end
    buf = Vector{UInt8}(undef, content_length > 0 ? Int(min(content_length, 16 * 1024)) : 16 * 1024)
    received = 0
    while true
        n = body_read!(body, buf)
        n == 0 && break
        received += n
        _check_server_body_size!(Int64(received), limit)
        if received > length(out)
            grown = max(received, 2 * length(out))
            content_length >= received && (grown = Int(min(Int64(grown), content_length)))
            resize!(out, grown)
        end
        copyto!(out, received - n + 1, buf, 1, n)
    end
    return resize!(out, received)
end

function _rebuffered_request(
    request::Request,
    body::B,
    content_length::Int64,
)::Request{B} where {B<:AbstractBody}
    return _request_nocopy(
        request.method,
        request.target,
        copy(request.headers),
        copy(request.trailers),
        body,
        request.host,
        content_length,
        UInt8(request.proto_major),
        UInt8(request.proto_minor),
        request.close,
        get_request_context(request),
    )
end

function _buffer_server_request(request::Request, max_body_bytes::Integer; close_body_on_error::Bool=true)::Request
    body = request.body
    body isa EmptyBody && return request
    limit = Int64(max_body_bytes)
    limit >= 0 || throw(ArgumentError("max_body_bytes must be >= 0"))
    body_bytes = try
        if request.content_length >= 0
            _check_server_body_size!(Int64(request.content_length), limit)
        end
        _read_all_server_request_body(body, limit, request.content_length)
    catch
        close_body_on_error && @try_ignore body_close!(body)
        rethrow()
    end
    @try_ignore body_close!(body)
    # Positional internal constructor, one call per concrete body type: the
    # keyword form's `Core.kwcall` is not statically resolvable under
    # `juliac --trim`, and a Union-typed body would widen the rebuilt request.
    # Copy semantics of the keyword constructor are reproduced explicitly.
    return isempty(body_bytes) ?
           _rebuffered_request(request, EmptyBody(), Int64(0)) :
           _rebuffered_request(request, BytesBody(body_bytes), Int64(length(body_bytes)))
end

# `serve!` reads a request body before its handler runs, so over HTTP/1.1 and
# HTTP/2 it answers `Expect: 100-continue` first (RFC 9110 §10.1.1). A body whose
# Content-Length is over `max_body_bytes` gets 413 from `_buffer_server_request`
# instead.
@inline function _continue_before_buffering(request::Request, max_body_bytes::Int64)::Bool
    _request_expects_continue(request) || return false
    return !(max_body_bytes > 0 && request.content_length > max_body_bytes)
end

function _write_continue_before_buffering!(conn::Union{TCP.Conn,TLS.Conn}, request::Request, max_body_bytes::Int64)::Nothing
    _continue_before_buffering(request, max_body_bytes) || return nothing
    response = Response(
        100;
        proto_major=Int(request.proto_major),
        proto_minor=Int(request.proto_minor),
        content_length=0,
        request=request,
    )
    _write_all_response!(conn, response)
    return nothing
end

@inline function _request_body_fully_consumed(request::Request)::Bool
    body = request.body
    body isa EmptyBody && return true
    body isa BytesBody && return true
    if body isa _H2ServerBody
        return _h2_server_body_fully_consumed(body::_H2ServerBody)
    end
    if body isa FixedLengthBody
        return (body::FixedLengthBody).remaining == 0
    end
    if body isa ChunkedBody
        return (body::ChunkedBody).done
    end
    body isa EOFBody && return false
    return false
end

@inline function _stream_request_body_fully_consumed(stream::Stream)::Bool
    body = stream.request_body
    body isa EmptyBody && return true
    if body isa _H2ServerBody
        return _h2_server_body_fully_consumed(body::_H2ServerBody)
    end
    if body isa FixedLengthBody
        return (body::FixedLengthBody).remaining == 0
    end
    if body isa ChunkedBody
        return (body::ChunkedBody).done
    end
    body isa EOFBody && return false
    return false
end

# HTTP/1 request bodies on the server read from the connection's `_ConnReader`.
# Naming that type keeps each `body_read!` statically dispatched, which
# `juliac --trim=safe` requires; the bare body types leave the reader abstract.
@inline function _stream_request_body_read!(stream::Stream, dst::Vector{UInt8})::Int
    body = stream.request_body
    body isa EmptyBody && return 0
    if body isa _H2ServerBody
        return body_read!(body::_H2ServerBody, dst)
    end
    if body isa FixedLengthBody{_ConnReader}
        return body_read!(body::FixedLengthBody{_ConnReader}, dst)
    end
    if body isa ChunkedBody{_ConnReader}
        return body_read!(body::ChunkedBody{_ConnReader}, dst)
    end
    if body isa EOFBody{_ConnReader}
        return body_read!(body::EOFBody{_ConnReader}, dst)
    end
    throw(ProtocolError("unsupported server request body type $(typeof(body))"))
end

@inline function _stream_request_body_close!(stream::Stream)::Nothing
    body = stream.request_body
    body isa EmptyBody && return nothing
    if body isa _H2ServerBody
        body_close!(body::_H2ServerBody)
        return nothing
    end
    if body isa FixedLengthBody
        body_close!(body::FixedLengthBody)
        return nothing
    end
    if body isa ChunkedBody
        body_close!(body::ChunkedBody)
        return nothing
    end
    if body isa EOFBody
        body_close!(body::EOFBody)
        return nothing
    end
    throw(ProtocolError("unsupported server request body type $(typeof(body))"))
end

function _close_response_body!(response::Response)::Nothing
    if response.body isa AbstractBody
        @try_ignore body_close!(response.body::AbstractBody)
    end
    return nothing
end

function _write_all_response!(conn::Union{TCP.Conn,TLS.Conn}, response::Response, head::Bool=_is_head_request(response.request))::Nothing
    try
        _write_response!(conn, response, head)
    finally
        _close_response_body!(response)
    end
    return nothing
end

function _request_has_unsupported_expect(request::Request)::Bool
    values = headers(request.headers, "Expect")
    isempty(values) && return false
    saw_supported = false
    for value in values
        for token in eachsplit(value, ',')
            trimmed = _strip_ows(token)
            isempty(trimmed) && return true
            if _ascii_equal_fold(trimmed, "100-continue")
                saw_supported = true
                continue
            end
            return true
        end
    end
    return !saw_supported
end

@inline function _is_peer_close_error(err::Exception)::Bool
    err isa SystemError || return false
    errno = err.errnum
    return errno == Int(Base.Libc.ECONNRESET) ||
           errno == Int(Base.Libc.EPIPE) ||
           errno == Int(Base.Libc.ECONNABORTED)
end

# An error from writing to the client's connection: the client closed it or a
# write deadline passed.
@inline function _is_conn_write_error(err::Exception)::Bool
    return _is_peer_close_error(err) || _is_transport_timeout(err) ||
           err isa IOPoll.NetClosingError || err isa TLS.TLSError || err isa EOFError
end

@enum _ServerConnErrAction::UInt8 begin
    _SERVER_CONN_ERR_CLOSE = 0
    _SERVER_CONN_ERR_TIMEOUT = 1
    _SERVER_CONN_ERR_RETHROW = 2
end

@enum _H2ConnCloseKind::UInt8 begin
    _H2_CONN_CLOSE_CLEAN = 0
    _H2_CONN_CLOSE_PEER = 1
    _H2_CONN_CLOSE_PROTOCOL = 2
    _H2_CONN_CLOSE_INTERNAL = 3
end

@inline function _classify_server_conn_error(err::Exception)::_ServerConnErrAction
    _is_read_timeout(err) && return _SERVER_CONN_ERR_TIMEOUT
    if err isa ParseError || err isa ProtocolError || err isa EOFError ||
       err isa IOPoll.NetClosingError || err isa TLS.TLSError ||
       err isa TLS.TLSHandshakeTimeoutError || _is_peer_close_error(err)
        return _SERVER_CONN_ERR_CLOSE
    end
    return _SERVER_CONN_ERR_RETHROW
end

@inline function _classify_h2_conn_close(err::Exception)::_H2ConnCloseKind
    if err isa ProtocolError || err isa ParseError
        return _H2_CONN_CLOSE_PROTOCOL
    end
    if err isa IOPoll.DeadlineExceededError
        return _H2_CONN_CLOSE_PEER
    end
    if err isa EOFError || err isa IOPoll.NetClosingError || err isa TLS.TLSError
        return _H2_CONN_CLOSE_PEER
    end
    return _H2_CONN_CLOSE_INTERNAL
end

function _server_error_status(err)::Union{Nothing,Int}
    if err isa ParseError
        return 400
    end
    if err isa ProtocolError
        code = err.code
        if code == _PROTOCOL_ERROR_LINE_TOO_LONG || code == _PROTOCOL_ERROR_HEADERS_TOO_LARGE
            return 431
        elseif code == _PROTOCOL_ERROR_BODY_TOO_LARGE
            return 413
        elseif code == _PROTOCOL_ERROR_RESPONSE_LENGTH
            return 500
        end
        return 400
    end
    if _is_read_timeout(err)
        return 408
    end
    return nothing
end

# A stream handler error is a 500 unless the stream's own I/O raised it; that
# keeps its request-read status, such as 400 for a malformed body.
function _stream_error_status(stream::Stream, err)::Int
    err === stream.io_error || return 500
    status = _server_error_status(err)
    return status === nothing ? 500 : status::Int
end

# The record's `target` leaves out the query, which often carries credentials
# such as tokens and signatures.
function _log_handler_error(err, backtrace, request::Request, conn::Union{TCP.Conn,TLS.Conn})::Nothing
    target, _ = _split_request_target(request.target)
    @error "server handler error" exception = (err, backtrace) method = request.method target = target peer = _conn_remote_addr(conn)
    return nothing
end

function _try_write_server_error!(conn::Union{TCP.Conn,TLS.Conn}, request::Union{Nothing,Request}, status::Int)::Nothing
    response = Response(
        status;
        close=true,
        content_length=0,
        request=request,
    )
    @try_ignore begin
        _write_all_response!(conn, response)
    end
    @try_ignore begin
        _close_server_write!(conn)
    end
    _drain_before_close!(conn)
    return nothing
end

# Closing a socket that still holds unread input makes the kernel reset the
# connection, and the reset can make the peer drop a response it has received
# but not yet read (Windows does). So before a close that the peer may not
# expect, after the half-close, read and discard what the peer still sends until
# it closes (RFC 9112 §9.6), for at most 500 ms and 1 MiB.
function _drain_before_close!(conn::Union{TCP.Conn,TLS.Conn})::Nothing
    @try_ignore begin
        _set_read_deadline!(conn, _deadline_after(Int64(500_000_000)))
        buf = Vector{UInt8}(undef, 16 * 1024)
        drained = 0
        while drained < 1024 * 1024
            n = conn isa TLS.Conn ? readbytes!(conn::TLS.Conn, buf; all=false) : readbytes!(conn::TCP.Conn, buf; all=false)
            n == 0 && break
            drained += n
        end
    end
    return nothing
end

# Pass the accepted socket directly so the task specializes on its transport
# even though the server tracks both TCP and TLS in the same collection.
function _serve_conn!(server::Server, tracked::_ServerConn, conn::Union{TCP.Conn,TLS.Conn}, prefix::Union{Nothing,Vector{UInt8}}=nothing)::Nothing
    entered_helper = false
    try
        if conn isa TLS.Conn
            _set_read_deadline_for_header!(server, conn::TLS.Conn)
            # TLS needs an explicit handshake here so ALPN can pick h2 vs h1
            # before any HTTP parser commits to a protocol.
            TLS.handshake!(conn::TLS.Conn)
            proto = TLS.connection_state(conn::TLS.Conn).alpn_protocol
            entered_helper = true
            if proto == "h2"
                return _serve_h2_conn!(server, tracked, conn::TLS.Conn)
            end
            return _serve_h1_conn!(server, tracked, conn::TLS.Conn)
        end
        use_h2, reader_source = _probe_h2_preface!(server, conn::TCP.Conn, prefix)
        entered_helper = true
        if use_h2
            return _serve_h2_conn!(server, tracked, reader_source)
        end
        # The event loop or the h2c probe may already have armed the header deadline.
        return _serve_h1_conn!(server, tracked, reader_source, prefix !== nothing || server.allow_h2c)
    catch err
        action = _classify_server_conn_error(err::Exception)
        if action == _SERVER_CONN_ERR_TIMEOUT
            _try_write_server_error!(tracked.conn, nothing, 408)
            return nothing
        end
        if action == _SERVER_CONN_ERR_CLOSE
            return nothing
        end
        rethrow(err)
    finally
        if !entered_helper
            _finalize_server_conn!(server, tracked)
        end
    end
end

@inline _drain_buffered(server, reader) = _uses_event_loop(server) && _conn_reader_available(reader) > 0

# A connection handed over after the handler may already have its first
# response, or have finished writing it. Keep the writer in this function so
# precompile_server can compile the whole request path for a concrete handler.
function _serve_h1_conn!(
    server::Server, tracked::_ServerConn, reader_source, header_deadline_armed::Bool=false,
    pending::Union{Nothing,Tuple}=nothing, after_reply::Bool=false,
)::Nothing
    reader = _ConnReader(reader_source)
    write_buffer = UInt8[]
    try
        while true
            if after_reply
                _set_conn_state!(tracked, _ConnState.IDLE)
                _set_idle_deadline!(server, tracked.conn)
                # Start the next header deadline only after request bytes arrive.
                # Buffered pipeline bytes already belong to the next request.
                if _conn_reader_available(reader) == 0
                    try
                        _fill_conn_reader!(reader) == 0 && return nothing
                    catch err
                        _classify_server_conn_error(err::Exception) == _SERVER_CONN_ERR_RETHROW && rethrow(err)
                        return nothing
                    end
                end
            end
            if pending === nothing
                _server_shutting_down(server) && !_drain_buffered(server, reader) && return nothing
                header_deadline_armed || _set_read_deadline_for_header!(server, tracked.conn)
                header_deadline_armed = false
                request = try
                    # A peer that closes before its first byte sent no request, so it
                    # gets no 400. Later requests were checked the same way after the
                    # previous response, and arrive with bytes already buffered.
                    _conn_reader_available(reader) == 0 && _fill_conn_reader!(reader) == 0 && return nothing
                    read_request(reader; max_header_bytes=server.max_header_bytes)
                catch err
                    action = _classify_server_conn_error(err::Exception)
                    status = _server_error_status(err)
                    status === nothing || _try_write_server_error!(tracked.conn, nothing, status::Int)
                    if action != _SERVER_CONN_ERR_RETHROW
                        return nothing
                    end
                    rethrow(err)
                end
                _set_conn_state!(tracked, _ConnState.ACTIVE)
                # HTTP/2 arrives as h2c or over TLS ALPN, never as an HTTP/1 request line.
                if request.proto_major != UInt8(1)
                    _try_write_server_error!(tracked.conn, request, 505)
                    return nothing
                end
                if _request_has_unsupported_expect(request)
                    _try_write_server_error!(tracked.conn, request, 417)
                    return nothing
                end
                _set_read_deadline_for_body!(server, tracked.conn)
            else
                request = pending[1]
            end
            if server.stream
                stream = Stream(server, tracked, request)
                # Expose the per-connection reader so a stream handler can hand
                # the connection off to WebSockets.upgrade (which must recover any
                # bytes buffered past the request). Server streams otherwise read
                # the request body via stream.request_body, not stream.reader.
                stream.reader = reader
                try
                    _call_handler(server, stream)
                    if !(@atomic :acquire stream.write_closed)
                        closewrite(stream)
                    end
                    # `closeread` gives up on a body the handler left unread and
                    # marks the response to close the connection.
                    body_unread = !_stream_request_body_fully_consumed(stream)
                    closeread(stream)
                    _clear_deadlines!(server, tracked.conn)
                    if body_unread
                        @try_ignore _close_server_write!(tracked.conn)
                        _drain_before_close!(tracked.conn)
                        return nothing
                    end
                    _server_shutting_down(server) && return nothing
                    if _request_wants_close(request) || _response_wants_close(stream.response)
                        return nothing
                    end
                catch err
                    # Failed reads or writes on the connection and WebSocket closes come from the peer.
                    (err === stream.io_error || err isa WebSockets.WebSocketError) ||
                        _log_handler_error(err, catch_backtrace(), request, tracked.conn)
                    status = _stream_error_status(stream, err)
                    if !(@atomic :acquire stream.response_started)
                        @try_ignore begin
                            setstatus(stream, status)
                            stream.response.close = true
                            # The handler's response may declare framing for a
                            # body the error path never writes (e.g. a reused
                            # response whose body is already closed); reset it
                            # so closewrite can flush the error head instead of
                            # failing a Content-Length check before the head
                            # reaches the wire.
                            stream.response.content_length = 0
                            removeheader(stream.response.headers, "Content-Length")
                            removeheader(stream.response.headers, "Transfer-Encoding")
                            startwrite(stream)
                            closewrite(stream)
                        end
                    end
                    if !(@atomic :acquire stream.head_committed)
                        # No head reached the wire: the handler's own headers
                        # failed the attempt above, or writing had started with
                        # a deferred fixed-length head (#1303). Answer with a
                        # new error response.
                        _try_write_server_error!(tracked.conn, request, status)
                    end
                    # Return without `closewrite`: the connection closes, and a body
                    # that already started stays unterminated, so the client can tell
                    # the response is incomplete. A close-delimited body has no end
                    # to leave out, so its connection is reset.
                    stream.write_mode == _ServerStreamWriteMode.IDENTITY && (@atomic :acquire stream.head_committed) &&
                        _reset_server_transport!(tracked.conn)
                    return nothing
                end
            else
                if pending === nothing
                    handler_request = try
                        _write_continue_before_buffering!(tracked.conn, request, server.max_body_bytes)
                        _buffer_server_request(request, server.max_body_bytes)
                    catch err
                        status = _server_error_status(err)
                        _try_write_server_error!(tracked.conn, request, status === nothing ? 500 : status::Int)
                        return nothing
                    end
                    response = try
                        _call_request_handler(server, handler_request)
                    catch err
                        _log_handler_error(err, catch_backtrace(), request, tracked.conn)
                        _try_write_server_error!(tracked.conn, request, 500)
                        return nothing
                    end
                else
                    handler_request, response = pending
                    pending = nothing
                end
                if !(response isa Response)
                    @error "server handler must return HTTP.Response, got $(typeof(response))"
                    _try_write_server_error!(tracked.conn, request, 500)
                    return nothing
                end
                # A handler may return one response for many requests at once: never store request state on it.
                response_obj = response::Response
                # Build the head before writing anything, so that a response
                # that cannot be sent, such as one whose streaming body was
                # already sent (#1333) or one with an invalid header, gets 500.
                peer_http10 = handler_request.proto_minor == UInt8(0)
                head, use_chunked, trailer_values, allows_body = try
                    _response_head(response_obj, _is_head_request(handler_request), peer_http10, write_buffer)
                catch err
                    _log_handler_error(err, catch_backtrace(), request, tracked.conn)
                    _close_response_body!(response_obj)
                    _try_write_server_error!(tracked.conn, request, 500)
                    return nothing
                end
                _set_write_deadline!(server, tracked.conn)
                try
                    _write_response_parts!(tracked.conn, head, response_obj, use_chunked, trailer_values, allows_body, write_buffer)
                catch err
                    # The head may be out, so close the connection and leave the
                    # body unfinished; reset it when the body is close-delimited.
                    # An error that is not the connection's came from the
                    # response body, such as a failing body callback.
                    _is_conn_write_error(err::Exception) || _log_handler_error(err, catch_backtrace(), request, tracked.conn)
                    allows_body && !use_chunked && response_obj.content_length < 0 && _reset_server_transport!(tracked.conn)
                    return nothing
                finally
                    _close_response_body!(response_obj)
                end
                _clear_deadlines!(server, tracked.conn)
                _server_shutting_down(server) && !_drain_buffered(server, reader) && return nothing
                if _request_wants_close(handler_request) || _response_wants_close(response_obj)
                    return nothing
                end
                # A body sent without a length or chunking ends only when the connection closes.
                allows_body && !use_chunked && response_obj.content_length < 0 && _response_has_body(response_obj) && return nothing
            end
            after_reply = true
        end
    finally
        _finalize_server_conn!(server, tracked)
    end
    return nothing
end

# An OS error from accept, such as EMFILE (too many open files), passes once
# connections close, so it must not end the accept loop: log it, wait, and let
# the caller retry. The wait doubles from 5 ms to 1 s over consecutive failures;
# the return value is the wait used, to pass back in on the next failure.
function _wait_after_accept_error(err::Base.SystemError, delay_s::Float64)::Float64
    delay_s = delay_s == 0.0 ? 0.005 : min(2 * delay_s, 1.0)
    @error "server accept error; retrying" exception = err retry_in_s = delay_s
    IOPoll.sleep(delay_s)
    return delay_s
end

function _serve_listener!(server::Server, listener::Union{TCP.Listener,TLS.Listener}, ready::Threads.Event)
    _server_shutting_down(server) && throw(ProtocolError("server is shutting down"))
    _mark_server_listening!(server, listener)
    notify(ready)
    accept_delay_s = 0.0
    while true
        _server_shutting_down(server) && return nothing
        conn = try
            _accept_server_conn!(listener)
        catch err
            if _server_shutting_down(server)
                return nothing
            end
            if err isa IOPoll.NetClosingError || err isa EOFError
                return nothing
            end
            err isa Base.SystemError || rethrow(err)
            accept_delay_s = _wait_after_accept_error(err, accept_delay_s)
            continue
        end
        accept_delay_s = 0.0
        tracked = _ServerConn(conn, ReentrantLock(), nothing, _ConnState.NEW, floor(Int64, time()))
        _track_conn!(server, tracked)
        @_spawn_interactive _serve_conn!(server, tracked, conn)
    end
    return nothing
end

# Bind in the caller, not in the server task, so a busy port throws
# `AddressInUseError` instead of a `TaskFailedException`.
function _listen_tcp(network::AbstractString, address::String, backlog::Integer, reuseaddr::Bool)::TCP.Listener
    try
        return TCP.listen(network, address; backlog=backlog, reuseaddr=reuseaddr)
    catch err
        wrapped = _wrap_server_listen_error(err, address)
        wrapped === err ? rethrow() : throw(wrapped)
    end
end

function _check_server_startable(server::Server)::Nothing
    state = _server_state(server)
    state == _ServerState.CLOSED && throw(ProtocolError("closed servers cannot be restarted"))
    state == _ServerState.RUNNING && throw(ProtocolError("server is already running"))
    return nothing
end

function _start_server_task!(f::F, server::Server)::Server where {F}
    _check_server_startable(server)
    ready = Threads.Event(true)
    pool = _uses_event_loop(server) ? :default : :interactive
    task = Threads.@spawn pool begin
        try
            f(ready)
        catch
            notify(ready)
            rethrow()
        end
    end
    lock(server.lock)
    try
        server.serve_task = task
    finally
        unlock(server.lock)
    end
    wait(ready)
    # Surface a startup failure to the caller. Bind errors are raised before
    # the task starts (`_listen_tcp`); anything that fails inside the task is
    # rethrown as `TaskFailedException` without unwrapping, because the JuliaC
    # trim verifier rejects `current_exceptions(::Task)` and
    # `getproperty(::TaskFailedException, :task)`.
    if istaskdone(task) && istaskfailed(task)
        wait(task)
    end
    return server
end

"""
    listen!(server) -> Server

Start `server`, made with the [`Server`](@ref) constructor, in the background
and return it.
"""
function listen!(server::Server)::Server
    _check_server_startable(server)
    listener = _listen_tcp(server.network, _listen_address(server), server.backlog, server.reuseaddr)
    try
        return _start_server_task!(server) do ready
            try
                _serve_listener!(server, listener, ready)
            finally
                @try_ignore TCP.close(listener)
            end
        end
    catch
        @try_ignore TCP.close(listener)
        rethrow()
    end
end

@inline function _resolve_server_timeout_ns(ns_name::AbstractString, ns_value::Integer, seconds_name::AbstractString, seconds_value)::Int64
    seconds_value === nothing && return Int64(ns_value)
    ns_value == 0 || throw(ArgumentError("$(seconds_name) cannot be combined with $(ns_name)"))
    return _timeout_ns_from_seconds(seconds_name, seconds_value)
end

@inline function _resolve_server_timeouts(
    read_timeout_ns::Integer,
    read_timeout,
    read_header_timeout_ns::Integer,
    read_header_timeout,
    write_timeout_ns::Integer,
    write_timeout,
    idle_timeout_ns::Integer,
    idle_timeout,
    readtimeout,
)::Tuple{Int64,Int64,Int64,Int64}
    effective_read_timeout_ns = _resolve_server_timeout_ns("read_timeout_ns", read_timeout_ns, "read_timeout", read_timeout)
    if readtimeout !== nothing
        read_timeout === nothing || throw(ArgumentError("readtimeout cannot be combined with read_timeout"))
        read_timeout_ns == 0 || throw(ArgumentError("readtimeout cannot be combined with read_timeout_ns"))
        @warn "`readtimeout` is deprecated; use `read_timeout` for server inactivity timeouts" maxlog=1
        effective_read_timeout_ns = _timeout_ns_from_seconds("readtimeout", readtimeout)
    end
    return (
        effective_read_timeout_ns,
        _resolve_server_timeout_ns("read_header_timeout_ns", read_header_timeout_ns, "read_header_timeout", read_header_timeout),
        _resolve_server_timeout_ns("write_timeout_ns", write_timeout_ns, "write_timeout", write_timeout),
        _resolve_server_timeout_ns("idle_timeout_ns", idle_timeout_ns, "idle_timeout", idle_timeout),
    )
end

@inline function _warn_server_verbose_compat(verbose)::Nothing
    verbose === nothing || verbose === false || @warn "`verbose` is accepted for compatibility on the HTTP 2.0 server but is not implemented yet" maxlog=1
    return nothing
end

"""
    listen!(handler, host="127.0.0.1", port=8080; kwargs...) -> Server
    listen!(handler, port; kwargs...) -> Server
    listen!(handler, listener; kwargs...) -> Server

Start an HTTP server in the background and return its [`Server`](@ref).
`handler(stream::Stream)` reads each request from the [`Stream`](@ref) and
writes the response to it. `listen!` takes the keywords of [`serve!`](@ref)
except `max_body_bytes`, since a stream handler reads the body itself, and
`event_loop`.
"""
function listen!(
    handler::F, host::AbstractString="127.0.0.1", port_num::Integer=8080;
    read_timeout_ns::Integer=Int64(0),
    read_header_timeout_ns::Integer=Int64(0),
    write_timeout_ns::Integer=Int64(0),
    idle_timeout_ns::Integer=Int64(0),
    read_timeout=nothing,
    read_header_timeout=nothing,
    write_timeout=nothing,
    idle_timeout=nothing,
    readtimeout=nothing,
    verbose=nothing,
    max_header_bytes::Integer=1 * 1024 * 1024,
    http2_settings::HTTP2Settings=HTTP2Settings(),
    max_concurrent_streams::Integer=_H2_DEFAULT_MAX_CONCURRENT_STREAMS,
    allow_h2c::Bool=true,
    invokelatest::Bool=false,
    listenany::Bool=false,
    reuseaddr::Bool=true,
    backlog::Integer=128,
) where {F}
    effective_read_timeout_ns, effective_read_header_timeout_ns, effective_write_timeout_ns, effective_idle_timeout_ns =
        _resolve_server_timeouts(read_timeout_ns, read_timeout, read_header_timeout_ns, read_header_timeout, write_timeout_ns, write_timeout, idle_timeout_ns, idle_timeout, readtimeout)
    _warn_server_verbose_compat(verbose)
    return listen!(Server(
        network="tcp",
        address=HostResolvers.join_host_port(host, Int(port_num)),
        handler=handler,
        stream=true,
        read_timeout_ns=effective_read_timeout_ns,
        read_header_timeout_ns=effective_read_header_timeout_ns,
        write_timeout_ns=effective_write_timeout_ns,
        idle_timeout_ns=effective_idle_timeout_ns,
        max_header_bytes=max_header_bytes,
        http2_settings=http2_settings,
        max_concurrent_streams=max_concurrent_streams,
        allow_h2c=allow_h2c,
        invokelatest=invokelatest,
        listenany=listenany,
        reuseaddr=reuseaddr,
        backlog=backlog,
    ))
end

function listen!(
    handler::F, port_num::Integer;
    read_timeout_ns::Integer=Int64(0),
    read_header_timeout_ns::Integer=Int64(0),
    write_timeout_ns::Integer=Int64(0),
    idle_timeout_ns::Integer=Int64(0),
    read_timeout=nothing,
    read_header_timeout=nothing,
    write_timeout=nothing,
    idle_timeout=nothing,
    readtimeout=nothing,
    verbose=nothing,
    max_header_bytes::Integer=1 * 1024 * 1024,
    http2_settings::HTTP2Settings=HTTP2Settings(),
    max_concurrent_streams::Integer=_H2_DEFAULT_MAX_CONCURRENT_STREAMS,
    allow_h2c::Bool=true,
    invokelatest::Bool=false,
    listenany::Bool=false,
    reuseaddr::Bool=true,
    backlog::Integer=128,
) where {F}
    return listen!(
        handler,
        "127.0.0.1",
        port_num;
        read_timeout_ns=read_timeout_ns,
        read_header_timeout_ns=read_header_timeout_ns,
        write_timeout_ns=write_timeout_ns,
        idle_timeout_ns=idle_timeout_ns,
        read_timeout=read_timeout,
        read_header_timeout=read_header_timeout,
        write_timeout=write_timeout,
        idle_timeout=idle_timeout,
        readtimeout=readtimeout,
        verbose=verbose,
        max_header_bytes=max_header_bytes,
        http2_settings=http2_settings,
        max_concurrent_streams=max_concurrent_streams,
        allow_h2c=allow_h2c,
        invokelatest=invokelatest,
        listenany=listenany,
        reuseaddr=reuseaddr,
        backlog=backlog,
    )
end

function listen!(
    handler::F, listener::Union{TCP.Listener,TLS.Listener};
    read_timeout_ns::Integer=Int64(0),
    read_header_timeout_ns::Integer=Int64(0),
    write_timeout_ns::Integer=Int64(0),
    idle_timeout_ns::Integer=Int64(0),
    read_timeout=nothing,
    read_header_timeout=nothing,
    write_timeout=nothing,
    idle_timeout=nothing,
    readtimeout=nothing,
    verbose=nothing,
    max_header_bytes::Integer=1 * 1024 * 1024,
    http2_settings::HTTP2Settings=HTTP2Settings(),
    max_concurrent_streams::Integer=_H2_DEFAULT_MAX_CONCURRENT_STREAMS,
    allow_h2c::Bool=true,
    invokelatest::Bool=false,
    listenany::Bool=false,
    reuseaddr::Bool=true,
    backlog::Integer=128,
    ) where {F}
    effective_read_timeout_ns, effective_read_header_timeout_ns, effective_write_timeout_ns, effective_idle_timeout_ns =
        _resolve_server_timeouts(read_timeout_ns, read_timeout, read_header_timeout_ns, read_header_timeout, write_timeout_ns, write_timeout, idle_timeout_ns, idle_timeout, readtimeout)
    _warn_server_verbose_compat(verbose)
    listenany && throw(ArgumentError("listenany is not valid when passing an existing listener"))
    _ = reuseaddr
    _ = backlog
    bound_address, _ = _listener_bound_address(listener)
    server = Server(
        network="tcp",
        address=bound_address,
        handler=handler,
        stream=true,
        read_timeout_ns=effective_read_timeout_ns,
        read_header_timeout_ns=effective_read_header_timeout_ns,
        write_timeout_ns=effective_write_timeout_ns,
        idle_timeout_ns=effective_idle_timeout_ns,
        max_header_bytes=max_header_bytes,
        http2_settings=http2_settings,
        max_concurrent_streams=max_concurrent_streams,
        allow_h2c=allow_h2c,
        invokelatest=invokelatest,
        listenany=false,
        reuseaddr=reuseaddr,
        backlog=backlog,
    )
    return _start_server_task!(server) do ready
        _serve_listener!(server, listener, ready)
    end
end

"""
    listen(handler, args...; kwargs...) -> Server

Like [`listen!`](@ref), but block until the server is closed.
"""
function listen(handler::F, args...; kwargs...) where {F}
    server = listen!(handler, args...; kwargs...)
    try
        wait(server)
    finally
        @try_ignore begin
            close(server)
        end
    end
    return server
end

"""
    serve!(handler, host="127.0.0.1", port=8080; kwargs...) -> Server
    serve!(handler, port; kwargs...) -> Server
    serve!(handler, listener; kwargs...) -> Server

Start an HTTP server in the background and return its [`Server`](@ref).
`handler(req::Request)` returns the [`Response`](@ref) for each request; a
handler that throws sends `500 Internal Server Error`. Port `0` picks a free
port. `listener` is a listener from `Reseau.TCP.listen` or
`Reseau.TLS.listen`; pass a TLS listener to serve HTTPS. By default, server
tasks run on Julia's `:interactive` thread pool. See [`Server`](@ref).

# Keywords

- `event_loop = false` (experimental): poll plain TCP connections on Linux
  x86-64 or ARM64 with one event loop per worker in Julia's `:default` thread
  pool, instead of one task per connection on `:interactive`. One task handles
  many requests, with fresh task-local storage per call. When a handler yields
  or keeps a worker busy, another task takes over polling and that connection
  stays with the regular server, as do split or pipelined requests, upgrades,
  HTTP/2, and streaming responses. A non-yielding handler needs at least two
  default threads for polling to continue. TLS listeners and unsupported
  platforms throw `ArgumentError` at startup.
- `read_header_timeout`, `read_timeout`, `write_timeout`, `idle_timeout`:
  timeouts in seconds, all off by default. Each also has a nanosecond form
  ending in `_ns`, such as `read_timeout_ns`. `read_header_timeout` limits
  reading a request's head, `read_timeout` then limits reading its body, and
  `idle_timeout` limits the wait for the next request on a kept-alive
  connection. The header and idle timeouts fall back to `read_timeout` when
  they are `0`. A request whose head or body times out gets
  `408 Request Timeout`.
- `max_body_bytes = 64 MiB`: the largest request body `serve!` reads into
  memory; a larger one gets `413 Content Too Large`. `0` means no limit.
- `max_header_bytes = 1 MiB`: the largest request head.
- `http2_settings`: the [`HTTP2Settings`](@ref) for HTTP/2 connections.
- `max_concurrent_streams = 100`: the most HTTP/2 streams a connection may
  have open; `0` means no limit.
- `allow_h2c = true`: serve cleartext HTTP/2 to clients that send the HTTP/2
  connection preface.
- `invokelatest = false`: `true` calls `handler` through `Base.invokelatest`,
  so it sees methods defined after the server starts. Without it, a route
  registered on a running `Router` gets `500 Internal Server Error`, and a
  handler edited with Revise keeps running its old code.
- `listenany = false`: `true` ignores `port` and listens on a free port.
- `reuseaddr = true`, `backlog = 128`: options for the listener that `serve!`
  creates; they do not apply to a `listener` argument.

# Extended help

`readtimeout` is a deprecated name for `read_timeout`.
"""
function serve!(
    handler::F,
    listener::Union{TCP.Listener,TLS.Listener};
    event_loop::Bool=false,
    read_timeout_ns::Integer=Int64(0),
    read_header_timeout_ns::Integer=Int64(0),
    write_timeout_ns::Integer=Int64(0),
    idle_timeout_ns::Integer=Int64(0),
    read_timeout=nothing,
    read_header_timeout=nothing,
    write_timeout=nothing,
    idle_timeout=nothing,
    readtimeout=nothing,
    verbose=nothing,
    max_header_bytes::Integer=1 * 1024 * 1024,
    max_body_bytes::Integer=_SERVER_DEFAULT_MAX_BODY_BYTES,
    http2_settings::HTTP2Settings=HTTP2Settings(),
    max_concurrent_streams::Integer=_H2_DEFAULT_MAX_CONCURRENT_STREAMS,
    allow_h2c::Bool=true,
    invokelatest::Bool=false,
    listenany::Bool=false,
    reuseaddr::Bool=true,
    backlog::Integer=128,
) where {F}
    event_loop && _check_event_loop(listener)
    effective_read_timeout_ns, effective_read_header_timeout_ns, effective_write_timeout_ns, effective_idle_timeout_ns =
        _resolve_server_timeouts(read_timeout_ns, read_timeout, read_header_timeout_ns, read_header_timeout, write_timeout_ns, write_timeout, idle_timeout_ns, idle_timeout, readtimeout)
    _warn_server_verbose_compat(verbose)
    listenany && throw(ArgumentError("listenany is not valid when passing an existing listener"))
    _ = reuseaddr
    _ = backlog
    bound_address, _ = _listener_bound_address(listener)
    server = Server(
        network="tcp",
        address=bound_address,
        handler=handler,
        stream=false,
        read_timeout_ns=effective_read_timeout_ns,
        read_header_timeout_ns=effective_read_header_timeout_ns,
        write_timeout_ns=effective_write_timeout_ns,
        idle_timeout_ns=effective_idle_timeout_ns,
        max_header_bytes=max_header_bytes,
        max_body_bytes=max_body_bytes,
        http2_settings=http2_settings,
        max_concurrent_streams=max_concurrent_streams,
        allow_h2c=allow_h2c,
        invokelatest=invokelatest,
        listenany=false,
        reuseaddr=reuseaddr,
        backlog=backlog,
    )
    event_loop && return _start_event_loops!(server, listener::TCP.Listener)
    return _start_server_task!(server) do ready
        _serve_listener!(server, listener, ready)
    end
end

function serve!(
    handler::F,
    host::AbstractString="127.0.0.1",
    port_num::Integer=8080;
    event_loop::Bool=false,
    read_timeout_ns::Integer=Int64(0),
    read_header_timeout_ns::Integer=Int64(0),
    write_timeout_ns::Integer=Int64(0),
    idle_timeout_ns::Integer=Int64(0),
    read_timeout=nothing,
    read_header_timeout=nothing,
    write_timeout=nothing,
    idle_timeout=nothing,
    readtimeout=nothing,
    verbose=nothing,
    max_header_bytes::Integer=1 * 1024 * 1024,
    max_body_bytes::Integer=_SERVER_DEFAULT_MAX_BODY_BYTES,
    http2_settings::HTTP2Settings=HTTP2Settings(),
    max_concurrent_streams::Integer=_H2_DEFAULT_MAX_CONCURRENT_STREAMS,
    allow_h2c::Bool=true,
    invokelatest::Bool=false,
    listenany::Bool=false,
    reuseaddr::Bool=true,
    backlog::Integer=128,
) where {F}
    event_loop && _check_event_loop()
    bind_address = HostResolvers.join_host_port(host, listenany ? 0 : Int(port_num))
    listener = _listen_tcp("tcp", bind_address, backlog, reuseaddr)
    try
        return serve!(
            handler,
            listener;
            event_loop=event_loop,
            read_timeout_ns=read_timeout_ns,
            read_header_timeout_ns=read_header_timeout_ns,
            write_timeout_ns=write_timeout_ns,
            idle_timeout_ns=idle_timeout_ns,
            read_timeout=read_timeout,
            read_header_timeout=read_header_timeout,
            write_timeout=write_timeout,
            idle_timeout=idle_timeout,
            readtimeout=readtimeout,
            verbose=verbose,
            max_header_bytes=max_header_bytes,
            max_body_bytes=max_body_bytes,
            http2_settings=http2_settings,
            max_concurrent_streams=max_concurrent_streams,
            allow_h2c=allow_h2c,
            invokelatest=invokelatest,
            reuseaddr=reuseaddr,
            backlog=backlog,
        )
    catch
        @try_ignore begin
            TCP.close(listener)
        end
        rethrow()
    end
end

function serve!(
    handler::F,
    port_num::Integer;
    event_loop::Bool=false,
    read_timeout_ns::Integer=Int64(0),
    read_header_timeout_ns::Integer=Int64(0),
    write_timeout_ns::Integer=Int64(0),
    idle_timeout_ns::Integer=Int64(0),
    read_timeout=nothing,
    read_header_timeout=nothing,
    write_timeout=nothing,
    idle_timeout=nothing,
    readtimeout=nothing,
    verbose=nothing,
    max_header_bytes::Integer=1 * 1024 * 1024,
    max_body_bytes::Integer=_SERVER_DEFAULT_MAX_BODY_BYTES,
    http2_settings::HTTP2Settings=HTTP2Settings(),
    max_concurrent_streams::Integer=_H2_DEFAULT_MAX_CONCURRENT_STREAMS,
    allow_h2c::Bool=true,
    invokelatest::Bool=false,
    listenany::Bool=false,
    reuseaddr::Bool=true,
    backlog::Integer=128,
) where {F}
    return serve!(
        handler,
        "127.0.0.1",
        port_num;
        event_loop=event_loop,
        read_timeout_ns=read_timeout_ns,
        read_header_timeout_ns=read_header_timeout_ns,
        write_timeout_ns=write_timeout_ns,
        idle_timeout_ns=idle_timeout_ns,
        read_timeout=read_timeout,
        read_header_timeout=read_header_timeout,
        write_timeout=write_timeout,
        idle_timeout=idle_timeout,
        readtimeout=readtimeout,
        verbose=verbose,
        max_header_bytes=max_header_bytes,
        max_body_bytes=max_body_bytes,
        http2_settings=http2_settings,
        max_concurrent_streams=max_concurrent_streams,
        allow_h2c=allow_h2c,
        invokelatest=invokelatest,
        listenany=listenany,
        reuseaddr=reuseaddr,
        backlog=backlog,
    )
end

"""
    serve(handler, args...; kwargs...) -> Server

Like [`serve!`](@ref), but block until the server is closed.
"""
function serve(
    handler::F,
    args...;
    event_loop::Bool=false,
    read_timeout_ns::Integer=Int64(0),
    read_header_timeout_ns::Integer=Int64(0),
    write_timeout_ns::Integer=Int64(0),
    idle_timeout_ns::Integer=Int64(0),
    read_timeout=nothing,
    read_header_timeout=nothing,
    write_timeout=nothing,
    idle_timeout=nothing,
    readtimeout=nothing,
    verbose=nothing,
    max_header_bytes::Integer=1 * 1024 * 1024,
    max_body_bytes::Integer=_SERVER_DEFAULT_MAX_BODY_BYTES,
    http2_settings::HTTP2Settings=HTTP2Settings(),
    max_concurrent_streams::Integer=_H2_DEFAULT_MAX_CONCURRENT_STREAMS,
    allow_h2c::Bool=true,
    invokelatest::Bool=false,
    listenany::Bool=false,
    reuseaddr::Bool=true,
    backlog::Integer=128,
) where {F}
    server = serve!(
        handler,
        args...;
        event_loop=event_loop,
        read_timeout_ns=read_timeout_ns,
        read_header_timeout_ns=read_header_timeout_ns,
        write_timeout_ns=write_timeout_ns,
        idle_timeout_ns=idle_timeout_ns,
        read_timeout=read_timeout,
        read_header_timeout=read_header_timeout,
        write_timeout=write_timeout,
        idle_timeout=idle_timeout,
        readtimeout=readtimeout,
        verbose=verbose,
        max_header_bytes=max_header_bytes,
        max_body_bytes=max_body_bytes,
        http2_settings=http2_settings,
        max_concurrent_streams=max_concurrent_streams,
        allow_h2c=allow_h2c,
        invokelatest=invokelatest,
        listenany=listenany,
        reuseaddr=reuseaddr,
        backlog=backlog,
    )
    try
        wait(server)
    finally
        @try_ignore begin
            close(server)
        end
    end
    return server
end

"""
    HTTP.precompile_server(F::Type) -> Bool

Compile the code that a server whose handler has type `F` runs to accept
connections and answer requests, for [`serve!`](@ref) and [`listen!`](@ref)
alike, over HTTP/1.1 and HTTP/2, with or without TLS. Nothing runs and no
socket opens. Like `precompile`, it returns `false` when some of that code
cannot be compiled.

Without it, a new process compiles this code for its handler type when the
server starts and when the first connection and the first HTTP/2 request
arrive, which can take more than a second. Call `precompile_server` in a
package's precompile workload, with the type of the handler the package serves,
so that the package image keeps the code:

```julia
handler(req::HTTP.Request) = HTTP.Response(200, "ok")
HTTP.precompile_server(typeof(handler))
```
"""
function precompile_server(::Type{F}) where {F}
    S = Server{F}
    # The accept loop, each connection, and each HTTP/2 stream run in tasks of
    # their own, so compiling one does not compile the next.
    ok = true
    for L in (TCP.Listener, TLS.Listener)
        ok &= precompile(_serve_listener!, (S, L, Threads.Event))
    end
    for C in (TCP.Conn, TLS.Conn)
        ok &= precompile(_serve_conn!, (S, _ServerConn, C))
        ok &= precompile(_handle_h2_stream!, (
            S, _ServerConn, C, ReentrantLock, _H2SendWindowState, ReentrantLock,
            Dict{UInt32,_H2ServerStreamState}, UInt32, _H2ServerStreamState, Vector{HeaderField},
        ))
    end
    return ok
end
