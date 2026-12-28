# Serving HTTP/1.1, HTTP/2, HTTPS, and WebSockets on Reseau's event loops.
#
# Reseau calls `_loop_turn!` whenever a connection has input, its read deadline
# has passed, or the server is closing. A turn answers what has arrived. It may
# also wait (for the rest of a request body, in the handler, or for a slow
# client): Reseau then lets a standby runner take over the loop meanwhile.

mutable struct _LoopConn{S<:Server,C<:Union{TCP.Conn,TLS.Conn}}
    const tracked::_ServerConn
    # The connection has answered at least one request.
    after_reply::Bool
    # The start of a request whose head has not arrived in full.
    input::Vector{UInt8}
    h2::Union{Nothing,_H2Serving{S,C}}
end

# Shared by all connections without partial input. Never modified.
const _NO_INPUT = UInt8[]

@inline _conn_tryread!(conn::TCP.Conn, buf::AbstractVector{UInt8}) = TCP.tryread!(conn, buf)
@inline _conn_tryread!(conn::TLS.Conn, buf::AbstractVector{UInt8}) = TLS.tryread!(conn, buf)

function _start_event_loops!(server::S, listener::L)::S where {S<:Server,L<:Union{TCP.Listener,TLS.Listener}}
    _check_server_startable(server)
    isopen(listener) || throw(IOPoll.NetClosingError())
    effective_listener = _limit_handshakes(server, listener)
    C = listener isa TLS.Listener ? TLS.Conn : TCP.Conn
    _mark_server_listening!(server, listener)
    ready = Threads.Event(true)
    pool = server.threadpool === :interactive && Threads.nthreads(:interactive) > 0 ? :interactive : :default
    task = EventLoops._spawn_on_pool(pool) do
        try
            EventLoops._accept(
                (conn, c, buf) -> _loop_turn!(server, conn, c, buf),
                effective_listener;
                setup = conn -> _loop_conn(server, conn),
                threadpool = server.threadpool,
                drain_timeout = Inf,
                ready = ready,
                onjob = _run_h2_stream_job!,
                job_type = _H2StreamJob{S,C},
            )
        catch
            notify(ready)
            rethrow()
        finally
            _set_server_state!(server, _ServerState.CLOSED)
        end
    end
    lock(server.lock)
    try
        server.serve_task = task
    finally
        unlock(server.lock)
    end
    wait(ready)
    # Surface a startup failure to the caller without unwrapping
    # `TaskFailedException`, so `juliac --trim` stays statically resolvable.
    if istaskdone(task) && istaskfailed(task)
        wait(task)
    end
    return server
end

# The header timeout covers the TLS handshake before the first request head.
_limit_handshakes(::Server, listener::TCP.Listener) = listener
function _limit_handshakes(server::Server, listener::TLS.Listener)
    limit = server.read_header_timeout_ns > 0 ? server.read_header_timeout_ns : server.read_timeout_ns
    config = listener.config
    limit > 0 && config.handshake_timeout_ns == 0 || return listener
    return TLS.Listener(listener.listener, TLS.Config(config; handshake_timeout_ns=limit))
end

function _loop_conn(server::S, conn::C) where {S<:Server,C<:Union{TCP.Conn,TLS.Conn}}
    tracked = _ServerConn(conn)
    _track_conn!(server, tracked)
    c = _LoopConn{S,C}(tracked, false, _NO_INPUT, nothing)
    if _server_shutting_down(server)
        _finalize_server_conn!(server, tracked)
        return c
    end
    if conn isa TLS.Conn && TLS.connection_state(conn).alpn_protocol == "h2"
        c.h2 = _H2Serving(server, tracked, conn, _ConnReader(conn))
    end
    _set_read_deadline_for_header!(server, conn)
    return c
end

function _loop_turn!(server::Server, conn::C, c::_LoopConn, buf::Vector{UInt8})::Nothing where {C<:Union{TCP.Conn,TLS.Conn}}
    h2 = c.h2
    if h2 !== nothing
        _serve_h2_frames!(h2)
        return nothing
    end
    keep = false
    try
        websocket = c.tracked.websocket
        keep = websocket === nothing ? _loop_h1_turn!(server, conn, c, buf) : _run!(websocket, _WS_TURN, _server_shutting_down(server), buf)
    catch err
        action = _classify_server_conn_error(err::Exception)
        action == _SERVER_CONN_ERR_RETHROW && rethrow()
        # Between requests, an idle client gets no error response.
        waiting = c.after_reply && isempty(c.input)
        action == _SERVER_CONN_ERR_TIMEOUT && !waiting && _try_write_server_error!(conn, nothing, 408)
    finally
        keep || _finalize_server_conn!(server, c.tracked)
    end
    return nothing
end

# Returns whether the connection stays open.
function _loop_h1_turn!(server::Server, conn::C, c::_LoopConn, buf::Vector{UInt8})::Bool where {C<:Union{TCP.Conn,TLS.Conn}}
    n = _conn_tryread!(conn, buf)
    n === nothing && return !_server_shutting_down(server)
    input = buf
    if n == 0
        isempty(c.input) && return false
        # Let the general HTTP/1 path answer a truncated request cleanly.
        input = c.input
        n = length(input)
    elseif !isempty(c.input) || !_head_arrived(buf, 1, n)
        if isempty(c.input)
            c.input = buf[1:n]
            c.after_reply && _set_read_deadline_for_header!(server, conn)
        else
            append!(c.input, view(buf, 1:n))
        end
        _awaits_head(server, c, n) && return !_server_shutting_down(server)
        input = c.input
        n = length(input)
    end
    request = server.stream ? nothing : _scan_request(input, n, server.max_header_bytes, server.max_body_bytes)
    # A body that arrived with its head still has to honor the body deadline.
    if request === nothing || (request.content_length > 0 && server.read_timeout_ns > 0)
        go_on = _loop_h1_general!(server, conn, c, input === buf ? buf[1:n] : input)
        # WebSocket messages may have arrived right behind the upgrade handshake.
        websocket = c.tracked.websocket
        websocket === nothing || return _run!(websocket, _WS_DELIVER, false, buf)
        go_on || return false
        c.h2 === nothing || return true
    else
        _set_conn_state!(c.tracked, _ConnState.ACTIVE)
        _loop_h1_request!(server, conn, c, request, buf) || return false
    end
    c.input = _NO_INPUT
    c.after_reply = true
    if _server_has_any_timeouts(server)
        _clear_deadlines!(server, conn)
        _set_idle_deadline!(server, conn)
    end
    _set_conn_state!(c.tracked, _ConnState.IDLE)
    return !_server_shutting_down(server)
end

# Whether the empty line that ends a request head is among `buf[start:stop]`.
function _head_arrived(buf::Vector{UInt8}, start::Int, stop::Int)::Bool
    # Most requests arrive whole without a body.
    stop - start >= 3 && @inbounds(buf[stop] == 0x0a && buf[stop-1] == 0x0d && buf[stop-2] == 0x0a && buf[stop-3] == 0x0d) && return true
    at = start
    while true
        at = findnext(==(0x0a), buf, at)
        (at === nothing || at > stop) && return false
        at >= start + 3 && @inbounds(buf[at-1] == 0x0d && buf[at-2] == 0x0a && buf[at-3] == 0x0d) && return true
        at += 1
    end
end

# Whether to wait for more of the head in `c.input`, whose last `n` bytes are new.
# Input that cannot become a valid request is rejected immediately.
function _awaits_head(server::Server, c::_LoopConn, n::Int)::Bool
    input = c.input
    stop = length(input)
    stop > server.max_header_bytes && return false
    if !c.after_reply && server.allow_h2c && c.tracked.conn isa TCP.Conn
        # The HTTP/2 preface contains an empty line before its end.
        k = min(stop, length(_H2_PREFACE))
        view(input, 1:k) == view(_H2_PREFACE, 1:k) && return k < length(_H2_PREFACE)
    end
    new = stop - n + 1
    _head_arrived(input, max(1, new - 3), stop) && return false
    line_end = findfirst(==(0x0a), input)
    (line_end === nothing || line_end < new) && return true
    line_end > 1 && input[line_end-1] == 0x0d || return false
    try
        _parse_request_line(String(input[1:line_end-2]))
    catch
        return false
    end
    return true
end

# One whole request, usually with a small response. Specialized on the request body.
function _loop_h1_request!(server::Server, conn::Union{TCP.Conn,TLS.Conn}, c::_LoopConn, request::Request{B}, buf::Vector{UInt8})::Bool where {B}
    response = try
        _call_handler(server, request)
    catch err
        _log_handler_error(err, catch_backtrace(), request, conn)
        _try_write_server_error!(conn, request, 500)
        return false
    end
    if response isa Response && !_is_head_request(request)
        # The request is parsed, so reuse `buf` to format a small response.
        room = length(buf)
        empty!(buf)
        try
            small = try
                _append_small_reply!(buf, response)
            catch err
                _log_handler_error(err, catch_backtrace(), request, conn)
                _try_write_server_error!(conn, request, 500)
                return false
            end
            if small
                _set_write_deadline!(server, conn)
                write(conn, buf)
                return !_request_wants_close(request)
            end
        finally
            resize!(buf, room)
        end
    end
    return _serve_h1_request!(server, c.tracked, request, UInt8[], Some(response))
end

# General HTTP/1 path (streaming, chunked bodies, pipelined requests, upgrades,
# and cleartext h2c preface) until all buffered requests have been answered.
function _loop_h1_general!(server::Server, conn::C, c::_LoopConn, input::Vector{UInt8})::Bool where {C<:Union{TCP.Conn,TLS.Conn}}
    source = if conn isa TCP.Conn && !c.after_reply
        use_h2, probed = _probe_h2_preface!(server, conn, input)
        if use_h2
            c.h2 = _H2Serving(server, c.tracked, conn, _ConnReader(probed))
            return _serve_h2_frames!(c.h2)
        end
        probed
    else
        _ServerPrefaceConn(input, conn)
    end
    return _serve_h1_requests!(server, c.tracked, _ConnReader(source), true)
end
