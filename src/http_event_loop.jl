# Serving HTTP/1.1, HTTP/2, HTTPS, and WebSockets on Reseau's event loops.
#
# Reseau calls `_loop_turn!` whenever a connection has input, its read deadline
# has passed, or the server is closing. A turn answers what has arrived. It may
# also wait (for the rest of a request body, in the handler, or for a slow
# client): Reseau then lets a standby runner take over the loop meanwhile.

mutable struct _LoopConn{S<:Server,C<:Union{TCP.Conn,TLS.Conn}}
    const server::S
    const tracked::_ServerConn
    # The connection has answered at least one request.
    after_reply::Bool
    # The start of a request whose head has not arrived in full.
    input::Vector{UInt8}
    line_start::Int
    request_line_bytes::Int
    @atomic h2::Union{Nothing,_H2Serving{S,C}}
end

# Shared by all connections without partial input. Never modified.
const _NO_INPUT = UInt8[]

@inline _conn_tryread!(conn::TCP.Conn, buf::AbstractVector{UInt8}) = TCP.tryread!(conn, buf)
@inline _conn_tryread!(conn::TLS.Conn, buf::AbstractVector{UInt8}) = TLS.tryread!(conn, buf)

function _start_event_loops!(server::S, listener::L, threadpool::Symbol=server.threadpool)::S where {S<:Server,L<:Union{TCP.Listener,TLS.Listener}}
    pool = TCP._resolve_threadpool(threadpool)
    isopen(listener) || throw(IOPoll.NetClosingError())
    effective_listener = _limit_handshakes(server, listener)
    control = TCP._Control(effective_listener, IOPoll.NEVER)
    ready = Threads.Event(true)
    # Publish the listener, task and fully initialized loop handles together.
    # The accept task signals readiness without taking server.lock.
    task = @lock server.lock begin
        _check_server_startable(server)
        server.listener = listener
        server.control = control
        server.threadpool = threadpool
        server.bound_address, server.bound_port = _listener_bound_address(listener)
        _set_server_state!(server, _ServerState.RUNNING)
        server.serve_task = TCP._spawn_on_pool(pool) do
            try
                TCP._accept(
                    (conn, c, buf) -> _loop_turn!(server, conn, c, buf),
                    effective_listener;
                    setup = conn -> _loop_conn(server, conn),
                    threadpool = pool,
                    control = control,
                    ready = ready,
                    onjob = _run_h2_stream_job!,
                    job_type = Val(_H2StreamJob{S,TCP._conn_type(effective_listener)}),
                )
            finally
                _set_server_state!(server, _ServerState.CLOSED)
                notify(ready)
            end
        end
        wait(ready)
        server.serve_task::Task
    end
    # On startup failure the task publishes CLOSED before signaling ready.
    # Wait for the original failure even if the task is still unwinding.
    _server_state(server) == _ServerState.CLOSED && wait(task)
    return server
end

# The header timeout covers the TLS handshake before the first request head.
_limit_handshakes(::Server, listener::TCP.Listener) = listener
function _limit_handshakes(server::Server, listener::TLS.Listener)
    limit = server.read_header_timeout_ns > 0 ? server.read_header_timeout_ns : server.read_timeout_ns
    config = listener.config
    limit > 0 && (config.handshake_timeout_ns == 0 || limit < config.handshake_timeout_ns) || return listener
    return TLS.Listener(listener.listener, TLS.Config(config; handshake_timeout_ns=limit))
end

function _loop_conn(server::S, conn::C) where {S<:Server,C<:Union{TCP.Conn,TLS.Conn}}
    tracked = _ServerConn(conn)
    c = _LoopConn{S,C}(server, tracked, false, _NO_INPUT, 1, 0, nothing)
    if conn isa TLS.Conn && TLS.connection_state(conn).alpn_protocol == "h2"
        @atomic c.h2 = _H2Serving(server, tracked, conn, _ConnReader(conn))
    end
    _set_read_deadline_for_header!(server, conn)
    # Setup may fail or race a forced stop. Publish only completed state.
    _track_conn!(server, tracked) || _finalize_server_conn!(server, tracked)
    return c
end

# Socket retirement also covers closes outside the reader, including a
# forced shutdown while a handler is blocked on unrelated work.
function TCP._retire!(c::_LoopConn)
    tracked = c.tracked
    _set_conn_state!(tracked, _ConnState.CLOSED)
    try
        h2 = @atomic c.h2
        h2 === nothing || _cancel_h2_streams!(h2)
        websocket = @atomic tracked.websocket
        websocket === nothing || _abort_websocket!(websocket, c.server.threadpool)
    finally
        _untrack_conn!(c.server, tracked)
    end
    return nothing
end

function _loop_turn!(server::Server, conn::C, c::_LoopConn, buf::Vector{UInt8})::Nothing where {C<:Union{TCP.Conn,TLS.Conn}}
    h2 = @atomic c.h2
    if h2 !== nothing
        _serve_h2_frames!(h2)
        return nothing
    end
    keep = false
    try
        websocket = @atomic c.tracked.websocket
        keep = websocket === nothing ? _loop_h1_turn!(server, conn, c, buf) : _run!(websocket, _WS_TURN, _server_shutting_down(server), buf)
    catch err
        if err isa ProtocolError && err.code == _PROTOCOL_ERROR_HEADERS_TOO_LARGE
            _try_write_server_error!(conn, nothing, 431)
            return nothing
        end
        action = _classify_server_conn_error(err::Exception)
        action == _SERVER_CONN_ERR_RETHROW && rethrow()
        # Between requests, an idle client gets no error response.
        waiting = c.after_reply && isempty(c.input)
        action == _SERVER_CONN_ERR_TIMEOUT && !waiting && _try_write_server_error!(conn, nothing, 408)
    finally
        # A switch to h2c transfers shutdown to _serve_h2_frames!.
        keep || (@atomic c.h2) !== nothing || _finalize_server_conn!(server, c.tracked)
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
    elseif !isempty(c.input) || !_head_arrived(buf, 1, n) ||
            (!c.after_reply && server.allow_h2c && conn isa TCP.Conn && n < length(_H2_PREFACE) && _preface_matches(buf, n))
        if isempty(c.input)
            c.input = buf[1:n]
            _set_conn_state!(c.tracked, _ConnState.ACTIVE)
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
        c.input = _NO_INPUT
        _loop_h1_general!(server, conn, c, input, n) || return false
        # WebSocket messages may have arrived right behind the upgrade handshake.
        websocket = @atomic c.tracked.websocket
        websocket === nothing || return _run!(websocket, _WS_DELIVER, false, buf)
        (@atomic c.h2) === nothing || return true
        isempty(c.input) || return !_server_shutting_down(server)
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
    @inbounds for at in (start+3):stop
        buf[at] == 0x0a && buf[at-1] == 0x0d && buf[at-2] == 0x0a && buf[at-3] == 0x0d && return true
    end
    return false
end

@inline _preface_matches(buf, n) = view(buf, 1:n) == view(_H2_PREFACE, 1:n)

# Whether to wait for more of the head in `c.input`, whose last `n` bytes are new.
# Input that cannot become a valid request is rejected immediately.
function _awaits_head(server::Server, c::_LoopConn, n::Int)::Bool
    input = c.input
    stop = length(input)
    if !c.after_reply && server.allow_h2c && c.tracked.conn isa TCP.Conn
        # The HTTP/2 preface contains an empty line before its end.
        k = min(stop, length(_H2_PREFACE))
        _preface_matches(input, k) && return k < length(_H2_PREFACE)
        # A prefix that just diverged may already contain a complete HTTP/1 head.
        prev = stop - n
        0 < prev < length(_H2_PREFACE) && _preface_matches(input, prev) && (n = stop)
    end
    # Keep incomplete lines on the loop. Passing them to the blocking parser
    # would leave shutdown waiting for the peer to finish the line.
    new = stop - n + 1
    if new == 1
        c.line_start = 1
        c.request_line_bytes = 0
    end
    for i in new:stop
        input[i] == 0x0a || continue
        i > c.line_start && input[i-1] == 0x0d || return false
        i - c.line_start + 1 > _HTTP1_DEFAULT_MAX_LINE_BYTES && return false
        i == c.line_start + 1 && return false
        if c.line_start == 1
            try
                _parse_request_line(String(input[1:i-2]))
            catch
                return false
            end
            c.request_line_bytes = i
        end
        c.line_start = i + 1
    end
    stop - c.line_start + 1 > _HTTP1_DEFAULT_MAX_LINE_BYTES && return false
    # As in _read_headers, the request line is outside the header budget.
    if c.request_line_bytes > 0 && stop - c.request_line_bytes > server.max_header_bytes
        throw(ProtocolError("HTTP/1 headers exceed configured max_header_bytes", _PROTOCOL_ERROR_HEADERS_TOO_LARGE))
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
    return _write_h1_response!(server, c.tracked, request, response, UInt8[])
end

# General HTTP/1 path (streaming, chunked bodies, pipelined requests, upgrades,
# and cleartext h2c preface) until all buffered requests have been answered.
function _loop_h1_general!(server::Server, conn::C, c::_LoopConn, input::Vector{UInt8}, n::Int)::Bool where {C<:Union{TCP.Conn,TLS.Conn}}
    reader = _ConnReader(conn, max(n, _CONN_READER_DEFAULT_BUFFER_BYTES))
    copyto!(reader.buf, 1, input, 1, n)
    reader.stop = n
    if conn isa TCP.Conn && !c.after_reply && server.allow_h2c &&
            n >= length(_H2_PREFACE) && _preface_matches(input, length(_H2_PREFACE))
        h2 = _H2Serving(server, c.tracked, conn, reader)
        @atomic c.h2 = h2
        _set_conn_state!(c.tracked, _ConnState.ACTIVE)
        return _serve_h2_frames!(h2)
    end
    return _serve_h1_requests!(server, c, reader)
end
