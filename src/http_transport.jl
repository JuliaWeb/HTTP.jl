# HTTP client transport, connection pooling, and low-level HTTP/1 roundtrip APIs.

using CodecZlib
import TranscodingStreams
using Reseau.TCP
using Reseau.HostResolvers
using Reseau.TLS
using Reseau.IOPoll
using Reseau.SOCKS
import Reseau: SocketOps

const _CONN_READER_DEFAULT_BUFFER_BYTES = 16 * 1024
const _TRANSPORT_WRITE_BODY_CHUNK_BYTES = 16 * 1024
const _REQUEST_WRITE_CONTINUE_PENDING = UInt8(0x0)
const _REQUEST_WRITE_CONTINUE_ALLOWED = UInt8(0x1)
const _REQUEST_WRITE_CONTINUE_SUPPRESSED = UInt8(0x2)
const _H1_BODY_EMPTY = UInt8(0x0)
const _H1_BODY_FIXED = UInt8(0x1)
const _H1_BODY_CHUNKED = UInt8(0x2)
const _H1_BODY_EOF = UInt8(0x3)
const _TransportHostResolver = typeof(HostResolvers.HostResolver())

"""
    _RequestDeadlineWriteIO(inner, conn, request)

Small write-through adapter that reapplies the request's current write deadline
before each outbound body write.
"""
mutable struct _RequestDeadlineWriteIO{S} <: IO
    inner::S
    conn
    request::Request
end

"""
    _ConnReader(conn, buffer_bytes=16*1024)

Buffered `IO` adapter layered over `TCP.Conn` or `TLS.Conn`.

HTTP/1 parsing wants a byte-oriented reader with a small amount of lookahead so
it can parse lines and then continue reading bodies from the same transport.
This type provides that without forcing the transport types themselves to own
HTTP-specific buffering policy.
"""
function _ConnReader(conn::Union{TCP.Conn,TLS.Conn}, buffer_bytes::Integer=_CONN_READER_DEFAULT_BUFFER_BYTES)
    buffer_bytes > 0 || throw(ArgumentError("buffer_bytes must be > 0"))
    return _ConnReader(Vector{UInt8}(undef, Int(buffer_bytes)), 1, 0, conn)
end

@inline function _set_conn_reader_conn!(reader::_ConnReader, conn::Union{TCP.Conn,TLS.Conn})::Nothing
    if conn isa TCP.Conn
        reader.conn = conn
    else
        reader.conn = conn::TLS.Conn
    end
    return nothing
end

@inline function _conn_reader_available(reader::_ConnReader)::Int
    reader.next > reader.stop && return 0
    return reader.stop - reader.next + 1
end

@inline function _request_write_deadline_needs_refresh(request::Request)::Bool
    return _request_write_idle_timeout_ns(request) > 0
end

@inline function _apply_request_write_deadline!(io::_RequestDeadlineWriteIO)::Nothing
    # The overall request deadline is applied once when the connection is
    # acquired. Only an idle timeout moves after each write and needs refresh.
    _request_write_deadline_needs_refresh(io.request) || return nothing
    _set_conn_write_deadline!(io.conn::Conn, _request_write_deadline_ns(io.request))
    return nothing
end

function Base.write(io::_RequestDeadlineWriteIO, b::UInt8)::Int
    _apply_request_write_deadline!(io)
    return write(io.inner, b)
end

function _request_deadline_write_bytes!(io::_RequestDeadlineWriteIO, data::AbstractVector{UInt8})::Int
    _apply_request_write_deadline!(io)
    return write(io.inner, data)
end

Base.write(io::_RequestDeadlineWriteIO, data::Vector{UInt8})::Int = _request_deadline_write_bytes!(io, data)
Base.write(io::_RequestDeadlineWriteIO, data::StridedVector{UInt8})::Int = _request_deadline_write_bytes!(io, data)
Base.write(io::_RequestDeadlineWriteIO, data::AbstractVector{UInt8})::Int = _request_deadline_write_bytes!(io, data)
# disambiguate vs Base's write(::IO, ::Base.CodeUnits) (#1302)
Base.write(io::_RequestDeadlineWriteIO, data::Base.CodeUnits{UInt8})::Int = _request_deadline_write_bytes!(io, data)

# Hook unsafe_write instead of write(::IO, ::Union{String, SubString{String}}):
# Base's generic string write funnels through unsafe_write, so strings still
# get the deadline applied, while extending `write` for String on a new IO
# type invalidates every abstractly-inferred `write(::IO, ::String)` call site
# in the ecosystem (measured: 1383 invalidated instances at `using` time).
function Base.unsafe_write(io::_RequestDeadlineWriteIO, p::Ptr{UInt8}, n::UInt)::Int
    _apply_request_write_deadline!(io)
    return unsafe_write(io.inner, p, n)
end

@inline function _fill_conn_reader!(reader::_ConnReader)::Int
    conn = reader.conn
    n = if conn isa TCP.Conn
        readbytes!(conn, reader.buf; all=false)
    elseif conn isa TLS.Conn
        readbytes!(conn, reader.buf; all=false)
    else
        error("unexpected _ConnReader conn type")
    end
    reader.next = 1
    reader.stop = n
    return n
end

function _upcoming_header_keys(reader::_ConnReader)::Int
    _conn_reader_available(reader) == 0 && return 0
    nkeys = 0
    line_start = reader.next
    i = reader.next
    while i <= reader.stop && nkeys < 1000
        if @inbounds(reader.buf[i]) == 0x0a
            line_len = i - line_start + 1
            if line_len == 1
                break
            end
            first = @inbounds(reader.buf[line_start])
            if first == 0x0d && line_len == 2
                break
            end
            if first != 0x20 && first != 0x09
                nkeys += 1
            end
            line_start = i + 1
        end
        i += 1
    end
    return nkeys
end

"""
    Conn

Internal pooled HTTP/1 connection record. It bundles the underlying transport,
the parser's `_ConnReader`, a reusable request serialization buffer, and a few
small pieces of pooling metadata such as `reused` and `last_used_ns`.
"""
mutable struct Conn
    key::String
    address::String
    secure::Bool
    tcp::Union{Nothing,TCP.Conn}
    tls::Union{Nothing,TLS.Conn}
    reader::_ConnReader
    request_buf::IOBuffer
    reused::Bool
    @atomic closed::Bool
    @atomic slot_released::Bool
    # When the connection was opened or last returned to the pool, by `time_ns()`
    # and by `_wall_time_ns()`; see `_idle_age_ns`.
    last_used_ns::Int64
    last_used_wall_ns::Int64
    # Server-advertised keep-alive idle bound (`Keep-Alive: timeout=<s>`, less
    # `_KEEPALIVE_TIMEOUT_MARGIN_NS`) in ns; `0` when the peer gave no hint.
    keepalive_timeout_ns::Int64
end

# The wall-clock time in nanoseconds since the Unix epoch.
_wall_time_ns()::Int64 = round(Int64, time() * 1.0e9)

# How long a pooled connection has been idle: from `since_ns` (by `time_ns()`)
# and `since_wall_ns` (by `_wall_time_ns()`) to now. `time_ns()` is not moved by
# changes to the system time, but on Linux it stops while the machine is
# suspended, as a Fly.io Machine or a sleeping laptop is. A connection left idle
# through a 10-minute suspend looks only as old as the time the machine ran,
# though the peer or a NAT has long since dropped it. The wall clock counts the
# suspend. The idle age is the larger of the two, so neither a suspend nor the
# system time being set back makes an old connection look new.
@inline function _idle_age_ns(since_ns::Int64, since_wall_ns::Int64, now_ns::Int64, now_wall_ns::Int64)::Int64
    return max(now_ns - since_ns, now_wall_ns - since_wall_ns)
end

const _CONN_WAITER_WAITING = UInt8(0)
const _CONN_WAITER_CONN = UInt8(1)
const _CONN_WAITER_DIAL = UInt8(2)
const _CONN_WAITER_ERROR = UInt8(3)
const _CONN_WAITER_CANCELED = UInt8(4)

mutable struct _ConnWaiter
    key::String
    signal::Threads.Event
    conn::Union{Nothing,Conn}
    err::Union{Nothing,Exception}
    @atomic state::UInt8
end

function _ConnWaiter(key::String)
    return _ConnWaiter(key, Threads.Event(true), nothing, nothing, _CONN_WAITER_WAITING)
end

mutable struct _RequestWriteState
    expects_continue::Bool
    @atomic continue_state::UInt8
    @atomic stop_upload::Bool
    @atomic allow_writer_close::Bool
    @atomic writer_done::Bool
    # The upload's failure, set before the writer closes the connection over it.
    @atomic err::Union{Nothing,Exception}
    # Wakes the upload task waiting for `100 Continue`: it fires at the wait's
    # deadline, or at once when the response decides the wait.
    continue_timer::Union{Nothing,IOPoll.TimerState}
end

function _RequestWriteState(expects_continue::Bool)
    continue_timer = expects_continue ? IOPoll.TimerState() : nothing
    return _RequestWriteState(expects_continue, _REQUEST_WRITE_CONTINUE_PENDING, false, true, false, nothing, continue_timer)
end

"""
    Transport(; tls_config=nothing, proxy=nothing, retry_bucket=RetryBucket(),
              max_idle_per_host=2, max_idle_total=64, max_conns_per_host=0,
              idle_timeout_ns=90_000_000_000, max_header_bytes=1024*1024,
              max_line_bytes=64*1024, local_addr=nothing)

The connection pool of a [`Client`](@ref), with the settings for opening
connections.

- `tls_config`: a `Reseau.TLS.Config` for `https://` connections.
- `proxy`: a [`ProxyConfig`](@ref), a proxy URL, or `nothing` to connect
  directly. A `Client` created without a `transport` uses
  [`ProxyFromEnvironment`](@ref) instead.
- `retry_bucket`: the [`RetryBucket`](@ref) that limits retries, or `nothing`.
- `max_idle_per_host`, `max_idle_total`: how many idle HTTP/1 connections to
  keep for one host and in all.
- `max_conns_per_host`: the most HTTP/1 connections to one host, counting idle,
  busy, and opening ones; further requests wait for one. `0` means no limit.
- `idle_timeout_ns`: how long, in nanoseconds, an idle HTTP/1 or HTTP/2
  connection stays reusable; `0` means no limit. Keep it below the idle timeout
  of NATs and load balancers on the path, often a few minutes, so that requests
  are not sent on connections they dropped. Idle time includes time the machine
  spent suspended or asleep. A response header
  `Keep-Alive: timeout=N` shortens it to `N - 1` seconds for that connection.
- `max_line_bytes`, `max_header_bytes`: the longest HTTP/1 response line and the
  largest response head (and chunked trailers); a longer one fails the request
  with a [`ProtocolError`](@ref). `max_line_bytes` defaults to the smaller of
  64 KiB and `max_header_bytes`. Raise it for servers that send very long
  header lines, such as large `Content-Security-Policy` values.
- `local_addr`: the source IP address of connections, as a string or a
  `Reseau.TCP.SocketAddrV4`/`SocketAddrV6`.
"""
mutable struct Transport
    host_resolver::_TransportHostResolver
    tls_config::Union{Nothing,TLS.Config}
    proxy::ProxyConfig
    retry_bucket::Union{Nothing,RetryBucket}
    max_idle_per_host::Int
    max_idle_total::Int
    max_conns_per_host::Int
    idle_timeout_ns::Int64
    max_line_bytes::Int
    max_header_bytes::Int
    lock::ReentrantLock
    waiter_condition::Threads.Condition
    idle::Dict{String,Vector{Conn}}
    waiters::Dict{String,Vector{_ConnWaiter}}
    conns_per_host::Dict{String,Int}
    @atomic idle_total::Int
    @atomic closed::Bool
    # Ends `waiters` waits at their request deadlines.
    const deadline_watch::_DeadlineWatch
end

mutable struct H1Body <: AbstractBody
    kind::UInt8
    reader::_ConnReader
    transport::Transport
    conn::Conn
    request::Request
    trailers::Headers
    remaining::Int64
    max_line_bytes::Int
    max_header_bytes::Int
    reusable::Bool
    manage_conn::Bool
    done::Bool
    @atomic closed::Bool
    @atomic released::Bool
    cancel_context::Union{Nothing,RequestContext}
    cancel_callback::Union{Nothing,Function}
end

# Normalize a user-supplied local bind address into a Reseau `SocketEndpoint`.
# Modeled on Go's `net.Dialer.LocalAddr`: an IP-literal string binds that source
# IP with an OS-chosen ephemeral port (the common case — pick the interface, let
# the kernel pick the port), while a ready-made `TCP.SocketAddrV4`/`SocketAddrV6`
# gives full control including a fixed source port. Interface *names* (curl's
# `--interface eth0`) are intentionally not accepted — like Go, the address is
# an IP, which keeps resolution out of the transport.
function _normalize_local_addr(addr)::Union{Nothing,TCP.SocketEndpoint}
    addr === nothing && return nothing
    addr isa TCP.SocketEndpoint && return addr
    if addr isa AbstractString
        s = String(addr)
        isempty(s) && throw(ArgumentError("local_addr string must be a non-empty IP literal"))
        v4 = HostResolvers._parse_ipv4_literal(s)
        v4 === nothing || return TCP.SocketAddrV4(v4, 0)
        v6 = HostResolvers._parse_ipv6_literal(s)
        v6 === nothing || return TCP.SocketAddrV6(v6, 0)
        throw(ArgumentError("local_addr '$s' is not a valid IPv4 or IPv6 address literal"))
    end
    throw(ArgumentError("local_addr must be an IP-literal String or a Reseau TCP.SocketAddrV4/SocketAddrV6, got $(typeof(addr))"))
end

function Transport(;
    tls_config::Union{Nothing,TLS.Config}=nothing,
    proxy=nothing,
    retry_bucket::Union{Nothing,RetryBucket}=RetryBucket(),
    max_idle_per_host::Integer=2,
    max_idle_total::Integer=64,
    max_conns_per_host::Integer=0,
    idle_timeout_ns::Integer=Int64(90_000_000_000),
    max_header_bytes::Integer=_HTTP1_DEFAULT_MAX_HEADER_BYTES,
    max_line_bytes::Integer=min(_HTTP1_DEFAULT_MAX_LINE_BYTES, max_header_bytes),
    local_addr=nothing,
)
    max_idle_per_host > 0 || throw(ArgumentError("max_idle_per_host must be > 0"))
    max_idle_total > 0 || throw(ArgumentError("max_idle_total must be > 0"))
    max_conns_per_host >= 0 || throw(ArgumentError("max_conns_per_host must be >= 0"))
    idle_timeout_ns >= 0 || throw(ArgumentError("idle_timeout_ns must be >= 0"))
    max_header_bytes > 0 || throw(ArgumentError("max_header_bytes must be > 0"))
    max_line_bytes > 0 || throw(ArgumentError("max_line_bytes must be > 0"))
    # A line can never be accepted past the header-block limit, so a larger
    # per-line limit would only be dead configuration; reject it up front.
    max_line_bytes <= max_header_bytes || throw(ArgumentError("max_line_bytes ($(Int(max_line_bytes))) must be <= max_header_bytes ($(Int(max_header_bytes)))"))
    host_resolver = HostResolvers.HostResolver(local_addr=_normalize_local_addr(local_addr))
    lock = ReentrantLock()
    return Transport(
        host_resolver,
        tls_config,
        _normalize_proxy_config(proxy),
        retry_bucket,
        Int(max_idle_per_host),
        Int(max_idle_total),
        Int(max_conns_per_host),
        Int64(idle_timeout_ns),
        Int(max_line_bytes),
        Int(max_header_bytes),
        lock,
        Threads.Condition(lock),
        Dict{String,Vector{Conn}}(),
        Dict{String,Vector{_ConnWaiter}}(),
        Dict{String,Int}(),
        0,
        false,
        _DeadlineWatch(),
    )
end

@inline function _transport_closed(transport::Transport)::Bool
    return @atomic :acquire transport.closed
end

# A summary: the TLS config holds session state and the pool holds connections.
function Base.show(io::IO, transport::Transport)
    print(io, "HTTP.Transport(", _transport_closed(transport) ? "closed" : "open",
        ", idle_connections=", @atomic(:acquire, transport.idle_total),
        ", max_idle_per_host=", transport.max_idle_per_host,
        ", max_conns_per_host=", transport.max_conns_per_host,
        ", tls_config=", transport.tls_config === nothing ? "default" : "custom",
        ", proxy=")
    show(io, transport.proxy)
    print(io, ")")
    return nothing
end

@inline function _conn_closed(conn::Conn)::Bool
    return @atomic :acquire conn.closed
end

# Servers may close idle keep-alive connections without a `Keep-Alive` hint
# (MinIO and many Go servers do so after 30 seconds). Before reusing an idle
# connection, check without waiting whether the peer closed it or sent data an
# idle HTTP/1 connection must not have received. Either way it cannot carry a
# request, and a non-idempotent request sent on it would fail without a safe
# retry. Plain TCP connections peek one byte from the socket.
function _idle_conn_reusable(conn::Conn)::Bool
    _conn_reader_available(conn.reader) == 0 || return false
    if conn.secure
        # TLS may already hold records the socket no longer shows, and some
        # records carry no data (session tickets). `tryread!` processes both
        # without waiting: 0 means the peer closed, a count is data an idle
        # HTTP/1 connection must not have, and `nothing` means it is idle.
        return try
            TLS.tryread!(conn.tls::TLS.Conn, Vector{UInt8}(undef, 1)) === nothing
        catch
            false
        end
    end
    byte = Ref{UInt8}(0)
    n = GC.@preserve byte SocketOps.recv_from!(
        conn.tcp.fd.pfd.sysfd, Base.unsafe_convert(Ptr{UInt8}, byte), Csize_t(1), SocketOps.MSG_PEEK)
    return n < 0 && SocketOps.last_error() == Int32(Base.Libc.EAGAIN)
end

function _conn_stream(conn::Conn)
    if conn.secure
        conn.tls === nothing && throw(ProtocolError("transport connection missing TLS stream"))
        return conn.tls::TLS.Conn
    end
    conn.tcp === nothing && throw(ProtocolError("transport connection missing TCP stream"))
    return conn.tcp::TCP.Conn
end

function _set_conn_read_deadline!(conn::Conn, deadline_ns::Int64)
    if conn.secure
        conn.tls === nothing || TLS.set_read_deadline!(conn.tls::TLS.Conn, deadline_ns)
    else
        conn.tcp === nothing || TCP.set_read_deadline!(conn.tcp::TCP.Conn, deadline_ns)
    end
    return nothing
end

function _set_conn_write_deadline!(conn::Conn, deadline_ns::Int64)
    if conn.secure
        conn.tls === nothing || TLS.set_write_deadline!(conn.tls::TLS.Conn, deadline_ns)
    else
        conn.tcp === nothing || TCP.set_write_deadline!(conn.tcp::TCP.Conn, deadline_ns)
    end
    return nothing
end

@inline function _transport_request_wants_close(request::Request)::Bool
    request.close && return true
    return headercontains(request.headers, "Connection", "close")
end

@inline function _request_expects_continue(request::Request)::Bool
    _request_has_body(request) || return false
    request.proto_major > 1 && return headercontains(request.headers, "Expect", "100-continue")
    request.proto_major == 1 || return false
    request.proto_minor >= 1 || return false
    return headercontains(request.headers, "Expect", "100-continue")
end

@inline function _request_write_should_wait_for_continue(write_state::Union{Nothing,_RequestWriteState})::Bool
    return write_state !== nothing && (write_state::_RequestWriteState).expects_continue
end

@inline function _request_write_continue_state(write_state::_RequestWriteState)::UInt8
    return @atomic :acquire write_state.continue_state
end

# Records the answer to `Expect: 100-continue` and wakes the upload task.
function _request_write_decide_continue!(write_state::_RequestWriteState, state::UInt8)::Nothing
    @atomic :release write_state.continue_state = state
    timer = write_state.continue_timer
    timer === nothing || IOPoll.schedule_timer!(timer::IOPoll.TimerState, Int64(time_ns()))
    return nothing
end

@inline _request_write_mark_continue_allowed!(write_state::_RequestWriteState)::Nothing =
    _request_write_decide_continue!(write_state, _REQUEST_WRITE_CONTINUE_ALLOWED)

@inline _request_write_mark_continue_suppressed!(write_state::_RequestWriteState)::Nothing =
    _request_write_decide_continue!(write_state, _REQUEST_WRITE_CONTINUE_SUPPRESSED)

@inline function _request_write_should_stop(write_state::Union{Nothing,_RequestWriteState})::Bool
    write_state === nothing && return false
    return @atomic :acquire (write_state::_RequestWriteState).stop_upload
end

@inline function _request_write_request_stop!(write_state::_RequestWriteState)::Nothing
    @atomic :release write_state.stop_upload = true
    return nothing
end

@inline function _request_write_allows_close(write_state::Union{Nothing,_RequestWriteState})::Bool
    write_state === nothing && return true
    return @atomic :acquire (write_state::_RequestWriteState).allow_writer_close
end

@inline function _request_write_disallow_close!(write_state::_RequestWriteState)::Nothing
    @atomic :release write_state.allow_writer_close = false
    return nothing
end

@inline function _request_write_done(write_state::Union{Nothing,_RequestWriteState})::Bool
    write_state === nothing && return true
    return @atomic :acquire (write_state::_RequestWriteState).writer_done
end

@inline function _request_write_mark_done!(write_state::Union{Nothing,_RequestWriteState})::Nothing
    write_state === nothing && return nothing
    @atomic :release (write_state::_RequestWriteState).writer_done = true
    return nothing
end

@inline function _request_write_error(write_state::Union{Nothing,_RequestWriteState})::Union{Nothing,Exception}
    write_state === nothing && return nothing
    return @atomic :acquire (write_state::_RequestWriteState).err
end

# The peer closed or reset the connection during the upload. A response it sent
# before closing is still readable, and otherwise the reader sees EOF or a reset.
@inline function _request_write_peer_closed(err::Exception)::Bool
    if err isa TLS.TLSError
        cause = (err::TLS.TLSError).cause
        cause isa Exception || return false
        err = cause::Exception
    end
    return _is_peer_close_error(err)
end

# When to stop waiting for `100 Continue`; a zero `timeout_ns` sends the body at once.
function _expect_continue_deadline_ns(timeout_ns::Int64, request_deadline::Int64, now_ns::Int64=Int64(time_ns()))::Int64
    timeout_ns == 0 && return now_ns
    timeout_deadline = now_ns > typemax(Int64) - timeout_ns ? typemax(Int64) : now_ns + timeout_ns
    request_deadline == 0 && return timeout_deadline
    return min(request_deadline, timeout_deadline)
end

# Waits until the response allows the body (`true`), suppresses it (`false`),
# or the wait times out (`true`: send the body anyway).
function _await_expect_continue!(write_state::_RequestWriteState, request::Request, request_deadline::Int64)::Bool
    deadline_ns = _expect_continue_deadline_ns(_request_expect_continue_timeout_ns(request), request_deadline)
    timer = write_state.continue_timer::IOPoll.TimerState
    # Arm before reading the state: an answer recorded after the read re-arms
    # the timer for now, so the wait below ends at once.
    armed = deadline_ns > Int64(time_ns()) && IOPoll.schedule_timer!(timer, deadline_ns)
    while true
        state = _request_write_continue_state(write_state)
        state == _REQUEST_WRITE_CONTINUE_ALLOWED && return true
        state == _REQUEST_WRITE_CONTINUE_SUPPRESSED && return false
        # Unarmed, the deadline has passed or the poller has stopped.
        (armed && Int64(time_ns()) < deadline_ns) || return true
        IOPoll.waittimer(timer)
    end
end

function _write_exact_body_transport!(
    io::IO,
    body::AbstractBody,
    expected_len::Int64,
    write_state::Union{Nothing,_RequestWriteState}=nothing,
)::Bool
    expected_len < 0 && throw(ArgumentError("expected_len must be >= 0"))
    expected_len == 0 && return true
    buf = Vector{UInt8}(undef, Int(min(Int64(_TRANSPORT_WRITE_BODY_CHUNK_BYTES), expected_len)))
    remaining = expected_len
    while remaining > 0
        _request_write_should_stop(write_state) && return false
        remaining < length(buf) && resize!(buf, Int(remaining))
        n = body_read!(body, buf)
        n > 0 || throw(ProtocolError("body ended before expected Content-Length bytes were written"))
        _request_write_should_stop(write_state) && return false
        write(io, n == length(buf) ? buf : @view(buf[1:n]))
        remaining -= n
    end
    return true
end

function _write_exact_bytes_body_transport!(
    stream,
    body::BytesBody,
    expected_len::Int64,
    write_state::Union{Nothing,_RequestWriteState}=nothing,
)::Bool
    expected_len < 0 && throw(ArgumentError("expected_len must be >= 0"))
    expected_len == 0 && return true
    available = (length(body.data) - body.next_index) + 1
    available >= expected_len || throw(ProtocolError("body ended before expected Content-Length bytes were written"))
    remaining = expected_len
    while remaining > 0
        _request_write_should_stop(write_state) && return false
        chunk_len = Int(min(Int64(_TRANSPORT_WRITE_BODY_CHUNK_BYTES), remaining))
        stop_index = body.next_index + chunk_len - 1
        chunk = if body.next_index == 1 && stop_index == length(body.data)
            body.data
        else
            view(body.data, body.next_index:stop_index)
        end
        # `stream` is deliberately untyped (multiple transports); without the
        # Int assert `n` infers Any and poisons the loop comparisons with
        # invalidation-prone `>(::Any, ::Int)` edges
        n = Int(write(stream, chunk))
        n == chunk_len || throw(ProtocolError("transport short write"))
        body.next_index = stop_index + 1
        remaining -= n
    end
    return true
end

function _write_chunked_body_transport!(
    io::IO,
    body::AbstractBody,
    trailer_values::Headers,
    write_state::Union{Nothing,_RequestWriteState}=nothing,
)::Bool
    buf = Vector{UInt8}(undef, _TRANSPORT_WRITE_BODY_CHUNK_BYTES)
    while true
        _request_write_should_stop(write_state) && return false
        n = body_read!(body, buf)
        n == 0 && break
        _request_write_should_stop(write_state) && return false
        print(io, string(n, base=16), "\r\n")
        write(io, @view(buf[1:n]))
        write(io, "\r\n")
    end
    write(io, "0\r\n")
    _write_headers!(io, trailer_values)
    write(io, "\r\n")
    return true
end

function _close_conn!(conn::Conn)::Bool
    if _conn_closed(conn)
        return false
    end
    @atomic :release conn.closed = true
    if conn.secure
        if conn.tls !== nothing
            @try_ignore begin
                TLS.close(conn.tls::TLS.Conn)
            end
        end
    else
        if conn.tcp !== nothing
            @try_ignore begin
                TCP.close(conn.tcp::TCP.Conn)
            end
        end
    end
    return true
end

@inline function _notify_waiter!(waiter::_ConnWaiter)
    notify(waiter.signal)
    return nothing
end

@inline function _waiter_waiting(waiter::_ConnWaiter)::Bool
    return (@atomic :acquire waiter.state) == _CONN_WAITER_WAITING
end

function _enqueue_waiter_locked!(transport::Transport, waiter::_ConnWaiter)
    queue = get(() -> _ConnWaiter[], transport.waiters, waiter.key)
    push!(queue, waiter)
    transport.waiters[waiter.key] = queue
    notify(transport.waiter_condition; all=true)
    return waiter
end

function _remove_waiter_locked!(transport::Transport, key::String, waiter::_ConnWaiter)
    queue = get(() -> nothing, transport.waiters, key)
    queue === nothing && return nothing
    idx = findfirst(isequal(waiter), queue::Vector{_ConnWaiter})
    idx === nothing || deleteat!(queue::Vector{_ConnWaiter}, idx)
    isempty(queue::Vector{_ConnWaiter}) && delete!(transport.waiters, key)
    return nothing
end

function _next_waiter_locked!(transport::Transport, key::String)::Union{Nothing,_ConnWaiter}
    queue = get(() -> nothing, transport.waiters, key)
    queue === nothing && return nothing
    while !isempty(queue::Vector{_ConnWaiter})
        waiter = popfirst!(queue::Vector{_ConnWaiter})
        if _waiter_waiting(waiter)
            isempty(queue::Vector{_ConnWaiter}) && delete!(transport.waiters, key)
            return waiter
        end
    end
    delete!(transport.waiters, key)
    return nothing
end

@inline function _conn_slots_locked(transport::Transport, key::String)::Int
    return get(() -> 0, transport.conns_per_host, key)
end

function _reserve_conn_slot_locked!(transport::Transport, key::String)::Bool
    current = _conn_slots_locked(transport, key)
    max_per_host = transport.max_conns_per_host
    if max_per_host != 0 && current >= max_per_host
        return false
    end
    transport.conns_per_host[key] = current + 1
    return true
end

function _decrement_conn_slot_locked!(transport::Transport, key::String)
    current = _conn_slots_locked(transport, key)
    current <= 1 ? delete!(transport.conns_per_host, key) : (transport.conns_per_host[key] = current - 1)
    return nothing
end

function _promote_waiter_to_dial_locked!(transport::Transport, key::String)::Union{Nothing,_ConnWaiter}
    transport.max_conns_per_host == 0 && return nothing
    _reserve_conn_slot_locked!(transport, key) || return nothing
    waiter = _next_waiter_locked!(transport, key)
    if waiter === nothing
        _decrement_conn_slot_locked!(transport, key)
        return nothing
    end
    waiter.conn = nothing
    waiter.err = nothing
    @atomic :release waiter.state = _CONN_WAITER_DIAL
    return waiter
end

function _release_conn_slot_locked!(transport::Transport, key::String)::Union{Nothing,_ConnWaiter}
    _decrement_conn_slot_locked!(transport, key)
    _transport_closed(transport) && return nothing
    return _promote_waiter_to_dial_locked!(transport, key)
end

function _close_owned_conn!(transport::Transport, conn::Conn)
    _close_conn!(conn)
    waiter = nothing
    lock(transport.lock)
    try
        (@atomic :acquire conn.slot_released) && return nothing
        @atomic :release conn.slot_released = true
        waiter = _release_conn_slot_locked!(transport, conn.key)
    finally
        unlock(transport.lock)
    end
    waiter === nothing || _notify_waiter!(waiter)
    return nothing
end

function _close_owned_conns!(transport::Transport, conns::Vector{Conn})
    for conn in conns
        _close_owned_conn!(transport, conn)
    end
    return nothing
end

function _deliver_waiter_conn_locked!(waiter::_ConnWaiter, conn::Conn)::Bool
    _waiter_waiting(waiter) || return false
    waiter.conn = conn
    waiter.err = nothing
    @atomic :release waiter.state = _CONN_WAITER_CONN
    return true
end

function _deliver_waiter_error_locked!(waiter::_ConnWaiter, err::Exception)::Bool
    _waiter_waiting(waiter) || return false
    waiter.conn = nothing
    waiter.err = err
    @atomic :release waiter.state = _CONN_WAITER_ERROR
    return true
end

"""
    _wait_for_conn!(transport, waiter, deadline_ns, context=nothing; clock_ns=time_ns)

Wait until `waiter` is handed a pooled connection (returned) or a slot to dial
one (returns `:dial`), or fails. It throws `IOPoll.DeadlineExceededError` once
`deadline_ns` (absolute `time_ns()`, `0` for none) passes, and the
`CanceledError` of `context` once `cancel!` is called on it. A waiter
handed a connection or a slot before either keeps it.
"""
function _wait_for_conn!(
    transport::Transport,
    waiter::_ConnWaiter,
    deadline_ns::Int64,
    context::Union{Nothing,RequestContext}=nothing;
    clock_ns::Function=time_ns,
)
    if context === nothing
        return _wait_for_conn_loop!(transport, waiter, deadline_ns, clock_ns)
    end
    ctx = context::RequestContext
    # `cancel!` fails the wait; this runs it now if `ctx` is already canceled.
    on_cancel = () -> _cancel_conn_waiter!(transport, waiter, ctx)
    _on_cancel!(ctx, on_cancel)
    try
        return _wait_for_conn_loop!(transport, waiter, deadline_ns, clock_ns)
    finally
        _remove_cancel_callback!(ctx, on_cancel)
    end
end

function _wait_for_conn_loop!(transport::Transport, waiter::_ConnWaiter, deadline_ns::Int64, clock_ns::Function)
    while true
        state = @atomic :acquire waiter.state
        if state == _CONN_WAITER_CONN
            return waiter.conn::Conn
        elseif state == _CONN_WAITER_DIAL
            return :dial
        elseif state == _CONN_WAITER_ERROR
            throw(waiter.err::Exception)
        elseif state == _CONN_WAITER_CANCELED
            throw(IOPoll.DeadlineExceededError())
        end
        if deadline_ns != 0 && Int64(clock_ns()) >= deadline_ns
            lock(transport.lock)
            try
                if _waiter_waiting(waiter)
                    _remove_waiter_locked!(transport, waiter.key, waiter)
                    @atomic :release waiter.state = _CONN_WAITER_CANCELED
                    throw(IOPoll.DeadlineExceededError())
                end
            finally
                unlock(transport.lock)
            end
            continue
        end
        _wait_until!(transport.deadline_watch, waiter.signal, deadline_ns)
    end
end

# Fails `waiter` with the `CanceledError` of `ctx` and wakes it, unless it was
# already handed a connection, a dial slot, or an error. Runs as a `cancel!`
# callback: `transport.lock` is never held across I/O.
function _cancel_conn_waiter!(transport::Transport, waiter::_ConnWaiter, ctx::RequestContext)::Nothing
    failed = false
    lock(transport.lock)
    try
        failed = _deliver_waiter_error_locked!(waiter, _canceled_error(ctx))
        failed && _remove_waiter_locked!(transport, waiter.key, waiter)
    finally
        unlock(transport.lock)
    end
    failed && _notify_waiter!(waiter)
    return nothing
end

function _prepare_conn_for_reuse!(conn::Conn)
    if conn.secure
        conn.tls === nothing || TLS.set_deadline!(conn.tls::TLS.Conn, Int64(0))
    else
        conn.tcp === nothing || TCP.set_deadline!(conn.tcp::TCP.Conn, Int64(0))
    end
    conn.last_used_ns = time_ns()
    conn.last_used_wall_ns = _wall_time_ns()
    return nothing
end

function _host_for_sni(address::AbstractString)::String
    host, _ = HostResolvers.split_host_port(address)
    return host
end

function _copy_tls_config_for_request(
    cfg::TLS.Config,
    server_name::String,
    alpn_protocols::Vector{String},
    curve_preferences::Vector{UInt16},
    handshake_timeout_ns::Int64,
)::TLS.Config
    # Copy by name through Reseau's own constructor. It shares the session caches,
    # ticket keys, and loaded identity with `cfg`, so per-request copies keep resuming
    # sessions, and it never depends on the order or number of `TLS.Config` fields.
    return TLS.Config(
        cfg;
        server_name = server_name,
        alpn_protocols = alpn_protocols,
        curve_preferences = curve_preferences,
        handshake_timeout_ns = handshake_timeout_ns,
    )
end

function _effective_tls_config(
    transport::Transport,
    address::String,
    server_name::Union{Nothing,String},
    handshake_timeout_ns::Int64=Int64(0),
)::TLS.Config
    sni = server_name === nothing ? _host_for_sni(address) : server_name
    cfg = transport.tls_config
    if cfg === nothing
        return TLS.Config(
            sni,
            true,
            true,
            TLS.ClientAuthMode.NoClientCert,
            nothing,
            nothing,
            nothing,
            nothing,
            String[],
            UInt16[],
            handshake_timeout_ns,
            TLS.TLS1_2_VERSION,
            nothing,
            false,
            64,
        )
    end
    effective_handshake_timeout_ns = _min_nonzero_ns(cfg.handshake_timeout_ns, handshake_timeout_ns)
    if cfg.server_name !== nothing && effective_handshake_timeout_ns == cfg.handshake_timeout_ns
        return cfg
    end
    return _copy_tls_config_for_request(
        cfg,
        cfg.server_name === nothing ? sni : cfg.server_name::String,
        cfg.alpn_protocols,
        cfg.curve_preferences,
        effective_handshake_timeout_ns,
    )
end

function _write_request_bytes!(stream, request_io::IOBuffer)
    data = take!(request_io)
    request_bytes = length(data)
    request_bytes == 0 && return nothing
    n = write(stream, data)
    n == request_bytes || throw(ProtocolError("transport short write"))
    return nothing
end

@inline function _request_forward_address(request::Request)::String
    if request.host !== nothing
        return request.host::String
    end
    host_values = headers(request.headers, "Host")
    isempty(host_values) && throw(ProtocolError("proxy-forward request is missing host"))
    length(host_values) == 1 || throw(ProtocolError("proxy-forward request has multiple Host headers"))
    return first(host_values)
end

@inline function _request_proxy_authorization(plan::_ProxyPlan)::Union{Nothing,String}
    if plan.mode == _ProxyPlanMode.HTTP_FORWARD
        proxy = plan.proxy
        proxy === nothing && return nothing
        return (proxy::_ProxyTarget).authorization
    end
    return nothing
end

function _prepare_request_headers_for_write(
    request::Request,
    plan::_ProxyPlan,
)::Tuple{Headers,Bool}
    return _prepare_request_headers_for_write(request, _request_proxy_authorization(plan))
end

function _write_start_line!(io::IO, request::Request, plan::_ProxyPlan)
    if plan.mode == _ProxyPlanMode.HTTP_FORWARD
        forward_address = _request_forward_address(request)
        # Absolute-form (forward-proxy) start line concatenates the host
        # authority into the request target, so the host must be validated for
        # CR/LF/CTL in addition to the method and target. Otherwise an attacker
        # controlling the URL could smuggle a request through the proxy to an
        # internal host. Validate the components before assembling the wire form.
        _validate_request_start_line!(request.method, request.target, forward_address)
        target = _request_url(false, forward_address, request.target)
        _print_request_line!(io, request.method, target, request.proto_major, request.proto_minor)
        return nothing
    end
    return _write_start_line!(io, request)
end

function _write_request_head!(
    io::IO,
    request::Request,
    plan::_ProxyPlan,
)::Tuple{Bool,Headers}
    headers, use_chunked = _prepare_request_headers_for_write(request, plan)
    trailer_values = use_chunked ? _prepare_trailer_header!(headers, request.trailers) : Headers()
    _normalize_outgoing_headers!(headers)
    _write_start_line!(io, request, plan)
    _append_headers!(io, headers)
    write(io, "\r\n")
    return use_chunked, trailer_values
end

# Writes the request head to `stream`. Returns whether the body is chunked and
# the trailers to send after it.
function _send_request_head!(request_io::IOBuffer, stream, request::Request, plan::_ProxyPlan)::Tuple{Bool,Headers}
    use_chunked, trailer_values = _write_request_head!(request_io, request, plan)
    _write_request_bytes!(stream, request_io)
    return use_chunked, trailer_values
end

# Writes the request body after its head. Returns `false` when the upload
# stopped before the whole body was sent.
function _write_request_body!(
    stream,
    request::Request,
    use_chunked::Bool,
    trailer_values::Headers,
    write_state::Union{Nothing,_RequestWriteState}=nothing,
    request_deadline::Int64=Int64(0),
)::Bool
    _request_has_body(request) || return true
    !_request_write_should_wait_for_continue(write_state) || (_await_expect_continue!(write_state::_RequestWriteState, request, request_deadline) || return false)
    if use_chunked
        return _write_chunked_body_transport!(stream, request.body, trailer_values, write_state)
    end
    request.content_length < 0 && return true
    body = request.body
    if body isa BytesBody
        return _write_exact_bytes_body_transport!(stream, body::BytesBody, request.content_length, write_state)
    end
    return _write_exact_body_transport!(stream, body, request.content_length, write_state)
end

function _write_request_streaming!(request_io::IOBuffer, stream, request::Request, plan::_ProxyPlan)::Bool
    use_chunked, trailer_values = _send_request_head!(request_io, stream, request, plan)
    return _write_request_body!(stream, request, use_chunked, trailer_values)
end

# Writes the request body on a task of its own, after the caller has sent the
# head. Keep task captures concrete so ahead-of-time compilation retains its
# entry method.
function _start_request_writer!(
    stream::S,
    request::Request,
    use_chunked::Bool,
    trailer_values::Headers,
    write_state::_RequestWriteState,
    request_deadline::Int64,
    conn::Conn,
) where {S}
    return Threads.@spawn begin
        try
            _write_request_body!(stream, request, use_chunked, trailer_values, write_state, request_deadline)
        catch err
            ex = err isa Exception ? err : ProtocolError("request upload failed")
            @atomic :release write_state.err = ex
            # Any other failure leaves the reader waiting for a response that
            # will not come, so the connection is closed under it.
            _request_write_peer_closed(ex) && return nothing
            _request_write_allows_close(write_state) || return nothing
            @try_ignore _close_conn!(conn)
        finally
            @try_ignore body_close!(request.body)
            _request_write_mark_done!(write_state)
        end
        return nothing
    end
end

function _perform_http_connect_tunnel!(
    tcp::TCP.Conn,
    proxy::_ProxyTarget,
    target_address::String,
    deadline_ns::Int64,
)::Nothing
    deadline_ns == 0 || TCP.set_deadline!(tcp, deadline_ns)
    headers = Headers()
    setheader(headers, "Host", target_address)
    proxy.authorization === nothing || setheader(headers, "Proxy-Authorization", proxy.authorization::String)
    request = Request(
        "CONNECT",
        target_address;
        headers=headers,
        host=target_address,
        content_length=0,
    )
    request_io = IOBuffer()
    write_request!(request_io, request)
    _write_request_bytes!(tcp, request_io)
    response = _read_incoming_response(_ConnReader(tcp), request)
    response.head.status == 200 || throw(ProtocolError("proxy CONNECT failed with status $(response.head.status)"))
    body = response.rawbody
    @try_ignore begin
        if body isa EmptyBody
        elseif body isa FixedLengthBody
            body_close!(body)
        elseif body isa ChunkedBody
            body_close!(body)
        elseif body isa EOFBody
            body_close!(body)
        else
            error("unexpected proxy CONNECT response body type")
        end
    end
    return nothing
end

@inline function _proxy_plan_is_socks(plan::_ProxyPlan)::Bool
    return plan.mode == _ProxyPlanMode.SOCKS5 || plan.mode == _ProxyPlanMode.SOCKS5H
end

function _perform_socks_connect!(
    tcp::TCP.Conn,
    proxy::_ProxyTarget,
    target_address::String,
    deadline_ns::Int64,
)::Nothing
    try
        SOCKS.connect!(
            tcp,
            target_address;
            username=proxy.username,
            password=proxy.password,
            deadline_ns=deadline_ns,
        )
    catch err
        ex = err::Exception
        # Keep SOCKS failures catchable as HTTP-typed exceptions; timeouts and
        # EOFs keep their existing transport classifications.
        if ex isa SOCKS.AuthenticationError ||
                ex isa SOCKS.ReplyError ||
                ex isa SOCKS.ProtocolError ||
                ex isa SOCKS.TargetAddressError
            throw(ConnectError(target_address, ex))
        end
        rethrow(ex)
    end
    return nothing
end

function _new_tcp_conn!(
    plan::_ProxyPlan,
    address::String,
    host_resolver::_TransportHostResolver,
    connect_deadline_ns::Int64=Int64(0),
)::TCP.Conn
    tcp = TCP.connect(host_resolver, "tcp", plan.first_hop_address)
    try
        if plan.mode == _ProxyPlanMode.HTTP_TUNNEL
            proxy = plan.proxy
            proxy === nothing && throw(ProtocolError("proxy CONNECT tunnel is missing proxy config"))
            _perform_http_connect_tunnel!(tcp, proxy::_ProxyTarget, address, connect_deadline_ns)
        elseif _proxy_plan_is_socks(plan)
            proxy = plan.proxy
            proxy === nothing && throw(ProtocolError("SOCKS proxy connection is missing proxy config"))
            _perform_socks_connect!(tcp, proxy::_ProxyTarget, address, connect_deadline_ns)
        end
    catch
        @try_ignore TCP.close(tcp)
        rethrow()
    end
    return tcp
end

function _new_conn!(
    transport::Transport,
    plan::_ProxyPlan,
    address::String,
    secure::Bool,
    server_name::Union{Nothing,String},
    host_resolver::_TransportHostResolver=transport.host_resolver,
    connect_deadline_ns::Int64=Int64(0),
    tls_handshake_timeout_ns::Int64=Int64(0),
)::Conn
    if secure
        return _new_conn_tls!(
            transport,
            plan,
            address,
            server_name,
            host_resolver,
            connect_deadline_ns,
            tls_handshake_timeout_ns,
        )
    end
    return _new_conn_tcp!(
        plan,
        address,
        host_resolver,
        connect_deadline_ns,
    )
end

function _new_conn_tcp!(
    plan::_ProxyPlan,
    address::String,
    host_resolver::_TransportHostResolver,
    connect_deadline_ns::Int64=Int64(0),
)::Conn
    tcp = _new_tcp_conn!(plan, address, host_resolver, connect_deadline_ns)
    return Conn(plan.pool_key, plan.first_hop_address, false, tcp, nothing, _ConnReader(tcp), IOBuffer(), false, false, false, time_ns(), _wall_time_ns(), Int64(0))
end

function _new_conn_tls!(
    transport::Transport,
    plan::_ProxyPlan,
    address::String,
    server_name::Union{Nothing,String},
    host_resolver::_TransportHostResolver=transport.host_resolver,
    connect_deadline_ns::Int64=Int64(0),
    tls_handshake_timeout_ns::Int64=Int64(0),
)::Conn
    tcp = _new_tcp_conn!(plan, address, host_resolver, connect_deadline_ns)
    try
        cfg = _effective_tls_config(transport, address, server_name, tls_handshake_timeout_ns)
        tls = TLS.client(tcp, cfg)
        connect_deadline_ns == 0 || TLS.set_deadline!(tls, connect_deadline_ns)
        TLS.handshake!(tls)
        return Conn(plan.pool_key, plan.first_hop_address, true, tcp, tls, _ConnReader(tls), IOBuffer(), false, false, false, time_ns(), _wall_time_ns(), Int64(0))
    catch err
        @try_ignore TCP.close(tcp)
        # Type TLS failures at the site where the phase is known: a TLSError
        # here arose during connection setup. TLS failures on established
        # connections reach the public boundary as `TLSTransportError` instead.
        err isa TLS.TLSError && throw(_tls_setup_error(err::TLS.TLSError, tls_handshake_timeout_ns, connect_deadline_ns, host_resolver.deadline_ns))
        rethrow()
    end
end

function _evict_expired_idle_locked!(transport::Transport, key::String, now_ns::Int64, now_wall_ns::Int64)::Vector{Conn}
    idle_list = get(() -> nothing, transport.idle, key)
    idle_list === nothing && return Conn[]
    kept = Conn[]
    stale = Conn[]
    for conn in idle_list::Vector{Conn}
        age_ns = _idle_age_ns(conn.last_used_ns, conn.last_used_wall_ns, now_ns, now_wall_ns)
        expired = (transport.idle_timeout_ns > 0 && age_ns > transport.idle_timeout_ns) ||
                  (conn.keepalive_timeout_ns > 0 && age_ns > conn.keepalive_timeout_ns)
        if _conn_closed(conn) || expired
            @atomic :acquire_release transport.idle_total -= 1
            push!(stale, conn)
            continue
        end
        push!(kept, conn)
    end
    if isempty(kept)
        delete!(transport.idle, key)
    else
        transport.idle[key] = kept
    end
    return stale
end

function _dial_reserved_conn!(
    transport::Transport,
    plan::_ProxyPlan,
    address::String,
    secure::Bool,
    server_name::Union{Nothing,String},
    host_resolver::_TransportHostResolver,
    connect_deadline_ns::Int64,
    tls_handshake_timeout_ns::Int64,
)::Conn
    try
        return _new_conn!(
            transport,
            plan,
            address,
            secure,
            server_name,
            host_resolver,
            connect_deadline_ns,
            tls_handshake_timeout_ns,
        )
    catch
        waiter_to_notify = nothing
        lock(transport.lock)
        try
            waiter_to_notify = _release_conn_slot_locked!(transport, plan.pool_key)
        finally
            unlock(transport.lock)
        end
        waiter_to_notify === nothing || _notify_waiter!(waiter_to_notify)
        rethrow()
    end
end

function _acquire_conn!(
    transport::Transport,
    plan::_ProxyPlan,
    address::String,
    secure::Bool,
    server_name::Union{Nothing,String},
    acquire_deadline_ns::Int64=Int64(0),
    host_resolver::_TransportHostResolver=transport.host_resolver,
    connect_deadline_ns::Int64=Int64(0),
    tls_handshake_timeout_ns::Int64=Int64(0),
    ;
    force_fresh::Bool=false,
    context::Union{Nothing,RequestContext}=nothing,
)::Conn
    _transport_closed(transport) && throw(ProtocolError("transport is closed"))
    waiter = nothing
    while true
        stale = Conn[]
        conn = nothing
        should_dial = false
        lock(transport.lock)
        try
            _transport_closed(transport) && throw(ProtocolError("transport is closed"))
            append!(stale, _evict_expired_idle_locked!(transport, plan.pool_key, Int64(time_ns()), _wall_time_ns()))
            idle_list = get(() -> nothing, transport.idle, plan.pool_key)
            while idle_list !== nothing && !isempty(idle_list::Vector{Conn})
                conn = pop!(idle_list::Vector{Conn})
                @atomic :acquire_release transport.idle_total -= 1
                isempty(idle_list::Vector{Conn}) && delete!(transport.idle, plan.pool_key)
                if !_conn_closed(conn::Conn) && _idle_conn_reusable(conn::Conn)
                    (conn::Conn).reused = true
                    break
                end
                push!(stale, conn::Conn)
                conn = nothing
                idle_list = get(() -> nothing, transport.idle, plan.pool_key)
            end
            if conn === nothing && isempty(stale)
                if _reserve_conn_slot_locked!(transport, plan.pool_key)
                    should_dial = true
                else
                    waiter = _ConnWaiter(plan.pool_key)
                    _enqueue_waiter_locked!(transport, waiter)
                end
            end
        finally
            unlock(transport.lock)
        end
        if !isempty(stale)
            _close_owned_conns!(transport, stale)
            conn === nothing && continue
        end
        if conn !== nothing
            if force_fresh
                # Transfer this connection's already-counted pool slot to the
                # replacement dial. This keeps max_conns_per_host exact.
                _close_conn!(conn::Conn)
                return _dial_reserved_conn!(
                    transport,
                    plan,
                    address,
                    secure,
                    server_name,
                    host_resolver,
                    connect_deadline_ns,
                    tls_handshake_timeout_ns,
                )
            end
            return conn::Conn
        end
        if should_dial
            return _dial_reserved_conn!(
                transport,
                plan,
                address,
                secure,
                server_name,
                host_resolver,
                connect_deadline_ns,
                tls_handshake_timeout_ns,
            )
        end
        result = _wait_for_conn!(transport, waiter::_ConnWaiter, acquire_deadline_ns, context)
        if result === :dial
            return _dial_reserved_conn!(
                transport,
                plan,
                address,
                secure,
                server_name,
                host_resolver,
                connect_deadline_ns,
                tls_handshake_timeout_ns,
            )
        end
        conn = result::Conn
        conn.reused = true
        if force_fresh
            # A capped acquire can receive a direct handoff. Replace it under
            # the same reserved slot instead of returning a reused connection.
            _close_conn!(conn)
            return _dial_reserved_conn!(
                transport,
                plan,
                address,
                secure,
                server_name,
                host_resolver,
                connect_deadline_ns,
                tls_handshake_timeout_ns,
            )
        end
        return conn
    end
end

function _put_idle_conn!(transport::Transport, conn::Conn)
    if _transport_closed(transport) || _conn_closed(conn)
        _close_owned_conn!(transport, conn)
        return nothing
    end
    try
        _prepare_conn_for_reuse!(conn)
    catch
        _close_owned_conn!(transport, conn)
        return nothing
    end
    waiter_to_notify = nothing
    should_close = false
    lock(transport.lock)
    try
        if _transport_closed(transport)
            should_close = true
        else
            waiter = _next_waiter_locked!(transport, conn.key)
            if waiter !== nothing && _deliver_waiter_conn_locked!(waiter, conn)
                waiter_to_notify = waiter
            else
                idle_list = get(() -> Conn[], transport.idle, conn.key)
                if length(idle_list) >= transport.max_idle_per_host || (@atomic :acquire transport.idle_total) >= transport.max_idle_total
                    should_close = true
                else
                    push!(idle_list, conn)
                    transport.idle[conn.key] = idle_list
                    @atomic :acquire_release transport.idle_total += 1
                end
            end
        end
    finally
        unlock(transport.lock)
    end
    waiter_to_notify === nothing || (_notify_waiter!(waiter_to_notify); return nothing)
    should_close && _close_owned_conn!(transport, conn)
    return nothing
end

"""
    close_idle_connections!()
    close_idle_connections!(client::HTTP.Client)
    close_idle_connections!(transport::HTTP.Transport)

Close the idle connections in a pool; requests in progress are not affected.
Without an argument, it uses the shared client of calls that pass no `client`.

The `Client` and no-argument forms also close idle HTTP/2 connections, and
forget which origins answered with HTTP/1.1, so later requests try HTTP/2 with
them again. The `Transport` form covers only its HTTP/1 connections.
"""
function close_idle_connections!(transport::Transport)
    to_close = Conn[]
    lock(transport.lock)
    try
        for (_, idle_list) in transport.idle
            for conn in idle_list
                push!(to_close, conn)
            end
        end
        empty!(transport.idle)
        @atomic :release transport.idle_total = 0
    finally
        unlock(transport.lock)
    end
    _close_owned_conns!(transport, to_close)
    return nothing
end

"""
    close(transport)

Close `transport` and eagerly drop every idle connection it owns. In-flight
requests are allowed to finish on the connections they already hold.
"""
function Base.close(transport::Transport)
    _transport_closed(transport) && return nothing
    to_close = Conn[]
    waiters_to_notify = _ConnWaiter[]
    err = ProtocolError("transport is closed")
    lock(transport.lock)
    try
        _transport_closed(transport) && return nothing
        @atomic :release transport.closed = true
        for (_, idle_list) in transport.idle
            append!(to_close, idle_list)
        end
        empty!(transport.idle)
        @atomic :release transport.idle_total = 0
        for (_, queue) in transport.waiters
            for waiter in queue
                _deliver_waiter_error_locked!(waiter, err) && push!(waiters_to_notify, waiter)
            end
        end
        empty!(transport.waiters)
    finally
        unlock(transport.lock)
    end
    _close_owned_conns!(transport, to_close)
    foreach(_notify_waiter!, waiters_to_notify)
    # Every waiter now has an error to take, and new requests fail; this ends
    # the watcher of the waiters' deadlines.
    _close_deadline_watch!(transport.deadline_watch)
    return nothing
end

"""
    idle_connection_count(transport; key=nothing) -> Int

Return the number of idle HTTP/1 connections in `transport`, or only those for
`key`, a scheme and address such as `"https://example.com:443"`.
"""
function idle_connection_count(transport::Transport; key::Union{Nothing,AbstractString}=nothing)::Int
    lock(transport.lock)
    try
        if key === nothing
            return @atomic :acquire transport.idle_total
        end
        idle_list = get(() -> nothing, transport.idle, String(key))
        idle_list === nothing && return 0
        return length(idle_list::Vector{Conn})
    finally
        unlock(transport.lock)
    end
end

function Base.read(reader::_ConnReader, ::Type{UInt8})
    if _conn_reader_available(reader) > 0
        b = @inbounds reader.buf[reader.next]
        reader.next += 1
        return b
    end
    n = _fill_conn_reader!(reader)
    n == 0 && throw(EOFError())
    reader.next = 2
    b = @inbounds reader.buf[1]
    return b
end

function Base.readbytes!(reader::_ConnReader, dst::AbstractVector{UInt8}, nb::Integer=length(dst))
    target = min(Int(nb), length(dst))
    target <= 0 && return 0
    total = 0
    available = _conn_reader_available(reader)
    if available > 0
        copied = min(available, target)
        copyto!(dst, 1, reader.buf, reader.next, copied)
        reader.next += copied
        total = copied
        total == target && return total
    end
    while total < target
        n = _fill_conn_reader!(reader)
        n == 0 && break
        copied = min(n, target - total)
        copyto!(dst, total + 1, reader.buf, 1, copied)
        reader.next = copied + 1
        reader.stop = n
        total += copied
    end
    return total
end

@inline function _read_u8(reader::_ConnReader)::UInt8
    if _conn_reader_available(reader) > 0
        b = @inbounds reader.buf[reader.next]
        reader.next += 1
        return b
    end
    n = _fill_conn_reader!(reader)
    n == 0 && throw(ParseError("unexpected EOF while reading HTTP/1 data"))
    reader.next = 2
    b = @inbounds reader.buf[1]
    return b
end

function _readline_crlf(reader::_ConnReader, max_line_bytes::Integer)::String
    max_line_bytes <= 0 && throw(ArgumentError("max_line_bytes must be > 0"))
    # Fast path: line fully contained in the current fill of the conn buffer.
    # This is the common case for HTTP/1 request lines and headers in
    # well-behaved clients, and avoids the per-line Vector{UInt8} allocation
    # and copy that the multi-buffer slow path requires.
    if _conn_reader_available(reader) > 0
        start = reader.next
        stop = reader.stop
        nl_idx = 0
        @inbounds for i in start:stop
            if reader.buf[i] == 0x0a
                nl_idx = i
                break
            end
        end
        if nl_idx > 0
            line_len = nl_idx - start + 1
            line_len > max_line_bytes && throw(ProtocolError("HTTP/1 line exceeds configured max_line_bytes", _PROTOCOL_ERROR_LINE_TOO_LONG))
            reader.next = nl_idx + 1
            # Require CRLF, as the slow path below does. Accepting a bare LF only
            # here would make parsing depend on TCP segmentation, a parser
            # differential that enables request smuggling behind a proxy.
            content_stop = nl_idx - 1
            (content_stop < start || @inbounds(reader.buf[content_stop]) != 0x0d) &&
                throw(ParseError("HTTP/1 line not terminated by CRLF (bare LF)"))
            content_stop -= 1
            content_len = content_stop - start + 1
            content_len <= 0 && return ""
            return unsafe_string(pointer(reader.buf, start), content_len)
        end
    end
    # Slow path: line spans multiple buffer fills.
    bytes = UInt8[]
    while true
        if _conn_reader_available(reader) == 0
            n = _fill_conn_reader!(reader)
            n > 0 || throw(ParseError("unexpected EOF while reading HTTP/1 data"))
        end
        start = reader.next
        stop = reader.stop
        nl_idx = 0
        @inbounds for i in start:stop
            if reader.buf[i] == 0x0a
                nl_idx = i
                break
            end
        end
        if nl_idx == 0
            segment_len = stop - start + 1
            length(bytes) + segment_len > max_line_bytes && throw(ProtocolError("HTTP/1 line exceeds configured max_line_bytes", _PROTOCOL_ERROR_LINE_TOO_LONG))
            append!(bytes, @view(reader.buf[start:stop]))
            reader.next = stop + 1
            continue
        end
        segment_len = nl_idx - start + 1
        length(bytes) + segment_len > max_line_bytes && throw(ProtocolError("HTTP/1 line exceeds configured max_line_bytes", _PROTOCOL_ERROR_LINE_TOO_LONG))
        append!(bytes, @view(reader.buf[start:nl_idx]))
        reader.next = nl_idx + 1
        nbytes = length(bytes)
        # Require CRLF, as the fast path above does: a bare LF is rejected,
        # not kept in the line.
        if nbytes >= 2 && bytes[nbytes-1] == 0x0d && bytes[nbytes] == 0x0a
            resize!(bytes, nbytes - 2)
            return String(bytes)
        end
        throw(ParseError("HTTP/1 line not terminated by CRLF (bare LF)"))
    end
end

@inline function _reset_request_buffer!(conn::Conn)::IOBuffer
    request_buf = conn.request_buf
    truncate(request_buf, 0)
    seekstart(request_buf)
    return request_buf
end

@inline function _body_immediately_empty(body::H1Body)::Bool
    return body.kind == _H1_BODY_EMPTY
end

@inline function _body_uses_eof_framing(body::H1Body)::Bool
    return body.kind == _H1_BODY_EOF
end

function trailers(body::H1Body)::Headers
    return copy(body.trailers)
end

@inline function _new_h1_body(
    kind::UInt8,
    reader::_ConnReader,
    transport::Transport,
    conn::Conn,
    request::Request,
    trailers::Headers,
    remaining::Int64,
    max_line_bytes::Int,
    max_header_bytes::Int,
    done::Bool=false,
)::H1Body
    return H1Body(
        kind,
        reader,
        transport,
        conn,
        request,
        trailers,
        remaining,
        max_line_bytes,
        max_header_bytes,
        false,
        false,
        done,
        false,
        false,
        nothing,
        nothing,
    )
end

# Servers that bound keep-alive idleness advertise it as
# `Keep-Alive: timeout=<seconds>[, max=<n>]` (RFC 2068 §19.7.1; still emitted by
# Apache, nginx, HAProxy and others). Reusing a pooled connection after that
# window has elapsed races the server's close: an idempotent request burns a
# retry, anything else fails outright. The hint is therefore honored as a
# per-connection idle bound alongside `idle_timeout_ns`. The server's clock
# started when it finished *sending* the response, before the client finished
# reading it, so a safety margin is subtracted (as Node's undici does with its
# `keepAliveTimeoutThreshold`); a hint that leaves no headroom marks the
# connection as not reusable at all. The `max=<n>` parameter is ignored: a
# server that exhausts it answers with `Connection: close`, which is already
# honored.
const _KEEPALIVE_TIMEOUT_MARGIN_NS = Int64(1_000_000_000)
const _KEEPALIVE_TIMEOUT_MAX_S = typemax(Int64) ÷ Int64(1_000_000_000)

"""
    _keepalive_timeout_hint_ns(hdrs::Headers) -> Int64

Return the `timeout` parameter of the response's `Keep-Alive` header in
nanoseconds, or `-1` when the header is absent or carries no well-formed
(unsigned decimal) `timeout`. Parameter names are case-insensitive, a
quoted value is accepted, and an absurdly large value saturates.
"""
function _keepalive_timeout_hint_ns(hdrs::Headers)::Int64
    for value in headers(hdrs, "Keep-Alive")
        for param in eachsplit(value, ',')
            eq = findfirst(==('='), param)
            eq === nothing && continue
            name = _strip_ows(SubString(param, firstindex(param), prevind(param, eq)))
            _ascii_lowercase_equal(name, "timeout") || continue
            raw = _strip_ows(SubString(param, nextind(param, eq)))
            if ncodeunits(raw) >= 2 && startswith(raw, '"') && endswith(raw, '"')
                raw = _strip_ows(SubString(raw, nextind(raw, firstindex(raw)), prevind(raw, lastindex(raw))))
            end
            (!isempty(raw) && all(isdigit, raw)) || continue
            secs = tryparse(Int64, raw)
            secs === nothing && (secs = _KEEPALIVE_TIMEOUT_MAX_S)
            return min(secs, _KEEPALIVE_TIMEOUT_MAX_S) * Int64(1_000_000_000)
        end
    end
    return Int64(-1)
end

@inline function _ascii_lowercase_equal(a::AbstractString, lower::String)::Bool
    ncodeunits(a) == ncodeunits(lower) || return false
    for (ca, cb) in zip(codeunits(a), codeunits(lower))
        (ca == cb || (UInt8('A') <= ca <= UInt8('Z') && ca + 0x20 == cb)) || return false
    end
    return true
end

"""
    _note_keepalive_hint!(conn::Conn, hdrs::Headers) -> Bool

Record the server-advertised keep-alive idle bound from a response on `conn`
and return whether the connection may be pooled at all. Without a hint the
pool's `idle_timeout_ns` alone applies.
"""
function _note_keepalive_hint!(conn::Conn, hdrs::Headers)::Bool
    hint_ns = _keepalive_timeout_hint_ns(hdrs)
    bound_ns = hint_ns < 0 ? Int64(0) : hint_ns - _KEEPALIVE_TIMEOUT_MARGIN_NS
    if hint_ns >= 0 && bound_ns <= 0
        conn.keepalive_timeout_ns = Int64(0)
        return false
    end
    conn.keepalive_timeout_ns = bound_ns
    return true
end

@inline function _response_reusable(response::_IncomingResponse, request::Request)::Bool
    response.head.close && return false
    _transport_request_wants_close(request) && return false
    headercontains(response.head.headers, "Connection", "close") && return false
    _body_uses_eof_framing(response.rawbody) && return false
    return true
end

@inline function _retryable_request(request::Request)::Bool
    return _retryable_request_method(request.method) && _retryable_request_body(request)
end

const _retryable_method = _retryable_request_method

@inline function _retryable_reused_conn_error(err)::Bool
    # Iterative cause-unwrapping (not recursion) keeps this resolvable for
    # trimmed static compilation.
    current = err
    while true
        current isa EOFError && return true
        current isa SystemError && return true
        current isa ParseError && return true
        current isa IOPoll.NetClosingError && return true
        current isa IOPoll.NotPollableError && return true
        current isa IOPoll.DeadlineExceededError && return false
        if current isa TLS.TLSError
            # A reused TLS connection whose peer vanished surfaces reads and
            # writes as TLSError wrapping the underlying transport failure
            # (e.g. an RST as `SystemError`, or a truncated stream carrying
            # only the shared truncation message). Classify by the cause so
            # dead reused connections are retried here instead of consuming
            # the caller's retry budget (#1353).
            (current::TLS.TLSError).message == _TLS_TRUNCATED_STREAM_MESSAGE && return true
            cause = (current::TLS.TLSError).cause
            cause === nothing && return false
            current = cause::Exception
            continue
        end
        return false
    end
end

@inline function _request_upload_abort_error(err)::Bool
    # TLS reports the TCP write failure as its cause.
    err isa TLS.TLSError && (err = (err::TLS.TLSError).cause)
    err isa EOFError && return true
    err isa SystemError && return true
    err isa IOPoll.NetClosingError && return true
    err isa IOPoll.DeadlineExceededError && return true
    return false
end

@inline function _release_h1_body!(body::H1Body)::Nothing
    body.manage_conn || return nothing
    was_released = @atomic :acquire body.released
    was_released && return nothing
    @atomic :release body.released = true
    _clear_h1_cancel_callback!(body)
    if body.reusable
        _put_idle_conn!(body.transport, body.conn)
    else
        _close_owned_conn!(body.transport, body.conn)
    end
    return nothing
end

@inline function _clear_h1_cancel_callback!(body::H1Body)::Nothing
    ctx = body.cancel_context
    cb = body.cancel_callback
    body.cancel_context = nothing
    body.cancel_callback = nothing
    if ctx !== nothing && cb !== nothing
        _remove_cancel_callback!(ctx::RequestContext, cb::Function)
    end
    return nothing
end

@inline function _arm_h1_body!(
    body::H1Body,
    reusable::Bool,
    cancel_context::Union{Nothing,RequestContext}=nothing,
    cancel_callback::Union{Nothing,Function}=nothing,
)::H1Body
    body.reusable = reusable
    body.manage_conn = true
    body.cancel_context = cancel_context
    body.cancel_callback = cancel_callback
    return body
end

@inline function _finish_h1_body!(body::H1Body)::Nothing
    body.done = true
    @atomic :release body.closed = true
    _release_h1_body!(body)
    return nothing
end

function body_closed(body::H1Body)::Bool
    return @atomic :acquire body.closed
end

function _read_next_h1_chunk!(body::H1Body)::Nothing
    line = _readline_crlf(body.reader, body.max_line_bytes)
    size = _parse_chunk_size(line)
    if size == 0
        parsed_trailers = _read_headers(body.reader, body.max_line_bytes, body.max_header_bytes)
        _validate_incoming_trailers!(parsed_trailers)
        empty!(body.trailers)
        for (key, value) in parsed_trailers
            appendheader(body.trailers, key, value)
        end
        body.done = true
        body.remaining = 0
        return nothing
    end
    body.remaining = size
    return nothing
end

function body_close!(body::H1Body)
    was_closed = @atomic :acquire body.closed
    was_closed && return nothing
    @atomic :release body.closed = true
    body.done || (body.reusable = false)
    body.done = true
    _release_h1_body!(body)
    return nothing
end

function body_read!(body::H1Body, dst::AbstractVector{UInt8})::Int
    isempty(dst) && return 0
    body_closed(body) && return 0
    try
        if body.manage_conn && _request_read_idle_timeout_ns(body.request) > 0
            _set_conn_read_deadline!(body.conn, _request_read_deadline_ns(body.request))
        end
        if body.kind == _H1_BODY_EMPTY
            _finish_h1_body!(body)
            return 0
        elseif body.kind == _H1_BODY_FIXED
            if body.remaining <= 0
                _finish_h1_body!(body)
                return 0
            end
            to_read = min(Int64(length(dst)), body.remaining)
            n = _read_exact!(body.reader, dst, to_read)
            n == to_read || throw(ParseError("truncated fixed-length HTTP/1 body"))
            body.remaining -= n
            body.remaining == 0 && _finish_h1_body!(body)
            return n
        elseif body.kind == _H1_BODY_CHUNKED
            if body.done
                _finish_h1_body!(body)
                return 0
            end
            body.remaining == 0 && _read_next_h1_chunk!(body)
            if body.done
                _finish_h1_body!(body)
                return 0
            end
            to_read = min(Int64(length(dst)), body.remaining)
            n = _read_exact!(body.reader, dst, to_read)
            n == to_read || throw(ParseError("truncated chunked HTTP/1 body"))
            body.remaining -= n
            if body.remaining == 0
                _consume_crlf(body.reader)
            end
            return n
        elseif body.kind == _H1_BODY_EOF
            n = try
                readbytes!(body.reader, dst, length(dst))
            catch err
                err isa EOFError || rethrow(err)
                0
            end
            n == 0 && _finish_h1_body!(body)
            return n
        end
        error("unexpected H1 body kind")
    catch err
        body.reusable = false
        body.done = true
        @atomic :release body.closed = true
        _release_h1_body!(body)
        wrapped = err isa Exception ? _wrap_tls_transport_error(err::Exception) : err
        wrapped === err ? rethrow() : throw(wrapped)
    end
end

# The size of an HTTP/1 response head on the wire: status line, fields, CRLFs.
function _response_head_bytes(head::_IncomingResponseHead)::Int
    n = ncodeunits("HTTP/1.1 100 ") + ncodeunits(head.reason) + 4
    for (key, value) in head.headers
        n += ncodeunits(key) + ncodeunits(value) + 4
    end
    return n
end

function _read_transport_incoming_response(
    reader::_ConnReader,
    transport::Transport,
    conn::Conn,
    request::Request,
)
    max_line_bytes = transport.max_line_bytes
    max_header_bytes = transport.max_header_bytes
    line = _readline_crlf(reader, max_line_bytes)
    proto_major, proto_minor, status, reason = _parse_status_line(line)
    headers = _read_headers(reader, max_line_bytes, max_header_bytes)
    chunked = _parse_transfer_encoding!(headers, proto_major, proto_minor)
    content_length = _parse_content_length(headers)
    chunked && removeheader(headers, "Content-Length")
    content_length = chunked ? Int64(-1) : content_length
    close = _should_close_connection(headers, proto_major, proto_minor)
    request_is_head = request.method == "HEAD"
    request_is_connect_tunnel = request.method == "CONNECT" && status >= 200 && status < 300
    body = if !_body_allowed_for_status(status) || request_is_head || request_is_connect_tunnel || content_length == 0
        _new_h1_body(
            _H1_BODY_EMPTY,
            reader,
            transport,
            conn,
            request,
            Headers(),
            Int64(0),
            Int(max_line_bytes),
            Int(max_header_bytes),
            true,
        )
    elseif chunked
        trailers = Headers()
        _new_h1_body(
            _H1_BODY_CHUNKED,
            reader,
            transport,
            conn,
            request,
            trailers,
            Int64(0),
            Int(max_line_bytes),
            Int(max_header_bytes),
        )
    elseif content_length > 0
        _new_h1_body(
            _H1_BODY_FIXED,
            reader,
            transport,
            conn,
            request,
            Headers(),
            content_length,
            Int(max_line_bytes),
            Int(max_header_bytes),
        )
    else
        _new_h1_body(
            _H1_BODY_EOF,
            reader,
            transport,
            conn,
            request,
            Headers(),
            Int64(-1),
            Int(max_line_bytes),
            Int(max_header_bytes),
        )
    end
    return _incoming_response_from_parts(
        status,
        reason,
        headers,
        body.trailers,
        body,
        _body_immediately_empty(body) ? Int64(0) : content_length,
        proto_major,
        proto_minor,
        close,
        request,
    )
end

"""
    _roundtrip_incoming!(transport, address, request, false, nothing, transport.proxy, 1)

Execute one HTTP/1 request/response exchange through `transport`.

This is the low-level HTTP/1 path used by the higher-level client APIs. It
returns an `_IncomingResponse` before the public `Response` conversion step.

When a replayable idempotent request fails on a *reused* pooled connection with
an error that marks the connection dead, the exchange is retried on another
connection. Pooled connections can die in correlated batches (a peer or
middlebox discarding every connection parked during the same idle window), so
the retry repeats while failures keep landing on reused connections. After at
most `max_idle_per_host` reused acquisitions, the last attempt replaces any
idle or handed-off connection with a fresh dial (#1353). A failure on that
fresh connection propagates.

Throws parser, protocol, transport, TLS, and timeout exceptions depending on
where the exchange fails.
"""
function _roundtrip_incoming!(
    transport::Transport,
    address::AbstractString,
    request::Request,
    secure::Bool=false,
    server_name::Union{Nothing,AbstractString}=nothing,
    proxy_config::ProxyConfig=transport.proxy,
    attempt::Int=1,
    retry_template::Union{Nothing,Request}=nothing,
)
    if retry_template === nothing && attempt == 1 && _retryable_request(request)
        retry_template = _copy_request(request)
    end
    while true
        attempt_request = request
        request_deadline = _request_deadline_ns(attempt_request)
        plan = _proxy_plan(proxy_config, secure, String(address), server_name === nothing ? nothing : String(server_name))
        connect_host_resolver = _request_connect_host_resolver(transport.host_resolver, attempt_request)
        connect_deadline_ns = _request_connect_phase_deadline_ns(transport.host_resolver, attempt_request)
        tls_handshake_timeout_ns = _request_connect_phase_timeout_ns(transport.host_resolver, attempt_request)
        request_ctx = get_request_context(attempt_request)
        canceled(request_ctx) && throw(CanceledError(request_ctx.cancel_message === nothing ? "request canceled" : request_ctx.cancel_message::String))
        conn = _acquire_conn!(
            transport,
            plan,
            String(address),
            secure,
            server_name === nothing ? nothing : String(server_name),
            request_deadline,
            connect_host_resolver,
            connect_deadline_ns,
            tls_handshake_timeout_ns;
            force_fresh = attempt > transport.max_idle_per_host,
            context = request_ctx,
        )
        was_reused = conn.reused
        cancel_cb = let conn = conn
            () -> begin
                try
                    _set_conn_read_deadline!(conn, Int64(1))
                    _set_conn_write_deadline!(conn, Int64(1))
                catch
                end
                try
                    _close_conn!(conn)
                catch
                end
            end
        end
        _on_cancel!(request_ctx, cancel_cb)
        write_state = nothing
        try
            canceled(request_ctx) && throw(CanceledError(request_ctx.cancel_message === nothing ? "request canceled" : request_ctx.cancel_message::String))
            _apply_conn_deadline!(conn, request_deadline)
            request_io = _reset_request_buffer!(conn)
            stream = _conn_stream(conn)
            deadline_stream = _RequestDeadlineWriteIO(stream, conn, attempt_request)
            has_request_body = _request_has_body(attempt_request)
            write_state = has_request_body ? _RequestWriteState(_request_expects_continue(attempt_request)) : nothing
            writer_task = nothing
            if has_request_body
                # The head goes out from this task, so the response can be read
                # right after it. The body is written by a task of its own: a
                # server may answer once it has the head and close before taking
                # the body, and that answer is read below.
                use_chunked, trailer_values = try
                    _send_request_head!(request_io, deadline_stream, attempt_request, plan)
                catch
                    @try_ignore begin
                        body_close!(attempt_request.body)
                    end
                    rethrow()
                end
                writer_task = _start_request_writer!(
                    deadline_stream, attempt_request, use_chunked, trailer_values,
                    write_state::_RequestWriteState, request_deadline, conn,
                )
            else
                try
                    _write_request_streaming!(request_io, deadline_stream, attempt_request, plan)
                finally
                    @try_ignore begin
                        body_close!(attempt_request.body)
                    end
                end
            end
            reader = conn.reader
            _set_conn_read_deadline!(conn, _request_response_header_deadline_ns(attempt_request))
            raw_response = _read_transport_incoming_response(reader, transport, conn, attempt_request)
            # HTTP/1 informational responses are consumed internally so callers
            # observe the final non-1xx response. Their heads share the
            # `max_header_bytes` budget, as in Go, so a peer cannot send them forever.
            informational_bytes = 0
            while (raw_response.head.status >= 100 && raw_response.head.status < 200) && raw_response.head.status != 101
                informational_bytes += _response_head_bytes(raw_response.head)
                informational_bytes > transport.max_header_bytes &&
                    throw(ProtocolError("HTTP/1 informational responses exceed configured max_header_bytes", _PROTOCOL_ERROR_HEADERS_TOO_LARGE))
                if _request_write_should_wait_for_continue(write_state) && raw_response.head.status == 100
                    _request_write_mark_continue_allowed!(write_state::_RequestWriteState)
                end
                @try_ignore begin
                    body_close!(raw_response.rawbody)
                end
                raw_response = _read_transport_incoming_response(reader, transport, conn, attempt_request)
            end
            _set_conn_read_deadline!(conn, request_deadline)
            early_final = false
            if _request_write_should_wait_for_continue(write_state) && _request_write_continue_state(write_state::_RequestWriteState) == _REQUEST_WRITE_CONTINUE_PENDING
                _request_write_mark_continue_suppressed!(write_state::_RequestWriteState)
                early_final = true
            end
            if has_request_body && !_request_write_done(write_state)
                early_final = true
                _request_write_request_stop!(write_state::_RequestWriteState)
                _request_write_disallow_close!(write_state::_RequestWriteState)
                _set_conn_write_deadline!(conn, Int64(time_ns()))
            end
            # Without an early final response the writer has finished, and its
            # task only has to return.
            has_request_body && !early_final && wait(writer_task::Task)
            if has_request_body && writer_task !== nothing && istaskdone(writer_task::Task)
                err = _request_write_error(write_state)
                if err !== nothing
                    # A peer that closed during the upload answered before taking the whole body.
                    peer_closed = _request_write_peer_closed(err::Exception)
                    (peer_closed || (early_final && _request_upload_abort_error(err::Exception))) || throw(err::Exception)
                    early_final = true
                end
            end
            reusable = _response_reusable(raw_response, attempt_request)
            early_final && (reusable = false)
            reusable && (reusable = _note_keepalive_hint!((raw_response.rawbody::H1Body).conn, raw_response.head.headers))
            body = _arm_h1_body!(raw_response.rawbody::H1Body, reusable, request_ctx, cancel_cb)
            if _body_immediately_empty(body)
                body_close!(body)
            end
            return _IncomingResponse(raw_response.head, body)
        catch caught
            # An upload failure, such as a write timeout, explains a failed read:
            # the writer or the peer closed the connection under it. Read before
            # closing here, which fails a still-running upload.
            write_err = _request_write_error(write_state)
            err = write_err === nothing ? caught : write_err::Exception
            _remove_cancel_callback!(request_ctx, cancel_cb)
            _close_owned_conn!(transport, conn)
            if attempt <= transport.max_idle_per_host && was_reused && retry_template !== nothing && _retryable_reused_conn_error(err)
                request = _copy_request(retry_template::Request)
                attempt += 1
                continue
            end
            wrapped = err isa Exception ? _wrap_tls_transport_error(err::Exception) : err
            wrapped === caught ? rethrow() : throw(wrapped)
        end
    end
end

"""
    roundtrip!(transport, address, request; secure=false, server_name=nothing) -> Response

Send `request` to `address` (`"host:port"`) over one HTTP/1 connection from
`transport`, without redirects, cookies, or the client's retry rules.
`secure = true` uses TLS,
with `server_name` for SNI and certificate checks. The response body is a
stream; read it with [`body_read!`](@ref) and close it with
[`body_close!`](@ref).
"""
function roundtrip!(transport::Transport, address::String, request::Request)
    return _streaming_response(_roundtrip_incoming!(transport, address, request, false, nothing))
end

function roundtrip!(
    transport::Transport,
    address::AbstractString,
    request::Request;
    secure::Bool=false,
    server_name::Union{Nothing,AbstractString}=nothing,
)
    return _streaming_response(_roundtrip_incoming!(transport, address, request, secure, server_name))
end
