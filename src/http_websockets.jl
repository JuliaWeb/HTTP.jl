"""
    HTTP.WebSockets

WebSocket clients and servers. [`open`](@ref) connects to a server, and
[`listen!`](@ref) starts one; [`upgrade`](@ref) serves WebSockets from an
`HTTP.listen!` handler. Each connection is a [`WebSocket`](@ref).
"""
module WebSockets

import Base: close, iterate, isready

import ..Headers
import ..HTTPError
import ..HostResolvers
import ..Request
import ..Response
import ..TCP
import ..TLS
import ..IOPoll
import ..Conn as TransportConn
import ..BytesBody
import ..AbstractBody
import ..EmptyBody
import ..ParseError
import ..ProtocolError
import ..TooManyRedirectsError
import .._log_handler_error
import .._conn_tryread!
import .._WebSocketCall
import .._WS_TURN
import .._WS_ABORT
import .._WebSocketCallbacks
import ..Client
import ..CookieJar
import ..COOKIEJAR
import ..Cookies
import .._ConnReader
import .._ascii_equal_fold
import .._ascii_lowercase_string
import .._strip_ows
import .._blocking_readbytes!
import .._USE_TRANSPORT_PROXY
import .._close_conn!
import .._client_for_request
import .._conn_reader_available
import .._conn_stream
import .._call_handler
import .._close_deadline_watch!
import .._DeadlineWatch
import .._copy_request
import .._copy_request_for_send
import .._cookie_header
import .._effective_cookiejar
import .._host_for_sni
import .._host_path_from_request
import .._normalize_cookies_input
import .._normalize_headers_input
import .._parse_http_url
import .._prepare_request_for_redirect
import .._proxy_config_for_request
import .._proxy_plan
import .._ProxyPlanMode
import .._ProxyTarget
import .._public_response_from_parts
import .._read_response_common
import .._redirect_policy
import .._redirect_referer
import .._request_deadline_ns
import .._request_connect_host_resolver
import .._request_connect_phase_deadline_ns
import .._request_connect_phase_timeout_ns
import .._request_read_idle_timeout_ns
import .._request_response_header_deadline_ns
import .._request_write_deadline_ns
import .._phase_deadline_ns
import .._resolve_request_timeout_settings
import .._apply_request_timeout_settings!
import ..get_request_context
import .._request_url
import .._resolve_redirect_target
import .._should_copy_sensitive_headers_on_redirect
import .._store_set_cookies!
import .._strip_sensitive_redirect_headers!
import .._apply_conn_deadline!
import .._clear_conn_deadline!
import .._new_conn!
import .._set_conn_read_deadline!
import .._set_conn_write_deadline!
import .._is_redirect_status
import .._base64encode
import ..@try_ignore
import ..header
import ..headers
import ..hasheader
import ..setheader
import ..removeheader
import ..body_close!
import ..read_request
import ..write_response!
import ..write_request!
import .._write_request_head!
import .._wrap_client_transport_error
import .._is_peer_close_error
import .._is_transport_timeout
import ..Stream
import .._clear_deadlines!
import .._resolve_server_timeout_ns
import .._wait_after_accept_error
import .._wait_until!
import ..@_spawn_interactive

include("http_websocket_pmce.jl")
include("http_websocket_codec.jl")

const DEFAULT_MAX_FRAME_SIZE = 16 * 1024 * 1024
const DEFAULT_MAX_FRAG = 1024
const DEFAULT_READ_BUFFER_BYTES = 16 * 1024

"""
    Conn

Low-level WebSocket codec connection state.

This is primarily useful for advanced integrations that need direct access to
frame-level state. Most client and server code should work with
[`WebSocket`](@ref) instead.
"""
const Conn = WSConn

"""
    CloseFrameBody(code, reason="")

Structured close payload carrying the WebSocket close status code and optional
UTF-8 reason text.
"""
struct CloseFrameBody
    code::Int
    reason::String
end

"""
    WebSocketError

Raised when a WebSocket is closed or breaks the protocol. `err.message` is the
[`CloseFrameBody`](@ref): codes 1000, 1001, and 1005 mean a normal close.
"""
struct WebSocketError <: HTTPError
    message::CloseFrameBody
end

isok(err::WebSocketError) = return err.message.code in (1000, 1001, 1005)
isok(_) = return false

function Base.showerror(io::IO, err::WebSocketError)
    print(io, "websocket closed with status ", err.message.code)
    isempty(err.message.reason) || print(io, ": ", err.message.reason)
    return nothing
end

"""
    WebSocket

One WebSocket connection, returned by [`open`](@ref) and passed to the handler
of a WebSocket server. Use [`send`](@ref), [`receive`](@ref), [`ping`](@ref),
[`pong`](@ref), and `close(ws)`. Iterating over it yields each message until
the peer closes the connection.
"""
mutable struct WebSocket{S,C}
    subprotocol::Union{Nothing,String}
    stream::S
    close_transport!::C
    codec::WSConn
    maxframesize::Int
    maxfragmentation::Int
    readchannel::Channel{Union{String,Vector{UInt8}}}
    readtask::Union{Nothing,Task}
    @atomic readclosed::Bool
    @atomic writeclosed::Bool
    # Notified, under its lock, after `readclosed` is set; `close` waits on it
    # for the peer's answer to a close frame.
    readclosed_cond::Threads.Condition
    closelock::ReentrantLock
    sendlock::ReentrantLock
    handshake_request::Union{Nothing,Request}
    handshake_response::Union{Nothing,Response}
    fragment_opcode::Union{Nothing,UInt8}
    fragment_payload::Vector{UInt8}
    fragment_count::Int
    # Whether the in-progress fragmented message is permessage-deflate compressed
    # (carried from the first frame's RSV1 bit; reassembled bytes are inflated
    # once the final fragment arrives).
    fragment_compressed::Bool
    closebody::Union{Nothing,CloseFrameBody}
    read_idle_timeout_ns::Int64
    # Messages go to a callback (`onmessage`), so no task waits in `receive`.
    callbacks::Bool
    @atomic stop_delivery::Bool
    # Bytes of received messages queued in `readchannel` and not yet taken by
    # `receive`; see `_enqueue_message!`.
    @atomic queued_bytes::Int
end

function WebSocket(
    stream::S,
    close_transport!::C;
    subprotocol::Union{Nothing,AbstractString}=nothing,
    maxframesize::Integer=DEFAULT_MAX_FRAME_SIZE,
    maxfragmentation::Integer=DEFAULT_MAX_FRAG,
    read_idle_timeout_ns::Integer=0,
    is_client::Bool=true,
    pmce::Union{Nothing,PMCEContext}=nothing,
) where {S,C}
    maxframesize > 0 || throw(ArgumentError("maxframesize must be > 0"))
    maxfragmentation > 0 || throw(ArgumentError("maxfragmentation must be > 0"))
    max_frame_size = Int(maxframesize)
    channel = Channel{Union{String,Vector{UInt8}}}(Inf)
    codec = WSConn(is_client=is_client, max_incoming_payload_length=UInt64(max_frame_size), pmce=pmce)
    ws = WebSocket(
        subprotocol === nothing ? nothing : String(subprotocol),
        stream,
        close_transport!,
        codec,
        max_frame_size,
        Int(maxfragmentation),
        channel,
        nothing,
        false,
        false,
        Threads.Condition(),
        ReentrantLock(),
        ReentrantLock(),
        nothing,
        nothing,
        nothing,
        UInt8[],
        0,
        false,
        nothing,
        Int64(read_idle_timeout_ns),
        false,
        false,
        0,
    )
    return ws
end

struct _ClientHandshake
    conn::Union{Nothing,TransportConn}
    response::Response{EmptyBody}
    buffered::Vector{UInt8}
    request::Request
end

# Builds the handshake response for `_read_response_common`. The handshake reads only
# the status and headers, so whatever body the response framing produced is closed
# here and replaced with an empty one: the response has one type for every framing.
function _handshake_response_from_parts(
    status::Int,
    reason::String,
    headers::Headers,
    trailers::Headers,
    body::AbstractBody,
    content_length::Int64,
    proto_major::UInt8,
    proto_minor::UInt8,
    close::Bool,
    request::Union{Nothing,Request},
)::Response{EmptyBody}
    @try_ignore body_close!(body)
    return _public_response_from_parts(
        status, reason, headers, trailers, EmptyBody(), content_length, proto_major, proto_minor, close, request,
    )
end

isbinary(x) = x isa AbstractVector{UInt8}
istext(x) = x isa AbstractString
opcode(x) = isbinary(x) ? WsOpcode.BINARY : WsOpcode.TEXT
_to_bytes(x::AbstractVector{UInt8}) = x
_to_bytes(x::AbstractString) = codeunits(String(x))
_to_bytes(x) = codeunits(string(x))

function isclosed(ws::WebSocket)::Bool
    return (@atomic ws.readclosed) && (@atomic ws.writeclosed)
end

"""
    isupgrade(message) -> Bool

Return `true` when `message` is a WebSocket upgrade. For a request this checks
for a valid client upgrade handshake — use it to guard [`upgrade`](@ref) inside
an `HTTP.listen!` stream handler. For a response it checks for a `101 Switching
Protocols` handshake response.
"""
function isupgrade(message::Request)::Bool
    return ws_is_websocket_request(message)
end

function isupgrade(message::Response)::Bool
    message.status == 101 || return false
    _response_has_token(message.headers, "Upgrade", "websocket") || return false
    _response_has_token(message.headers, "Connection", "upgrade") || return false
    return true
end

function _response_has_token(hdrs::Headers, name::AbstractString, token::AbstractString)::Bool
    values = headers(hdrs, name)
    isempty(values) && return false
    for value in values
        for part in eachsplit(value, ',')
            _ascii_equal_fold(_strip_ows(part), token) && return true
        end
    end
    return false
end

function _queue_close!(ws::WebSocket, body::CloseFrameBody)::Nothing
    ws.closebody = body
    @atomic ws.readclosed = true
    if isopen(ws.readchannel)
        close(ws.readchannel, WebSocketError(body))
    end
    _notify_read_closed!(ws)
    return nothing
end

# Wakes the `close` calls waiting for the read side to close. Callers set
# `ws.readclosed` first; notifying under the lock means a `close` that saw it
# unset is already waiting.
function _notify_read_closed!(ws::WebSocket)::Nothing
    @lock ws.readclosed_cond notify(ws.readclosed_cond; all=true)
    return nothing
end

# How long `close` waits for the peer to answer its close frame.
const _WS_CLOSE_WAIT_NS = Int64(5_000_000_000)

# Waits until the read side of `ws` closes, as when the peer's answer to a close
# frame arrives or the connection ends, or until `deadline_ns` (an absolute
# `time_ns()` value) passes.
function _wait_read_closed!(ws::WebSocket, deadline_ns::Int64)::Nothing
    cond = ws.readclosed_cond
    watch = nothing
    lock(cond)
    try
        while !(@atomic ws.readclosed) && Int64(time_ns()) < deadline_ns
            watch === nothing && (watch = _DeadlineWatch())
            _wait_until!(watch::_DeadlineWatch, cond, deadline_ns)
        end
    finally
        unlock(cond)
        # Ends the watcher now rather than at the deadline.
        watch === nothing || _close_deadline_watch!(watch::_DeadlineWatch)
    end
    return nothing
end

function _close_channel!(ws::WebSocket)::Nothing
    isopen(ws.readchannel) && close(ws.readchannel)
    return nothing
end

# Received messages wait in `readchannel` until `receive` takes them. A peer that
# sends faster than the handler receives, or to a handler that never receives,
# would grow that queue without bound, so the connection is closed with status
# 1008 once the unread messages pass four times `maxframesize` bytes. A
# `maxframesize` too large for that product to fit an `Int` (such as
# `typemax(Int)`) leaves the queue uncapped.
struct _WebSocketQueueFullError <: Exception end

@inline _ws_message_bytes(msg)::Int = msg isa String ? sizeof(msg::String) : length(msg::Vector{UInt8})

function _enqueue_message!(ws::WebSocket, msg)::Nothing
    if isopen(ws.readchannel)
        queued = @atomic ws.queued_bytes += _ws_message_bytes(msg)
        cap = ws.maxframesize > typemax(Int) ÷ 4 ? typemax(Int) : 4 * ws.maxframesize
        queued > cap && throw(_WebSocketQueueFullError())
        @try_ignore begin
            put!(ws.readchannel, msg)
        end
    end
    return nothing
end

function _valid_close_status(code::Int)::Bool
    code < 0 && return false
    code > typemax(UInt16) && return false
    return ws_is_valid_close_status(UInt16(code))
end

function _take_conn_reader_buffer!(reader::_ConnReader)::Vector{UInt8}
    available = _conn_reader_available(reader)
    available == 0 && return UInt8[]
    buffered = Vector{UInt8}(undef, available)
    copyto!(buffered, 1, reader.buf, reader.next, available)
    reader.next = reader.stop + 1
    return buffered
end

function _flush_ws_output_locked!(ws::WebSocket)::Nothing
    outgoing = ws_get_outgoing_data!(ws.codec)
    isempty(outgoing) && return nothing
    write(ws.stream, outgoing)
    return nothing
end

function _flush_ws_output!(ws::WebSocket)::Nothing
    @lock ws.sendlock begin
        _flush_ws_output_locked!(ws)
    end
    return nothing
end

# Concurrency invariant: `ws.codec.outgoing` is a plain `Vector`, and
# mutating a Julia `Vector` from two OS threads at once is undefined behavior.
# `ws_on_incoming_data!` is not purely a parser — the auto-PONG and CLOSE-echo
# paths append onto `outgoing` — so it must run under the same
# `ws.sendlock` that guards application-initiated `send`/`ping`/`pong`/`close`
# (which append/flush that buffer). Otherwise the reader task, spawned
# separately and processing a remote PING flood, races those application sends and
# can corrupt the array metadata / segfault the process. We take the lock only
# around the decode + flush, never across the blocking socket read in the reader
# loop, so this cannot deadlock with concurrent senders.
function _process_incoming_data!(
    ws::WebSocket,
    on_frame::F, # `::F`, so the callback this only passes along keeps its type
    data::AbstractVector{UInt8},
    datalen::Int=lastindex(data),
)::Nothing where {F<:Function}
    @lock ws.sendlock begin
        ws_on_incoming_data!(on_frame, ws.codec, data, datalen)
        _flush_ws_output_locked!(ws)
    end
    return nothing
end

function _process_incoming_data!(ws::WebSocket, data::AbstractVector{UInt8}, datalen::Int=lastindex(data))::Nothing
    return _process_incoming_data!(ws, frame -> _process_incoming_frame!(ws, frame), data, datalen)
end

function _process_incoming_frame!(ws::WebSocket, frame::WsFrame)::Nothing
    frame.payload_length <= ws.maxframesize || begin
        close_body = CloseFrameBody(1009, "frame too large")
        _queue_close!(ws, close_body)
        return nothing
    end
    op = frame.opcode
    fin = frame.fin
    # The decoder hands each frame its own payload buffer, so use it without
    # copying.
    frame_payload = frame.payload
    if op == UInt8(WsOpcode.PING) || op == UInt8(WsOpcode.PONG)
        return nothing
    end
    if op == UInt8(WsOpcode.CLOSE)
        close_body = if length(frame_payload) >= 2
            code, reason = ws_decode_close_payload(frame_payload)
            _valid_close_status(Int(code)) || begin
                _queue_close!(ws, CloseFrameBody(1002, "invalid close status code"))
                return nothing
            end
            CloseFrameBody(Int(code), isempty(reason) ? "" : String(reason))
        else
            CloseFrameBody(1005, "")
        end
        @atomic ws.writeclosed = true
        _queue_close!(ws, close_body)
        return nothing
    end
    if op == UInt8(WsOpcode.CONTINUATION)
        if ws.fragment_opcode === nothing
            _queue_close!(ws, CloseFrameBody(1002, "unexpected continuation"))
            return nothing
        end
        ws.fragment_count += 1
        if ws.fragment_count > ws.maxfragmentation
            _queue_close!(ws, CloseFrameBody(1009, "message too large"))
            return nothing
        end
        append!(ws.fragment_payload, frame_payload)
        if fin
            msg_opcode = ws.fragment_opcode::UInt8
            compressed = ws.fragment_compressed
            data = copy(ws.fragment_payload)
            ws.fragment_opcode = nothing
            ws.fragment_compressed = false
            empty!(ws.fragment_payload)
            ws.fragment_count = 0
            _deliver_data_message!(ws, msg_opcode, data, compressed)
        end
        return nothing
    end
    if op == UInt8(WsOpcode.TEXT) || op == UInt8(WsOpcode.BINARY)
        ws.fragment_opcode === nothing || begin
            _queue_close!(ws, CloseFrameBody(1002, "unexpected new data frame"))
            return nothing
        end
        if fin
            _deliver_data_message!(ws, op, frame_payload, frame.rsv[1])
            ws.fragment_count = 0
        else
            ws.fragment_opcode = op
            ws.fragment_payload = frame_payload
            ws.fragment_compressed = frame.rsv[1]
            ws.fragment_count = 1
            if ws.fragment_count > ws.maxfragmentation
                _queue_close!(ws, CloseFrameBody(1009, "message too large"))
            end
        end
    end
    return nothing
end

# Inflate (if compressed), UTF-8-validate text, and enqueue a completed data
# message. permessage-deflate decompresses the whole reassembled message, so
# UTF-8 validation of text necessarily happens here rather than in the decoder.
function _deliver_data_message!(ws::WebSocket, msg_opcode::UInt8, data::Vector{UInt8}, compressed::Bool)::Nothing
    if compressed
        pmce = ws.codec.pmce
        if pmce === nothing
            _queue_close!(ws, CloseFrameBody(1002, "compressed frame without negotiated extension"))
            return nothing
        end
        data = try
            pmce_decompress!(pmce, data; max_size=ws.maxframesize)
        catch err
            err isa WebSocketProtocolError || rethrow(err)
            _queue_close!(ws, CloseFrameBody(1009, "permessage-deflate decode failed"))
            return nothing
        end
    end
    if msg_opcode == UInt8(WsOpcode.TEXT)
        isvalid(String, data) || begin
            _queue_close!(ws, CloseFrameBody(1007, "invalid UTF-8 text payload"))
            return nothing
        end
        _enqueue_message!(ws, String(data))
    else
        _enqueue_message!(ws, data)
    end
    return nothing
end

# Set the read deadline directly on the underlying Reseau stream so an opt-in
# WebSocket read idle timeout can be re-armed before each read.
_ws_arm_read_deadline!(stream::TLS.Conn, deadline_ns::Int64) = TLS.set_read_deadline!(stream, deadline_ns)
_ws_arm_read_deadline!(stream::TCP.Conn, deadline_ns::Int64) = TCP.set_read_deadline!(stream, deadline_ns)
_ws_read_deadline_ns(timeout_ns::Int64)::Int64 = _phase_deadline_ns(timeout_ns, Int64(0))
_ws_protocol_error_is_too_large(err::WebSocketProtocolError)::Bool =
    occursin("exceeds configured maximum", err.message)

function _read_error_close_body(err)::CloseFrameBody
    # A read idle timeout surfaces as IOPoll.DeadlineExceededError over TCP, or
    # wrapped in a TLS.TLSError (`.cause`) over TLS.
    if err isa IOPoll.DeadlineExceededError || (err isa TLS.TLSError && (err::TLS.TLSError).cause isa IOPoll.DeadlineExceededError)
        return CloseFrameBody(1006, "websocket read idle timeout")
    elseif err isa WebSocketInvalidPayloadError
        return CloseFrameBody(1007, "invalid websocket payload")
    elseif err isa WebSocketProtocolError
        too_large = _ws_protocol_error_is_too_large(err::WebSocketProtocolError)
        return too_large ? CloseFrameBody(1009, "message too large") : CloseFrameBody(1002, "websocket protocol error")
    elseif err isa _WebSocketQueueFullError
        return CloseFrameBody(1008, "too many unread messages")
    end
    return CloseFrameBody(1006, "")
end

function _ws_read_loop!(ws::WebSocket, buffer_bytes::Int=DEFAULT_READ_BUFFER_BYTES)::Nothing
    buffer_bytes > 0 || throw(ArgumentError("buffer_bytes must be > 0"))
    buf = Vector{UInt8}(undef, buffer_bytes)
    # hoisted: one callback closure for the whole loop, not one per socket read
    on_frame = frame -> _process_incoming_frame!(ws, frame)
    try
        while true
            # Opt-in read idle timeout: re-arm before each read so it fires only
            # after `read_idle_timeout` seconds with no data, resetting whenever a
            # frame arrives (#1062).
            ws.read_idle_timeout_ns > 0 &&
                _ws_arm_read_deadline!(ws.stream, _ws_read_deadline_ns(ws.read_idle_timeout_ns))
            # Read into the reusable `buf`; `readavailable` would allocate a
            # fresh 64 KiB buffer on every read.
            n = _blocking_readbytes!(ws.stream, buf, length(buf))
            n == 0 && break
            # Decode + flush under `ws.sendlock` so the auto-PONG/CLOSE-echo
            # frames appended onto `ws.codec.outgoing` never race a
            # concurrent application `send`/`ping`/`close` (see
            # `_process_incoming_data!`). The blocking read above runs
            # outside the lock, so concurrent senders cannot deadlock the reader.
            _process_incoming_data!(ws, on_frame, buf, n)
            (@atomic ws.readclosed) && break
        end
        if !(@atomic ws.readclosed)
            _queue_close!(ws, CloseFrameBody(1006, ""))
        end
    catch err
        close_body = _read_error_close_body(err)
        if !(@atomic ws.readclosed)
            _queue_close!(ws, close_body)
        end
        if !(@atomic ws.writeclosed) && close_body.code != 1006
            @try_ignore begin
                close(ws, close_body)
            end
        end
    finally
        if isclosed(ws)
            @try_ignore begin
                ws.close_transport!()
            end
        end
    end
    return nothing
end

function _start_read_task!(ws::WebSocket, buffer_bytes::Int=DEFAULT_READ_BUFFER_BYTES)::Nothing
    ws.readtask !== nothing && return nothing
    # Sticky (`@async`, not `Threads.@spawn`): pin the reader to a home thread.
    # The poller wakes it via `schedule(task)`; a migratable reader would be
    # woken into the global pool, forcing a cold parked-worker wake whose cost
    # scales with nthreads (catastrophic at -t 32). Requires Reseau's `pollwait!`
    # to preserve task stickiness (it must not reset `task.sticky = false`).
    ws.readtask = @async _ws_read_loop!(ws, buffer_bytes)
    return nothing
end

# Shared client-side handshake completion for both `open` forms: build the
# client `WebSocket` over an already-established `stream`, record the handshake
# messages, replay any early frames the server already sent (`buffered`), and
# start the read task.
function _finish_client_websocket(
    stream,
    # `::C`: Julia does not specialize on a function that is only passed along.
    close_transport!::C,
    request::Request,
    response::Response,
    negotiated::Union{Nothing,String},
    # Positional, not a keyword: a keyword call with a `Union`-typed value builds its
    # `NamedTuple` type at run time, which `juliac --trim` cannot resolve.
    pmce::Union{Nothing,PMCEContext}=nothing;
    maxframesize::Integer,
    maxfragmentation::Integer,
    read_idle_timeout_ns::Integer=0,
    buffered::Vector{UInt8}=UInt8[],
) where {C}
    ws = WebSocket(
        stream,
        close_transport!;
        subprotocol=negotiated,
        maxframesize=maxframesize,
        maxfragmentation=maxfragmentation,
        read_idle_timeout_ns=read_idle_timeout_ns,
        is_client=true,
        pmce=pmce,
    )
    ws.handshake_request = request
    ws.handshake_response = response
    if !isempty(buffered)
        _process_incoming_data!(ws, buffered)
    end
    _start_read_task!(ws)
    return ws
end

# A pooled connection's stream is a TCP or a TLS connection. Reading it here, inside a
# method specialized on the subprotocol and compression types, keeps each call's
# argument unions small enough for inference to split.
_finish_client_websocket(conn::TransportConn, close_transport!::C, request::Request, response::Response,
    negotiated::Union{Nothing,String}, pmce::Union{Nothing,PMCEContext}; kw...) where {C} =
    _finish_client_websocket(_conn_stream(conn), close_transport!, request, response, negotiated, pmce; kw...)

"""
    send(ws, message) -> Int

Send one text or binary message on `ws`.

`message` may be an `AbstractString`, an `AbstractVector{UInt8}`, or an
iterable of chunks. Iterable inputs are sent as one fragmented message and the
returned value is the total payload bytes sent.
"""
function send(ws::WebSocket, x)
    @lock ws.sendlock begin
        (@atomic ws.writeclosed) && throw(WebSocketError(CloseFrameBody(1006, "websocket is closed")))
        pmce = ws.codec.pmce
        if !isbinary(x) && !istext(x)
            # An iterable of chunks. With permessage-deflate the whole logical
            # message is compressed as one DEFLATE stream, so we gather the
            # chunks and emit a single compressed frame; otherwise each chunk
            # is sent as a fragment.
            if pmce !== nothing
                buf = UInt8[]
                msg_opcode = nothing
                for item in x
                    msg_opcode === nothing && (msg_opcode = opcode(item))
                    append!(buf, _to_bytes(item))
                end
                op = msg_opcode === nothing ? UInt8(WsOpcode.TEXT) : UInt8(msg_opcode)
                comp = pmce_compress!(pmce, buf)
                ws_send_frame!(ws.codec, op, comp; fin=true, rsv1=true)
                _flush_ws_output_locked!(ws)
                return length(buf)
            end
            first = true
            total = 0
            state = iterate(x)
            if state === nothing
                ws_send_frame!(ws.codec, UInt8(WsOpcode.TEXT), UInt8[]; fin=true)
                _flush_ws_output_locked!(ws)
                return 0
            end
            item, st = state
            next_state = iterate(x, st)
            while true
                total += length(_to_bytes(item))
                ws_send_frame!(ws.codec, UInt8(first ? opcode(item) : WsOpcode.CONTINUATION), _to_bytes(item); fin=next_state === nothing)
                first = false
                next_state === nothing && break
                item, st = next_state
                next_state = iterate(x, st)
            end
            _flush_ws_output_locked!(ws)
            return total
        end
        bytes = _to_bytes(x)
        if pmce !== nothing
            comp = pmce_compress!(pmce, bytes)
            ws_send_frame!(ws.codec, UInt8(opcode(x)), comp; fin=true, rsv1=true)
            _flush_ws_output_locked!(ws)
            return length(bytes)
        end
        ws_send_frame!(ws.codec, UInt8(opcode(x)), bytes; fin=true)
        _flush_ws_output_locked!(ws)
        return length(bytes)
    end
end

"""
    ping(ws, data=UInt8[]) -> nothing

Send a WebSocket ping control frame with optional payload bytes.
"""
function ping(ws::WebSocket, data=UInt8[])
    @lock ws.sendlock begin
        (@atomic ws.writeclosed) && throw(WebSocketError(CloseFrameBody(1006, "websocket is closed")))
        ws_send_ping!(ws.codec, _to_bytes(data))
        _flush_ws_output_locked!(ws)
    end
    return nothing
end

"""
    pong(ws, data=UInt8[]) -> nothing

Send a WebSocket pong control frame with optional payload bytes.
"""
function pong(ws::WebSocket, data=UInt8[])
    @lock ws.sendlock begin
        (@atomic ws.writeclosed) && throw(WebSocketError(CloseFrameBody(1006, "websocket is closed")))
        ws_send_pong!(ws.codec, _to_bytes(data))
        _flush_ws_output_locked!(ws)
    end
    return nothing
end

"""
    receive(ws) -> Union{String, Vector{UInt8}}

Receive the next complete message from `ws`.

Text messages are returned as `String`; binary messages are returned as
`Vector{UInt8}`. Throws `WebSocketError` once the connection has closed.
"""
function receive(ws::WebSocket)
    ws.callbacks && throw(ArgumentError("WebSocket messages are delivered to onmessage"))
    if (@atomic ws.readclosed) || !isopen(ws.readchannel)
        if isready(ws.readchannel)
            return _take_message!(ws)
        end
        throw(WebSocketError(ws.closebody === nothing ? CloseFrameBody(1006, "") : ws.closebody::CloseFrameBody))
    end
    return _take_message!(ws)
end

function _take_message!(ws::WebSocket)
    msg = take!(ws.readchannel)
    @atomic ws.queued_bytes -= _ws_message_bytes(msg)
    return msg
end

"""
    isready(ws) -> Bool

Return `true` when at least one complete message is buffered and can be read with
[`receive`](@ref) without blocking, and `false` otherwise. Useful for polling a
WebSocket for incoming messages without committing to a blocking `receive`.

A `false` result does not imply the connection is closed — more messages may
still arrive. Conversely, messages buffered before the connection closed remain
`isready` and are returned by `receive` before it throws.
"""
isready(ws::WebSocket)::Bool = isready(ws.readchannel)

function Base.iterate(ws::WebSocket, st=nothing)
    # Note: do not early-return on isclosed(ws) here: messages may still be
    # buffered in ws.readchannel after the read task has set readclosed=true
    # and the close path has set writeclosed=true. receive() already handles
    # the buffered-take fast-path when the channel is closed but non-empty.
    if isclosed(ws) && !isready(ws.readchannel)
        return nothing
    end
    try
        return receive(ws), nothing
    catch err
        isok(err) && return nothing
        rethrow(err)
    end
end

function close(ws::WebSocket, body::Union{Nothing,CloseFrameBody}=nothing)
    # 1006 records that the connection closed without a close frame, such as
    # when the peer hung up or a read timed out (RFC 6455 §7.1.5). It is never
    # sent, and there is no close to answer: the connection just closes.
    abnormal = body !== nothing && body.code == 1006
    @lock ws.closelock begin
        # Only the first local close starts the wait for the peer's answer.
        ws.callbacks && (@atomic ws.stop_delivery = true)
        if !(@atomic ws.writeclosed)
            @atomic ws.writeclosed = true
            if body === nothing
                @try_ignore begin
                    @lock ws.sendlock begin
                        ws_close!(ws.codec; status_code=UInt16(1000), reason=UInt8[])
                        _flush_ws_output_locked!(ws)
                    end
                end
            elseif !abnormal
                if !_valid_close_status(body.code)
                    body = CloseFrameBody(1002, "invalid close status code")
                end
                @try_ignore begin
                    @lock ws.sendlock begin
                        ws_close!(ws.codec; status_code=UInt16(body.code), reason=codeunits(body.reason))
                        _flush_ws_output_locked!(ws)
                    end
                end
            end
        elseif ws.callbacks && !(@atomic ws.readclosed) && !abnormal
            return nothing
        end
    end
    if !(@atomic ws.readclosed)
        # The server event loop reads the peer's answer and closes the
        # connection; waiting here inside `onmessage` would stall that turn.
        if ws.callbacks && !abnormal
            try
                _ws_arm_read_deadline!(ws.stream, Int64(time_ns()) + _WS_CLOSE_WAIT_NS)
                return nothing
            catch err
                err isa Union{IOPoll.NetClosingError,TLS.TLSError} || rethrow()
            end
        elseif !abnormal
            _wait_read_closed!(ws, Int64(time_ns()) + _WS_CLOSE_WAIT_NS)
        end
        @atomic ws.readclosed = true
        _notify_read_closed!(ws)
    end
    @try_ignore begin
        ws.close_transport!()
    end
    _close_channel!(ws)
    return nothing
end

function _apply_websocket_request_headers!(
    headers::Headers,
    key::String,
    subprotocols::AbstractVector{<:AbstractString}=String[],
    pmce_offer::Union{Nothing,AbstractString}=nothing,
)::Nothing
    setheader(headers, "Upgrade", "websocket")
    setheader(headers, "Connection", "Upgrade")
    setheader(headers, "Sec-WebSocket-Key", key)
    setheader(headers, "Sec-WebSocket-Version", "13")
    if isempty(subprotocols)
        removeheader(headers, "Sec-WebSocket-Protocol")
    else
        setheader(headers, "Sec-WebSocket-Protocol", join(String.(subprotocols), ", "))
    end
    if pmce_offer === nothing
        removeheader(headers, "Sec-WebSocket-Extensions")
    else
        setheader(headers, "Sec-WebSocket-Extensions", String(pmce_offer))
    end
    return nothing
end

function _parse_websocket_url(url::AbstractString, query=nothing)
    text = String(url)
    lower = _ascii_lowercase_string(text)
    if startswith(lower, "ws://")
        return _parse_http_url("http://" * text[6:end], query)
    elseif startswith(lower, "wss://")
        return _parse_http_url("https://" * text[7:end], query)
    elseif startswith(lower, "http://") || startswith(lower, "https://")
        return _parse_http_url(text, query)
    end
    throw(ArgumentError("websocket URL must use ws://, wss://, http://, or https://"))
end

function _normalize_websocket_redirect_location(location::AbstractString)::String
    text = String(location)
    lower = _ascii_lowercase_string(text)
    if startswith(lower, "ws://")
        return "http://" * text[6:end]
    elseif startswith(lower, "wss://")
        return "https://" * text[7:end]
    end
    return text
end

function _validate_websocket_upgrade!(
    response::Response,
    expected_accept::String,
    requested_subprotocols::AbstractVector{<:AbstractString},
)::Union{Nothing,String}
    isupgrade(response) || throw(WebSocketError(CloseFrameBody(1002, "websocket handshake failed")))
    accept = header(response.headers, "Sec-WebSocket-Accept")
    accept == expected_accept || throw(WebSocketError(CloseFrameBody(1002, "websocket handshake accept mismatch")))
    subprotocol = header(response.headers, "Sec-WebSocket-Protocol", nothing)
    subprotocol === nothing && return nothing
    normalized = _strip_ows(subprotocol)
    isempty(normalized) && return nothing
    if isempty(requested_subprotocols)
        throw(WebSocketError(CloseFrameBody(1002, "unexpected websocket subprotocol in response")))
    end
    normalized in String.(requested_subprotocols) || throw(WebSocketError(CloseFrameBody(1002, "unrequested websocket subprotocol in response")))
    return normalized
end

function _websocket_roundtrip!(
    client::Client,
    address::String,
    request::Request,
    secure::Bool,
    server_name::String,
    proxy_config,
)::_ClientHandshake
    deadline_ns = _request_deadline_ns(request)
    connect_host_resolver = _request_connect_host_resolver(client.transport.host_resolver, request)
    connect_deadline_ns = _request_connect_phase_deadline_ns(client.transport.host_resolver, request)
    tls_handshake_timeout_ns = _request_connect_phase_timeout_ns(client.transport.host_resolver, request)
    plan = _proxy_plan(proxy_config, secure, address)
    conn = _new_conn!(
        client.transport,
        plan,
        address,
        secure,
        server_name,
        connect_host_resolver,
        connect_deadline_ns,
        tls_handshake_timeout_ns,
    )
    try
        _apply_conn_deadline!(conn, deadline_ns)
        request_io = conn.request_buf
        truncate(request_io, 0)
        seekstart(request_io)
        wire_target = plan.mode == _ProxyPlanMode.HTTP_FORWARD ? _request_url(secure, address, request.target) : nothing
        proxy_auth = plan.mode == _ProxyPlanMode.HTTP_FORWARD && plan.proxy !== nothing ? (plan.proxy::_ProxyTarget).authorization : nothing
        # The handshake request has no body, so its head is the whole request.
        _write_request_head!(request_io, request, wire_target, proxy_auth)
        stream = _conn_stream(conn)
        nbytes = request_io.size
        _set_conn_write_deadline!(conn, _request_write_deadline_ns(request))
        wrote = write(stream, request_io.data, nbytes)
        wrote == nbytes || throw(ProtocolError("transport short write"))
        _set_conn_read_deadline!(conn, _request_response_header_deadline_ns(request))
        response = _read_response_common(_handshake_response_from_parts, conn.reader, request)
        if response.status != 101
            _close_conn!(conn)
            return _ClientHandshake(nothing, response, UInt8[], request)
        end
        buffered = _take_conn_reader_buffer!(conn.reader)
        _clear_conn_deadline!(conn)
        return _ClientHandshake(conn, response, buffered, request)
    catch
        _close_conn!(conn)
        rethrow()
    end
end

function _open_client_websocket(
    url::AbstractString;
    client::Union{Nothing,Client}=nothing,
    connect_timeout::Real=30,
    require_ssl_verification::Bool=true,
    kwargs...,
)::WebSocket
    req_client, owns_client = _client_for_request(client, connect_timeout, require_ssl_verification)
    return _open_client_websocket(url, req_client, owns_client; client=client, connect_timeout=connect_timeout, kwargs...)
end

# The handshake runs on `req_client`. When `owns_client`, a failed handshake
# closes it; otherwise the WebSocket closes it when it closes.
function _open_client_websocket(
    url::AbstractString,
    req_client::Client,
    owns_client::Bool;
    headers=Pair{String,String}[],
    maxframesize::Integer=DEFAULT_MAX_FRAME_SIZE,
    maxfragmentation::Integer=DEFAULT_MAX_FRAG,
    subprotocols::AbstractVector{<:AbstractString}=String[],
    query=nothing,
    client::Union{Nothing,Client}=nothing,
    redirect::Bool=true,
    redirect_limit::Union{Nothing,Integer}=nothing,
    redirect_method=nothing,
    forwardheaders::Bool=true,
    cookies=true,
    cookiejar::Union{Nothing,CookieJar}=nothing,
    proxy=_USE_TRANSPORT_PROXY,
    connect_timeout::Real=30,
    request_timeout::Real=0,
    response_header_timeout::Real=0,
    read_idle_timeout::Real=0,
    write_idle_timeout::Real=0,
    compress::Bool=false,
)::WebSocket
    try
        parsed = _parse_websocket_url(url, query)
        req_headers = _normalize_headers_input(headers)
        normalized_cookies = _normalize_cookies_input(cookies)
        if parsed.authorization !== nothing && !hasheader(req_headers, "Authorization")
            setheader(req_headers, "Authorization", parsed.authorization::String)
        end
        pmce_offer = compress ? _pmce_client_offer_header() : nothing
        key = ws_random_handshake_key()
        _apply_websocket_request_headers!(req_headers, key, subprotocols, pmce_offer)
        request = Request("GET", parsed.target; headers=req_headers, host=parsed.host_header, body=EmptyBody(), content_length=0)
        request_timeout_ns, timeout_config = _resolve_request_timeout_settings(
            request_timeout,
            connect_timeout,
            response_header_timeout,
            read_idle_timeout,
            write_idle_timeout,
        )
        _apply_request_timeout_settings!(get_request_context(request), request_timeout_ns, timeout_config)
        client === nothing || proxy === _USE_TRANSPORT_PROXY || throw(ArgumentError("proxy override is not supported when passing an explicit Client"))
        proxy_config = _proxy_config_for_request(req_client, proxy)
        effective_cookiejar = _effective_cookiejar(client, cookiejar)
        redirect_policy = _redirect_policy(req_client, redirect ? redirect_limit : 0, redirect_method, forwardheaders)
        current_address = parsed.address
        current_secure = parsed.secure
        current_server_name = parsed.server_name
        current_request = request
        initial_address = current_address
        # Remember the original scheme so the sensitive-header same-origin check can
        # detect an https/wss -> http/ws downgrade across the redirect chain.
        initial_secure = current_secure
        for redirect_count in 0:redirect_policy.max_redirects
            send_request = _copy_request(current_request)
            host, path = _host_path_from_request(current_address, current_request)
            manual_cookies = normalized_cookies === false ? Cookies.Cookie[] : Cookies.readcookies(send_request.headers, "")
            cookie_value = _cookie_header(effective_cookiejar, normalized_cookies, current_secure, host, path, manual_cookies)
            cookie_value === nothing || setheader(send_request.headers, "Cookie", cookie_value)
            expected_accept = ws_compute_accept_key(header(send_request.headers, "Sec-WebSocket-Key")::String)
            attempt = _websocket_roundtrip!(req_client, current_address, send_request, current_secure, current_server_name, proxy_config)
            _store_set_cookies!(effective_cookiejar, normalized_cookies, current_secure, host, path, attempt.response.headers)
            response = attempt.response
            if response.status == 101
                negotiated, pmce_ctx = try
                    sub = _validate_websocket_upgrade!(response, expected_accept, subprotocols)
                    ctx = nothing
                    if compress
                        params = _pmce_client_accept(header(response.headers, "Sec-WebSocket-Extensions", nothing))
                        params === nothing || (ctx = PMCEContext(params, true))
                    elseif header(response.headers, "Sec-WebSocket-Extensions", nothing) !== nothing
                        # server must not enable an extension we did not offer
                        throw(WebSocketError(CloseFrameBody(1002, "server enabled an unoffered websocket extension")))
                    end
                    sub, ctx
                catch
                    attempt.conn === nothing || _close_conn!(attempt.conn::TransportConn)
                    rethrow()
                end
                conn = attempt.conn
                conn === nothing && throw(ProtocolError("websocket upgrade succeeded without an active connection"))
                close_transport! = let conn = conn::TransportConn, owned_client = owns_client, local_client = req_client
                    () -> begin
                        _close_conn!(conn)
                        owned_client && close(local_client)
                        return nothing
                    end
                end
                # Replaying `buffered` can fail on a bad frame from the server.
                return try
                    _finish_client_websocket(
                        conn::TransportConn,
                        close_transport!,
                        send_request,
                        response,
                        negotiated,
                        pmce_ctx;
                        maxframesize=maxframesize,
                        maxfragmentation=maxfragmentation,
                        read_idle_timeout_ns=_request_read_idle_timeout_ns(send_request),
                        buffered=attempt.buffered,
                    )
                catch
                    _close_conn!(conn::TransportConn)
                    rethrow()
                end
            end
            if !_is_redirect_status(response.status) || redirect_policy.max_redirects == 0
                throw(WebSocketError(CloseFrameBody(1002, "websocket handshake failed: status $(response.status)")))
            end
            location = header(response.headers, "Location", nothing)
            if location === nothing || isempty(location::String)
                throw(WebSocketError(CloseFrameBody(1002, "websocket handshake failed: status $(response.status)")))
            end
            if redirect_count == redirect_policy.max_redirects
                throw(TooManyRedirectsError(redirect_policy.max_redirects, response))
            end
            previous_secure = current_secure
            previous_address = current_address
            previous_target = current_request.target
            current_address, current_secure, next_target, next_host_header = _resolve_redirect_target(
                current_address,
                current_secure,
                _normalize_websocket_redirect_location(location::String),
                current_request.target,
                current_request.host,
            )
            current_server_name = _host_for_sni(current_address)
            current_request = _prepare_request_for_redirect(current_request, response.status, next_target, redirect_policy)
            key = ws_random_handshake_key()
            _apply_websocket_request_headers!(current_request.headers, key, subprotocols, pmce_offer)
            current_request.host = next_host_header
            next_ref = _redirect_referer(previous_secure, previous_address, previous_target, current_secure, header(current_request.headers, "Referer", nothing))
            if next_ref === nothing
                removeheader(current_request.headers, "Referer")
            else
                setheader(current_request.headers, "Referer", next_ref::String)
            end
            # Strip credential headers on any cross-origin hop: a change of scheme,
            # host, or port.
            if !_should_copy_sensitive_headers_on_redirect(initial_address, current_address, initial_secure, current_secure)
                _strip_sensitive_redirect_headers!(current_request.headers)
                _apply_websocket_request_headers!(current_request.headers, key, subprotocols, pmce_offer)
                # Stop re-applying caller-supplied explicit cookies once we leave the
                # original origin; otherwise `_cookie_header` re-attaches them on the
                # next hop after the Cookie header was just stripped.
                if normalized_cookies isa Vector{Cookies.Cookie}
                    normalized_cookies = Cookies.Cookie[]
                end
            end
        end
        throw(ProtocolError("unexpected websocket redirect loop termination"))
    catch
        owns_client && close(req_client)
        rethrow()
    end
end

"""
    open(url; kwargs...) -> WebSocket
    open(f, url; kwargs...)

Connect to the WebSocket server at `url`, a `ws://` or `wss://` URL, and return
the [`WebSocket`](@ref). With a function `f`, `open` calls `f(ws)`, closes the
connection with status 1000 when `f` returns, and returns the value of `f`.

- `headers`, `query`, `subprotocols`: the handshake's headers, query
  parameters, and offered subprotocols.
- `maxframesize = 16 MiB`, `maxfragmentation = 1024`: the largest incoming
  frame and the most frames in one message. The payloads of all fragments in
  a message must also fit within `maxframesize` bytes (status 1009). Complete
  messages waiting for `receive` share a separate limit of four times
  `maxframesize` bytes (status 1008).
- `compress = false`: offer permessage-deflate compression
  ([RFC 7692](https://www.rfc-editor.org/rfc/rfc7692)), used when the server
  accepts it.
- `connect_timeout = 30`, `request_timeout`, `response_header_timeout`,
  `read_idle_timeout`, `write_idle_timeout`: handshake timeouts in seconds, as
  for `HTTP.request`. `read_idle_timeout` keeps applying after the handshake:
  if nothing arrives for that long, the connection closes.
- `client`, `proxy`, `redirect`, `redirect_limit`, `redirect_method`,
  `forwardheaders`, `cookies`, `cookiejar`, `require_ssl_verification`: as for
  `HTTP.request`.
"""
function open(
    url::AbstractString;
    suppress_close_error::Bool=false,
    headers=Pair{String,String}[],
    maxframesize::Integer=DEFAULT_MAX_FRAME_SIZE,
    maxfragmentation::Integer=DEFAULT_MAX_FRAG,
    subprotocols::AbstractVector{<:AbstractString}=String[],
    query=nothing,
    client::Union{Nothing,Client}=nothing,
    redirect::Bool=true,
    redirect_limit::Union{Nothing,Integer}=nothing,
    redirect_method=nothing,
    forwardheaders::Bool=true,
    cookies=true,
    cookiejar::Union{Nothing,CookieJar}=nothing,
    proxy=_USE_TRANSPORT_PROXY,
    connect_timeout::Real=30,
    request_timeout::Real=0,
    response_header_timeout::Real=0,
    read_idle_timeout::Real=0,
    write_idle_timeout::Real=0,
    require_ssl_verification::Bool=true,
    kwargs...,
)
    ws = try
        _open_client_websocket(
            url;
            headers=headers,
            maxframesize=maxframesize,
            maxfragmentation=maxfragmentation,
            subprotocols=subprotocols,
            query=query,
            client=client,
            redirect=redirect,
            redirect_limit=redirect_limit,
            redirect_method=redirect_method,
            forwardheaders=forwardheaders,
            cookies=cookies,
            cookiejar=cookiejar,
            proxy=proxy,
            connect_timeout=connect_timeout,
            request_timeout=request_timeout,
            response_header_timeout=response_header_timeout,
            read_idle_timeout=read_idle_timeout,
            write_idle_timeout=write_idle_timeout,
            require_ssl_verification=require_ssl_verification,
            kwargs...,
        )
    catch err
        # Raise the HTTP error types `request` raises, such as `ConnectError`.
        wrapped = err isa Exception ? _wrap_client_transport_error(err::Exception, "websocket handshake") : err
        wrapped === err ? rethrow() : throw(wrapped)
    end
    return ws
end

function open(
    f::Function,
    url::AbstractString;
    suppress_close_error::Bool=false,
    kwargs...,
)
    ws = open(url; suppress_close_error=suppress_close_error, kwargs...)
    try
        return f(ws)
    catch err
        if err isa WebSocketError && isok(err)
            return nothing
        end
        rethrow(err)
    finally
        if !isclosed(ws)
            try
                close(ws, CloseFrameBody(1000, ""))
            catch err
                if !(suppress_close_error && err isa WebSocketError)
                    rethrow(err)
                end
            end
        end
    end
end

# Perform the websocket client handshake directly over a caller-provided `io`,
# bypassing the connection pool and TLS/proxy machinery. The handshake request is
# serialized and written to `io`, then the 101 response is parsed back off it. The
# returned WebSocket's `close_transport!` is a no-op: the caller retains ownership
# of `io` and is responsible for closing it.
function _open_client_websocket_io(
    io::IO;
    target::AbstractString="/",
    host::AbstractString="",
    headers=Pair{String,String}[],
    maxframesize::Integer=DEFAULT_MAX_FRAME_SIZE,
    maxfragmentation::Integer=DEFAULT_MAX_FRAG,
    subprotocols::AbstractVector{<:AbstractString}=String[],
)::WebSocket
    req_headers = _normalize_headers_input(headers)
    isempty(host) || setheader(req_headers, "Host", host)
    key = ws_random_handshake_key()
    _apply_websocket_request_headers!(req_headers, key, subprotocols)
    request = Request("GET", String(target); headers=req_headers, host=String(host), body=EmptyBody(), content_length=0)
    expected_accept = ws_compute_accept_key(header(request.headers, "Sec-WebSocket-Key")::String)

    # Serialize and write the handshake request to the caller's transport.
    request_buf = IOBuffer()
    write_request!(request_buf, request)
    write(io, take!(request_buf))

    response = _read_response_common(_handshake_response_from_parts, io, request)
    negotiated = _validate_websocket_upgrade!(response, expected_accept, subprotocols)

    # No-op `close_transport!`: the caller retains ownership of `io`.
    return _finish_client_websocket(
        io,
        () -> nothing,
        request,
        response,
        negotiated;
        maxframesize=maxframesize,
        maxfragmentation=maxfragmentation,
    )
end

"""
    open(io::IO; target="/", host="", headers=[], subprotocols=String[],
         maxframesize=16 MiB, maxfragmentation=1024) -> WebSocket
    open(f, io::IO; kwargs...)

Do the client handshake over `io`, a stream that is already connected, such as
a `TCPSocket` or a TLS stream, instead of connecting to a URL. `target` is the
request path, and `host` the `Host` header, which is left out when empty.
`open` never closes `io`; with `f`, it sends a close frame over `io` when `f`
returns.
"""
open(io::IO; kwargs...) = _open_client_websocket_io(io; kwargs...)

function open(
    f::Function,
    io::IO;
    suppress_close_error::Bool=false,
    kwargs...,
)
    ws = open(io; kwargs...)
    try
        return f(ws)
    catch err
        if err isa WebSocketError && isok(err)
            return nothing
        end
        rethrow(err)
    finally
        if !isclosed(ws)
            try
                close(ws, CloseFrameBody(1000, ""))
            catch err
                if !(suppress_close_error && err isa WebSocketError)
                    rethrow(err)
                end
            end
        end
    end
end

"""
    Server(; network="tcp", address="127.0.0.1:0", handler, tls_config=nothing, ...)

WebSocket server handle returned by [`listen!`](@ref) and [`serve!`](@ref).

Hold onto the returned value so you can inspect its bound address with
[`server_addr`](@ref), wait on it with `wait(server)`, or stop it with
[`forceclose`](@ref).
"""
mutable struct Server{F}
    network::String
    address::String
    handler::F
    tls_config::Union{Nothing,TLS.Config}
    subprotocols::Vector{String}
    check_origin::Union{Nothing,Function}
    maxframesize::Int
    maxfragmentation::Int
    read_buffer_bytes::Int
    compress::Bool
    invokelatest::Bool
    # Limits on reading the handshake request and on a session's silence; 0 is none.
    read_header_timeout_ns::Int64
    idle_timeout_ns::Int64
    lock::ReentrantLock
    listener::Union{Nothing,TCP.Listener,TLS.Listener}
    serve_task::Union{Nothing,Task}
    active_tcp_conns::Set{TCP.Conn}
    active_tls_conns::Set{TLS.Conn}
    active_tasks::Set{Task}
    active_sessions::IdDict{Any,Nothing}
    bound_address::Union{Nothing,String}
    @atomic shutting_down::Bool
end

function Server(;
    network::AbstractString="tcp",
    address::AbstractString="127.0.0.1:0",
    handler::F,
    tls_config::Union{Nothing,TLS.Config}=nothing,
    subprotocols::AbstractVector{<:AbstractString}=String[],
    check_origin::Union{Nothing,Function}=nothing,
    maxframesize::Integer=DEFAULT_MAX_FRAME_SIZE,
    maxfragmentation::Integer=DEFAULT_MAX_FRAG,
    read_buffer_bytes::Integer=DEFAULT_READ_BUFFER_BYTES,
    compress::Bool=false,
    invokelatest::Bool=false,
    read_header_timeout_ns::Integer=0,
    idle_timeout_ns::Integer=0,
) where {F}
    maxframesize > 0 || throw(ArgumentError("maxframesize must be > 0"))
    maxfragmentation > 0 || throw(ArgumentError("maxfragmentation must be > 0"))
    read_buffer_bytes > 0 || throw(ArgumentError("read_buffer_bytes must be > 0"))
    read_header_timeout_ns >= 0 || throw(ArgumentError("read_header_timeout_ns must be >= 0"))
    idle_timeout_ns >= 0 || throw(ArgumentError("idle_timeout_ns must be >= 0"))
    return Server(
        String(network),
        String(address),
        handler,
        tls_config,
        String.(subprotocols),
        check_origin,
        Int(maxframesize),
        Int(maxfragmentation),
        Int(read_buffer_bytes),
        compress,
        invokelatest,
        Int64(read_header_timeout_ns),
        Int64(idle_timeout_ns),
        ReentrantLock(),
        nothing,
        nothing,
        Set{TCP.Conn}(),
        Set{TLS.Conn}(),
        Set{Task}(),
        IdDict{Any,Nothing}(),
        nothing,
        false,
    )
end

@inline function _server_shutting_down(server::Server)::Bool
    return @atomic :acquire server.shutting_down
end

"""
    server_addr(server) -> String

Return the host:port address currently bound by `server`.
"""
function server_addr(server::Server)::String
    lock(server.lock)
    try
        server.bound_address === nothing && throw(ProtocolError("websocket server is not listening"))
        return server.bound_address::String
    finally
        unlock(server.lock)
    end
end

function _listener_bound_address(listener)::String
    if listener isa TLS.Listener
        laddr = TLS.addr(listener::TLS.Listener)
    else
        laddr = TCP.addr(listener::TCP.Listener)
    end
    if laddr isa TCP.SocketAddrV4
        return HostResolvers.join_host_port("127.0.0.1", Int((laddr::TCP.SocketAddrV4).port))
    end
    return HostResolvers.join_host_port("::1", Int((laddr::TCP.SocketAddrV6).port))
end

function _track_conn!(server::Server, conn, task::Task)::Nothing
    lock(server.lock)
    try
        if conn isa TCP.Conn
            push!(server.active_tcp_conns, conn::TCP.Conn)
        else
            push!(server.active_tls_conns, conn::TLS.Conn)
        end
        push!(server.active_tasks, task)
    finally
        unlock(server.lock)
    end
    return nothing
end

function _untrack_conn!(server::Server, conn, task::Task)::Nothing
    lock(server.lock)
    try
        if conn isa TCP.Conn
            delete!(server.active_tcp_conns, conn::TCP.Conn)
        else
            delete!(server.active_tls_conns, conn::TLS.Conn)
        end
        delete!(server.active_tasks, task)
    finally
        unlock(server.lock)
    end
    return nothing
end

function _track_session!(server::Server, ws::WebSocket)::Nothing
    lock(server.lock)
    try
        server.active_sessions[ws] = nothing
    finally
        unlock(server.lock)
    end
    return nothing
end

function _untrack_session!(server::Server, ws::WebSocket)::Nothing
    lock(server.lock)
    try
        delete!(server.active_sessions, ws)
    finally
        unlock(server.lock)
    end
    return nothing
end

function _active_sessions(server::Server)::Vector{Any}
    sessions = []
    lock(server.lock)
    try
        append!(sessions, keys(server.active_sessions))
    finally
        unlock(server.lock)
    end
    return sessions
end

function _active_ws_tasks(server::Server)::Vector{Task}
    tasks = Task[]
    lock(server.lock)
    try
        append!(tasks, server.active_tasks)
    finally
        unlock(server.lock)
    end
    return tasks
end

function _close_ws_server_conn!(conn)::Nothing
    @try_ignore begin
        if conn isa TLS.Conn
            TLS.close(conn::TLS.Conn)
        else
            TCP.close(conn::TCP.Conn)
        end
    end
    return nothing
end

function _write_ws_response!(conn, response::Response)::Nothing
    io = IOBuffer()
    write_response!(io, response)
    bytes = take!(io)
    write(conn, bytes)
    return nothing
end

# Split a Host header value into (host, port). When the value carries no
# explicit port (the norm for default-port servers, where browsers omit the
# port), substitute `default_port` so the server's effective origin is fully
# determined. Returns `nothing` if the value cannot be parsed as a host[:port].
function _split_host_with_default_port(value::AbstractString, default_port::Integer)::Union{Nothing,Tuple{String,String}}
    s = String(value)
    isempty(s) && return nothing
    # An IPv6 literal is bracketed (`[::1]`); a port, if present, follows the
    # closing bracket as `]:port`. For non-bracketed hosts a trailing `:port`
    # is the only colon. Detect an explicit port without tripping over the
    # colons inside an IPv6 literal.
    has_explicit_port = if startswith(s, '[')
        close_idx = findfirst(==(']'), s)
        close_idx === nothing && return nothing
        close_idx < lastindex(s) && s[nextind(s, close_idx)] == ':'
    else
        occursin(':', s)
    end
    if has_explicit_port
        return try
            HostResolvers.split_host_port(s)
        catch
            nothing
        end
    end
    host = startswith(s, '[') ? s[nextind(s, firstindex(s)):prevind(s, lastindex(s))] : s
    return (host, string(default_port))
end

# Default Origin policy for WebSocket upgrades. The browser same-origin policy
# is defined over the full (scheme, host, port) triple, so all three must match
# the server's own origin. `server_secure` indicates whether the server speaks
# wss/https (true) or ws/http (false) and provides the scheme component plus the
# default port (443 vs 80) used when the Host header omits the port.
function _origin_allowed_default(request::Request, server_secure::Bool=false)::Bool
    origin = header(request.headers, "Origin", nothing)
    origin === nothing && return true
    parsed = try
        _parse_http_url(origin::String)
    catch
        return false
    end
    # The Origin's scheme must match the server's transport: a wss/https server
    # must not accept ws/http origins (and vice versa).
    parsed.secure == server_secure || return false
    request_host = request.host === nothing ? header(request.headers, "Host", nothing) : request.host
    request_host === nothing && return false
    # `parsed.address` always carries a port, defaulting to the Origin scheme's
    # default (80/443) when the Origin omits it.
    origin_host, origin_port = HostResolvers.split_host_port(parsed.address)
    server_default_port = server_secure ? 443 : 80
    server = _split_host_with_default_port(request_host::String, server_default_port)
    server === nothing && return false
    req_host, req_port = server
    return _ascii_equal_fold(origin_host, req_host) && origin_port == req_port
end

function _run_origin_check(checker, request::Request)::Bool
    origin = header(request.headers, "Origin", nothing)
    if applicable(checker, request, origin)
        result = checker(request, origin)
    elseif applicable(checker, request)
        result = checker(request)
    else
        throw(ArgumentError("check_origin callback must accept (request) or (request, origin)"))
    end
    result isa Bool || throw(ArgumentError("check_origin callback must return Bool"))
    return result
end

function _origin_allowed(server::Server, request::Request)::Bool
    checker = server.check_origin
    # A server configured with a TLS config serves wss/https; otherwise ws/http.
    checker === nothing && return _origin_allowed_default(request, server.tls_config !== nothing)
    return _run_origin_check(checker, request)
end

function _upgrade_response(
    request::Request;
    subprotocols::AbstractVector{<:AbstractString}=String[],
    check_origin::Union{Nothing,Function}=nothing,
    compress::Bool=false,
    server_secure::Bool=false,
)::Response
    uppercase(request.method) == "GET" || return Response(400, BytesBody(Vector{UInt8}("websocket upgrade required")); content_length=26, headers=Headers())
    _ws_headers_have_token(request.headers, "Upgrade", "websocket", false) || return Response(400, BytesBody(Vector{UInt8}("websocket upgrade required")); content_length=26, headers=Headers())
    _ws_headers_have_token(request.headers, "Connection", "upgrade", false) || return Response(400, BytesBody(Vector{UInt8}("websocket upgrade required")); content_length=26, headers=Headers())
    version = header(request.headers, "Sec-WebSocket-Version", nothing)
    version === nothing && return Response(400, BytesBody(Vector{UInt8}("websocket upgrade required")); content_length=26, headers=Headers())
    _strip_ows(version) == "13" || return Response(400, BytesBody(Vector{UInt8}("websocket upgrade required")); content_length=26, headers=Headers())
    raw_key = header(request.headers, "Sec-WebSocket-Key", nothing)
    raw_key === nothing && return Response(400, BytesBody(Vector{UInt8}("missing websocket key")); content_length=21, headers=Headers())
    allowed = check_origin === nothing ? _origin_allowed_default(request, server_secure) : _run_origin_check(check_origin, request)
    allowed || return Response(403, BytesBody(Vector{UInt8}("websocket origin rejected")); content_length=25, headers=Headers())
    key = ws_get_request_sec_websocket_key(request)
    key === nothing && return Response(400, BytesBody(Vector{UInt8}("invalid websocket key")); content_length=21, headers=Headers())
    headers = Headers()
    setheader(headers, "Upgrade", "websocket")
    setheader(headers, "Connection", "Upgrade")
    setheader(headers, "Sec-WebSocket-Accept", ws_compute_accept_key(key::String))
    selected = isempty(subprotocols) ? nothing : ws_select_subprotocol(request, subprotocols)
    selected === nothing || setheader(headers, "Sec-WebSocket-Protocol", selected::String)
    neg = _pmce_negotiate_for_request(header(request.headers, "Sec-WebSocket-Extensions", nothing), compress)
    neg === nothing || setheader(headers, "Sec-WebSocket-Extensions", neg[2])
    return Response(101, EmptyBody(); headers=headers, content_length=0, request=request)
end

_upgrade_response(request::Request, server::Server)::Response =
    _upgrade_response(
        request;
        subprotocols=server.subprotocols,
        check_origin=server.check_origin,
        compress=server.compress,
        server_secure=server.tls_config !== nothing,
    )

# Build the server-side permessage-deflate context for an accepted upgrade, or
# nothing. Re-runs the (deterministic) negotiation that produced the response's
# Sec-WebSocket-Extensions header.
function _server_pmce_context(request::Request, compress::Bool)::Union{Nothing,PMCEContext}
    neg = _pmce_negotiate_for_request(header(request.headers, "Sec-WebSocket-Extensions", nothing), compress)
    neg === nothing && return nothing
    return PMCEContext(neg[1], false)
end

"""
    upgrade(f, stream::HTTP.Stream; subprotocols=String[], check_origin=nothing,
            maxframesize=16 MiB, maxfragmentation=1024, compress=false)

Answer a WebSocket handshake on an HTTP/1.1 server `stream` and call
`f(ws::WebSocket)`. Use it in an `HTTP.listen!` handler to serve WebSockets and
ordinary HTTP routes from one server. Check the request with
[`isupgrade`](@ref) first, and call `upgrade` before writing to the stream:

```julia
HTTP.listen!("127.0.0.1", 8080) do stream
    if HTTP.WebSockets.isupgrade(stream.message)
        HTTP.WebSockets.upgrade(stream) do ws
            for msg in ws
                HTTP.WebSockets.send(ws, msg)
            end
        end
    else
        HTTP.setstatus(stream, 200)
        HTTP.startwrite(stream)
        write(stream, "ok")
    end
end
```

`upgrade` returns when `f` does, and the connection is then closed. The
keywords work as for [`listen!`](@ref). A stream on an HTTP/2 connection
throws `WebSocketError`.

    upgrade(stream::HTTP.Stream; onmessage, onclose=ws -> nothing, kwargs...) -> WebSocket

Answer the handshake and return the `WebSocket` immediately. After the stream
handler returns, the server calls `onmessage(ws, message)` for each message,
one at a time and in order, and `onclose(ws)` once when the connection ends.
On Linux, macOS and FreeBSD, idle connections share the server's event loops.
Windows uses a task per connection.

```julia
clients = Set{Any}()
clients_lock = ReentrantLock()
HTTP.listen!("127.0.0.1", 8080) do stream
    ws = HTTP.WebSockets.upgrade(stream;
        onmessage = (ws, msg) -> HTTP.WebSockets.send(ws, msg),
        onclose = ws -> @lock(clients_lock, delete!(clients, ws)),
    )
    @lock clients_lock push!(clients, ws)
end
```

Any task may [`send`](@ref) on the returned `WebSocket`. In callback mode,
`onmessage` owns incoming messages. Calling [`receive`](@ref) throws an
`ArgumentError`. Calling `close(ws)` stops delivery and returns without
waiting for the peer's answer.
"""
function upgrade(f::Function, stream::Stream; kwargs...)
    ws = _accept_websocket!(stream; kwargs...)
    _start_read_task!(ws)
    try
        f(ws)
    catch err
        if !isclosed(ws)
            if err isa WebSocketError
                close(ws, (err::WebSocketError).message)
            else
                close(ws, CloseFrameBody(1011, "unexpected server websocket error"))
            end
        end
        isok(err) || rethrow(err)
    finally
        if !isclosed(ws)
            body = ws.closebody === nothing ? CloseFrameBody(1000, "") : ws.closebody::CloseFrameBody
            @try_ignore begin
                close(ws, body)
            end
        end
    end
    return nothing
end

function upgrade(stream::Stream; onmessage::F, onclose::G=Returns(nothing), kwargs...) where {F,G}
    ws = _accept_websocket!(stream; kwargs...)
    ws.callbacks = true
    callbacks = _MessageCallbacks(ws, onmessage, onclose)
    call = _WebSocketCall(callbacks, _websocket_call(typeof(callbacks)))
    @atomic stream.tracked.websocket = call
    return ws
end

struct _MessageCallbacks{W<:WebSocket,F,G} <: _WebSocketCallbacks
    ws::W
    onmessage::F
    onclose::G
end

struct _RunCallbacks{C} <: Function end

function (::_RunCallbacks{C})(w::_WebSocketCall) where {C}
    c = w.callbacks::C
    try
        if w.step == _WS_ABORT
            (@atomic c.ws.readclosed) || _queue_close!(c.ws, CloseFrameBody(1006, ""))
        elseif w.step == _WS_TURN
            _loop_turn!(c, w.closing, w.buf) && return nothing
        else
            _deliver_messages!(c) && return nothing
        end
        @atomic w.open = false
        _finish_callbacks!(c)
    catch err
        w.err = err isa Exception ? err : ErrorException("WebSocket callback threw a non-exception value")
    end
    return nothing
end

@generated _websocket_call(::Type{C}) where {C} = :(@cfunction($(_RunCallbacks{C}()), Cvoid, (Ref{_WebSocketCall},)))

function _loop_turn!(c::_MessageCallbacks, closing::Bool, buf::Vector{UInt8})::Bool
    ws = c.ws
    # The peer answers with a close frame of its own, which ends the connection.
    closing && !(@atomic ws.writeclosed) && close(ws, CloseFrameBody(1001, "server is closing"))
    n = try
        _conn_tryread!(ws.stream, buf)
    catch err
        return _receive_failed!(c, err)
    end
    return n === nothing || _receive_bytes!(c, buf, n)
end

function _receive_bytes!(c::_MessageCallbacks, buf::Vector{UInt8}, n::Int)::Bool
    ws = c.ws
    try
        n == 0 ? _queue_close!(ws, CloseFrameBody(1006, "")) : _process_incoming_data!(ws, buf, n)
    catch err
        return _receive_failed!(c, err)
    end
    return _deliver_messages!(c)
end

function _receive_failed!(c::_MessageCallbacks, err)::Bool
    body = _read_error_close_body(err)
    (@atomic c.ws.readclosed) || _queue_close!(c.ws, body)
    return _deliver_messages!(c)
end

function _deliver_messages!(c::_MessageCallbacks)::Bool
    ws = c.ws
    # A peer's close frame can follow valid messages in the same read. Deliver
    # those messages, but stop if the application initiates a close.
    while isready(ws.readchannel)
        msg = _take_message!(ws)
        (@atomic ws.stop_delivery) && continue
        try
            TCP._with_clean_storage(() -> c.onmessage(ws, msg))
        catch err
            if err isa WebSocketError
                close(ws, err.message)
            else
                _log_handler_error(err, catch_backtrace(), ws.handshake_request, ws.stream)
                close(ws, CloseFrameBody(1011, "unexpected server websocket error"))
            end
        end
    end
    return !(@atomic ws.readclosed)
end

function _finish_callbacks!(c::_MessageCallbacks)
    ws = c.ws
    body = ws.closebody
    close(ws, body === nothing ? CloseFrameBody(1000, "") : body::CloseFrameBody)
    try
        TCP._with_clean_storage(() -> c.onclose(ws))
    catch err
        _log_handler_error(err, catch_backtrace(), ws.handshake_request, ws.stream)
    end
    return nothing
end

# Answers the handshake and takes the connection away from the HTTP/1 code.
function _accept_websocket!(
    stream::Stream;
    subprotocols::AbstractVector{<:AbstractString}=String[],
    check_origin::Union{Nothing,Function}=nothing,
    maxframesize::Integer=DEFAULT_MAX_FRAME_SIZE,
    maxfragmentation::Integer=DEFAULT_MAX_FRAG,
    compress::Bool=false,
)
    stream.tracked === nothing &&
        throw(WebSocketError(CloseFrameBody(1011, "stream cannot be upgraded: not an HTTP/1.1 server stream")))
    (stream.message.proto_major != UInt8(1) || stream.h2_conn !== nothing) &&
        throw(WebSocketError(CloseFrameBody(1011, "WebSocket upgrade over HTTP/2 is not supported")))

    conn = stream.tracked.conn
    # A TLS connection means the server speaks wss/https; plain TCP means ws/http.
    response = _upgrade_response(
        stream.message;
        subprotocols=subprotocols,
        check_origin=check_origin,
        compress=compress,
        server_secure=conn isa TLS.Conn,
    )
    # The handshake response goes straight to the connection, so take it away
    # from the HTTP/1 server loop first: record the response as the stream's
    # committed head (so the loop sends no other response, even if this write
    # fails, and logging reports this status), close the stream's read and
    # write sides (so the loop's closewrite/closeread are no-ops), and ask for
    # connection close (so the loop reads no request from what is now a
    # WebSocket).
    stream.response = response
    @atomic :release stream.head_committed = true
    @atomic :release stream.response_started = true
    @atomic :release stream.write_closed = true
    @atomic :release stream.read_closed = true
    try
        _write_ws_response!(conn, response)
    catch err
        stream.io_error = err
        rethrow()
    end
    # Set after the write: `close` would add `Connection: close` to the 101.
    response.close = true

    if response.status != 101
        _close_ws_server_conn!(conn)
        throw(WebSocketError(CloseFrameBody(1002, "websocket upgrade rejected with status $(response.status)")))
    end

    # The HTTP request body's deadline does not apply to WebSocket messages.
    _clear_deadlines!(conn)
    return _upgraded_socket(stream, conn, response, maxframesize, maxfragmentation, compress)
end

# Specialize on the actual transport so the callback pointer and the frame
# decoder both see a concrete WebSocket type in trimmed builds.
function _upgraded_socket(stream::Stream, conn::C, response::Response, maxframesize, maxfragmentation, compress) where {C<:Union{TCP.Conn,TLS.Conn}}
    buffered = stream.reader isa _ConnReader ? _take_conn_reader_buffer!(stream.reader::_ConnReader) : UInt8[]
    ws = WebSocket(
        conn,
        () -> _close_ws_server_conn!(conn),
        subprotocol=header(response.headers, "Sec-WebSocket-Protocol"),
        maxframesize=maxframesize,
        maxfragmentation=maxfragmentation,
        is_client=false,
        pmce=_server_pmce_context(stream.message, compress),
    )
    ws.handshake_request = stream.message
    ws.handshake_response = response
    if !isempty(buffered)
        _process_incoming_data!(ws, buffered)
    end
    return ws
end

function _serve_ws_session!(server::Server, conn, request::Request, response::Response)::Nothing
    close_transport! = () -> begin
        _close_ws_server_conn!(conn)
        return nothing
    end
    ws = WebSocket(
        conn,
        close_transport!,
        subprotocol=header(response.headers, "Sec-WebSocket-Protocol"),
        maxframesize=server.maxframesize,
        maxfragmentation=server.maxfragmentation,
        read_idle_timeout_ns=server.idle_timeout_ns,
        is_client=false,
        pmce=_server_pmce_context(request, server.compress),
    )
    ws.handshake_request = request
    ws.handshake_response = response
    _start_read_task!(ws, server.read_buffer_bytes)
    _track_session!(server, ws)
    try
        _call_handler(server, ws)
    catch err
        if !isclosed(ws)
            if err isa WebSocketError
                close(ws, (err::WebSocketError).message)
            else
                close(ws, CloseFrameBody(1011, "unexpected server websocket error"))
            end
        end
        isok(err) || rethrow(err)
    finally
        if !isclosed(ws)
            # Prefer the real close reason captured by _queue_close! (e.g.
            # 1009 frame too large, 1007 invalid utf8, 1002 protocol error)
            # over the default 1000 so the peer sees the actual cause when
            # a handler returns normally after an internal protocol violation.
            body = ws.closebody === nothing ? CloseFrameBody(1000, "") : ws.closebody::CloseFrameBody
            @try_ignore begin
                close(ws, body)
            end
        end
        _untrack_session!(server, ws)
    end
    return nothing
end

function _serve_ws_conn!(server::Server, conn)::Nothing
    task = current_task()
    _track_conn!(server, conn, task)
    try
        server.read_header_timeout_ns > 0 &&
            _ws_arm_read_deadline!(conn, _ws_read_deadline_ns(server.read_header_timeout_ns))
        request = try
            read_request(_ConnReader(conn))
        catch err
            (err isa ParseError || err isa ProtocolError) || rethrow()
            # A malformed handshake request gets 400 before the connection closes.
            @try_ignore _write_ws_response!(conn, Response(400, EmptyBody(); content_length=0, close=true))
            return nothing
        end
        server.read_header_timeout_ns > 0 && _ws_arm_read_deadline!(conn, Int64(0))
        response = _upgrade_response(request, server)
        _write_ws_response!(conn, response)
        response.status == 101 || return nothing
        _serve_ws_session!(server, conn, request, response)
    catch err
        # Nothing waits on this task, so an error the handler (or a
        # `check_origin` callback) raised is reported here.
        _ws_peer_error(err) || @error "websocket server error" exception = (err, catch_backtrace())
    finally
        _close_ws_server_conn!(conn)
        _untrack_conn!(server, conn, task)
    end
    return nothing
end

# An error that comes from the connection rather than from server code: the peer
# closed it, broke the protocol, or stopped responding.
@inline function _ws_peer_error(err)::Bool
    return err isa WebSocketError || err isa EOFError || err isa IOPoll.NetClosingError ||
           err isa TLS.TLSError || _is_transport_timeout(err) || (err isa Exception && _is_peer_close_error(err::Exception))
end

function _mark_ws_server_listening!(server::Server, listener)::Nothing
    bound_address = _listener_bound_address(listener)
    lock(server.lock)
    try
        server.listener = listener
        server.bound_address = bound_address
    finally
        unlock(server.lock)
    end
    return nothing
end

function serve!(server::Server, listener, ready::Threads.Event)::Server
    _server_shutting_down(server) && throw(ProtocolError("websocket server is shutting down"))
    _mark_ws_server_listening!(server, listener)
    notify(ready)
    accept_delay_s = 0.0
    while !_server_shutting_down(server)
        conn = try
            if listener isa TLS.Listener
                TLS.accept(listener::TLS.Listener)
            else
                TCP.accept(listener::TCP.Listener)
            end
        catch err
            _server_shutting_down(server) && return server
            err isa EOFError && return server
            err isa Base.SystemError || rethrow(err)
            accept_delay_s = _wait_after_accept_error(err, accept_delay_s)
            continue
        end
        accept_delay_s = 0.0
        @_spawn_interactive _serve_ws_conn!(server, conn)
    end
    return server
end

function _listen_ws(server::Server, ready::Threads.Event)
    listener = server.tls_config === nothing ?
               TCP.listen(server.network, server.address; backlog=128) :
               TLS.listen(server.network, server.address, server.tls_config::TLS.Config; backlog=128)
    try
        serve!(server, listener, ready)
    finally
        @try_ignore begin
            if listener isa TLS.Listener
                TLS.close(listener::TLS.Listener)
            else
                TCP.close(listener::TCP.Listener)
            end
        end
    end
    return server
end

"""
    forceclose(server) -> nothing

Immediately stop accepting new WebSocket connections and close active sessions.
"""
function forceclose(server::Server)::Nothing
    @atomic :release server.shutting_down = true
    listener = nothing
    lock(server.lock)
    try
        listener = server.listener
        server.listener = nothing
    finally
        unlock(server.lock)
    end
    if listener !== nothing
        @try_ignore begin
            if listener isa TLS.Listener
                TLS.close(listener::TLS.Listener)
            else
                TCP.close(listener::TCP.Listener)
            end
        end
    end
    sessions = _active_sessions(server)
    for session in sessions
        @try_ignore begin
            close(session::WebSocket, CloseFrameBody(1001, "server shutting down"))
        end
    end
    lock(server.lock)
    try
        for conn in server.active_tcp_conns
            _close_ws_server_conn!(conn)
        end
        for conn in server.active_tls_conns
            _close_ws_server_conn!(conn)
        end
    finally
        unlock(server.lock)
    end
    return nothing
end

function Base.close(server::Server)
    forceclose(server)
    wait(server)
    return nothing
end

function Base.wait(server::Server)
    serve_task = nothing
    lock(server.lock)
    try
        serve_task = server.serve_task
    finally
        unlock(server.lock)
    end
    serve_task === nothing || wait(serve_task::Task)
    for task in _active_ws_tasks(server)
        task === current_task() && continue
        wait(task)
    end
    return nothing
end

"""
    listen!(handler, host="127.0.0.1", port=8080; kwargs...) -> Server

Start a WebSocket server in the background and return its [`Server`](@ref).
`handler(ws::WebSocket)` runs for each connection. Port `0`, or
`listenany = true`, picks a free port; [`server_addr`](@ref) returns the
address.

- `tls_config`: a `Reseau.TLS.Config` to serve `wss://`.
- `subprotocols`: the subprotocols the server accepts.
- `check_origin`: a function `(request)` or `(request, origin)` that returns
  `true` to accept a handshake. By default a handshake with an `Origin` header
  is accepted only when the origin's scheme, host, and port match the server.
- `compress = false`: accept permessage-deflate compression
  ([RFC 7692](https://www.rfc-editor.org/rfc/rfc7692)) from clients that offer
  it.
- `invokelatest = false`: `true` calls `handler` through `Base.invokelatest`,
  so it sees methods defined after the server starts, as for `HTTP.serve!`.
  Without it, a handler edited with Revise keeps running its old code.
- `maxframesize = 16 MiB`, `maxfragmentation = 1024`: the largest incoming
  frame and the most frames in one message. The payloads of all fragments in
  a message must also fit within `maxframesize` bytes (status 1009). Complete
  messages waiting for `receive` share a separate limit of four times
  `maxframesize` bytes (status 1008).
- `read_header_timeout`, `read_timeout`, `idle_timeout`: timeouts in seconds,
  all off by default, as for `HTTP.serve!`; each also has a nanosecond form
  ending in `_ns`. `read_header_timeout` limits the handshake, from accepting
  the connection to the end of the upgrade request, and `idle_timeout` closes
  a connection on which nothing arrives for that long. Both fall back to
  `read_timeout` when they are `0`.

WebSocket server tasks use Julia's `:interactive` thread pool. Start Julia with
at least one interactive thread, such as `--threads=4,1`, to isolate server work
from non-yielding tasks on the default pool. Without an interactive thread,
Julia falls back to the default pool.
"""
function listen!(
    handler::Function,
    host::AbstractString="127.0.0.1",
    port::Integer=8080;
    tls_config::Union{Nothing,TLS.Config}=nothing,
    subprotocols::AbstractVector{<:AbstractString}=String[],
    check_origin::Union{Nothing,Function}=nothing,
    maxframesize::Integer=DEFAULT_MAX_FRAME_SIZE,
    maxfragmentation::Integer=DEFAULT_MAX_FRAG,
    read_buffer_bytes::Integer=DEFAULT_READ_BUFFER_BYTES,
    listenany::Bool=false,
    compress::Bool=false,
    invokelatest::Bool=false,
    read_timeout=nothing,
    read_header_timeout=nothing,
    idle_timeout=nothing,
    read_timeout_ns::Integer=Int64(0),
    read_header_timeout_ns::Integer=Int64(0),
    idle_timeout_ns::Integer=Int64(0),
)::Server
    bind_port = listenany ? 0 : Int(port)
    read_ns = _resolve_server_timeout_ns("read_timeout_ns", read_timeout_ns, "read_timeout", read_timeout)
    header_ns = _resolve_server_timeout_ns("read_header_timeout_ns", read_header_timeout_ns, "read_header_timeout", read_header_timeout)
    idle_ns = _resolve_server_timeout_ns("idle_timeout_ns", idle_timeout_ns, "idle_timeout", idle_timeout)
    server = Server(
        network="tcp",
        address=HostResolvers.join_host_port(host, bind_port),
        handler=handler,
        tls_config=tls_config,
        subprotocols=subprotocols,
        check_origin=check_origin,
        maxframesize=maxframesize,
        maxfragmentation=maxfragmentation,
        read_buffer_bytes=read_buffer_bytes,
        compress=compress,
        invokelatest=invokelatest,
        read_header_timeout_ns=header_ns > 0 ? header_ns : read_ns,
        idle_timeout_ns=idle_ns > 0 ? idle_ns : read_ns,
    )
    ready = Threads.Event(true)
    server.serve_task = @_spawn_interactive begin
        try
            _listen_ws(server, ready)
        catch
            notify(ready)
            rethrow()
        end
    end
    wait(ready)
    return server
end

"""`serve!` is another name for [`listen!`](@ref)."""
serve!(handler::Function, host::AbstractString="127.0.0.1", port::Integer=8080; kwargs...) = listen!(handler, host, port; kwargs...)

"""
    listen(handler, host="127.0.0.1", port=8080; kwargs...) -> Server

Start a WebSocket server and block until it exits.
"""
function listen(handler::Function, host::AbstractString="127.0.0.1", port::Integer=8080; kwargs...)
    server = listen!(handler, host, port; kwargs...)
    wait(server)
    return server
end

# Documented public API of this submodule (accessed as `HTTP.WebSockets.name`).
# Version-gated like the main module so the source parses on Julia 1.10.
@static if Base.VERSION >= v"1.11.0-DEV.469"
    Core.eval(@__MODULE__, Expr(:public,
        :CloseFrameBody, :Conn, :Server, :WebSocket, :WebSocketError, :forceclose,
        :isupgrade, :listen, :listen!, :open, :ping, :pong, :receive, :send, :serve!,
        :server_addr, :upgrade,
    ))
end

end
