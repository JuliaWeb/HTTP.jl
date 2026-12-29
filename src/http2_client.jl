# HTTP/2 client connection and roundtrip implementation.
using Reseau.TCP
using Reseau.HostResolvers
using Reseau.TLS
using Reseau.IOPoll

const _H2_PREFACE = collect(codeunits("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"))
const _H2_DEFAULT_MAX_HEADER_LIST_SIZE = 10 * 1024 * 1024
const _H2_DEFAULT_MAX_HEADER_BLOCK_BYTES = 2 * _H2_DEFAULT_MAX_HEADER_LIST_SIZE
"""
    H2NegotiationError

Raised when the connection transport succeeds but cannot be used for HTTP/2,
most notably when TLS ALPN negotiates a protocol other than `h2`.
"""
struct H2NegotiationError <: HTTPError
    message::String
end

function Base.showerror(io::IO, err::H2NegotiationError)
    print(io, err.message)
    return nothing
end

"""
    H2GoAwayError

Raised when an HTTP/2 connection can no longer accept a stream because the peer
sent `GOAWAY`.
"""
struct H2GoAwayError <: HTTPError
    message::String
    last_stream_id::UInt32
end

function Base.showerror(io::IO, err::H2GoAwayError)
    print(io, err.message)
    return nothing
end

# Thrown on the client pool's path when the connection took no stream for a
# request: it had closed, failed, or stopped taking streams. Nothing of the
# request was sent, so the pool may send it on another connection; `err` is the
# error to report otherwise.
struct _H2StreamNotOpenedError <: Exception
    err::Exception
end

# RFC 9113 §7 error codes (0x0–0xd).
const _H2_ERROR_CODE_NAMES = (
    "NO_ERROR", "PROTOCOL_ERROR", "INTERNAL_ERROR", "FLOW_CONTROL_ERROR",
    "SETTINGS_TIMEOUT", "STREAM_CLOSED", "FRAME_SIZE_ERROR", "REFUSED_STREAM",
    "CANCEL", "COMPRESSION_ERROR", "CONNECT_ERROR", "ENHANCE_YOUR_CALM",
    "INADEQUATE_SECURITY", "HTTP_1_1_REQUIRED",
)
const _H2_REFUSED_STREAM = UInt32(0x7)

function _h2_error_code_name(code::UInt32)::String
    code < UInt32(length(_H2_ERROR_CODE_NAMES)) && return _H2_ERROR_CODE_NAMES[Int(code) + 1]
    return string("0x", string(code; base = 16))
end

"""
    H2StreamResetError

Raised when the peer resets an HTTP/2 stream with `RST_STREAM`. Carries the
RFC 9113 §7 `error_code`. `REFUSED_STREAM` guarantees the stream was closed
prior to any processing (RFC 9113 §8.7), so such requests are retried when
retries are enabled.
"""
struct H2StreamResetError <: HTTPError
    error_code::UInt32
end

function Base.showerror(io::IO, err::H2StreamResetError)
    print(io, "HTTP/2 stream reset by peer: ", _h2_error_code_name(err.error_code))
    return nothing
end

"""
    H2StreamState

Per-stream response assembly state owned by the shared HTTP/2 client read loop.

Each active stream has exactly one `H2StreamState`. The read loop appends
header fragments and DATA payloads here, while the response body reader drains
them and returns HTTP/2 flow-control credits back to the peer.
"""
mutable struct H2StreamState
    stream_id::UInt32
    lock::ReentrantLock
    condition::Threads.Condition
    header_block::Vector{UInt8}
    # END_STREAM of the HEADERS frame that opened the header block currently
    # accumulating in `header_block`. The flag travels on the first frame of a
    # block, but the block only becomes meaningful once END_HEADERS completes
    # it (RFC 9113 §4.3), so it is applied together with the decoded block.
    header_block_end_stream::Bool
    decoded_headers::Union{Nothing,Vector{HeaderField}}
    pending_trailers::Headers
    response_trailers::Union{Nothing,Headers}
    body::Vector{UInt8}
    body_read_index::Int
    # The stream receive window this client advertised. Credit goes back only as
    # the body is read, so the window left is this minus the unread bytes.
    recv_window_size::Int
    headers_complete::Bool
    stream_done::Bool
    trailers_published::Bool
    conn_errored::Bool
    stream_error::Union{Nothing,Exception}
end

function H2StreamState(stream_id::UInt32, recv_window_size::Int=_H2_DEFAULT_WINDOW_SIZE)
    lock = ReentrantLock()
    return H2StreamState(
        stream_id,
        lock,
        Threads.Condition(lock),
        UInt8[],
        false,
        nothing,
        Headers(),
        nothing,
        UInt8[],
        1,
        recv_window_size,
        false,
        false,
        false,
        false,
        nothing,
    )
end

"""
    H2Connection

Stateful HTTP/2 client connection with HPACK codec state, stream registry, and
connection-level flow-control bookkeeping.

One `H2Connection` multiplexes many logical requests over a single TCP or TLS
transport. A dedicated background read task owns frame intake and distributes
completed data to per-stream consumers.
"""
mutable struct H2Connection
    address::String
    secure::Bool
    tcp::TCP.Conn
    tls::Union{Nothing,TLS.Conn}
    reader::_ConnReader
    peer_max_send_frame_size::Int
    encoder::Encoder
    decoder::Decoder
    next_stream_id::UInt32
    state_lock::ReentrantLock
    write_lock::ReentrantLock
    streams::Dict{UInt32,H2StreamState}
    stream_condition::Threads.Condition
    read_task::Union{Nothing,Task}
    read_loop_condition::Threads.Condition
    conn_error::Union{Nothing,ProtocolError}
    window_condition::Threads.Condition
    conn_send_window::Int64
    initial_stream_send_window::Int64
    stream_send_window::Dict{UInt32,Int64}
    # Streams whose send side is closed: the peer completed its response
    # (END_STREAM) or reset the stream, or the request was canceled. Guarded by
    # `state_lock` and checked by `_reserve_send_window!` so a body writer
    # parked on flow control aborts instead of waiting for WINDOW_UPDATE
    # frames the peer will never send (RFC 9113 §8.1 permits a server to
    # respond before the request body completes).
    send_closed_streams::Set{UInt32}
    peer_max_concurrent_streams::Int
    peer_max_header_list_size::Int
    peer_goaway_last_stream_id::UInt32
    accepting_new_streams::Bool
    max_header_block_bytes::Int
    # The stream receive window advertised in SETTINGS_INITIAL_WINDOW_SIZE
    # (`HTTP2Settings.initial_window_size`), given to every `H2StreamState`
    # opened on this connection.
    recv_window_size::Int
    # CONTINUATION sequencing state, mirroring the server read loop. When a
    # HEADERS/CONTINUATION frame arrives without END_HEADERS, this records the
    # stream id whose header block is still open; the next frame on the
    # connection MUST be a CONTINUATION for the same stream (RFC 7540 6.10).
    # Touched only from the single-threaded read loop, so it needs no lock.
    continuation_stream::UInt32
    # While a header block is open on a live stream, holds that stream's state so
    # the trailing CONTINUATION frames are still delivered to it even if the
    # application thread unregisters the stream mid-block (the read loop and
    # `_unregister_stream!` run concurrently). `nothing` when no live block is
    # open. Touched only from the single-threaded read loop.
    open_header_stream::Union{Nothing,H2StreamState}
    # Scratch buffer that accumulates header block fragments for a header block
    # belonging to an unknown/closed stream. HPACK's dynamic table is
    # connection-scoped (RFC 7541 2.3.2 / 4), so even discarded header blocks
    # must be decoded as a single block to keep the decoder in sync; we buffer
    # the fragments here until END_HEADERS, decode once, then discard.
    # Touched only from the single-threaded read loop.
    orphan_header_block::Vector{UInt8}
    # Bytes the open header block has cost, counting each HEADERS/CONTINUATION
    # frame's 9-byte header with its fragment, so empty CONTINUATION frames also
    # reach `max_header_block_bytes`. Touched only from the read loop.
    header_block_bytes::Int
    # Concurrent acquirers that have committed to opening a stream on this
    # connection but haven't reached `_register_stream!` yet. Used by
    # `_h2_conn_available` so a second caller doesn't decide a peer-capped
    # connection is reusable while the first caller is still in flight.
    pending_stream_count::Int
    # `time_ns()` and `_wall_time_ns()` at the moment the connection last became
    # fully idle (no registered streams and no pending reservations); stamped at
    # creation and on each transition into that state. Guarded by `state_lock`.
    # The pool uses them, through `_idle_age_ns`, to evict connections idle past
    # the transport's `idle_timeout_ns`:
    # NATs and load balancers silently drop idle flows, and a request written
    # onto such a connection stalls until the kernel's retransmission limit
    # (~15 min on Linux) because no RST/FIN ever arrives (#1331).
    idle_since_ns::Int64
    idle_since_wall_ns::Int64
    # Every stream below this id was followed by a frame from the peer. A
    # request abandoned at or above it saw no sign the connection is alive.
    # Guarded by `state_lock`.
    read_before_stream_id::UInt32
    @atomic closed::Bool
    # Holds each DATA payload (and a frame header split across reads) between
    # reading it and copying it into its stream. Touched only by the read loop.
    frame_buf::Vector{UInt8}
    # Encoding space for WINDOW_UPDATE frames. Guarded by `write_lock`.
    window_update_buf::Vector{UInt8}
    # Ends the waits on this connection's conditions that have a deadline.
    const deadline_watch::_DeadlineWatch
end

"""
    H2Body

Streaming HTTP/2 response body backed by per-stream read-loop buffers.

Reading from `H2Body` drains the buffered DATA bytes accumulated by the read
loop, and each successful read sends WINDOW_UPDATE frames so the peer can keep
transmitting.
"""
mutable struct H2Body <: AbstractBody
    conn::H2Connection
    stream_id::UInt32
    state::H2StreamState
    request::Request
    trailers::Headers
    expected_content_length::Int64
    bytes_read::Int64
    @atomic closed::Bool
    cancel_context::Union{Nothing,RequestContext}
    cancel_callback::Union{Nothing,Function}
end

@inline function _h2_stream(conn::H2Connection)
    if conn.secure
        conn.tls === nothing && throw(ProtocolError("HTTP/2 connection missing TLS stream"))
        return conn.tls::TLS.Conn
    end
    return conn.tcp
end

function _write_all_h2!(conn::H2Connection, bytes::AbstractVector{UInt8})
    stream = _h2_stream(conn)
    total = 0
    while total < length(bytes)
        n = write(stream, @view bytes[(total+1):end])
        n > 0 || throw(ProtocolError("HTTP/2 write made no progress"))
        total += n
    end
    return nothing
end

function _set_h2_write_deadline!(conn::H2Connection, deadline_ns::Int64)::Nothing
    if conn.secure
        conn.tls === nothing || TLS.set_write_deadline!(conn.tls::TLS.Conn, deadline_ns)
    else
        TCP.set_write_deadline!(conn.tcp, deadline_ns)
    end
    return nothing
end

function _write_frame_h2!(conn::H2Connection, frame::AbstractFrame, write_deadline_ns::Int64=Int64(0))
    _write_frame_bytes_h2!(conn, _frame_bytes(frame), write_deadline_ns)
    return nothing
end

function _write_frame_bytes_h2!(conn::H2Connection, bytes::Vector{UInt8}, write_deadline_ns::Int64)
    _set_h2_write_deadline!(conn, write_deadline_ns)
    _write_all_h2!(conn, bytes)
    return nothing
end

function _write_frame_h2_threadsafe!(conn::H2Connection, frame::AbstractFrame, write_deadline_ns::Int64=Int64(0))
    bytes = _frame_bytes(frame)
    lock(conn.write_lock)
    try
        _write_frame_bytes_h2!(conn, bytes, write_deadline_ns)
    finally
        unlock(conn.write_lock)
    end
    return nothing
end

# Whether a request's write deadline (0: none) has passed.
@inline _h2_write_deadline_passed(write_deadline_ns::Int64)::Bool =
    write_deadline_ns != 0 && Int64(time_ns()) >= write_deadline_ns

# Writes pre-encoded request DATA frame bytes under the connection write lock
# and returns `true`, or `false` without writing when the request's deadline
# passed while it waited for the lock. A failed write can leave part of a frame
# on the wire, so it fails the connection; other upload failures end only their
# own stream.
function _write_bytes_h2_threadsafe!(conn::H2Connection, bytes::AbstractVector{UInt8}, write_deadline_ns::Int64)::Bool
    try
        lock(conn.write_lock)
        try
            # The socket's deadline would fail the write before a byte went out.
            _h2_write_deadline_passed(write_deadline_ns) && return false
            _set_h2_write_deadline!(conn, write_deadline_ns)
            _write_all_h2!(conn, bytes)
        finally
            unlock(conn.write_lock)
        end
    catch err
        _fail_h2_connection!(conn, ProtocolError("HTTP/2 write failed", err::Exception))
        rethrow()
    end
    return true
end

# Gives back send window reserved for DATA that was not sent.
function _return_send_window!(conn::H2Connection, stream_id::UInt32, nbytes::Int)
    lock(conn.state_lock)
    try
        conn.conn_send_window += nbytes
        haskey(conn.stream_send_window, stream_id) &&
            (conn.stream_send_window[stream_id] += nbytes)
        notify(conn.window_condition; all=true)
    finally
        unlock(conn.state_lock)
    end
    return nothing
end

@inline function _h2_max_data_frame_size(conn::H2Connection)::Int
    return conn.peer_max_send_frame_size
end

"""
    _mark_h2_send_closed!(conn, stream_id)

Record that no more request DATA may be sent on `stream_id` (the peer ended or
reset the stream, or the request was canceled) and wake any body writer parked
in `_reserve_send_window!` waiting for flow-control credit.
"""
function _mark_h2_send_closed!(conn::H2Connection, stream_id::UInt32)
    lock(conn.state_lock)
    try
        if haskey(conn.streams, stream_id)
            push!(conn.send_closed_streams, stream_id)
        end
        notify(conn.window_condition; all=true)
    finally
        unlock(conn.state_lock)
    end
    return nothing
end

@inline function _h2_send_closed(conn::H2Connection, stream_id::UInt32)::Bool
    lock(conn.state_lock)
    try
        return stream_id in conn.send_closed_streams || !haskey(conn.stream_send_window, stream_id)
    finally
        unlock(conn.state_lock)
    end
end

# Waits once for `window_condition`; the caller rechecks the windows. Callers hold
# `state_lock`.
function _wait_h2_send_window_locked!(
    conn::H2Connection,
    deadline_ns::Int64;
    clock_ns::Function=time_ns,
)::Nothing
    deadline_ns != 0 && Int64(clock_ns()) >= deadline_ns && throw(IOPoll.DeadlineExceededError())
    _wait_until!(conn.deadline_watch, conn.window_condition, deadline_ns)
    return nothing
end

# Returns the number of DATA payload bytes the caller may send (> 0), or 0 when
# the stream's send side closed (peer response complete, stream reset, request
# canceled, or stream unregistered) and the caller must stop sending.
function _reserve_send_window!(conn::H2Connection, stream_id::UInt32, wanted::Int, deadline_ns::Int64)::Int
    wanted > 0 || throw(ArgumentError("wanted send window must be > 0"))
    lock(conn.state_lock)
    try
        while true
            # A stream the peer is done with, such as one a GOAWAY rejected just
            # before the connection closed, stops its upload first; its own error
            # then reaches the caller. A failed connection keeps stream entries.
            stream_id in conn.send_closed_streams && return 0
            haskey(conn.stream_send_window, stream_id) || return 0
            (@atomic :acquire conn.closed) && throw(ProtocolError("HTTP/2 connection is closed"))
            conn.conn_error === nothing || throw(conn.conn_error::ProtocolError)
            stream_window = get(() -> Int64(0), conn.stream_send_window, stream_id)
            if stream_window <= 0 || conn.conn_send_window <= 0
                # Both the connection-level and per-stream windows must allow
                # progress. The read loop replenishes these via WINDOW_UPDATE.
                _wait_h2_send_window_locked!(conn, deadline_ns)
                continue
            end
            allowed = min(Int64(wanted), conn.conn_send_window, stream_window, Int64(_h2_max_data_frame_size(conn)))
            conn.conn_send_window -= allowed
            conn.stream_send_window[stream_id] = stream_window - allowed
            return Int(allowed)
        end
    finally
        unlock(conn.state_lock)
    end
end

# Returns `true` when all of `data` was written, `false` when the stream's send
# side closed mid-body and the remaining payload must be abandoned. `framebuf`
# is the caller's reusable buffer for one frame header plus payload, so each
# DATA frame goes out in one transport write.
function _write_data_frames_h2!(conn::H2Connection, stream_id::UInt32, request::Request,
    data::AbstractVector{UInt8}, end_stream::Bool, framebuf::Vector{UInt8})::Bool
    offset = 1
    total_len = length(data)
    while offset <= total_len
        remaining = min(total_len - offset + 1, length(framebuf) - 9)
        write_deadline_ns = _request_write_deadline_ns(request)
        chunk_len = _reserve_send_window!(conn, stream_id, remaining, write_deadline_ns)
        chunk_len == 0 && return false
        final_chunk = (offset + chunk_len - 1) == total_len
        _encode_header_bytes!(framebuf, FrameHeader(chunk_len, FRAME_DATA,
            end_stream && final_chunk ? FLAG_END_STREAM : UInt8(0), stream_id))
        copyto!(framebuf, 10, data, offset, chunk_len)
        if !_write_bytes_h2_threadsafe!(conn, @view(framebuf[1:(9 + chunk_len)]), write_deadline_ns)
            _return_send_window!(conn, stream_id, chunk_len)
            throw(IOPoll.DeadlineExceededError())
        end
        offset += chunk_len
    end
    return true
end

function _apply_peer_settings!(conn::H2Connection, settings::Vector{Pair{UInt16,UInt32}})
    header_table_size = nothing
    lock(conn.state_lock)
    try
        for setting in settings
            id = setting.first
            value = setting.second
            if id == UInt16(0x1)
                header_table_size = _h2_settings_limit(value)
            elseif id == UInt16(0x2)
                value == UInt32(0) || throw(ProtocolError("HTTP/2 servers must not enable push"))
            elseif id == UInt16(0x3)
                conn.peer_max_concurrent_streams = _h2_settings_limit(value)
            elseif id == UInt16(0x4)
                value > UInt32(0x7fff_ffff) && throw(ProtocolError("HTTP/2 SETTINGS_INITIAL_WINDOW_SIZE too large"))
                new_window = Int64(value)
                delta = new_window - conn.initial_stream_send_window
                conn.initial_stream_send_window = new_window
                for stream_id in keys(conn.stream_send_window)
                    window = conn.stream_send_window[stream_id] + delta
                    # RFC 9113 §6.9.2: a connection error of type FLOW_CONTROL_ERROR.
                    window > _H2_FLOW_CONTROL_MAX_WINDOW && throw(ProtocolError("HTTP/2 SETTINGS_INITIAL_WINDOW_SIZE change overflowed a stream flow-control window"))
                    conn.stream_send_window[stream_id] = window
                end
            elseif id == UInt16(0x5)
                value < UInt32(16_384) && throw(ProtocolError("HTTP/2 SETTINGS_MAX_FRAME_SIZE too small"))
                value > UInt32(16_777_215) && throw(ProtocolError("HTTP/2 SETTINGS_MAX_FRAME_SIZE too large"))
                conn.peer_max_send_frame_size = Int(value)
            elseif id == UInt16(0x6)
                conn.peer_max_header_list_size = _h2_settings_limit(value)
            end
        end
        notify(conn.window_condition; all=true)
        notify(conn.stream_condition; all=true)
    finally
        unlock(conn.state_lock)
    end
    if header_table_size !== nothing
        size = min(header_table_size::Int, _MAX_ENCODER_DYNAMIC_TABLE_SIZE)
        lock(conn.write_lock)
        try
            set_max_dynamic_table_size_limit!(conn.encoder, size)
            set_max_dynamic_table_size!(conn.encoder, size)
        finally
            unlock(conn.write_lock)
        end
    end
    return nothing
end

function _set_stream_error!(state::H2StreamState, err::Exception)
    lock(state.lock)
    try
        state.stream_error === nothing && (state.stream_error = err)
        state.stream_done = true
        notify(state.condition)
    finally
        unlock(state.lock)
    end
    return nothing
end

@inline function _stream_failed(state::H2StreamState)::Bool
    return state.conn_errored || state.stream_error !== nothing
end

@inline function _stream_conn_error(conn::H2Connection)::ProtocolError
    err = conn.conn_error
    return err === nothing ? ProtocolError("HTTP/2 connection failed") : (err::ProtocolError)
end

"""
    _close_h2_if_streams_done!(conn; on_streams_done=Returns(nothing)) -> Bool

Close `conn` if every registered stream is done, and return whether it is closed
now. The read loop calls it when it can read no more frames: responses that are
already complete stay readable, so only a connection with an unfinished stream
needs `_fail_h2_connection!`.

One `state_lock` hold covers the check and the close, and
`_try_register_stream_locked!` checks `closed` under the same lock, so a stream
is either registered before the check (and counted by it) or refused. A stream
that registered between the two would wait forever for frames nobody reads.

`on_streams_done` runs under the lock once the streams are found done, before
the connection is marked closed; tests use it to act at that point.
"""
function _close_h2_if_streams_done!(conn::H2Connection; on_streams_done::F=Returns(nothing))::Bool where {F}
    lock(conn.state_lock)
    try
        (@atomic :acquire conn.closed) && return true
        for state in values(conn.streams)
            state.stream_done || return false
        end
        on_streams_done()
        @atomic :release conn.closed = true
        # Wake waits for a stream slot or flow-control credit; they recheck `closed`.
        notify(conn.window_condition; all=true)
        notify(conn.stream_condition; all=true)
    finally
        unlock(conn.state_lock)
    end
    _close_h2_transports!(conn)
    return true
end

@inline function _throw_stream_error(conn::H2Connection, state::H2StreamState)::Nothing
    err = state.stream_error
    if err !== nothing
        wrapped = _wrap_tls_transport_error(err::Exception)
        throw(wrapped)
    end
    if state.conn_errored
        wrapped = _wrap_tls_transport_error(_stream_conn_error(conn))
        throw(wrapped)
    end
    return nothing
end

function _set_stream_conn_errored!(state::H2StreamState)
    lock(state.lock)
    try
        state.conn_errored = true
        notify(state.condition)
    finally
        unlock(state.lock)
    end
    return nothing
end

function _stream_state(conn::H2Connection, stream_id::UInt32)::Union{Nothing,H2StreamState}
    lock(conn.state_lock)
    try
        return get(() -> nothing, conn.streams, stream_id)
    finally
        unlock(conn.state_lock)
    end
end

function _h2_conn_available(conn::H2Connection)::Bool
    lock(conn.state_lock)
    try
        (@atomic :acquire conn.closed) && return false
        conn.conn_error === nothing || return false
        conn.accepting_new_streams || return false
        conn.next_stream_id <= conn.peer_goaway_last_stream_id || return false
        # Count callers currently between `_acquire_h2_conn!` and
        # `_register_stream!` so two acquirers can't both lay claim to the
        # last available slot on a peer-capped connection.
        in_flight = length(conn.streams) + conn.pending_stream_count
        return in_flight < conn.peer_max_concurrent_streams
    finally
        unlock(conn.state_lock)
    end
end

"""
    _try_claim_h2_pending_slot!(conn) -> Bool

If `conn` has an available slot, atomically reserve it by bumping
`pending_stream_count`. Returns `true` on success, `false` when the slot was
just taken by another acquirer or the connection is no longer usable.

The reservation must be released by exactly one of:
* `_release_h2_pending_slot!(conn)` if the request never reaches
  `_register_stream!` (e.g. an early failure), or
* `_register_stream!` itself, which converts the reservation into an entry in
  `streams`.
"""
function _try_claim_h2_pending_slot!(conn::H2Connection)::Bool
    lock(conn.state_lock)
    try
        (@atomic :acquire conn.closed) && return false
        conn.conn_error === nothing || return false
        conn.accepting_new_streams || return false
        conn.next_stream_id <= conn.peer_goaway_last_stream_id || return false
        in_flight = length(conn.streams) + conn.pending_stream_count
        in_flight < conn.peer_max_concurrent_streams || return false
        conn.pending_stream_count += 1
        return true
    finally
        unlock(conn.state_lock)
    end
end

"""
    _release_h2_pending_slot!(conn)

Drop a reservation made by `_try_claim_h2_pending_slot!` without performing a
`_register_stream!`. Used to back out cleanly when the caller decides not to
proceed (e.g. before opening a new connection on a different host).
"""
function _release_h2_pending_slot!(conn::H2Connection)
    lock(conn.state_lock)
    try
        conn.pending_stream_count -= 1
        _h2_stamp_idle_locked!(conn)
        notify(conn.stream_condition; all=true)
    finally
        unlock(conn.state_lock)
    end
    _close_h2_if_drained!(conn)
    return nothing
end

# Record the moment the connection becomes fully idle (no registered streams,
# no pending reservations). Callers must hold `state_lock`. Stamping only on
# the transition into the idle state keeps `idle_since_ns` monotone with real
# inactivity: a connection that keeps serving traffic is never considered idle,
# and one that goes quiet ages from the moment its last stream finished.
@inline function _h2_stamp_idle_locked!(conn::H2Connection)
    if isempty(conn.streams) && conn.pending_stream_count <= 0
        conn.idle_since_ns = Int64(time_ns())
        conn.idle_since_wall_ns = _wall_time_ns()
    end
    return nothing
end

"""
    _h2_conn_idle_expired(conn, idle_timeout_ns, now_ns, now_wall_ns) -> Bool

`true` when `conn` has no registered streams or pending reservations and has
been idle longer than `idle_timeout_ns` (`0` disables the check). Pooled HTTP/2
connections idle past the network's silent-drop window (NAT/load-balancer idle
timeouts are commonly a few minutes) must not be handed out again: the peer is
gone but no RST/FIN ever arrives, so the next request stalls until the kernel
retransmission limit (#1331).
"""
function _h2_conn_idle_expired(conn::H2Connection, idle_timeout_ns::Int64, now_ns::Int64, now_wall_ns::Int64)::Bool
    idle_timeout_ns > 0 || return false
    lock(conn.state_lock)
    try
        isempty(conn.streams) || return false
        conn.pending_stream_count > 0 && return false
        return _idle_age_ns(conn.idle_since_ns, conn.idle_since_wall_ns, now_ns, now_wall_ns) > idle_timeout_ns
    finally
        unlock(conn.state_lock)
    end
end

# `true` when the connection carries no registered streams and no pending
# reservations right now (regardless of how long it has been that way).
function _h2_conn_fully_idle(conn::H2Connection)::Bool
    lock(conn.state_lock)
    try
        return isempty(conn.streams) && conn.pending_stream_count <= 0
    finally
        unlock(conn.state_lock)
    end
end

function _h2_conn_reusable(conn::H2Connection)::Bool
    lock(conn.state_lock)
    try
        (@atomic :acquire conn.closed) && return false
        conn.conn_error === nothing || return false
        return conn.accepting_new_streams && conn.next_stream_id <= conn.peer_goaway_last_stream_id
    finally
        unlock(conn.state_lock)
    end
end

"""
    _wait_for_stream_slot!(conn, request)

Block until the connection has room for another concurrent client-initiated
stream, the connection fails, or `request` is canceled or reaches its
deadline. Does not hold `write_lock`, so the read loop and other writers can
keep making progress.
"""
function _wait_for_stream_slot!(conn::H2Connection, request::Request)
    ctx = get_request_context(request)
    deadline_ns = _request_deadline_ns(request)
    wake = () -> lock(() -> notify(conn.stream_condition; all=true), conn.state_lock)
    waiting = false
    lock(conn.state_lock)
    try
        while true
            canceled(ctx) && throw(_canceled_error(ctx))
            (@atomic :acquire conn.closed) && throw(ProtocolError("HTTP/2 connection is closed"))
            conn.conn_error === nothing || throw(conn.conn_error::ProtocolError)
            if !conn.accepting_new_streams || conn.next_stream_id > conn.peer_goaway_last_stream_id
                throw(H2GoAwayError("HTTP/2 connection is draining after GOAWAY", conn.peer_goaway_last_stream_id))
            end
            length(conn.streams) < conn.peer_max_concurrent_streams && return nothing
            if !waiting
                # `cancel!` wakes the wait; runs `wake` now if already canceled.
                waiting = true
                _on_cancel!(ctx, wake)
                continue
            end
            deadline_ns != 0 && Int64(time_ns()) >= deadline_ns && throw(IOPoll.DeadlineExceededError())
            _wait_until!(conn.deadline_watch, conn.stream_condition, deadline_ns)
        end
    finally
        unlock(conn.state_lock)
        waiting && _remove_cancel_callback!(ctx, wake)
    end
end

"""
    _try_register_stream_locked!(conn, claimed=false) -> Union{Nothing,H2StreamState}

Allocate a stream id and bookkeeping entry without blocking. Returns
`nothing` if the connection is at `peer_max_concurrent_streams` so the caller
can release `write_lock` and wait for a slot to free up before retrying.
`claimed` says whether the caller holds a reservation from
`_try_claim_h2_pending_slot!`, which the new stream then replaces.
"""
function _try_register_stream_locked!(conn::H2Connection, claimed::Bool=false)::Union{Nothing,H2StreamState}
    lock(conn.state_lock)
    try
        (@atomic :acquire conn.closed) && throw(ProtocolError("HTTP/2 connection is closed"))
        conn.conn_error === nothing || throw(conn.conn_error::ProtocolError)
        if !conn.accepting_new_streams || conn.next_stream_id > conn.peer_goaway_last_stream_id
            throw(H2GoAwayError("HTTP/2 connection is draining after GOAWAY", conn.peer_goaway_last_stream_id))
        end
        length(conn.streams) < conn.peer_max_concurrent_streams || return nothing
        stream_id = conn.next_stream_id
        conn.next_stream_id += UInt32(2)
        state = H2StreamState(stream_id, conn.recv_window_size)
        conn.streams[stream_id] = state
        conn.stream_send_window[stream_id] = conn.initial_stream_send_window
        claimed && (conn.pending_stream_count -= 1)
        return state
    finally
        unlock(conn.state_lock)
    end
end

"""
    _register_stream_and_send_headers!(conn, request, headers; pending_slot_claimed=false, pooled=false) -> H2StreamState

Allocate a fresh client stream id and emit the initial HEADERS (+ optional
END_STREAM) frames for it as a single atomic step on the wire.

Holding `write_lock` for the register-then-write window guarantees HTTP/2
stream identifiers reach the peer in strictly increasing order, even when
many tasks share the same connection. Without this, two concurrent requests
can pick IDs A < B (under `state_lock`), then race on `write_lock` and write
B's HEADERS first; per RFC 7540 §5.1.1 the peer then closes A as idle and
replies with GOAWAY when A's frames eventually appear.

Concurrency-stream limits are honored by waiting for a slot OUTSIDE
`write_lock` so the read loop can keep draining frames (and the body reader
can release its window updates). After acquiring `write_lock` we re-check the
slot; if a competing task burned it first, we drop `write_lock` and retry.

With `pooled`, a connection that takes no stream (closed, failed, or draining
after GOAWAY or `_retire_h2_if_unanswered!`) throws `_H2StreamNotOpenedError`
wrapping the reason, so the client pool can send the request elsewhere.
"""
function _register_stream_and_send_headers!(
    conn::H2Connection,
    request::Request,
    headers::Vector{HeaderField};
    pending_slot_claimed::Bool=false,
    pooled::Bool=false,
)::H2StreamState
    end_stream = request.body isa EmptyBody
    write_deadline_ns = _request_write_deadline_ns(request)
    # When the pool acquirer reserved a pending slot for us, we must release
    # it on any abnormal exit. Once `_try_register_stream_locked!` succeeds,
    # the reservation is converted into the real stream entry and we no
    # longer own it.
    pending_owned = pending_slot_claimed
    success = false
    opened = false
    try
        while true
            _wait_for_stream_slot!(conn, request)
            stream_state = nothing
            lock(conn.write_lock)
            try
                (@atomic :acquire conn.closed) && throw(ProtocolError("HTTP/2 connection is closed"))
                conn.conn_error === nothing || throw(conn.conn_error::ProtocolError)
                # A deadline that passed while the request waited for the lock
                # fails only the request: the write would fail before a byte
                # went out, and the HPACK encoder must not move for a block that
                # is never sent, or the connection would have to fail.
                _h2_write_deadline_passed(write_deadline_ns) && throw(IOPoll.DeadlineExceededError())
                stream_state = _try_register_stream_locked!(conn, pending_owned)
                if stream_state !== nothing
                    pending_owned = false
                    opened = true
                    try
                        header_block = encode_header_block(conn.encoder, headers)
                        _write_h2_header_block_locked!(
                            conn,
                            stream_state.stream_id,
                            header_block,
                            end_stream,
                            write_deadline_ns,
                        )
                    catch err
                        _unregister_stream!(conn, stream_state.stream_id)
                        _fail_h2_connection!(conn, ProtocolError("HTTP/2 write failed", err::Exception))
                        rethrow()
                    end
                end
            finally
                unlock(conn.write_lock)
            end
            if stream_state !== nothing
                success = true
                return stream_state::H2StreamState
            end
            # Slot was burned by another task between `_wait_for_stream_slot!`
            # and our write_lock acquisition; wait for one to free and retry.
        end
    catch err
        # Before a stream exists, only the connection's refusals throw these;
        # a deadline or cancellation ends the request.
        if pooled && !opened && (err isa ProtocolError || err isa H2GoAwayError)
            throw(_H2StreamNotOpenedError(err::Exception))
        end
        rethrow()
    finally
        if !success && pending_owned
            _release_h2_pending_slot!(conn)
        end
    end
end

function _unregister_stream!(conn::H2Connection, stream_id::UInt32)
    lock(conn.state_lock)
    try
        pop!(conn.streams, stream_id, nothing)
        pop!(conn.stream_send_window, stream_id, nothing)
        delete!(conn.send_closed_streams, stream_id)
        _h2_stamp_idle_locked!(conn)
        notify(conn.stream_condition; all=true)
    finally
        unlock(conn.state_lock)
    end
    _close_h2_if_drained!(conn)
    return nothing
end

# A connection that takes no new streams (after GOAWAY, or retired by
# `_retire_h2_if_unanswered!`) closes once the streams it still carries are
# done, as Go's transport does. This does not wait for the read loop, so
# callers may hold a stream lock.
function _close_h2_if_drained!(conn::H2Connection)
    lock(conn.state_lock)
    try
        conn.accepting_new_streams && return nothing
        (isempty(conn.streams) && conn.pending_stream_count == 0) || return nothing
        (@atomic :acquire conn.closed) && return nothing
        @atomic :release conn.closed = true
    finally
        unlock(conn.state_lock)
    end
    _close_h2_transports!(conn)
    return nothing
end

function _close_h2_transports!(conn::H2Connection)
    # Every close path marks the connection closed first, so the waits this
    # wakes end there.
    _close_deadline_watch!(conn.deadline_watch)
    if conn.secure
        if conn.tls !== nothing
            @try_ignore TLS.close(conn.tls::TLS.Conn)
        end
    end
    @try_ignore TCP.close(conn.tcp)
    return nothing
end

function _fail_h2_connection!(conn::H2Connection, err::ProtocolError)
    stream_states = H2StreamState[]
    lock(conn.state_lock)
    try
        conn.conn_error === nothing && (conn.conn_error = err)
        @atomic :release conn.closed = true
        notify(conn.window_condition; all=true)
        notify(conn.stream_condition; all=true)
        append!(stream_states, values(conn.streams))
    finally
        unlock(conn.state_lock)
    end
    for state in stream_states
        _set_stream_conn_errored!(state)
    end
    _close_h2_transports!(conn)
    return nothing
end

function _read_settings_until_ready!(conn::H2Connection)
    frame = read_frame!(conn.reader)
    frame isa SettingsFrame || throw(ProtocolError("HTTP/2 peer must send SETTINGS before other frames"))
    settings = frame::SettingsFrame
    settings.ack && throw(ProtocolError("initial HTTP/2 SETTINGS frame must not be ACK"))
    _apply_peer_settings!(conn, settings.settings)
    _write_frame_h2_threadsafe!(conn, SettingsFrame(true, Pair{UInt16,UInt32}[]))
    return nothing
end

function _handle_stream_header_fragment!(
    conn::H2Connection,
    state::H2StreamState,
    fragment::Vector{UInt8},
    end_headers::Bool,
    end_stream::Bool,
)
    lock(state.lock)
    try
        remaining = conn.max_header_block_bytes - length(state.header_block)
        remaining >= 0 && length(fragment) <= remaining || throw(ProtocolError("HTTP/2 response header block exceeded maximum size"))
        append!(state.header_block, fragment)
        # END_STREAM is carried by the HEADERS frame that opens a block, while
        # the block may complete on a later CONTINUATION frame (whose caller
        # passes `end_stream=false`). Remember it until END_HEADERS so the
        # stream is only marked done together with the decoded block; marking
        # it earlier let a waiter observe `stream_done` without a decoded head
        # or reject trailers spanning CONTINUATION frames.
        end_stream && (state.header_block_end_stream = true)
        end_headers || return nothing
        block_end_stream = state.header_block_end_stream
        state.header_block_end_stream = false
        decoded = decode_header_block(conn.decoder, state.header_block)
        empty!(state.header_block)
        if !state.headers_complete
            status = _h2_header_block_status(decoded)
            if status !== nothing && 100 <= status < 200
                # An informational (1xx) header block is not the response
                # (RFC 9113 §8.1): validate it, discard it, and keep waiting
                # for the final (>= 200) block (#1360).
                _check_h2_informational_response(decoded, block_end_stream)
            else
                state.decoded_headers = decoded
                state.headers_complete = true
            end
        else
            block_end_stream || throw(ProtocolError("HTTP/2 response trailers must end the stream"))
            # One pass in wire order: a peer picks how many trailer fields
            # arrive, so no per-name rescans.
            append!(state.pending_trailers, _decode_h2_trailer_headers(decoded))
            # If the response head was already constructed, the caller is
            # holding a reference to `state.response_trailers`. Publish the
            # decoded trailers into it immediately so callers that don't
            # drain the body still observe trailers on `response.trailers`.
            _publish_h2_response_trailers!(state)
        end
        if block_end_stream
            state.stream_done = true
        end
        notify(state.condition)
    finally
        unlock(state.lock)
    end
    return nothing
end

function _handle_stream_data!(conn::H2Connection, state::H2StreamState, frame::DataFrame)
    refund = 0
    overrun = false
    lock(state.lock)
    try
        if _stream_failed(state) || state.stream_done
            # Nobody will read this body any more (closed unread, reset, or
            # already ended), but the bytes still consumed the connection-level
            # receive window. Hand them back or the window leaks for good.
            state.conn_errored || (refund = length(frame.data))
        else
            # DATA may only follow the final response head (RFC 9113 §8.1). A DATA
            # frame arriving before it, including between an informational (1xx)
            # header block and the final head, is malformed rather than body bytes.
            state.headers_complete || throw(ProtocolError("HTTP/2 DATA frame received before the response headers"))
            # The whole payload, padding included, counts against the window
            # (RFC 9113 §6.9.1). Padding of earlier frames went back on arrival
            # and read bytes as they were read, so the window left is the
            # advertised one minus the unread bytes.
            if _stream_available_bytes(state) + length(frame.data) + frame.padding > state.recv_window_size
                overrun = true
                refund = _take_unread_h2_body_bytes!(state) + length(frame.data)
                state.stream_error === nothing && (state.stream_error = ProtocolError("HTTP/2 DATA exceeded the stream flow-control window"))
                state.stream_done = true
            else
                append!(state.body, frame.data)
                frame.end_stream && (state.stream_done = true)
            end
            notify(state.condition)
        end
    finally
        unlock(state.lock)
    end
    overrun && @try_ignore _write_frame_h2_threadsafe!(conn, RSTStreamFrame(frame.stream_id, UInt32(0x3)))  # FLOW_CONTROL_ERROR
    _send_window_updates!(conn, frame.stream_id, refund; stream_level=false)
    return nothing
end

"""
    _take_unread_h2_body_bytes!(state) -> Int

Drop whatever response-body bytes are still buffered in `state` and return how
many there were. Used when a body is abandoned so the caller can return the
connection-level flow-control credit for bytes that will never be read.
Callers must hold `state.lock`.
"""
function _take_unread_h2_body_bytes!(state::H2StreamState)::Int
    unread = _stream_available_bytes(state)
    state.body_read_index = length(state.body) + 1
    _compact_stream_body_buffer!(state)
    return unread
end

"""
    _discard_h2_stream!(conn, state, pooled=false)

Unregister a stream whose response never reached a reader (the request failed
before an `H2Body` existed) and return the connection-level window credit for
any response DATA already buffered on it. A stream the peer has not finished
is reset with CANCEL, which ends only this request. For a `pooled` connection
that sent nothing back since the stream opened, the pool also stops using it.
"""
function _discard_h2_stream!(conn::H2Connection, state::H2StreamState, pooled::Bool=false)
    unread = 0
    reset = false
    lock(state.lock)
    try
        if !state.stream_done
            state.stream_done = true
            reset = !state.conn_errored
            notify(state.condition)
        end
        state.conn_errored || (unread = _take_unread_h2_body_bytes!(state))
    finally
        unlock(state.lock)
    end
    if reset
        @try_ignore _write_frame_h2_threadsafe!(conn, RSTStreamFrame(state.stream_id, UInt32(0x8)))
        pooled && _retire_h2_if_unanswered!(conn, state.stream_id)
    end
    @try_ignore _send_window_updates!(conn, state.stream_id, unread; stream_level=false)
    _unregister_stream!(conn, state.stream_id)
    return nothing
end

# A request given up before any frame arrived after it was sent may be on a dead
# connection, as Go's transport also assumes. The pool then sends new requests
# elsewhere, and this connection closes once its other streams are done.
function _retire_h2_if_unanswered!(conn::H2Connection, stream_id::UInt32)
    lock(conn.state_lock)
    try
        conn.read_before_stream_id > stream_id && return nothing
        conn.accepting_new_streams = false
        notify(conn.stream_condition; all=true)
    finally
        unlock(conn.state_lock)
    end
    return nothing
end

"""
    _h2_stream_was_opened(conn, stream_id) -> Bool

Whether `stream_id` is a client-initiated stream this connection has already
allocated, i.e. a stream we may have abandoned rather than one the peer made up.
"""
function _h2_stream_was_opened(conn::H2Connection, stream_id::UInt32)::Bool
    isodd(stream_id) || return false
    lock(conn.state_lock)
    try
        return stream_id < conn.next_stream_id
    finally
        unlock(conn.state_lock)
    end
end

# Return `nbytes` of receive-window credit to the peer. The connection-level
# update is always sent; the stream-level one only while the stream is still
# alive (`stream_level=true`), since credit for a closed stream is meaningless.
function _send_window_updates!(conn::H2Connection, stream_id::UInt32, nbytes::Int; stream_level::Bool=true)
    nbytes <= 0 && return nothing
    increment = UInt32(nbytes)
    try
        lock(conn.write_lock)
        try
            bytes = _window_update_frames!(conn.window_update_buf, stream_id, increment, stream_level)
            _set_h2_write_deadline!(conn, Int64(0))
            _write_all_h2!(conn, bytes)
        finally
            unlock(conn.write_lock)
        end
    catch err
        if err isa EOFError || err isa IOPoll.NetClosingError || err isa SystemError || err isa TLS.TLSError
            return nothing
        end
        rethrow(err)
    end
    return nothing
end

"""
    _consume_orphan_header_fragment!(conn, stream_id, fragment, end_headers)

Buffer and (on END_HEADERS) HPACK-decode a header block that belongs to an
unknown or already-closed stream, discarding the decoded result.

HPACK's dynamic table is connection-scoped and mutated as a side effect of
decoding each header block (RFC 7541 2.3.2, 4). A header block that is silently
dropped instead of decoded leaves the client's dynamic table permanently out of
step with the server's encoder, so every later indexed reference on *any*
stream of the connection resolves against a stale table. We therefore must still
feed these bytes through `conn.decoder`. Because HPACK instructions may straddle
fragment boundaries, the block is accumulated across HEADERS/CONTINUATION frames
and decoded once when END_HEADERS arrives, exactly as for live streams.
"""
function _consume_orphan_header_fragment!(
    conn::H2Connection,
    stream_id::UInt32,
    fragment::Vector{UInt8},
    end_headers::Bool,
)
    remaining = conn.max_header_block_bytes - length(conn.orphan_header_block)
    if remaining < 0 || length(fragment) > remaining
        # The peer cannot be allowed to grow this scratch buffer without bound.
        # An oversized block on an unknown stream is a connection-level fault.
        empty!(conn.orphan_header_block)
        conn.continuation_stream = UInt32(0)
        throw(ProtocolError("HTTP/2 response header block exceeded maximum size"))
    end
    append!(conn.orphan_header_block, fragment)
    if end_headers
        # Decode for the dynamic-table side effect only, then discard the result.
        try
            decode_header_block(conn.decoder, conn.orphan_header_block)
        finally
            empty!(conn.orphan_header_block)
            conn.continuation_stream = UInt32(0)
        end
    else
        conn.continuation_stream = stream_id
    end
    return nothing
end

# The peer cannot be allowed to keep a header block open without bound, even
# with empty fragments: each frame costs its 9-byte header plus its fragment.
function _charge_h2_header_block_frame!(conn::H2Connection, fragment::Vector{UInt8})::Nothing
    conn.header_block_bytes += 9 + length(fragment)
    conn.header_block_bytes > conn.max_header_block_bytes &&
        throw(ProtocolError("HTTP/2 response header block exceeded maximum size"))
    return nothing
end

function _process_incoming_frame!(conn::H2Connection, frame::AbstractFrame)
    # Frame-local validation already happened in `read_frame!`; this function is
    # responsible for connection- and stream-level state transitions.
    #
    # CONTINUATION sequencing (RFC 7540 6.10): a HEADERS/CONTINUATION frame that
    # does not set END_HEADERS must be followed only by a CONTINUATION frame for
    # the same stream. Any other frame in that window is a connection error. This
    # mirrors the enforcement already performed in the server read loop.
    if conn.continuation_stream != UInt32(0)
        if !(frame isa ContinuationFrame && (frame::ContinuationFrame).stream_id == conn.continuation_stream)
            throw(ProtocolError("expected CONTINUATION for stream $(conn.continuation_stream)"))
        end
    elseif frame isa ContinuationFrame
        throw(ProtocolError("unexpected CONTINUATION frame"))
    end
    if frame isa SettingsFrame
        settings = frame::SettingsFrame
        if !settings.ack
            _apply_peer_settings!(conn, settings.settings)
            _write_frame_h2_threadsafe!(conn, SettingsFrame(true, Pair{UInt16,UInt32}[]))
        end
        return nothing
    elseif frame isa PingFrame
        ping = frame::PingFrame
        ping.ack || _write_frame_h2_threadsafe!(conn, PingFrame(true, ping.opaque_data))
        return nothing
    elseif frame isa GoAwayFrame
        goaway = frame::GoAwayFrame
        # Whatever the error code, streams above `last_stream_id` were not
        # processed and can be retried, and the peer may still answer the
        # others before it closes the connection (RFC 9113 §6.8).
        to_fail = Pair{UInt32,H2StreamState}[]
        lock(conn.state_lock)
        try
            conn.accepting_new_streams = false
            conn.peer_goaway_last_stream_id = min(conn.peer_goaway_last_stream_id, goaway.last_stream_id)
            for (stream_id, state) in conn.streams
                if stream_id > conn.peer_goaway_last_stream_id
                    push!(to_fail, stream_id => state)
                end
            end
            for failed in to_fail
                pop!(conn.streams, failed.first, nothing)
                pop!(conn.stream_send_window, failed.first, nothing)
            end
            notify(conn.stream_condition; all=true)
            notify(conn.window_condition; all=true)
        finally
            unlock(conn.state_lock)
        end
        reason = goaway.error_code == UInt32(0) ? "" : " ($(_h2_error_code_name(goaway.error_code)))"
        for failed in to_fail
            _set_stream_error!(failed.second, H2GoAwayError("HTTP/2 stream rejected by GOAWAY$reason", goaway.last_stream_id))
        end
        _close_h2_if_drained!(conn)
        return nothing
    elseif frame isa RSTStreamFrame
        rst = frame::RSTStreamFrame
        state = _stream_state(conn, rst.stream_id)
        state === nothing && return nothing
        # RFC 9113 §8.1: a server MAY send RST_STREAM with NO_ERROR after a
        # complete response to ask the client to abort the request body;
        # clients must not discard the response. A reset with another code can
        # also race with the final response frame. Once END_STREAM completed
        # the response normally, keep it regardless of the later reset code.
        benign = false
        lock((state::H2StreamState).lock)
        try
            benign = (state::H2StreamState).stream_done && !_stream_failed(state::H2StreamState)
        finally
            unlock((state::H2StreamState).lock)
        end
        benign || _set_stream_error!(state::H2StreamState, H2StreamResetError(rst.error_code))
        # Either way the peer will grant no more send window: wake any body
        # writer parked on flow control so it stops uploading.
        _mark_h2_send_closed!(conn, rst.stream_id)
        return nothing
    elseif frame isa WindowUpdateFrame
        update = frame::WindowUpdateFrame
        increment = Int64(update.window_size_increment)
        stream_overflow = false
        lock(conn.state_lock)
        try
            # RFC 9113 §6.9.1: a window above 2^31-1 is a FLOW_CONTROL_ERROR, for
            # the connection or for the one stream.
            if update.stream_id == UInt32(0)
                conn.conn_send_window + increment > _H2_FLOW_CONTROL_MAX_WINDOW &&
                    throw(ProtocolError("HTTP/2 WINDOW_UPDATE overflowed the connection flow-control window"))
                conn.conn_send_window += increment
            elseif haskey(conn.stream_send_window, update.stream_id)
                window = conn.stream_send_window[update.stream_id] + increment
                if window > _H2_FLOW_CONTROL_MAX_WINDOW
                    stream_overflow = true
                else
                    conn.stream_send_window[update.stream_id] = window
                end
            end
            notify(conn.window_condition; all=true)
        finally
            unlock(conn.state_lock)
        end
        if stream_overflow
            state = _stream_state(conn, update.stream_id)
            state === nothing || _set_stream_error!(state::H2StreamState, ProtocolError("HTTP/2 WINDOW_UPDATE overflowed the stream flow-control window"))
            @try_ignore _write_frame_h2_threadsafe!(conn, RSTStreamFrame(update.stream_id, UInt32(0x3)))  # FLOW_CONTROL_ERROR
            _mark_h2_send_closed!(conn, update.stream_id)
        end
        return nothing
    elseif frame isa HeadersFrame
        headers = frame::HeadersFrame
        # A HEADERS frame opens a header block.
        conn.header_block_bytes = 0
        _charge_h2_header_block_frame!(conn, headers.header_block_fragment)
        state = _stream_state(conn, headers.stream_id)
        if state === nothing
            # Unknown or already-closed stream (e.g. trailers racing
            # `_unregister_stream!`, or a malicious server). The header block is
            # not delivered to any application stream, but it MUST still pass
            # through the HPACK decoder to keep the connection's dynamic table
            # synchronized (RFC 7541 4); otherwise all later streams desync.
            _consume_orphan_header_fragment!(conn, headers.stream_id, headers.header_block_fragment, headers.end_headers)
            return nothing
        end
        # A response bearing END_STREAM means the peer is done with the stream
        # and will grant no more send window; wake any body writer parked on
        # flow control so the roundtrip can return this early response.
        headers.end_stream && _mark_h2_send_closed!(conn, headers.stream_id)
        _handle_stream_header_fragment!(conn, state::H2StreamState, headers.header_block_fragment, headers.end_headers, headers.end_stream)
        # Track an open header block so a missing END_HEADERS forces CONTINUATION
        # (RFC 7540 6.10) and the trailing frames still reach this stream even if
        # the application thread unregisters it before the block completes.
        if headers.end_headers
            conn.continuation_stream = UInt32(0)
            conn.open_header_stream = nothing
        else
            conn.continuation_stream = headers.stream_id
            conn.open_header_stream = state::H2StreamState
        end
        return nothing
    elseif frame isa PushPromiseFrame
        throw(ProtocolError("HTTP/2 server push is unsupported"))
    elseif frame isa ContinuationFrame
        cont = frame::ContinuationFrame
        _charge_h2_header_block_frame!(conn, cont.header_block_fragment)
        open_state = conn.open_header_stream
        if open_state !== nothing
            # Continuation of a header block that began on a live stream. Route
            # it to the captured state even if the stream was unregistered
            # mid-block so the block is decoded as a single unit.
            _handle_stream_header_fragment!(conn, open_state::H2StreamState, cont.header_block_fragment, cont.end_headers, false)
            if cont.end_headers
                conn.continuation_stream = UInt32(0)
                conn.open_header_stream = nothing
            else
                conn.continuation_stream = cont.stream_id
            end
            return nothing
        end
        # Otherwise this continues a header block for an unknown/closed stream:
        # decode for the HPACK side effect and discard, just like HEADERS above.
        _consume_orphan_header_fragment!(conn, cont.stream_id, cont.header_block_fragment, cont.end_headers)
        return nothing
    elseif frame isa DataFrame
        data = frame::DataFrame
        state = _stream_state(conn, data.stream_id)
        if state === nothing
            # DATA for a stream we already abandoned (typically closed unread
            # and reset, with the peer's DATA still in flight). Nobody consumes
            # it, but it did count against the connection-level window.
            if _h2_stream_was_opened(conn, data.stream_id)
                _send_window_updates!(conn, data.stream_id, length(data.data) + data.padding; stream_level=false)
            end
            return nothing
        end
        # Padding is flow-controlled but never reaches the body reader, so it
        # has to be returned here rather than on read.
        _send_window_updates!(conn, data.stream_id, data.padding; stream_level=!data.end_stream)
        # Mark before `_handle_stream_data!`, which can block while the
        # buffered body is drained.
        data.end_stream && _mark_h2_send_closed!(conn, data.stream_id)
        _handle_stream_data!(conn, state::H2StreamState, data)
        return nothing
    end
    return nothing
end

function _note_h2_frame_read!(conn::H2Connection)
    lock(conn.state_lock)
    try
        conn.read_before_stream_id = conn.next_stream_id
    finally
        unlock(conn.state_lock)
    end
    return nothing
end

function _run_h2_read_loop!(conn::H2Connection)
    try
        while true
            (@atomic :acquire conn.closed) && return nothing
            frame = read_frame!(conn.reader, conn.frame_buf)
            _note_h2_frame_read!(conn)
            _process_incoming_frame!(conn, frame)
        end
    catch err
        _close_h2_if_streams_done!(conn) && return nothing
        _fail_h2_connection!(conn, ProtocolError("HTTP/2 read loop failed", err::Exception))
        return nothing
    finally
        lock(conn.state_lock)
        try
            conn.read_task = nothing
            notify(conn.read_loop_condition; all=true)
        finally
            unlock(conn.state_lock)
        end
    end
end

function _start_h2_read_loop!(conn::H2Connection)
    lock(conn.state_lock)
    try
        conn.read_task !== nothing && return nothing
        # Keep the reader reachable in a trimmed client. It owns all response
        # frames once the synchronous SETTINGS exchange finishes.
        conn.read_task = TCP._spawn_on_pool(:default) do
            _run_h2_read_loop!(conn)
        end
    finally
        unlock(conn.state_lock)
    end
    return nothing
end

function _wait_h2_read_loop_exit!(conn::H2Connection, read_task::Task)
    lock(conn.state_lock)
    try
        while conn.read_task !== nothing && (conn.read_task::Task) === read_task
            wait(conn.read_loop_condition)
        end
    finally
        unlock(conn.state_lock)
    end
    return nothing
end

function _verify_h2_alpn!(conn::H2Connection)
    conn.secure || return nothing
    tls_conn = conn.tls
    tls_conn === nothing && throw(ProtocolError("HTTP/2 connection missing TLS stream"))
    state = TLS.connection_state(tls_conn::TLS.Conn)
    proto = state.alpn_protocol
    if proto != "h2"
        got = proto === nothing ? "<none>" : proto::String
        throw(H2NegotiationError("http2: unexpected ALPN protocol $got; want h2"))
    end
    return nothing
end

function _make_tls_config_for_h2(
    config::Union{Nothing,TLS.Config},
    address::String,
    server_name::Union{Nothing,String}=nothing,
    handshake_timeout_ns::Int64=Int64(0),
    allow_h1_alpn::Bool=false,
)::TLS.Config
    host, _ = HostResolvers.split_host_port(address)
    effective_server_name = server_name === nothing ? host : server_name
    default_protocols = allow_h1_alpn ? ["h2", "http/1.1"] : ["h2"]
    if config === nothing
        return TLS.Config(
            effective_server_name,
            true,
            true,
            TLS.ClientAuthMode.NoClientCert,
            nothing,
            nothing,
            nothing,
            nothing,
            default_protocols,
            UInt16[],
            handshake_timeout_ns,
            TLS.TLS1_2_VERSION,
            nothing,
            false,
            64,
        )
    end
    # If the user supplied an explicit ALPN list, honor it verbatim. Forcing
    # "h2" into a user-restricted list would let the connection negotiate h2
    # against an h1+h2 server even when the caller asked us to pin h1 only.
    # An empty list uses the caller's h2-attempt default: high-level :auto also
    # offers h1 so TLS can complete and fall back when the peer declines h2.
    protocols = isempty(config.alpn_protocols) ? default_protocols : copy(config.alpn_protocols)
    effective_handshake_timeout_ns = _min_nonzero_ns(config.handshake_timeout_ns, handshake_timeout_ns)
    # A server name set on the transport's TLS config is verified on every
    # connection, as for HTTP/1 (`_effective_tls_config`).
    if config.server_name !== nothing
        effective_server_name = config.server_name::String
    end
    return _copy_tls_config_for_request(
        config,
        effective_server_name,
        protocols,
        copy(config.curve_preferences),
        effective_handshake_timeout_ns,
    )
end

"""
    _connect_h2_from_tcp!(tcp, address, secure=false, tls_config=nothing, connect_deadline_ns=0,
                          http2_settings=HTTP2Settings(), request_deadline_ns=0) -> H2Connection

Open and initialize an HTTP/2 client connection on an existing TCP socket,
including client preface, SETTINGS exchange, optional TLS handshake, and ALPN
verification.

Returns a ready-to-use `H2Connection`. Throws `H2NegotiationError` for ALPN
failures, `ProtocolError` for invalid peer behavior during setup, and any TCP,
TLS, or I/O exceptions from the underlying transport. A TLS handshake cut off
by `connect_deadline_ns` throws `TLSHandshakeTimeoutError`, or
`DeadlineExceededError` when `request_deadline_ns` was the earlier deadline.
"""
function _connect_h2_from_tcp!(
    tcp::TCP.Conn,
    address::String,
    secure::Bool=false,
    tls_config::Union{Nothing,TLS.Config}=nothing,
    connect_deadline_ns::Int64=Int64(0),
    http2_settings::HTTP2Settings=HTTP2Settings(),
    request_deadline_ns::Int64=Int64(0),
)::H2Connection
    tls_conn = nothing
    try
        stream_reader = nothing
        connect_deadline_ns == 0 || TCP.set_deadline!(tcp, connect_deadline_ns)
        if secure
            try
                cfg = _make_tls_config_for_h2(tls_config, address)
                tls_conn = TLS.client(tcp, cfg)
                connect_deadline_ns == 0 || TLS.set_deadline!(tls_conn, connect_deadline_ns)
                TLS.handshake!(tls_conn)
            catch err
                # TLS.client can fail while it initializes client state, before
                # handshake! starts. Both operations are connection setup.
                handshake_timeout_ns = tls_config === nothing ? Int64(0) : (tls_config::TLS.Config).handshake_timeout_ns
                err isa TLS.TLSError && throw(_tls_setup_error(err::TLS.TLSError, handshake_timeout_ns, connect_deadline_ns, request_deadline_ns))
                rethrow()
            end
            stream_reader = _ConnReader(tls_conn::TLS.Conn)
        else
            stream_reader = _ConnReader(tcp)
        end
        state_lock = ReentrantLock()
        conn = H2Connection(
            address,
            secure,
            tcp,
            tls_conn,
            stream_reader,
            16_384,
            Encoder(),
            Decoder(
                max_string_length=_H2_DEFAULT_MAX_HEADER_LIST_SIZE,
                max_header_list_size=_H2_DEFAULT_MAX_HEADER_LIST_SIZE,
            ),
            UInt32(1),
            state_lock,
            ReentrantLock(),
            Dict{UInt32,H2StreamState}(),
            Threads.Condition(state_lock),
            nothing,
            Threads.Condition(state_lock),
            nothing,
            Threads.Condition(state_lock),
            Int64(65_535),
            Int64(65_535),
            Dict{UInt32,Int64}(),
            Set{UInt32}(),
            typemax(Int),
            0,
            typemax(UInt32),
            true,
            _H2_DEFAULT_MAX_HEADER_BLOCK_BYTES,
            http2_settings.initial_window_size,
            UInt32(0),
            nothing,
            UInt8[],
            0,
            0,
            Int64(time_ns()),
            _wall_time_ns(),
            UInt32(0),
            false,
            UInt8[],
            Vector{UInt8}(undef, 26),
            _DeadlineWatch(),
        )
        _verify_h2_alpn!(conn)
        _write_all_h2!(conn, _H2_PREFACE)
        # Push defaults to enabled (RFC 9113 §6.5.2), and this client fails the
        # connection on PUSH_PROMISE, so it turns push off.
        initial_settings = Pair{UInt16,UInt32}[_H2_SETTINGS_ENABLE_PUSH => UInt32(0)]
        if http2_settings.initial_window_size != _H2_DEFAULT_WINDOW_SIZE
            push!(initial_settings, _H2_SETTINGS_INITIAL_WINDOW_SIZE => UInt32(http2_settings.initial_window_size))
        end
        _write_frame_h2_threadsafe!(conn, SettingsFrame(false, initial_settings))
        if http2_settings.connection_window_size > _H2_DEFAULT_WINDOW_SIZE
            _write_frame_h2_threadsafe!(conn, WindowUpdateFrame(UInt32(0), UInt32(http2_settings.connection_window_size - _H2_DEFAULT_WINDOW_SIZE)))
        end
        _read_settings_until_ready!(conn)
        if tls_conn !== nothing
            TLS.set_deadline!(tls_conn::TLS.Conn, Int64(0))
        else
            TCP.set_deadline!(tcp, Int64(0))
        end
        _start_h2_read_loop!(conn)
        return conn
    catch
        if tls_conn !== nothing
            @try_ignore TLS.close(tls_conn::TLS.Conn)
        end
        @try_ignore TCP.close(tcp)
        rethrow()
    end
end

"""
    connect_h2!(tcp, address; secure=false, tls_config=nothing) -> H2Connection
    connect_h2!(address; secure=false, host_resolver=HostResolver(), tls_config=nothing) -> H2Connection

Establish an explicit HTTP/2 client connection.

This bypasses the higher-level `Client`/`Transport` pool and returns a reusable
`H2Connection` for applications that need direct session ownership.

HTTP/2 receive flow control is configurable with `http2_settings`, an
[`HTTP2Settings`](@ref) carrying the per-stream and connection-level receive
windows. It defaults to the protocol defaults, leaving existing behavior
unchanged.
"""
function connect_h2!(
    tcp::TCP.Conn,
    address::AbstractString;
    secure::Bool=false,
    tls_config::Union{Nothing,TLS.Config}=nothing,
    connect_deadline_ns::Int64=Int64(0),
    http2_settings::HTTP2Settings=HTTP2Settings(),
)::H2Connection
    return _connect_h2_from_tcp!(tcp, String(address), secure, tls_config, connect_deadline_ns, http2_settings)
end

function connect_h2!(
    address::AbstractString;
    secure::Bool=false,
    host_resolver::HostResolvers.HostResolver=HostResolvers.HostResolver(),
    tls_config::Union{Nothing,TLS.Config}=nothing,
    connect_deadline_ns::Int64=Int64(0),
    http2_settings::HTTP2Settings=HTTP2Settings(),
)::H2Connection
    tcp = TCP.connect(host_resolver, "tcp", address)
    return _connect_h2_from_tcp!(tcp, String(address), secure, tls_config, connect_deadline_ns, http2_settings, host_resolver.deadline_ns)
end

"""
    close(conn::H2Connection)

Close the HTTP/2 connection and underlying transport.

All active streams are failed, buffered readers are awakened, and the
background read loop is given a chance to exit. The function is idempotent and
returns `nothing`.
"""
function Base.close(conn::H2Connection)
    stream_states = H2StreamState[]
    read_task = nothing
    lock(conn.state_lock)
    try
        if @atomic :acquire conn.closed
            return nothing
        end
        @atomic :release conn.closed = true
        notify(conn.stream_condition; all=true)
        notify(conn.window_condition; all=true)
        conn.conn_error === nothing && (conn.conn_error = ProtocolError("HTTP/2 connection is closed"))
        append!(stream_states, values(conn.streams))
        read_task = conn.read_task
    finally
        unlock(conn.state_lock)
    end
    for state in stream_states
        _set_stream_conn_errored!(state)
    end
    _close_h2_transports!(conn)
    if read_task !== nothing && (read_task::Task) !== current_task()
        _wait_h2_read_loop_exit!(conn, read_task::Task)
    end
    return nothing
end

# Returns `true` when the full body (and END_STREAM) was sent, `false` when the
# upload was abandoned because the stream's send side closed first — e.g. the
# peer answered with a complete response before reading the whole request body
# (RFC 9113 §8.1), reset the stream, or the request was canceled. The caller
# decides how to close out the abandoned stream.
function _write_request_body_h2!(conn::H2Connection, stream_id::UInt32, request::Request)::Bool
    request.body isa EmptyBody && return true
    try
        if request.body isa BytesBody
            body = request.body::BytesBody
            data = body_closed(body) ? view(body.data, 1:0) : view(body.data, body.next_index:length(body.data))
            if !isempty(data)
                framebuf = Vector{UInt8}(undef, 9 + min(16 * 1024, length(data)))
                sent = _with_body_bytes(data) do bytes
                    _write_data_frames_h2!(conn, stream_id, request, bytes, true, framebuf)
                end
                sent && (body.next_index = length(body.data) + 1)
                return sent
            end
        else
            # Keep one chunk pending so END_STREAM travels with the last DATA.
            # Swap buffers after each write rather than allocating per chunk.
            framebuf = Vector{UInt8}(undef, 9 + 16 * 1024)
            pending = Vector{UInt8}(undef, 16 * 1024)
            buf = similar(pending)
            pending_n = body_read!(request.body, pending)
            while pending_n > 0
                n = body_read!(request.body, buf)
                _write_data_frames_h2!(conn, stream_id, request,
                    @view(pending[1:pending_n]), n == 0, framebuf) || return false
                n == 0 && return true
                pending, buf = buf, pending
                pending_n = n
            end
        end
        _h2_send_closed(conn, stream_id) && return false
        end_frame = _encode_header_bytes(FrameHeader(0, FRAME_DATA, FLAG_END_STREAM, stream_id))
        _write_bytes_h2_threadsafe!(conn, end_frame, _request_write_deadline_ns(request)) ||
            throw(IOPoll.DeadlineExceededError())
        return true
    finally
        @try_ignore body_close!(request.body)
    end
end

@inline function _is_h2_connection_specific_header(name::String)::Bool
    return name == "connection" || name == "proxy-connection" || name == "keep-alive" || name == "upgrade"
end

@inline function _strict_h2_outgoing_header_value(name::AbstractString, value::AbstractString)::String
    normalized = _normalize_strict_header_field_value(value)
    normalized === nothing && throw(ProtocolError("invalid HTTP/2 header field value for $(repr(name))"))
    return normalized
end

function _request_headers_for_h2(address::String, request::Request, secure::Bool)::Vector{HeaderField}
    method = request.method
    _valid_header_field_name(method) || throw(ProtocolError("invalid HTTP/2 :method pseudo-header"))
    authority = _strict_h2_outgoing_header_value(":authority", request.host === nothing ? address : (request.host::String))
    normal_connect = request.method == "CONNECT" && !startswith(request.target, "/")
    fields = HeaderField[HeaderField(":method", method, false)]
    push!(fields, HeaderField(":authority", authority, false))
    if !normal_connect
        push!(fields, HeaderField(":scheme", secure ? "https" : "http", false))
        push!(fields, HeaderField(":path", _strict_h2_outgoing_header_value(":path", request.target), false))
    end
    for key in header_keys(request.headers)
        startswith(key, ":") && throw(ProtocolError("HTTP/2 request headers must not include pseudo-header $(repr(key))"))
        _valid_header_field_name(key) || throw(ProtocolError("invalid HTTP/2 header field name: $(repr(key))"))
        lowered = _fast_lowercase(key)
        if lowered == "host" || _is_h2_connection_specific_header(lowered) || lowered == "transfer-encoding"
            continue
        end
        values = headers(request.headers, key)
        for value in values
            normalized = _strict_h2_outgoing_header_value(key, value)
            if lowered == "te"
                _ascii_lowercase_string(_trim_http_ows(normalized)) == "trailers" || continue
                push!(fields, HeaderField("te", "trailers", false))
                continue
            end
            if lowered == "cookie"
                for item in split(normalized, ';')
                    cookie_value = _trim_http_ows(item)
                    isempty(cookie_value) && continue
                    push!(fields, HeaderField("cookie", String(cookie_value), false))
                end
                continue
            end
            push!(fields, HeaderField(lowered, normalized, false))
        end
    end
    # HTTP/2 carries no Transfer-Encoding; DATA framing alone delimits the
    # body. Still advertise `content-length` when the body size is known
    # (RFC 9113 §8.1.1), matching the HTTP/1.1 client: intermediaries that
    # translate to an HTTP/1.1 origin otherwise forward the body without a
    # declared length, and origins commonly treat that as an empty body.
    if request.content_length >= 0 && !(request.body isa EmptyBody) && !hasheader(request.headers, "content-length")
        push!(fields, HeaderField("content-length", string(request.content_length), false))
    end
    return fields
end

# Peeks at the `:status` pseudo-header of a decoded response header block so
# the read loop can tell an informational (1xx) block from the final response
# head. Returns `nothing` when the block has no parseable `:status`; such a
# block is then treated as the head so `_decode_response_headers` reports the
# malformed pseudo-header on the request's own thread.
function _h2_header_block_status(headers::Vector{HeaderField})::Union{Nothing,Int}
    for header in headers
        header.name == ":status" || continue
        return _parse_status_code(header.value)
    end
    return nothing
end

# Validates an informational (1xx) response header block that arrived before
# the final response head. The block is discarded by the caller: like the
# HTTP/1 client, which consumes 1xx heads internally, callers only observe the
# final response and no trace event is emitted for the informational one. Two
# shapes are malformed and, like every other protocol error raised by the read
# loop, fail the connection:
#   * a 1xx block carrying END_STREAM: informational responses are never final,
#     so a stream that ends on one has no response head (RFC 9113 §8.1);
#   * 101 Switching Protocols, which HTTP/2 does not support (RFC 9113 §8.6);
#     the HTTP/1 client passes 101 through as the final response because the
#     Upgrade mechanism exists there, but no such mechanism exists here.
function _check_h2_informational_response(headers::Vector{HeaderField}, end_stream::Bool)::Nothing
    status, _ = _decode_response_headers(headers)
    end_stream && throw(ProtocolError("HTTP/2 informational response $(status) must not end the stream"))
    status == 101 && throw(ProtocolError("HTTP/2 does not support 101 Switching Protocols"))
    return nothing
end

function _decode_response_headers(headers::Vector{HeaderField})::Tuple{Int,Headers}
    status = nothing
    saw_regular = false
    out = Headers()
    for header in headers
        name = header.name
        value = header.value
        name == _ascii_lowercase_string(name) || throw(ProtocolError("HTTP/2 header field names must be lowercase"))
        normalized = _normalize_strict_header_field_value(value)
        normalized === nothing && throw(ProtocolError("invalid HTTP/2 header field value for $(repr(name))"))
        if startswith(name, ':')
            saw_regular && throw(ProtocolError("HTTP/2 pseudo-headers must precede regular headers"))
            if name == ":status"
                status === nothing || throw(ProtocolError("duplicate HTTP/2 :status pseudo-header"))
                parsed_status = _parse_status_code(normalized)
                parsed_status === nothing && throw(ProtocolError("malformed HTTP/2 :status pseudo-header"))
                status = parsed_status
            else
                throw(ProtocolError("unsupported HTTP/2 response pseudo-header $(repr(name))"))
            end
            continue
        end
        saw_regular = true
        _valid_header_field_name(name) || throw(ProtocolError("invalid HTTP/2 header field name: $(repr(name))"))
        if _is_h2_connection_specific_header(name) || name == "transfer-encoding" || name == "te"
            throw(ProtocolError("forbidden HTTP/2 response header $(repr(name))"))
        end
        push!(out, canonical_header_key(name) => normalized)
    end
    status === nothing && throw(ProtocolError("missing HTTP/2 :status pseudo-header"))
    return status::Int, _fold_received_fields!(out)
end

function _decode_h2_trailer_headers(headers::Vector{HeaderField})::Headers
    out = Headers()
    for header in headers
        name = header.name
        value = header.value
        name == _ascii_lowercase_string(name) || throw(ProtocolError("HTTP/2 trailer field names must be lowercase"))
        startswith(name, ':') && throw(ProtocolError("HTTP/2 trailers must not include pseudo-headers"))
        _valid_trailer_header_name(name) || throw(ProtocolError("invalid HTTP/2 trailer header $(repr(name))"))
        normalized = _normalize_strict_header_field_value(value)
        normalized === nothing && throw(ProtocolError("invalid HTTP/2 trailer field value for $(repr(name))"))
        push!(out, canonical_header_key(name) => normalized)
    end
    return _fold_received_fields!(out)
end

function _publish_h2_response_trailers!(state::H2StreamState)
    state.trailers_published && return nothing
    target = state.response_trailers
    target === nothing && return nothing
    append!(target::Headers, state.pending_trailers)
    # `pending_trailers` may still be empty if the trailing HEADERS frame has
    # not arrived yet. Drop what we already copied so a later call won't append
    # the same entries again, and keep `trailers_published=false` until the
    # stream is fully done so the read loop can deliver late-arriving trailers.
    empty!(state.pending_trailers.entries)
    if state.stream_done
        state.trailers_published = true
    end
    return nothing
end

function _write_h2_header_block_locked!(
    conn::H2Connection,
    stream_id::UInt32,
    header_block::Vector{UInt8},
    end_stream::Bool,
    write_deadline_ns::Int64=Int64(0),
)::Nothing
    _header_block_frames(stream_id, end_stream, header_block, conn.peer_max_send_frame_size) do frame
        _write_frame_h2!(conn, frame, write_deadline_ns)
    end
    return nothing
end

"""
    _stream_available_bytes(state) -> Int

Return the number of unread response-body bytes currently buffered in `state`.
"""
@inline function _stream_available_bytes(state::H2StreamState)::Int
    available = (length(state.body) - state.body_read_index) + 1
    return available > 0 ? available : 0
end

function _compact_stream_body_buffer!(state::H2StreamState)
    if state.body_read_index <= 1
        return nothing
    end
    if state.body_read_index > length(state.body)
        empty!(state.body)
        state.body_read_index = 1
        return nothing
    end
    if state.body_read_index > 4096 && state.body_read_index > (length(state.body) >>> 1)
        remaining = (length(state.body) - state.body_read_index) + 1
        # Move the unread bytes to the front in place: the buffer keeps its
        # capacity, so later DATA frames append without reallocating.
        copyto!(state.body, 1, state.body, state.body_read_index, remaining)
        resize!(state.body, remaining)
        state.body_read_index = 1
    end
    return nothing
end

function body_closed(body::H2Body)::Bool
    return @atomic :acquire body.closed
end

@inline function _clear_h2_cancel_callback!(body::H2Body)::Nothing
    ctx = body.cancel_context
    cb = body.cancel_callback
    body.cancel_context = nothing
    body.cancel_callback = nothing
    if ctx !== nothing && cb !== nothing
        _remove_cancel_callback!(ctx::RequestContext, cb::Function)
    end
    return nothing
end

function body_read!(body::H2Body, dst::AbstractVector{UInt8})::Int
    isempty(dst) && return 0
    body_closed(body) && return 0
    # The read deadline for this call, set when it first has to wait; -1 until then.
    wait_deadline_ns = Int64(-1)
    while true
        nread = 0
        unread = 0
        done = false
        too_many = false
        terminal_error::Union{Nothing,Exception} = nothing
        lock(body.state.lock)
        try
            available = _stream_available_bytes(body.state)
            if available > 0
                body.state.conn_errored && !body.state.stream_done && _throw_stream_error(body.conn, body.state)
                nread = min(length(dst), available)
                expected = body.expected_content_length
                if expected >= 0 && body.bytes_read + Int64(nread) > expected
                    too_many = true
                    body.state.stream_error = ProtocolError("HTTP/2 response body exceeded Content-Length")
                    body.state.stream_done = true
                    unread = _take_unread_h2_body_bytes!(body.state)
                    notify(body.state.condition)
                else
                    copyto!(dst, 1, body.state.body, body.state.body_read_index, nread)
                    body.state.body_read_index += nread
                    _compact_stream_body_buffer!(body.state)
                    notify(body.state.condition)
                end
            elseif body.state.stream_done
                # DATA buffered before a stream reset is still readable, but
                # once it is drained the terminal stream error must surface.
                # Otherwise a partial response without Content-Length looks
                # like a successful clean EOF.
                if body.state.stream_error !== nothing
                    terminal_error = body.state.stream_error
                else
                    _publish_h2_response_trailers!(body.state)
                    done = true
                end
            else
                _throw_stream_error(body.conn, body.state)
                wait_deadline_ns < 0 && (wait_deadline_ns = _request_read_deadline_ns(body.request))
                wait_deadline_ns != 0 && Int64(time_ns()) >= wait_deadline_ns && throw(IOPoll.DeadlineExceededError())
                _wait_until!(body.conn.deadline_watch, body.state.condition, wait_deadline_ns)
            end
        finally
            unlock(body.state.lock)
        end
        if terminal_error !== nothing
            @atomic :release body.closed = true
            _clear_h2_cancel_callback!(body)
            _unregister_stream!(body.conn, body.stream_id)
            throw(_wrap_tls_transport_error(terminal_error::Exception))
        end
        if too_many
            @atomic :release body.closed = true
            @try_ignore _write_frame_h2_threadsafe!(body.conn, RSTStreamFrame(body.stream_id, UInt32(0x1)))
            @try_ignore _send_window_updates!(body.conn, body.stream_id, unread; stream_level=false)
            _clear_h2_cancel_callback!(body)
            _unregister_stream!(body.conn, body.stream_id)
            throw(ProtocolError("HTTP/2 response body exceeded Content-Length"))
        end
        if nread > 0
            body.bytes_read += Int64(nread)
            try
                _send_window_updates!(body.conn, body.stream_id, nread)
            catch err
                wrapped = err isa Exception ? _wrap_tls_transport_error(err::Exception) : err
                wrapped === err ? rethrow() : throw(wrapped)
            end
            return nread
        end
        if done
            if body.expected_content_length >= 0 && body.bytes_read != body.expected_content_length
                @atomic :release body.closed = true
                _clear_h2_cancel_callback!(body)
                _unregister_stream!(body.conn, body.stream_id)
                throw(ProtocolError("HTTP/2 response body ended before Content-Length bytes were received"))
            end
            @atomic :release body.closed = true
            _clear_h2_cancel_callback!(body)
            _unregister_stream!(body.conn, body.stream_id)
            return 0
        end
    end
end

function body_close!(body::H2Body)
    was_closed = body_closed(body)
    was_closed && return nothing
    @atomic :release body.closed = true
    should_reset = false
    unread = 0
    lock(body.state.lock)
    try
        if !body.state.stream_done
            should_reset = true
            body.state.stream_error === nothing && (body.state.stream_error = ProtocolError("HTTP/2 response body closed"))
            body.state.stream_done = true
            notify(body.state.condition)
        end
        # Anything still buffered will never be read. Once `stream_done` is set
        # the read loop refunds later DATA for this stream itself, so the two
        # never double count.
        body.state.conn_errored || (unread = _take_unread_h2_body_bytes!(body.state))
    finally
        unlock(body.state.lock)
    end
    if should_reset
        @try_ignore _write_frame_h2_threadsafe!(body.conn, RSTStreamFrame(body.stream_id, UInt32(0x8)))
    end
    # The stream is gone either way, but the connection-level window is shared
    # with every other stream on this connection and has to be refilled.
    @try_ignore _send_window_updates!(body.conn, body.stream_id, unread; stream_level=false)
    _clear_h2_cancel_callback!(body)
    _unregister_stream!(body.conn, body.stream_id)
    return nothing
end

function _wait_stream_headers!(conn::H2Connection, state::H2StreamState, deadline_ns::Int64; clock_ns::Function=time_ns)
    lock(state.lock)
    try
        while !state.headers_complete && !state.stream_done && !_stream_failed(state)
            deadline_ns != 0 && Int64(clock_ns()) >= deadline_ns && throw(IOPoll.DeadlineExceededError())
            _wait_until!(conn.deadline_watch, state.condition, deadline_ns)
        end
    finally
        unlock(state.lock)
    end
    return nothing
end

# Sends `request` on `conn` and returns once the response head arrives. `pooled`
# marks a request from the client pool: a stream it gives up unanswered retires
# the connection, and a connection that takes no stream for it throws
# `_H2StreamNotOpenedError`.
function _h2_roundtrip_incoming!(
    conn::H2Connection,
    request::Request;
    pending_slot_claimed::Bool=false,
    pooled::Bool=false,
)::_IncomingResponse
    request_ctx = get_request_context(request)
    headers = try
        canceled(request_ctx) && throw(_canceled_error(request_ctx))
        _request_headers_for_h2(conn.address, request, conn.secure)
    catch
        pending_slot_claimed && _release_h2_pending_slot!(conn)
        rethrow()
    end
    if conn.peer_max_header_list_size > 0 && _header_list_size(headers) > conn.peer_max_header_list_size
        pending_slot_claimed && _release_h2_pending_slot!(conn)
        throw(ProtocolError("HTTP/2 request headers exceed peer SETTINGS_MAX_HEADER_LIST_SIZE"))
    end
    # Stream-id allocation and the initial HEADERS write must happen atomically
    # under write_lock. RFC 7540 §5.1.1 requires the peer to see stream
    # identifiers in monotonically increasing order; if two threads each
    # allocate an ID and then race to acquire write_lock, the wire order can be
    # inverted and the peer treats the lower-numbered stream as implicitly
    # closed (then sends GOAWAY when frames arrive on it).
    stream_state = _register_stream_and_send_headers!(conn, request, headers; pending_slot_claimed, pooled)
    cancel_cb = let conn = conn, stream_state = stream_state, request_ctx = request_ctx
        () -> begin
            _set_stream_error!(stream_state, _canceled_error(request_ctx))
            # Stop a body writer parked on flow control; cancellation means no
            # more request DATA may be sent on this stream.
            _mark_h2_send_closed!(conn, stream_state.stream_id)
            # Write the reset from its own task. `cancel!` can run on an HTTP/2
            # server's frame reader, which must not wait for this connection's writes.
            TCP._spawn_on_pool(:default) do
                @try_ignore _write_frame_h2_threadsafe!(conn, RSTStreamFrame(stream_state.stream_id, UInt32(0x8)))
            end
            lock(conn.state_lock)
            try
                notify(conn.window_condition; all=true)
                notify(conn.stream_condition; all=true)
            finally
                unlock(conn.state_lock)
            end
        end
    end
    _on_cancel!(request_ctx, cancel_cb)
    cleanup_on_exit = true
    cleanup_cancel_callback = true
    try
        if canceled(request_ctx)
            throw(_canceled_error(request_ctx))
        end
        end_stream = request.body isa EmptyBody
        sent = end_stream || try
            _write_request_body_h2!(conn, stream_state.stream_id, request)
        catch
            # A GOAWAY or REFUSED_STREAM can close the connection under the
            # upload. The stream's error then says why, and the request is safe
            # to retry (RFC 9113 §8.7).
            stream_err = lock(() -> stream_state.stream_error, stream_state.lock)
            (stream_err !== nothing && _h2_guaranteed_unprocessed(stream_err)) || rethrow()
            throw(stream_err)
        end
        if !sent
            # The upload was abandoned because the peer finished with the
            # stream first. When that was a benign early complete response
            # (no stream error), actively cancel our half of the stream
            # with NO_ERROR so the peer can release its stream state; a
            # peer-initiated reset or cancellation needs no reply.
            send_rst = lock(stream_state.lock) do
                stream_state.stream_error === nothing && !stream_state.conn_errored
            end
            if send_rst
                @try_ignore _write_frame_h2_threadsafe!(conn, RSTStreamFrame(stream_state.stream_id, UInt32(0x0)))
            end
        end
        _wait_stream_headers!(conn, stream_state, _request_response_header_deadline_ns(request))
        lock(stream_state.lock)
        try
            _throw_stream_error(conn, stream_state)
            stream_state.headers_complete || throw(ProtocolError("HTTP/2 response ended without END_HEADERS"))
            stream_state.decoded_headers === nothing && throw(ProtocolError("HTTP/2 response missing decoded headers"))
            decoded_headers = stream_state.decoded_headers::Vector{HeaderField}
            status, response_headers = _decode_response_headers(decoded_headers)
            response_content_length = _parse_content_length(response_headers)
            response_trailers = Headers()
            stream_state.response_trailers = response_trailers
            # If the trailing HEADERS frame already arrived before we got here,
            # `state.pending_trailers` has the values but `response_trailers`
            # was nothing at the time, so the read loop short-circuited. Drain
            # them into the user-visible `response_trailers` now.
            _publish_h2_response_trailers!(stream_state)
            if stream_state.stream_done && _stream_available_bytes(stream_state) == 0
                if response_content_length > 0 && _body_allowed_for_status(status) && request.method != "HEAD"
                    throw(ProtocolError("HTTP/2 response body ended before Content-Length bytes were received"))
                end
                _publish_h2_response_trailers!(stream_state)
                cleanup_on_exit = false
                _unregister_stream!(conn, stream_state.stream_id)
                return _IncomingResponse(
                    _IncomingResponseHead(
                        status,
                        "",
                        response_headers,
                        response_trailers,
                        response_content_length >= 0 ? response_content_length : Int64(0),
                        UInt8(2),
                        UInt8(0),
                        false,
                        request,
                        nothing,
                        nothing,
                        0,
                    ),
                    EmptyBody(),
                )
            end
            body = H2Body(conn, stream_state.stream_id, stream_state, request, response_trailers, response_content_length, Int64(0), false, request_ctx, cancel_cb)
            cleanup_cancel_callback = false
            cleanup_on_exit = false
            return _IncomingResponse(
                _IncomingResponseHead(
                    status,
                    "",
                    response_headers,
                    response_trailers,
                    response_content_length,
                    UInt8(2),
                    UInt8(0),
                    false,
                    request,
                    nothing,
                    nothing,
                    0,
                ),
                body,
            )
        finally
            unlock(stream_state.lock)
        end
    finally
        cleanup_cancel_callback && _remove_cancel_callback!(request_ctx, cancel_cb)
        cleanup_on_exit && _discard_h2_stream!(conn, stream_state, pooled)
    end
end

"""
    h2_roundtrip!(conn, request) -> Response

Send `request` over an existing `H2Connection` and return the streaming
`Response`.
"""
function h2_roundtrip!(conn::H2Connection, request::Request)::Response
    try
        return _streaming_response(_h2_roundtrip_incoming!(conn, request))
    catch err
        wrapped = err isa Exception ? _wrap_tls_transport_error(err::Exception) : err
        wrapped === err ? rethrow() : throw(wrapped)
    end
end
