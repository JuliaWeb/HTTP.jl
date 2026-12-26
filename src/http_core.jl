# Core HTTP request/response/header/body types and errors.
using Reseau.TCP
using Reseau.TLS
using Reseau.IOPoll
using Reseau.HostResolvers

"""
    HTTPError

Abstract supertype for HTTP-specific exceptions raised by HTTP.jl.
"""
abstract type HTTPError <: Exception end

"""
    ParseError

Raised when byte-level HTTP syntax cannot be parsed. This is used for malformed
request/status lines, invalid header syntax, truncated framed bodies, and other
wire-format failures where the peer did not send valid HTTP.
"""
struct ParseError <: HTTPError
    message::String
end

@enum _ProtocolErrorCode::UInt8 begin
    _PROTOCOL_ERROR_GENERIC = 0
    _PROTOCOL_ERROR_LINE_TOO_LONG = 1
    _PROTOCOL_ERROR_HEADERS_TOO_LARGE = 2
    _PROTOCOL_ERROR_BODY_TOO_LARGE = 3
    # A server response body that does not match its own Content-Length.
    _PROTOCOL_ERROR_RESPONSE_LENGTH = 4
    # An HTTP/2 header block over the peer's SETTINGS_MAX_HEADER_LIST_SIZE.
    _PROTOCOL_ERROR_PEER_HEADER_LIST = 5
    # An HTTP/2 flow-control violation by the peer (RFC 9113 FLOW_CONTROL_ERROR).
    _PROTOCOL_ERROR_FLOW_CONTROL = 6
end

"""
    ProtocolError

Raised when the bytes are syntactically valid but violate higher-level HTTP
rules. Examples include mismatched `Content-Length` values, impossible frame
ordering, or unsupported control-flow states in the client/server stacks.
"""
struct ProtocolError <: HTTPError
    message::String
    code::_ProtocolErrorCode
    err::Union{Nothing,Exception}
end

ProtocolError(msg, err::Exception) = ProtocolError(String(msg), _PROTOCOL_ERROR_GENERIC, err)
ProtocolError(msg, code::_ProtocolErrorCode=_PROTOCOL_ERROR_GENERIC) = ProtocolError(String(msg), code, nothing)

const _DEFAULT_SSE_CLIENT_MAX_LINE_BYTES = 1 * 1024 * 1024
const _DEFAULT_SSE_CLIENT_MAX_EVENT_BYTES = 16 * 1024 * 1024

"""
    CanceledError

Raised when request processing is canceled explicitly through `RequestContext`.
Unlike `ParseError` and `ProtocolError`, this usually reflects local control
flow rather than a bad peer.
"""
struct CanceledError <: HTTPError
    message::String
end

"""
    TimeoutError

Raised when a client timeout or deadline expires.

Fields:

- `operation::String`: `"connect"` or `"tls_handshake"` when `connect_timeout`
  expired, `"websocket handshake"` for a WebSocket handshake, and `"request"`
  for the other timeouts and for deadlines.
- `timeout_ns::Int64`: the timeout that expired, in nanoseconds, or `0` when it
  is not known.
- `elapsed_ns::Int64`: the time spent before it expired, in nanoseconds, or `0`
  when it is not known.
"""
struct TimeoutError <: HTTPError
    operation::String
    timeout_ns::Int64
    elapsed_ns::Int64
end

TimeoutError(operation::AbstractString, timeout_ns::Integer) =
    TimeoutError(String(operation), Int64(timeout_ns), Int64(0))

"""
    ConnectError(address, cause)

Raised when the client cannot connect to `address` (`host:port`). `cause` is
the underlying exception.
"""
struct ConnectError <: HTTPError
    address::String
    cause::Exception
end

ConnectError(address::AbstractString, cause::Exception) = ConnectError(String(address), cause)

"""
    DNSError(hostname, cause)

Raised when the client cannot resolve `hostname`. `cause` is the underlying
exception.
"""
struct DNSError <: HTTPError
    hostname::String
    cause::Exception
end

DNSError(hostname::AbstractString, cause::Exception) = DNSError(String(hostname), cause)

"""
    TLSHandshakeError(cause)

Raised when a TLS handshake fails (other than a handshake timeout, which
surfaces as [`TimeoutError`](@ref) with `operation = "tls_handshake"`). TLS
failures after connection setup surface as [`TLSTransportError`](@ref) instead.
"""
struct TLSHandshakeError <: HTTPError
    cause::Exception
end

"""
    TLSTransportError(cause)

Raised when TLS-level I/O fails on an established connection during a request
— for example a connection reset or a truncated TLS stream while writing the
request or reading the response. `cause` is the underlying
`Reseau.TLS.TLSError`. TLS failures during connection setup surface as
[`TLSHandshakeError`](@ref) (or [`TimeoutError`](@ref) for handshake timeouts)
instead.
"""
struct TLSTransportError <: HTTPError
    cause::Exception
end

"""
    AddressInUseError(address)

Raised when a server cannot bind because the requested address is already in
use. `address` records the bind target (host:port).
"""
struct AddressInUseError <: HTTPError
    address::String
end

AddressInUseError(address::AbstractString) = AddressInUseError(String(address))

function Base.showerror(io::IO, err::ParseError)
    print(io, "http parse error: ", err.message)
    return nothing
end

function Base.showerror(io::IO, err::ProtocolError)
    print(io, "http protocol error: ", err.message)
    wrapped = err.err
    if wrapped !== nothing
        print(io, " (caused by: ")
        showerror(io, wrapped::Exception)
        print(io, ")")
    end
    return nothing
end

function Base.showerror(io::IO, err::CanceledError)
    print(io, "http canceled: ", err.message)
    return nothing
end

function Base.showerror(io::IO, err::TimeoutError)
    print(io, "http timeout during ", err.operation)
    if err.timeout_ns > 0
        print(io, " (budget ", err.timeout_ns, " ns")
        if err.elapsed_ns > 0
            print(io, ", elapsed ", err.elapsed_ns, " ns")
        end
        print(io, ")")
    elseif err.elapsed_ns > 0
        print(io, " (elapsed ", err.elapsed_ns, " ns)")
    end
    return nothing
end

function Base.showerror(io::IO, err::ConnectError)
    print(io, "http connect error to ", err.address, ": ")
    showerror(io, err.cause)
    return nothing
end

function Base.showerror(io::IO, err::DNSError)
    print(io, "http dns error for ", err.hostname, ": ")
    showerror(io, err.cause)
    return nothing
end

function Base.showerror(io::IO, err::TLSHandshakeError)
    print(io, "http tls handshake error: ")
    showerror(io, err.cause)
    return nothing
end

function Base.showerror(io::IO, err::TLSTransportError)
    print(io, "http tls transport error: ")
    showerror(io, err.cause)
    return nothing
end

function Base.showerror(io::IO, err::AddressInUseError)
    print(io, "http address already in use: ", err.address)
    return nothing
end

"""
    HTTPTimeoutError

Another name for [`TimeoutError`](@ref).
"""
const HTTPTimeoutError = TimeoutError

"""
    _is_transport_timeout(err)

Return `true` if `err` is one of the lower-level transport/resolver/TLS timeout
exceptions raised by Reseau. These are intentionally wrapped at the public HTTP
boundary so callers can pattern-match against [`TimeoutError`](@ref) /
[`HTTPTimeoutError`](@ref) without depending on Reseau internals.
"""
@inline function _is_transport_timeout(err)::Bool
    err isa IOPoll.DeadlineExceededError && return true
    err isa HostResolvers.DialTimeoutError && return true
    err isa TLS.TLSHandshakeTimeoutError && return true
    return false
end

# Reseau reports a TLS read deadline as a `TLSError` wrapping the
# `DeadlineExceededError` that a TCP read throws directly.
@inline function _is_read_timeout(err)::Bool
    err isa IOPoll.DeadlineExceededError && return true
    err isa TLS.TLSError || return false
    tls_err = err::TLS.TLSError
    return tls_err.op == "read" && tls_err.cause isa IOPoll.DeadlineExceededError
end

# A read timeout as above, or a TLS write deadline reported the same way.
@inline function _is_io_timeout(err)::Bool
    _is_read_timeout(err) && return true
    err isa TLS.TLSError || return false
    tls_err = err::TLS.TLSError
    return tls_err.op == "write" && tls_err.cause isa IOPoll.DeadlineExceededError
end

"""
    _is_address_in_use_systemerror(err)

Heuristic that returns `true` when `err::SystemError` corresponds to the
"address already in use" condition (`EADDRINUSE`).
"""
@inline function _is_address_in_use_systemerror(err::Base.SystemError)::Bool
    return Int(err.errnum) == Int(Base.Libc.EADDRINUSE)
end

"""
    _wrap_transport_timeout(err, operation, timeout_ns=0, elapsed_ns=0)

If `err` is a transport-level timeout exception (see [`_is_transport_timeout`](@ref)),
return an [`HTTPTimeoutError`](@ref) tagged with `operation`. Otherwise return
`err` unchanged. Used at public HTTP boundaries to keep timeout exceptions
catchable as `HTTP.TimeoutError`.
"""
@inline function _wrap_transport_timeout(err, operation::AbstractString, timeout_ns::Integer=Int64(0), elapsed_ns::Integer=Int64(0))
    _is_transport_timeout(err) || return err
    return TimeoutError(String(operation), Int64(timeout_ns), Int64(elapsed_ns))
end

@inline function _opaddress(err::HostResolvers.OpError)::String
    addr = err.addr
    addr === nothing && return ""
    return string(addr)
end

# A TLS failure while a client connection is set up. A handshake cut off by
# the setup deadline is a connect timeout, as for a TCP dial, unless the
# request's own deadline was the earlier one.
function _tls_setup_error(err::TLS.TLSError, handshake_timeout_ns::Int64, connect_deadline_ns::Int64, request_deadline_ns::Int64)::Exception
    (err.op == "handshake" && err.cause isa IOPoll.DeadlineExceededError) || return TLSHandshakeError(err)
    request_deadline_ns != 0 && request_deadline_ns <= connect_deadline_ns && return err.cause::IOPoll.DeadlineExceededError
    return TLS.TLSHandshakeTimeoutError(handshake_timeout_ns)
end

function _wrap_op_error(err::HostResolvers.OpError, operation::AbstractString, timeout_ns::Int64, elapsed_ns::Int64=Int64(0))
    inner = err.err
    address = _opaddress(err)
    if inner isa HostResolvers.DialTimeoutError
        return TimeoutError(String("connect"), timeout_ns, elapsed_ns)
    end
    if inner isa TLS.TLSHandshakeTimeoutError
        return TimeoutError(String("tls_handshake"), Int64(inner.timeout_ns), elapsed_ns)
    end
    if inner isa IOPoll.DeadlineExceededError
        return TimeoutError(String(operation), timeout_ns, elapsed_ns)
    end
    if inner isa HostResolvers.LookupError
        return DNSError(inner.name, err)
    end
    if inner isa TLS.TLSError
        return TLSHandshakeError(err)
    end
    if inner isa Base.SystemError && _is_address_in_use_systemerror(inner)
        return AddressInUseError(address)
    end
    return ConnectError(address, err)
end

"""
    _wrap_client_transport_error(err, operation="request", timeout_ns=0, elapsed_ns=0)

Wrap Reseau-internal transport errors that escape the client request path so
callers see HTTP-typed exceptions only. Returns either a wrapped
[`TimeoutError`](@ref), [`ConnectError`](@ref), [`DNSError`](@ref),
[`TLSHandshakeError`](@ref), [`TLSTransportError`](@ref), or `err` unchanged
when no wrapping rule applies.

A bare `TLS.TLSError` reaching this boundary arose on an established
connection (handshake failures are typed `TLSHandshakeError` at the dial
sites), so it wraps as [`TLSTransportError`](@ref).
"""
_wrap_client_transport_error(err, operation::AbstractString="request", timeout_ns::Integer=Int64(0), elapsed_ns::Integer=Int64(0)) = err

@inline function _wrap_client_transport_error(err::Exception, operation::AbstractString="request", timeout_ns::Integer=Int64(0), elapsed_ns::Integer=Int64(0))
    if err isa TLS.TLSHandshakeTimeoutError
        return TimeoutError(String("tls_handshake"), Int64(err.timeout_ns), Int64(elapsed_ns))
    end
    if err isa HostResolvers.DialTimeoutError
        return TimeoutError(String("connect"), Int64(timeout_ns), Int64(elapsed_ns))
    end
    # The transport passes TLS failures up as `TLSTransportError`.
    if _is_io_timeout(err isa TLSTransportError ? (err::TLSTransportError).cause : err)
        return TimeoutError(String(operation), Int64(timeout_ns), Int64(elapsed_ns))
    end
    if err isa HostResolvers.OpError
        return _wrap_op_error(err::HostResolvers.OpError, operation, Int64(timeout_ns), Int64(elapsed_ns))
    end
    if err isa HostResolvers.LookupError
        return DNSError(err.name, err)
    end
    return _wrap_tls_transport_error(err)
end

_wrap_tls_transport_error(err) = err

@inline function _wrap_tls_transport_error(err::Exception)
    err isa TLSTransportError && return err
    err isa TLS.TLSError && return TLSTransportError(err)
    nested_tls = _find_nested_tls_transport_error(err)
    nested_tls === nothing || return TLSTransportError(nested_tls::TLS.TLSError)
    return err
end

function _find_nested_tls_transport_error(err)::Union{Nothing,TLS.TLSError}
    current = err
    while current isa ProtocolError
        cause = (current::ProtocolError).err
        cause === nothing && return nothing
        current = cause::Exception
    end
    current isa TLS.TLSError && return current::TLS.TLSError
    current isa TLSTransportError || return nothing
    cause = (current::TLSTransportError).cause
    return cause isa TLS.TLSError ? cause::TLS.TLSError : nothing
end

"""
    _wrap_server_listen_error(err, address)

Wrap Reseau-internal listen errors so server callers (e.g. `serve!`/`listen!`)
see HTTP-typed exceptions only. Returns [`AddressInUseError`](@ref) when the
underlying error is `EADDRINUSE`, otherwise rewraps as [`ConnectError`](@ref)
to keep the bind failure under the HTTPError hierarchy.
"""
function _wrap_server_listen_error(err, address::AbstractString)
    if err isa HostResolvers.OpError
        inner = err.err
        if inner isa Base.SystemError && _is_address_in_use_systemerror(inner)
            return AddressInUseError(address)
        end
        return ConnectError(String(address), err)
    end
    if err isa Base.SystemError && _is_address_in_use_systemerror(err)
        return AddressInUseError(address)
    end
    return err
end

# Deadline-bounded waits. `wait` on a `Threads.Condition` or `Threads.Event` has
# no timeout, so a wait that must also end at a deadline registers it with a
# `_DeadlineWatch`, which notifies the condition once the deadline passes.

const _DeadlineWaitable = Union{Threads.Condition,Threads.Event}

"""
    _DeadlineWatch()

Ends the waits of one owner (an HTTP/2 client or server connection, a connection
pool) on `Threads.Condition`s and `Threads.Event`s at their deadlines.

`_wait_until!` registers the condition and its absolute `time_ns()` deadline
here before it blocks and removes the registration once it wakes. While
registrations exist, one watcher task sleeps on a Reseau poller timer armed for
the earliest deadline. When the timer fires, the watcher removes each
registration whose deadline has passed and notifies its condition (every waiter
on it), then re-arms the timer for the earliest deadline left, or ends when none
is left. A woken waiter rechecks its state and deadline, as after any `notify`.

The owner calls `_close_deadline_watch!` when it closes, which wakes every
registered wait and ends the watcher. A wait that starts afterward is timed like
any other: it starts a new watcher, which ends with that wait.
"""
mutable struct _DeadlineWatch
    const lock::ReentrantLock
    # Registered waits, matched by index. Guarded by `lock`.
    const conds::Vector{_DeadlineWaitable}
    const deadlines::Vector{Int64}
    # The running watcher's timer (`nothing` when no watcher runs) and the
    # deadline it is armed for. Guarded by `lock`.
    timer::Union{Nothing,IOPoll.TimerState}
    armed_ns::Int64
    # Set by `_close_deadline_watch!` for the running watcher, which wakes every
    # registration at its next wake and clears it. Guarded by `lock`.
    wake_all::Bool
end

_DeadlineWatch() = _DeadlineWatch(ReentrantLock(), _DeadlineWaitable[], Int64[], nothing, Int64(0), false)

"""
    _wait_until!(watch, cond, deadline_ns)

Wait on `cond` until it is notified or `deadline_ns` passes. `deadline_ns` is an
absolute `time_ns()` value, and `0` waits without a deadline. As with `wait`,
callers hold the lock of a `Threads.Condition`, and afterward recheck their state
and whether the deadline has passed.

A stopped Reseau poller leaves the wait without a deadline. The poller stops
only with its sockets, so the waits on their conditions end once those fail.
"""
function _wait_until!(watch::_DeadlineWatch, cond::_DeadlineWaitable, deadline_ns::Int64)::Nothing
    if deadline_ns == 0 || !_watch_deadline!(watch, cond, deadline_ns)
        wait(cond)
        return nothing
    end
    try
        wait(cond)
    finally
        _unwatch_deadline!(watch, cond, deadline_ns)
    end
    return nothing
end

# Registers a wait on `cond` that must end by `deadline_ns`, starting a watcher
# or arming its timer earlier if needed. Returns `false`, registering nothing,
# when the Reseau poller has stopped.
function _watch_deadline!(watch::_DeadlineWatch, cond::_DeadlineWaitable, deadline_ns::Int64)::Bool
    lock(watch.lock)
    try
        timer = watch.timer
        if timer === nothing
            new_timer = IOPoll.TimerState()
            IOPoll.schedule_timer!(new_timer, deadline_ns) || return false
            watch.timer = new_timer
            watch.armed_ns = deadline_ns
            _start_deadline_watcher!(watch, new_timer)
        elseif deadline_ns < watch.armed_ns
            IOPoll.schedule_timer!(timer::IOPoll.TimerState, deadline_ns) || return false
            watch.armed_ns = deadline_ns
        end
        push!(watch.conds, cond)
        push!(watch.deadlines, deadline_ns)
        return true
    finally
        unlock(watch.lock)
    end
end

# Removes one registration of `cond` at `deadline_ns`, unless the watcher
# already removed it.
function _unwatch_deadline!(watch::_DeadlineWatch, cond::_DeadlineWaitable, deadline_ns::Int64)::Nothing
    lock(watch.lock)
    try
        conds = watch.conds
        deadlines = watch.deadlines
        for i in eachindex(conds)
            if deadlines[i] == deadline_ns && conds[i] === cond
                _remove_deadline_entry!(watch, i)
                break
            end
        end
    finally
        unlock(watch.lock)
    end
    return nothing
end

# Order does not matter, so the last entry fills the gap. Callers hold `watch.lock`.
function _remove_deadline_entry!(watch::_DeadlineWatch, i::Int)::Nothing
    last = length(watch.conds)
    if i != last
        watch.conds[i] = watch.conds[last]
        watch.deadlines[i] = watch.deadlines[last]
    end
    pop!(watch.conds)
    pop!(watch.deadlines)
    return nothing
end

"""
    _close_deadline_watch!(watch)

Wake every wait registered with `watch` and end its watcher. Owners call it when
they close: the woken waiters recheck their state and find the owner closed. It
does not stop `watch` from timing waits that start later, so a wait that begins
on a closed owner still ends at its deadline.
"""
function _close_deadline_watch!(watch::_DeadlineWatch)::Nothing
    timer = nothing
    lock(watch.lock)
    try
        timer = watch.timer
        # Without a watcher there are no registrations to wake.
        timer === nothing && return nothing
        watch.wake_all = true
    finally
        unlock(watch.lock)
    end
    # Firing the timer now wakes the watcher. When the poller has stopped, it
    # already closed the timer, which also wakes the watcher.
    IOPoll.schedule_timer!(timer::IOPoll.TimerState, Int64(time_ns()))
    return nothing
end

function _start_deadline_watcher!(watch::_DeadlineWatch, timer::IOPoll.TimerState)::Nothing
    Threads.@spawn _run_deadline_watcher!(watch, timer)
    return nothing
end

# The watcher task. Each time `timer` fires it wakes the registrations whose
# deadline has passed, and it ends once none is left. If it fails, it wakes
# every registration before it ends, so no wait is left without its deadline:
# the woken waiters recheck, and those that wait again start a new watcher.
function _run_deadline_watcher!(watch::_DeadlineWatch, timer::IOPoll.TimerState)::Nothing
    due = _DeadlineWaitable[]
    try
        while _wake_due_deadline_waits!(watch, timer, due)
        end
    catch
        _abandon_deadline_watcher!(watch, timer, due)
    end
    return nothing
end

# One round of the watcher: wait for `timer`, then notify the registrations
# whose deadline has passed, or all of them when `watch.wake_all` is set or the
# poller stopped (which closes `timer`). Returns whether registrations are left,
# with `timer` re-armed for the earliest; otherwise `watch` has no watcher.
function _wake_due_deadline_waits!(watch::_DeadlineWatch, timer::IOPoll.TimerState, due::Vector{_DeadlineWaitable})::Bool
    wake_all = !IOPoll.waittimer(timer)
    now_ns = Int64(time_ns())
    running = true
    lock(watch.lock)
    try
        conds = watch.conds
        deadlines = watch.deadlines
        wake_all |= watch.wake_all
        watch.wake_all = false
        next_ns = typemax(Int64)
        i = 1
        while i <= length(conds)
            if wake_all || deadlines[i] <= now_ns
                push!(due, conds[i])
                _remove_deadline_entry!(watch, i)
            else
                next_ns = min(next_ns, deadlines[i])
                i += 1
            end
        end
        if !isempty(conds) && !IOPoll.schedule_timer!(timer, next_ns)
            # The poller stopped after this timer fired.
            append!(due, conds)
            empty!(conds)
            empty!(deadlines)
        end
        if isempty(conds)
            running = false
            watch.timer = nothing
            watch.armed_ns = Int64(0)
        else
            watch.armed_ns = next_ns
        end
    finally
        unlock(watch.lock)
    end
    for cond in due
        _notify_deadline_waiter!(cond)
    end
    empty!(due)
    return running
end

# The watcher that owns `timer` failed. Drop every registration and notify its
# condition, along with the ones in `due` that the failed round had not
# notified yet, and leave `watch` without a watcher.
function _abandon_deadline_watcher!(watch::_DeadlineWatch, timer::IOPoll.TimerState, due::Vector{_DeadlineWaitable})::Nothing
    lock(watch.lock)
    try
        append!(due, watch.conds)
        empty!(watch.conds)
        empty!(watch.deadlines)
        if watch.timer === timer
            watch.timer = nothing
            watch.armed_ns = Int64(0)
            watch.wake_all = false
        end
    finally
        unlock(watch.lock)
    end
    for cond in due
        try
            _notify_deadline_waiter!(cond)
        catch
        end
    end
    empty!(due)
    return nothing
end

function _notify_deadline_waiter!(cond::Threads.Condition)::Nothing
    lock(cond)
    try
        notify(cond; all=true)
    finally
        unlock(cond)
    end
    return nothing
end

function _notify_deadline_waiter!(event::Threads.Event)::Nothing
    notify(event)
    return nothing
end

"""An empty `Vector{UInt8}` to pass as a body that has no bytes. It is shared, so do not modify it."""
const nobody = UInt8[]
const _BASE64_ALPHABET = codeunits("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")

macro try_ignore(ex)
    return quote
        try
            $(esc(ex))
        catch
            nothing
        end
        nothing
    end
end

function _base64encode(data::AbstractVector{UInt8})::String
    n = length(data)
    n == 0 && return ""
    out = Vector{UInt8}(undef, 4 * cld(n, 3))
    alphabet = _BASE64_ALPHABET
    i = 1
    j = 1
    @inbounds while i + 2 <= n
        b1 = data[i]
        b2 = data[i + 1]
        b3 = data[i + 2]
        out[j] = alphabet[Int(b1 >>> 2) + 1]
        out[j + 1] = alphabet[Int(((b1 & 0x03) << 4) | (b2 >>> 4)) + 1]
        out[j + 2] = alphabet[Int(((b2 & 0x0f) << 2) | (b3 >>> 6)) + 1]
        out[j + 3] = alphabet[Int(b3 & 0x3f) + 1]
        i += 3
        j += 4
    end
    remaining = n - i + 1
    if remaining == 1
        b1 = @inbounds data[i]
        out[j] = alphabet[Int(b1 >>> 2) + 1]
        out[j + 1] = alphabet[Int((b1 & 0x03) << 4) + 1]
        out[j + 2] = 0x3d
        out[j + 3] = 0x3d
    elseif remaining == 2
        b1 = @inbounds data[i]
        b2 = @inbounds data[i + 1]
        out[j] = alphabet[Int(b1 >>> 2) + 1]
        out[j + 1] = alphabet[Int(((b1 & 0x03) << 4) | (b2 >>> 4)) + 1]
        out[j + 2] = alphabet[Int((b2 & 0x0f) << 2) + 1]
        out[j + 3] = 0x3d
    end
    return String(out)
end

@inline function _base64encode(data::AbstractString)::String
    return _base64encode(codeunits(data))
end

@inline function _is_ascii_upper(c::Char)::Bool
    return 'A' <= c <= 'Z'
end

@inline function _is_ascii_lower(c::Char)::Bool
    return 'a' <= c <= 'z'
end

@inline function _to_ascii_upper(c::Char)::Char
    _is_ascii_lower(c) || return c
    return Char(UInt32(c) - 0x20)
end

@inline function _to_ascii_lower(c::Char)::Char
    _is_ascii_upper(c) || return c
    return Char(UInt32(c) + 0x20)
end

@inline function _to_ascii_lower(b::UInt8)::UInt8
    0x41 <= b <= 0x5a || return b
    return b + 0x20
end

# One byte per byte value: 1 if a token (RFC 9110 §5.6.2) may contain it.
const _TOKEN_TABLE = String(UInt8[
    (0x30 <= b <= 0x39 || 0x41 <= b <= 0x5a || 0x61 <= b <= 0x7a || b in codeunits("!#\$%&'*+-.^_`|~")) for b in 0x00:0xff
])
@inline _is_token_byte(b::UInt8)::Bool = @inbounds codeunit(_TOKEN_TABLE, Int(b) + 1) != 0x00

function _valid_header_field_name(name::AbstractString)::Bool
    raw = name isa String ? (name::String) : String(name)
    isempty(raw) && return false
    for b in codeunits(raw)
        _is_token_byte(b) || return false
    end
    return true
end

# Whether a field value can be sent as it is: no control bytes other than tabs,
# and no space or tab at either end. Same answer as
# `_normalize_header_field_value(value) === value`.
function _is_normal_header_field_value(value::String)::Bool
    bytes = codeunits(value)
    isempty(bytes) && return true
    @inbounds (bytes[1] == 0x20 || bytes[1] == 0x09 || bytes[end] == 0x20 || bytes[end] == 0x09) && return false
    bad = false
    @inbounds @simd for i in eachindex(bytes)
        b = bytes[i]
        bad |= ((b < 0x20) & (b != 0x09)) | (b == 0x7f)
    end
    return !bad
end

function _normalize_header_field_value(value::AbstractString)::Union{Nothing,String}
    raw = value isa String ? (value::String) : String(value)
    bytes = codeunits(raw)
    needs_rewrite = false
    @inbounds for b in bytes
        if b == 0x0d || b == 0x0a
            needs_rewrite = true
            continue
        end
        if (b < 0x20 || b == 0x7f) && b != 0x09
            return nothing
        end
    end
    sanitized = if needs_rewrite
        rewritten = Vector{UInt8}(undef, length(bytes))
        @inbounds for i in eachindex(bytes)
            b = bytes[i]
            rewritten[i] = (b == 0x0d || b == 0x0a) ? 0x20 : b
        end
        String(rewritten)
    else
        raw
    end
    return _trim_http_ows(sanitized)
end

function _normalize_strict_header_field_value(value::AbstractString)::Union{Nothing,String}
    raw = value isa String ? (value::String) : String(value)
    @inbounds for b in codeunits(raw)
        if b == 0x0d || b == 0x0a
            return nothing
        end
    end
    return _normalize_header_field_value(raw)
end

const _FORBIDDEN_TRAILER_HEADERS = Set([
    "Authorization",
    "Cache-Control",
    "Connection",
    "Content-Encoding",
    "Content-Length",
    "Content-Range",
    "Content-Type",
    "Expect",
    "Host",
    "Keep-Alive",
    "Max-Forwards",
    "Pragma",
    "Proxy-Authenticate",
    "Proxy-Authorization",
    "Proxy-Connection",
    "Range",
    "Realm",
    "Te",
    "Trailer",
    "Transfer-Encoding",
    "Www-Authenticate",
])

function _valid_trailer_header_name(name::AbstractString)::Bool
    canon = canonical_header_key(name)
    _valid_header_field_name(canon) || return false
    startswith(canon, "If-") && return false
    return !(canon in _FORBIDDEN_TRAILER_HEADERS)
end

function _string_contains_ctl_byte(value::AbstractString)::Bool
    @inbounds for b in codeunits(value)
        (b < 0x20 || b == 0x7f) && return true
    end
    return false
end

# True if `value` contains an ASCII SP (0x20) or HTAB (0x09). Used to reject
# interior whitespace in fields (e.g. the HTTP/2 :path pseudo-header) that must
# not be split when re-serialized into an HTTP/1 request line (RFC 9113 8.3.1).
function _string_contains_whitespace_byte(value::AbstractString)::Bool
    @inbounds for b in codeunits(value)
        (b == 0x20 || b == 0x09) && return true
    end
    return false
end

@inline function _is_valid_host_header_byte(b::UInt8)::Bool
    (0x30 <= b <= 0x39 || 0x41 <= b <= 0x5a || 0x61 <= b <= 0x7a) && return true
    return b == 0x21 || b == 0x24 || b == 0x25 || b == 0x26 || b == 0x27 || b == 0x28 ||
           b == 0x29 || b == 0x2a || b == 0x2b || b == 0x2c || b == 0x2d || b == 0x2e ||
           b == 0x3a || b == 0x3b || b == 0x3d || b == 0x5b || b == 0x5d || b == 0x5f ||
           b == 0x7e
end

function _valid_host_header(host::AbstractString)::Bool
    @inbounds for b in codeunits(host)
        _is_valid_host_header_byte(b) || return false
    end
    return true
end

const _COMMON_CANONICAL_HEADER_KEYS = Dict(
    "Accept" => "Accept",
    "Accept-Charset" => "Accept-Charset",
    "Accept-Encoding" => "Accept-Encoding",
    "Accept-Language" => "Accept-Language",
    "Accept-Query" => "Accept-Query",
    "Accept-Ranges" => "Accept-Ranges",
    "Cache-Control" => "Cache-Control",
    "Connection" => "Connection",
    "Content-Encoding" => "Content-Encoding",
    "Content-Language" => "Content-Language",
    "Content-Length" => "Content-Length",
    "Content-Type" => "Content-Type",
    "Cookie" => "Cookie",
    "Date" => "Date",
    "Host" => "Host",
    "Location" => "Location",
    "Referer" => "Referer",
    "Server" => "Server",
    "Set-Cookie" => "Set-Cookie",
    "Transfer-Encoding" => "Transfer-Encoding",
    "Trailer" => "Trailer",
    "User-Agent" => "User-Agent",
)

# The same names as they arrive over HTTP/2, so those need no new string.
const _LOWERCASE_CANONICAL_HEADER_KEYS = Dict(lowercase(k) => v for (k, v) in _COMMON_CANONICAL_HEADER_KEYS)

"""
    canonical_header_key(key) -> String

Return the header name `key` in canonical form, such as `Content-Type`: the
first letter and every letter after a `-` are uppercase, and the other ASCII
letters are lowercase. `key` is not checked for validity.
"""
function canonical_header_key(key::AbstractString)::String
    isempty(key) && return ""
    key_s = String(key)
    upper_next = true
    canonical = true
    @inbounds for b in codeunits(key_s)
        if upper_next
            if 0x61 <= b <= 0x7a
                canonical = false
                break
            end
        else
            if 0x41 <= b <= 0x5a
                canonical = false
                break
            end
        end
        upper_next = (b == 0x2d)
    end
    if canonical
        return get(() -> key_s, _COMMON_CANONICAL_HEADER_KEYS, key_s)
    end
    common = get(_LOWERCASE_CANONICAL_HEADER_KEYS, key_s, nothing)
    common === nothing || return common
    units = codeunits(key_s)
    out = Vector{UInt8}(undef, length(units))
    upper_next = true
    @inbounds for i in eachindex(units)
        b = units[i]
        out[i] = upper_next ? (0x61 <= b <= 0x7a ? b - 0x20 : b) : (0x41 <= b <= 0x5a ? b + 0x20 : b)
        upper_next = b == 0x2d
    end
    canon = String(out)
    return get(() -> canon, _COMMON_CANONICAL_HEADER_KEYS, canon)
end

"""
    Headers()
    Headers(items)
    Headers(pairs...; kwargs...)

An ordered vector of `String => String` header pairs.

Header names match in any case (RFC 9110 §5.1): `header`, `setheader`,
`removeheader`, `haskey`, and the other lookups ignore case, and each name keeps
the spelling it was stored with. HTTP/1 sends names in that spelling; HTTP/2
sends them in lowercase. Headers read from the network are stored in
[`canonical_header_key`](@ref) form, such as `Content-Type`, so a response looks
the same over HTTP/1 and HTTP/2.

`items` may be a vector, dictionary, or tuple of pairs, and keyword arguments
add more headers. The input is copied, and a header with the same name as the
one before it is joined onto it, as in [`appendheader`](@ref).
`Headers(n::Integer)` returns an empty collection with room for `n` headers.
"""
mutable struct Headers <: AbstractVector{Pair{String,String}}
    entries::Vector{Pair{String,String}}

    """Create and return an empty `Headers` collection."""
    Headers() = new(Pair{String,String}[])

    """Copy the pair storage of an existing `Headers`."""
    Headers(headers::Headers) = new(copy(headers.entries))

    # Uses `entries` itself as the storage.
    global _adopt_headers(entries::Vector{Pair{String,String}}) = new(entries)
end

function Headers(hint::Integer)
    hint < 0 && throw(ArgumentError("hint must be >= 0"))
    headers = Headers()
    sizehint!(headers.entries, Int(hint))
    return headers
end

Headers(items::AbstractDict) = mkheaders(items)
Headers(items::AbstractVector) = mkheaders(items)
Headers(items::Tuple) = mkheaders(items)

Headers(items::Union{Pair,Tuple}...; kwargs...) = mkheaders(items...; kwargs...)

Base.copy(headers::Headers) = Headers(headers)

Base.IndexStyle(::Type{Headers}) = IndexLinear()

Base.size(headers::Headers) = (length(headers.entries),)

Base.length(headers::Headers) = length(headers.entries)

Base.isempty(headers::Headers) = isempty(headers.entries)

function Base.empty!(headers::Headers)
    empty!(headers.entries)
    return headers
end

Base.iterate(headers::Headers, state...) = iterate(headers.entries, state...)

Base.getindex(headers::Headers, i::Int) = headers.entries[i]

@inline function _header_pair(key, value)::Pair{String,String}
    return String(key) => String(value)
end

function Base.setindex!(headers::Headers, item, i::Int)
    headers.entries[i] = _header_pair(first(item), last(item))
    return headers.entries[i]
end

function Base.setindex!(headers::Headers, value, key::Union{Symbol, AbstractString})
    setheader(headers, String(key) => string(value))
end

function Base.merge!(headers::Headers, items)
    for (key, value) in Headers(items)
        if _ascii_equal_fold(key, "Set-Cookie")
            push!(headers.entries, key => value)
        else
            setheader(headers, key => value)
        end
    end
    return headers
end

function Base.append!(headers::Headers, items)
    for (key, value) in Headers(items)
        appendheader(headers, key => value)
    end
    return headers
end

function Base.push!(headers::Headers, item)
    push!(headers.entries, _header_pair(first(item), last(item)))
    return headers
end

function _append_header_values!(headers::Headers, key, value)
    if value isa AbstractVector && !(value isa AbstractString)
        for item in value
            appendheader(headers, String(key) => String(item))
        end
        return headers
    end
    appendheader(headers, String(key) => String(value))
    return headers
end

"""
    mkheaders(headers_input) -> Headers

Convert `headers_input` to `Headers`. It may be `nothing`, a pair or 2-tuple, a
dictionary, or an iterable of pairs or 2-tuples. A `Headers` is returned as is,
without a copy. Each value, including each element of a vector value, is added
with [`appendheader`](@ref), which joins it onto the previous header when the
names match.
"""
function mkheaders(headers_input)
    headers_input === nothing && return Headers()
    headers_input isa Headers && return headers_input
    headers = Headers()
    if headers_input isa AbstractDict
        for (k, v) in pairs(headers_input)
            _append_header_values!(headers, k, v)
        end
        return headers
    elseif headers_input isa Pair
        pair = headers_input::Pair
        _append_header_values!(headers, pair.first, pair.second)
        return headers
    elseif headers_input isa Tuple && length(headers_input) == 2
        tup = headers_input::Tuple
        _append_header_values!(headers, tup[1], tup[2])
        return headers
    end
    for item in headers_input
        if item isa Pair
            pair = item::Pair
            _append_header_values!(headers, pair.first, pair.second)
            continue
        end
        if item isa Tuple && length(item) == 2
            tup = item::Tuple
            _append_header_values!(headers, tup[1], tup[2])
            continue
        end
        throw(ArgumentError("unsupported header entry type $(typeof(item)); expected Pair or 2-tuple"))
    end
    return headers
end

function mkheaders(items::Vector{Pair{String,String}})
    # Only neighbors with the same name need the joining that `appendheader` does.
    for i in 2:length(items)
        _ascii_equal_fold(first(items[i - 1]), first(items[i])) || continue
        headers = Headers(length(items))
        for item in items
            appendheader(headers, item)
        end
        return headers
    end
    return _adopt_headers(copy(items))
end

# Headers that the caller's collection does not share.
@inline _own_headers(items)::Headers = items isa Headers ? copy(items) : mkheaders(items)

mkheaders(items::Tuple{Vararg{Union{Pair,Tuple}}}; kwargs...) =
    mkheaders(Base.Iterators.flatten((items, kwargs)))

mkheaders(items::Union{Pair,Tuple}...; kwargs...) = mkheaders(Base.Iterators.flatten((items, kwargs)))

"""
Return a newly allocated `Vector{String}` of header keys in insertion order.
Names that differ only in case are listed once, in their first spelling.
"""
function header_keys(headers::Headers)::Vector{String}
    out = String[]
    seen = Set{String}()
    for (key, _) in headers
        folded = _ascii_lowercase_string(key)
        folded in seen && continue
        push!(seen, folded)
        push!(out, key)
    end
    return out
end

"""
    header(headers, key, default="")
    header(message, key, default="")

Return the first value of header `key`, or `default` if there is none. `key`
matches in any case. `message` is a `Request` or `Response`.
"""
function header(headers::Headers, key::AbstractString, default="")
    for (name, value) in headers
        _ascii_equal_fold(name, key) && return value
    end
    return default
end

"""
    headers(headers, key) -> Vector{String}
    headers(message, key) -> Vector{String}

Return every value of header `key`, in order, or `String[]` if there is none.
"""
function headers(headers::Headers, key::AbstractString)::Vector{String}
    out = String[]
    for (name, value) in headers
        _ascii_equal_fold(name, key) && push!(out, value)
    end
    return out
end

"""
    hasheader(headers, key) -> Bool
    hasheader(message, key) -> Bool

Return `true` when header `key` is present and its first value is not empty.
"""
function hasheader(headers::Headers, key::AbstractString)::Bool
    return header(headers, key) != ""
end

"""
    headers[key] -> String

Dict-style indexing on `Headers`. Returns the first value for `key`, matched
case-insensitively, throwing `KeyError(key)` if the header is absent or has
empty value. Use [`HTTP.header`](@ref) when you want a string default instead
of an exception.
"""
function Base.getindex(headers::Headers, key::AbstractString)::String
    v = header(headers, key)
    isempty(v) || return v
    hasheader(headers, key) || throw(KeyError(key))
    return v
end

"""
    get(headers, key, default)

Dict-style `get` on `Headers`. Returns the first value for `key`, including
an empty value, or `default` if the header is absent.
"""
Base.get(headers::Headers, key::AbstractString, default) = header(headers, key, default)

"""
    haskey(headers, key) -> Bool

Dict-style `haskey` on `Headers`. Returns `true` when `key` is present
(case-insensitive), regardless of whether its value is empty.
"""
function Base.haskey(headers::Headers, key::AbstractString)::Bool
    for (name, _) in headers
        _ascii_equal_fold(name, key) && return true
    end
    return false
end

# Request/Response convenience overloads are added later in this file once
# those types are defined.

"""
    hasheader(headers, key, value) -> Bool

Return `true` when any stored header value for `key` matches `value`
case-insensitively.
"""
function hasheader(headers::Headers, key::AbstractString, value::AbstractString)::Bool
    for (name, current) in headers
        _ascii_equal_fold(name, key) || continue
        _ascii_equal_fold(current, value) && return true
    end
    return false
end

"""
    setheader(headers, key => value) -> headers
    setheader(headers, key, value) -> headers
    setheader(message, key => value) -> message

Replace every value of header `key` with `value`. The header keeps the position
of its first occurrence and takes the spelling of `key`; a new header goes at
the end. [`setheader!`](@ref) is the same function.
"""
function setheader(headers::Headers, header::Pair)
    item = _header_pair(header.first, header.second)
    key = first(item)
    entries = headers.entries
    first_idx = 0
    write_idx = 1
    @inbounds for read_idx in eachindex(entries)
        entry = entries[read_idx]
        if _ascii_equal_fold(first(entry), key)
            if first_idx == 0
                first_idx = write_idx
                entries[write_idx] = item
                write_idx += 1
            end
            continue
        end
        if write_idx != read_idx
            entries[write_idx] = entry
        end
        write_idx += 1
    end
    if first_idx == 0
        push!(entries, item)
    else
        resize!(entries, write_idx - 1)
    end
    return headers
end

function setheader(headers::Headers, key::AbstractString, value::AbstractString)
    return setheader(headers, key => value)
end

"""
    appendheader(headers, key => value) -> headers
    appendheader(headers, key, value) -> headers
    appendheader(message, key => value) -> message

Add a header value. When the last header has the same name, in any case, the
value is joined onto it instead: with `"; "` for `Cookie` (RFC 6265 §5.4) and
with `","` for other names (RFC 9110 §5.3). `Set-Cookie` values always become
separate headers. [`appendheader!`](@ref) is the same function.
"""
function appendheader(headers::Headers, header::Pair)
    item = _header_pair(header.first, header.second)
    if !isempty(headers.entries)
        last_header = headers.entries[end]
        if !_ascii_equal_fold(first(item), "Set-Cookie") && _ascii_equal_fold(first(last_header), first(item))
            sep = _ascii_equal_fold(first(item), "Cookie") ? "; " : ","
            headers.entries[end] = first(last_header) => string(last(last_header), sep, last(item))
            return headers
        end
    end
    push!(headers.entries, item)
    return headers
end

function appendheader(headers::Headers, key::AbstractString, value::AbstractString)
    return appendheader(headers, key => value)
end

"""
    _fold_received_fields!(headers, separate=Returns(false)) -> headers

Join a received header section stored one entry per line, in one pass: a line
with the same name as the entry kept before it is joined onto that entry with a
comma, as `appendheader` does, and every `Cookie` line onto the first `Cookie`
entry with `"; "` (RFC 6265 §5.4). `Set-Cookie` lines and names for which
`separate` returns true stay separate. Each joined value is built once, so
repeated names cost linear rather than quadratic time.
"""
function _fold_received_fields!(headers::Headers, separate::F=Returns(false)) where {F}
    entries = headers.entries
    out = 0
    run = nothing     # the value of entries[out] and the values joined onto it
    cookie_at = 0
    cookie = nothing  # the joined Cookie value, from the second Cookie line on
    for i in eachindex(entries)
        key, value = entries[i]
        if _ascii_equal_fold(key, "Cookie") && cookie_at > 0
            if cookie === nothing
                cookie = IOBuffer()
                write(cookie, last(entries[cookie_at]))
            end
            # no separator while the joined value is still empty
            position(cookie) > 0 && write(cookie, "; ")
            write(cookie, value)
            continue
        end
        if out > 0 && _ascii_equal_fold(first(entries[out]), key) &&
           !_ascii_equal_fold(key, "Set-Cookie") && !separate(key)
            if run === nothing
                run = IOBuffer()
                write(run, last(entries[out]))
            end
            write(run, ',')
            write(run, value)
            continue
        end
        _store_run!(entries, out, run)
        run = nothing
        out += 1
        entries[out] = entries[i]
        _ascii_equal_fold(key, "Cookie") && (cookie_at = out)
    end
    _store_run!(entries, out, run)
    cookie === nothing || (entries[cookie_at] = first(entries[cookie_at]) => String(take!(cookie)))
    resize!(entries, out)
    return headers
end

@inline function _store_run!(entries::Vector{Pair{String,String}}, out::Int, run::Union{Nothing,IOBuffer})::Nothing
    run === nothing && return nothing
    entries[out] = first(entries[out]) => String(take!(run))
    return nothing
end

"""
    removeheader(headers, key) -> headers
    removeheader(message, key) -> message

Remove every value of header `key`. [`removeheader!`](@ref) is the same
function.
"""
function removeheader(headers::Headers, key::AbstractString)
    entries = headers.entries
    write_idx = 1
    @inbounds for read_idx in eachindex(entries)
        entry = entries[read_idx]
        if _ascii_equal_fold(first(entry), key)
            continue
        end
        if write_idx != read_idx
            entries[write_idx] = entry
        end
        write_idx += 1
    end
    resize!(entries, write_idx - 1)
    return headers
end

# `!` spellings of the mutating header functions (#1277). Each name is bound to
# the same function, so a method added under one name applies to both.
"""
    setheader!(headers, key => value) -> headers
    setheader!(headers, key, value) -> headers
    setheader!(message, key => value) -> message

The same function as [`setheader`](@ref).
"""
const setheader! = setheader

"""
    appendheader!(headers, key => value) -> headers
    appendheader!(headers, key, value) -> headers
    appendheader!(message, key => value) -> message

The same function as [`appendheader`](@ref).
"""
const appendheader! = appendheader

"""
    removeheader!(headers, key) -> headers
    removeheader!(message, key) -> message

The same function as [`removeheader`](@ref).
"""
const removeheader! = removeheader

# Lowercase only the ASCII letters of `s`, leaving other bytes as they are.
@inline _ascii_lowercase_string(s::AbstractString)::String = _ascii_case(s, false, false)

# `lowercase(s)` and `uppercase(s)` for header names, hosts, and methods. Base
# builds each result through an IOBuffer; here ASCII text is converted byte by
# byte, and a String already in that case is returned as is.
@inline _fast_lowercase(s::AbstractString)::String = _ascii_case(s, false, true)
@inline _fast_uppercase(s::AbstractString)::String = _ascii_case(s, true, true)

function _ascii_case(s::AbstractString, upper::Bool, unicode::Bool)::String
    str = s isa String ? s : String(s)
    units = codeunits(str)
    # The ASCII letters that change: lowercase ones for `upper`, else uppercase ones.
    lo, hi = upper ? (0x61, 0x7a) : (0x41, 0x5a)
    changes = false
    @inbounds for b in units
        if b >= 0x80 && unicode
            # Base's case mapping throws on invalid UTF-8, which peers can send
            # as header bytes; fold only the ASCII letters of such a string.
            isvalid(str) && return upper ? uppercase(str) : lowercase(str)
            unicode = false
        end
        changes |= lo <= b <= hi
    end
    changes || return str
    out = Vector{UInt8}(undef, length(units))
    @inbounds for i in eachindex(units)
        b = units[i]
        out[i] = lo <= b <= hi ? b ⊻ 0x20 : b
    end
    return String(out)
end

@inline function _ascii_equal_fold(a::AbstractString, b::AbstractString)::Bool
    ncodeunits(a) == ncodeunits(b) || return false
    @inbounds for i in 1:ncodeunits(a)
        _to_ascii_lower(codeunit(a, i)) == _to_ascii_lower(codeunit(b, i)) || return false
    end
    return true
end

@inline function _trim_http_ows(s::AbstractString)::String
    lo = firstindex(s)
    hi = lastindex(s)
    while lo <= hi
        c = s[lo]
        if c == ' ' || c == '\t'
            lo = nextind(s, lo)
            continue
        end
        break
    end
    while hi >= lo
        c = s[hi]
        if c == ' ' || c == '\t'
            hi = prevind(s, hi)
            continue
        end
        break
    end
    hi < lo && return ""
    # Most values have nothing to trim; return a String as is.
    s isa String && lo == firstindex(s) && hi == lastindex(s) && return s
    return String(SubString(s, lo, hi))
end

# `strip` for header text: removes only SP and HTAB, HTTP's whitespace (OWS,
# RFC 9110 §5.6.3), and returns a view. Base `strip` checks characters with
# `isspace`, which throws InvalidCharError on overlong UTF-8 that a peer can
# send in a header value.
@inline function _strip_ows(s::AbstractString)::SubString{String}
    str = s isa Union{String,SubString{String}} ? s : String(s)
    lo, hi = _trim_http_ows_bounds(codeunits(str))
    hi < lo && return SubString(str, 1, 0)
    return SubString(str, lo, thisind(str, hi))
end

@inline function _trim_http_ows_bounds(bytes)::Tuple{Int,Int}
    lo = firstindex(bytes)
    hi = lastindex(bytes)
    while lo <= hi && (bytes[lo] == 0x20 || bytes[lo] == 0x09)
        lo += 1
    end
    while hi >= lo && (bytes[hi] == 0x20 || bytes[hi] == 0x09)
        hi -= 1
    end
    return lo, hi
end

@inline function _ascii_equal_fold_slice(
    haystack::Base.CodeUnits{UInt8,String},
    lo::Int,
    hi::Int,
    needle::Base.CodeUnits{UInt8,String},
    needle_lo::Int,
    needle_hi::Int,
)::Bool
    (hi - lo) == (needle_hi - needle_lo) || return false
    j = needle_lo
    @inbounds for i in lo:hi
        _to_ascii_lower(haystack[i]) == _to_ascii_lower(needle[j]) || return false
        j += 1
    end
    return true
end

function _header_value_contains_token(value::String, token::String)::Bool
    token_bytes = codeunits(token)
    token_lo, token_hi = _trim_http_ows_bounds(token_bytes)
    token_hi >= token_lo || return false
    value_bytes = codeunits(value)
    i = firstindex(value_bytes)
    last = lastindex(value_bytes)
    while i <= last
        while i <= last && (value_bytes[i] == 0x20 || value_bytes[i] == 0x09)
            i += 1
        end
        seg_lo = i
        while i <= last && value_bytes[i] != UInt8(',')
            i += 1
        end
        seg_hi = i - 1
        while seg_hi >= seg_lo && (value_bytes[seg_hi] == 0x20 || value_bytes[seg_hi] == 0x09)
            seg_hi -= 1
        end
        if seg_hi >= seg_lo && _ascii_equal_fold_slice(value_bytes, seg_lo, seg_hi, token_bytes, token_lo, token_hi)
            return true
        end
        i += 1
    end
    return false
end

"""
    headercontains(headers, key, token) -> Bool
    headercontains(message, key, token) -> Bool

Return `true` when a value of header `key`, read as a comma-separated list,
contains `token`. Both the name and the token match in any case. Use it for
list-valued headers such as `Connection` and `Transfer-Encoding`.
"""
function headercontains(headers::Headers, key::AbstractString, token::AbstractString)::Bool
    needle = token isa String ? (token::String) : String(token)
    for (name, value) in headers
        _ascii_equal_fold(name, key) || continue
        _header_value_contains_token(value, needle) && return true
    end
    return false
end

"""
    defaultheader!(headers, key => value) -> headers
    defaultheader!(message, key => value) -> message

Add `key => value` unless header `key` is already present.
"""
function defaultheader!(headers::Headers, item::Pair)
    header(headers, first(item), nothing) === nothing || return headers
    return setheader(headers, item)
end

"""
Read at least one byte into `b` (up to `nb`), blocking until data is available
or EOF, and return the number of bytes read (`0` only at EOF).

The WebSocket read loop relies on Reseau's "block until at least one byte or
EOF" semantics, which `readbytes!(conn; all=false)` provides for Reseau conns.
A stdlib `TCPSocket` with `all=false` instead returns `0` whenever no bytes are
buffered *yet*, so for any other `IO` we reimplement the blocking contract on
top of `eof`/`bytesavailable`. This lets `WebSockets.open(io)` accept an
arbitrary caller-provided stream that bypasses the connection pool.
"""
function _blocking_readbytes!(conn::Union{TCP.Conn,TLS.Conn}, b::AbstractVector{UInt8}, nb::Integer=length(b))
    readbytes!(conn, b, nb; all=false)
end

function _blocking_readbytes!(io::IO, b::AbstractVector{UInt8}, nb::Integer=length(b))
    eof(io) && return 0
    n = min(bytesavailable(io), Int(nb))
    return readbytes!(io, b, n)
end

"""
Internal buffered reader that first drains already-read bytes before continuing
from the underlying TCP or TLS connection.
"""
mutable struct _ConnReader <: IO
    buf::Vector{UInt8}
    next::Int
    stop::Int
    conn::Union{TCP.Conn,TLS.Conn}
end

"""
Per-request timeout bundle normalized to nanoseconds and attached to
`RequestContext` for transport and stream code.
"""
struct _RequestTimeoutConfig
    connect_timeout_ns::Int64
    response_header_timeout_ns::Int64
    read_idle_timeout_ns::Int64
    write_idle_timeout_ns::Int64
    expect_continue_timeout_ns::Int64
end

struct _CancelCallbacks
    lock::ReentrantLock
    list::Vector{Function}
end

"""
    RequestContext(; deadline_ns=0)

Cancellation, deadline, and application data for one request. Pass one to a
client call with the `context` keyword; [`get_request_context`](@ref) returns
the context of a request a server is handling.

`deadline_ns` is an absolute `time_ns()` value, or `0` for no deadline. A client
request still running at the deadline throws [`TimeoutError`](@ref), and
[`cancel!`](@ref) makes it throw [`CanceledError`](@ref).

A server cancels the context of an HTTP/2 request when the request's stream is
reset, as when the client cancels the request, or when its connection closes. A
handler can check [`canceled`](@ref) to stop work that no client will receive.
An HTTP/1 server does not watch the connection while a handler runs; the handler
learns that the client has gone when a write to it fails.

Application data is stored under `Symbol` keys:

```julia
ctx = HTTP.RequestContext()
ctx[:request_id] = "abc"
get(ctx, :request_id, nothing)
```
"""
mutable struct RequestContext
    deadline_ns::Int64
    @atomic canceled_flag::Bool
    cancel_message::Union{Nothing,String}
    metadata::Union{Nothing,Dict{Symbol,Any}}
    timeout_config::Union{Nothing,_RequestTimeoutConfig}
    # Made by the first `_on_cancel!` or `cancel!`. Most requests never need it.
    @atomic cancel_callbacks::Union{Nothing,_CancelCallbacks}
end

function _cancel_callbacks!(ctx::RequestContext)::_CancelCallbacks
    current = @atomic :acquire ctx.cancel_callbacks
    current === nothing || return current
    fresh = _CancelCallbacks(ReentrantLock(), Function[])
    seen, swapped = @atomicreplace :acquire_release :acquire ctx.cancel_callbacks nothing => fresh
    return swapped ? fresh : seen::_CancelCallbacks
end

function RequestContext(; deadline_ns::Integer=Int64(0))
    deadline_ns < 0 && throw(ArgumentError("deadline_ns must be >= 0"))
    return RequestContext(Int64(deadline_ns), false, nothing, nothing, nothing, nothing)
end

"""
    set_deadline!(ctx, deadline_ns) -> ctx

Set the deadline of `ctx` to `deadline_ns`, an absolute `time_ns()` value. `0`
removes the deadline.
"""
function set_deadline!(ctx::RequestContext, deadline_ns::Integer)
    deadline_ns < 0 && throw(ArgumentError("deadline_ns must be >= 0"))
    ctx.deadline_ns = Int64(deadline_ns)
    return ctx
end

"""
    cancel!(ctx; message="request canceled") -> ctx

Cancel the request that uses `ctx`. Its current read or write stops, and the
request throws a [`CanceledError`](@ref) carrying `message`. Only the first call
takes effect, so a later call does not replace its `message`. `cancel!` does not
throw itself.
"""
function cancel!(ctx::RequestContext; message::AbstractString="request canceled")
    registered = _cancel_callbacks!(ctx)
    lock(registered.lock)
    callbacks = try
        canceled(ctx) && return ctx
        # Set the message before the flag, so a task that sees the flag sees the message.
        ctx.cancel_message = String(message)
        @atomic :release ctx.canceled_flag = true
        copy(registered.list)
    finally
        unlock(registered.lock)
    end
    for cb in callbacks
        try
            # A runtime call, because `juliac --trim` rejects a call on an
            # abstract `Function`. A trimmed program can run only methods
            # compiled into it, and `_on_cancel!` compiles one per callback type.
            ccall(:jl_apply_generic, Any, (Any, Ptr{Any}, UInt32), cb, C_NULL, UInt32(0))
        catch
            # callbacks must not propagate errors back into cancel!
        end
    end
    return ctx
end

@inline function _cancel_message(ctx::RequestContext)::String
    msg = ctx.cancel_message
    return msg === nothing ? "request canceled" : msg::String
end

@inline function _canceled_error(ctx::RequestContext)::CanceledError
    return CanceledError(_cancel_message(ctx))
end

"""
    _on_cancel!(ctx, callback) -> ctx

Register `callback` (a zero-argument function) to run once, when `ctx` is first
canceled. If `ctx` is already canceled, `callback` runs immediately. Internal
helper used by the transport layer to interrupt in-flight reads/writes.
`cancel!` can run callbacks on an HTTP/2 server connection's frame reader, so a
callback must not wait for I/O or for a lock that I/O can hold.
"""
function _on_cancel!(ctx::RequestContext, callback::Function)
    if (@atomic :acquire ctx.canceled_flag)
        try
            # Not inlined, so a trimmed program compiles a method for this
            # callback type that `cancel!` can call at run time. One such call
            # in `_on_cancel!` is enough.
            @noinline callback()
        catch
        end
        return ctx
    end
    registered = _cancel_callbacks!(ctx)
    lock(registered.lock)
    try
        if (@atomic :acquire ctx.canceled_flag)
            try
                callback()
            catch
            end
        else
            push!(registered.list, callback)
        end
    finally
        unlock(registered.lock)
    end
    return ctx
end

"""
    _remove_cancel_callback!(ctx, callback) -> ctx

Remove a previously-registered cancellation callback if still present.
"""
function _remove_cancel_callback!(ctx::RequestContext, callback::Function)
    registered = @atomic :acquire ctx.cancel_callbacks
    registered === nothing && return ctx
    lock(registered.lock)
    try
        for (idx, cb) in enumerate(registered.list)
            if cb === callback
                deleteat!(registered.list, idx)
                break
            end
        end
    finally
        unlock(registered.lock)
    end
    return ctx
end

"""
    canceled(ctx) -> Bool

Return `true` once [`cancel!`](@ref) has been called on `ctx`.
"""
function canceled(ctx::RequestContext)::Bool
    return @atomic :acquire ctx.canceled_flag
end

"""
    expired(ctx, now_ns=time_ns()) -> Bool

Return `true` when `ctx` has a deadline and `now_ns` has reached it.
"""
function expired(ctx::RequestContext, now_ns::Integer=time_ns())::Bool
    deadline = ctx.deadline_ns
    deadline <= 0 && return false
    return Int64(now_ns) >= deadline
end

@inline function _request_context_metadata!(
    ctx::RequestContext)::Dict{Symbol,Any}
    metadata = ctx.metadata
    metadata !== nothing && return metadata::Dict{Symbol,Any}
    metadata = Dict{Symbol,Any}()
    ctx.metadata = metadata
    return metadata
end

function Base.haskey(ctx::RequestContext, key::Symbol)::Bool
    metadata = ctx.metadata
    metadata === nothing && return false
    return haskey(metadata::Dict{Symbol,Any}, key)
end

function Base.getindex(ctx::RequestContext, key::Symbol)
    metadata = ctx.metadata
    metadata === nothing && throw(KeyError(key))
    return (metadata::Dict{Symbol,Any})[key]
end

function Base.setindex!(ctx::RequestContext, value, key::Symbol)
    _request_context_metadata!(ctx)[key] = value
    return value
end

function Base.get(default::Function, ctx::RequestContext, key::Symbol)
    metadata = ctx.metadata
    metadata === nothing && return default()
    return get(default, metadata::Dict{Symbol,Any}, key)
end

function Base.get(ctx::RequestContext, key::Symbol, default)
    metadata = ctx.metadata
    metadata === nothing && return default
    return get(metadata::Dict{Symbol,Any}, key, default)
end

function Base.empty!(ctx::RequestContext)
    metadata = ctx.metadata
    metadata === nothing || empty!(metadata::Dict{Symbol,Any})
    ctx.timeout_config = nothing
    return ctx
end

@inline function _compat_request_context(context)::RequestContext
    context isa RequestContext && return context::RequestContext
    context === nothing && return RequestContext()
    context isa AbstractDict || throw(ArgumentError("context must be a RequestContext, Dict-like object, or nothing"))
    ctx = RequestContext()
    metadata = _request_context_metadata!(ctx)
    for (key, value) in pairs(context::AbstractDict)
        key isa Symbol || throw(ArgumentError("request context keys must be Symbol"))
        metadata[key::Symbol] = value
    end
    return ctx
end

@inline function _compat_proto_version(version, default_major::Int=1, default_minor::Int=1)::Tuple{Int,Int}
    version === nothing && return default_major, default_minor
    if version isa VersionNumber
        return Int((version::VersionNumber).major), Int((version::VersionNumber).minor)
    end
    if version isa Tuple && length(version) == 2
        return Int(version[1]), Int(version[2])
    end
    if hasproperty(version, :major) && hasproperty(version, :minor)
        return Int(getproperty(version, :major)), Int(getproperty(version, :minor))
    end
    throw(ArgumentError("unsupported HTTP version value $(typeof(version))"))
end

"""
    AbstractBody

Supertype of request and response bodies that are read as a stream.

A subtype implements [`body_read!`](@ref), [`body_close!`](@ref), and
[`body_closed`](@ref).
"""
abstract type AbstractBody end

"""Zero-length body that immediately reports EOF and ignores close requests."""
struct EmptyBody <: AbstractBody
end

"""
    BytesBody(data)

Simple in-memory body backed by a retained `AbstractVector{UInt8}`. Reads
advance an internal cursor until EOF; closing marks the body closed but does
not free or truncate the stored bytes. Collection-style operations expose the
remaining unread bytes.

The public `data` field retains the original storage; `next_index` is the
one-based offset of the next unread byte. A read-only consumer such as a signer
may borrow `data` or `view(data, next_index:length(data))` without advancing the
cursor. Do not modify or resize the storage until the request, including any
retries, completes. Replay creates independent cursors over the same storage.
"""
mutable struct BytesBody{T<:AbstractVector{UInt8}} <: AbstractBody
    data::T
    next_index::Int
    @atomic closed::Bool
end

"""Retain `data` in a new `BytesBody` and reset the read cursor to the start."""
function BytesBody(data::T) where {T<:AbstractVector{UInt8}}
    return BytesBody{T}(data, 1, false)
end

# `copyto!` out of string-backed bytes runs an alias check on every block, and
# that check hashes the whole backing string because `objectid(::String)` is
# content-based. Copy through a non-owning array while the owner stays rooted,
# so the copy is linear. The array must not escape `f`.
_with_body_bytes(f::F, data) where {F} = f(data)
const _StringBodyBytes = Base.CodeUnits{UInt8,<:Union{String,SubString{String}}}
function _with_body_bytes(f::F, data::Union{_StringBodyBytes,SubArray{UInt8,1,<:_StringBodyBytes,Tuple{UnitRange{Int}},true}}) where {F}
    GC.@preserve data begin
        bytes = unsafe_wrap(Vector{UInt8}, pointer(data), length(data); own=false)
        return f(bytes)
    end
end

function Base.String(body::BytesBody)
    remaining = (length(body.data) - body.next_index) + 1
    remaining <= 0 && return ""
    bytes = Vector{UInt8}(undef, remaining)
    copyto!(bytes, 1, body.data, body.next_index, remaining)
    return String(bytes)
end

@inline function Base.length(body::BytesBody)::Int
    return max(0, (length(body.data) - body.next_index) + 1)
end

Base.isempty(body::BytesBody)::Bool = length(body) == 0
Base.eltype(::Type{<:BytesBody}) = UInt8
Base.IteratorSize(::Type{<:BytesBody}) = Base.HasLength()
Base.IteratorEltype(::Type{<:BytesBody}) = Base.HasEltype()
Base.firstindex(::BytesBody) = 1
Base.lastindex(body::BytesBody) = length(body)

function Base.getindex(body::BytesBody, i::Integer)::UInt8
    index = Int(i)
    1 <= index <= length(body) || throw(BoundsError(body, i))
    return @inbounds body.data[body.next_index + index - 1]
end

function Base.iterate(body::BytesBody, state::Int=body.next_index)
    state > length(body.data) && return nothing
    return @inbounds(body.data[state]), state + 1
end

function Base.copy(body::BytesBody)::Vector{UInt8}
    remaining = length(body)
    remaining == 0 && return UInt8[]
    bytes = Vector{UInt8}(undef, remaining)
    copyto!(bytes, 1, body.data, body.next_index, remaining)
    return bytes
end

Base.convert(::Type{Vector{UInt8}}, body::BytesBody) = copy(body)
(::Type{Array})(body::BytesBody) = copy(body)
(::Type{Array{UInt8}})(body::BytesBody) = copy(body)
(::Type{Vector{UInt8}})(body::BytesBody) = copy(body)

Base.String(::EmptyBody) = ""

# The same collection view as an empty `BytesBody`, so code such as
# `isempty(req.body)` works whether or not the request had a body.
Base.length(::EmptyBody) = 0
Base.isempty(::EmptyBody) = true
Base.eltype(::Type{EmptyBody}) = UInt8
Base.firstindex(::EmptyBody) = 1
Base.lastindex(::EmptyBody) = 0
Base.getindex(body::EmptyBody, i::Integer) = throw(BoundsError(body, i))
Base.iterate(::EmptyBody, state=nothing) = nothing
Base.copy(::EmptyBody) = UInt8[]
Base.convert(::Type{Vector{UInt8}}, ::EmptyBody) = UInt8[]
(::Type{Array})(::EmptyBody) = UInt8[]
(::Type{Array{UInt8}})(::EmptyBody) = UInt8[]
(::Type{Vector{UInt8}})(::EmptyBody) = UInt8[]

"""
    CallbackBody(read_cb, close_cb)

A body produced by a function. `read_cb(dst::Vector{UInt8})` fills the start of
`dst` and returns the number of bytes written, or `0` at the end of the body.
`close_cb()` runs once, when the body is closed. A `CallbackBody` can be read
only once.
"""
mutable struct CallbackBody{R,C} <: AbstractBody
    read_cb::R
    close_cb::C
    @atomic closed::Bool
end

function CallbackBody(read_cb::R, close_cb::C) where {R,C}
    return CallbackBody{R,C}(read_cb, close_cb, false)
end

@inline _compat_body_arg(::Nothing) = EmptyBody()
@inline _compat_body_arg(body::AbstractBody) = body
@inline _compat_body_arg(body::AbstractVector{UInt8}) = BytesBody(body)
# Request bodies alias a `String`'s bytes instead of copying them; this is safe
# because strings are immutable and body writers only read.
@inline _compat_body_arg(body::AbstractString) = BytesBody(codeunits(String(body)))

@inline _compat_body_length(::Nothing)::Int64 = Int64(0)
@inline _compat_body_length(::EmptyBody)::Int64 = Int64(0)
@inline _compat_body_length(body::BytesBody)::Int64 = Int64(max(0, length(body.data) - body.next_index + 1))
@inline _compat_body_length(body::AbstractVector{UInt8})::Int64 = Int64(length(body))
@inline _compat_body_length(body::AbstractString)::Int64 = Int64(ncodeunits(body))
@inline _compat_body_length(::AbstractBody)::Int64 = Int64(-1)

function _compat_body_arg(body)
    throw(ArgumentError("compat Request/Response constructors only support `nothing`, `HTTP.AbstractBody`, `AbstractString`, or `AbstractVector{UInt8}` bodies"))
end

@inline _response_body_arg(::Nothing) = EmptyBody()
@inline _response_body_arg(body::AbstractBody) = body
@inline _response_body_arg(body::AbstractVector{UInt8}) = body
# Responses keep `String` and `AbstractVector{UInt8}` bodies as given. They have
# no read cursor, so one `Response` can be sent any number of times (#1333).
# Requests wrap them in `BytesBody` because `Request` requires an `AbstractBody`.
@inline _response_body_arg(body::AbstractString) = String(body)
_response_body_arg(body) = _compat_body_arg(body)

"""
    body_closed(body) -> Bool

Return `true` once [`body_close!`](@ref) has closed `body`. Reading a body to
the end does not close it.
"""
function body_closed(::EmptyBody)::Bool
    return false
end

function body_closed(body::BytesBody)::Bool
    return @atomic :acquire body.closed
end

function body_closed(body::CallbackBody)::Bool
    return @atomic :acquire body.closed
end

"""
    body_read!(body, dst) -> Int

Read up to `length(dst)` bytes of `body` into `dst` and return how many were
read, or `0` at the end of the body.
"""
function body_read!(::EmptyBody, dst::AbstractVector{UInt8})::Int
    _ = dst
    return 0
end

function body_read!(body::BytesBody, dst::AbstractVector{UInt8})::Int
    body_closed(body) && return 0
    isempty(dst) && return 0
    available = (length(body.data) - body.next_index) + 1
    available <= 0 && return 0
    n = min(length(dst), available)
    start = body.next_index
    _with_body_bytes(body.data) do bytes
        copyto!(dst, 1, bytes, start, n)
    end
    body.next_index += n
    return n
end

function body_read!(body::CallbackBody, dst::Vector{UInt8})::Int
    body_closed(body) && return 0
    n = Int(body.read_cb(dst))
    n < 0 && throw(ProtocolError("body read callback returned negative byte count"))
    n <= length(dst) || throw(ProtocolError("body read callback exceeded destination buffer length"))
    return n
end

"""
    body_close!(body)

Close `body` and release what it holds. Closing a closed body does nothing, so
it is safe to call in a `finally` block.
"""
function body_close!(::EmptyBody)
    return nothing
end

function body_close!(body::BytesBody)
    @atomic :release body.closed = true
    return nothing
end

function body_close!(body::CallbackBody)
    was_closed = body_closed(body)
    was_closed && return nothing
    @atomic :release body.closed = true
    body.close_cb()
    return nothing
end

@inline _body_immediately_empty(::AbstractBody)::Bool = false
@inline _body_immediately_empty(::EmptyBody)::Bool = true
@inline _body_uses_eof_framing(::AbstractBody)::Bool = false

"""
    Request(method, target; headers=Headers(), body=nothing, trailers=Headers(),
            host=nothing, content_length=-1, proto_major=1, proto_minor=1,
            close=false, context=RequestContext(), copyheaders=true)
    Request(method, target, headers[, body])

An HTTP request: what a server handler receives, and what the client sends.

- `headers`, `trailers`: anything [`Headers`](@ref) accepts. They are copied
  unless `copyheaders = false` and they are `Headers` collections; the request
  then uses them directly, so do not touch them while the request is in use.
- `body`: a `String`, a byte vector, an [`AbstractBody`](@ref), or `nothing`.
- `host`: the authority sent as the HTTP/1 `Host` header or HTTP/2
  `:authority`.
- `content_length`: the body length in bytes. `-1` computes it for a
  `String`, byte-vector, or empty body, and means unknown for other bodies.
- `proto_major`, `proto_minor`: the HTTP version.
- `close`: close the connection after this request.
- `context`: the request's [`RequestContext`](@ref).

`req.context` returns the context's application data as a `Dict{Symbol,Any}`;
use [`get_request_context`](@ref) for the `RequestContext` itself.
"""
mutable struct Request{B<:AbstractBody}
    method::String
    target::String
    headers::Headers
    trailers::Headers
    body::B
    host::Union{Nothing,String}
    content_length::Int64
    proto_major::UInt8
    proto_minor::UInt8
    close::Bool
    context::RequestContext
end

Request() = _request_nocopy("", "", Headers(), Headers(), EmptyBody(), nothing, Int64(-1), UInt8(1), UInt8(1), false, RequestContext())

# `copyheaders=false` adopts an existing `Headers` collection without copying it.
# Every other input becomes a new collection either way.
function _request_headers(headers, copyheaders::Bool)::Headers
    headers isa Headers && return copyheaders ? copy(headers) : headers
    return mkheaders(headers)
end

function Request(
    method::AbstractString,
    target::AbstractString;
    headers=Headers(),
    trailers=Headers(),
    copyheaders::Bool=true,
    body=EmptyBody(),
    host::Union{Nothing,AbstractString}=nothing,
    content_length::Integer=Int64(-1),
    proto_major::Integer=1,
    proto_minor::Integer=1,
    close::Bool=false,
    context::RequestContext=RequestContext(),
)
    isempty(method) && throw(ArgumentError("method must not be empty"))
    isempty(target) && throw(ArgumentError("target must not be empty"))
    content_length < -1 && throw(ArgumentError("content_length must be >= -1"))
    (proto_major < 0 || proto_major > typemax(UInt8)) && throw(ArgumentError("proto_major must fit in UInt8"))
    (proto_minor < 0 || proto_minor > typemax(UInt8)) && throw(ArgumentError("proto_minor must fit in UInt8"))
    host_s = host === nothing ? nothing : String(host)
    actual_body = _compat_body_arg(body)
    actual_content_length = content_length < 0 ? _compat_body_length(body) : Int64(content_length)
    return Request{typeof(actual_body)}(
        String(method),
        String(target),
        _request_headers(headers, copyheaders),
        _request_headers(trailers, copyheaders),
        actual_body,
        host_s,
        actual_content_length,
        UInt8(proto_major),
        UInt8(proto_minor),
        close,
        context,
    )
end

function Request(
    method::AbstractString,
    target::AbstractString,
    headers;
    version=nothing,
    url=nothing,
    responsebody=nothing,
    parent=nothing,
    context=nothing,
)
    _ = url
    _ = responsebody
    _ = parent
    proto_major, proto_minor = _compat_proto_version(version)
    return Request(
        method,
        target;
        headers=headers,
        proto_major=proto_major,
        proto_minor=proto_minor,
        context=_compat_request_context(context),
    )
end

function Request(
    method::AbstractString,
    target::AbstractString,
    headers,
    body;
    version=nothing,
    url=nothing,
    responsebody=nothing,
    parent=nothing,
    context=nothing,
)
    _ = url
    _ = responsebody
    _ = parent
    proto_major, proto_minor = _compat_proto_version(version)
    return Request(
        method,
        target;
        headers=headers,
        body=_compat_body_arg(body),
        proto_major=proto_major,
        proto_minor=proto_minor,
        context=_compat_request_context(context),
    )
end

@inline function _request_nocopy(
    method::String,
    target::String,
    headers::Headers,
    trailers::Headers,
    body::B,
    host::Union{Nothing,String},
    content_length::Int64,
    proto_major::UInt8,
    proto_minor::UInt8,
    close::Bool,
    context::RequestContext,
)::Request{B} where {B<:AbstractBody}
    return Request{B}(
        method,
        target,
        headers,
        trailers,
        body,
        host,
        content_length,
        proto_major,
        proto_minor,
        close,
        context,
    )
end

"""
    get_request_context(request) -> RequestContext

Return the [`RequestContext`](@ref) of `request`, which holds its cancellation
state and deadline. `request.context` returns only the context's application
data.
"""
@inline get_request_context(request::Request)::RequestContext = getfield(request, :context)

@inline function _request_with_context(
    request::Request{B},
    context::RequestContext,
)::Request{B} where {B<:AbstractBody}
    return _request_nocopy(
        request.method,
        request.target,
        request.headers,
        request.trailers,
        request.body,
        request.host,
        request.content_length,
        request.proto_major,
        request.proto_minor,
        request.close,
        context,
    )
end

function Base.getproperty(request::Request, field::Symbol)
    field === :context && return _request_context_metadata!(getfield(request, :context))
    field === :version && return VersionNumber(Int(getfield(request, :proto_major)), Int(getfield(request, :proto_minor)))
    return getfield(request, field)
end

"""
    Response(status, [body]; headers=Headers(), reason="", trailers=Headers(),
             content_length=-1, proto_major=1, proto_minor=1, close=false,
             request=nothing)
    Response(status, headers, body)
    Response(body)

An HTTP response: what a server handler returns, and what the client returns.

`body`, passed by position or as a keyword, may be a `String`, a byte vector,
an [`AbstractBody`](@ref), or `nothing`. A `String` or byte vector is stored as
is, so one `Response` can be returned for many requests. `content_length`
defaults to the length of such a body. `request` is the request that produced
the response. `Response(body)` uses status 200.

A client response also has `response.url`, the final URL after redirects.
"""
mutable struct Response{B}
    status::Int
    reason::String
    headers::Headers
    trailers::Headers
    body::B
    content_length::Int64
    proto_major::UInt8
    proto_minor::UInt8
    close::Bool
    request::Union{Nothing,Request}
    request_url::Union{Nothing,String}
    previous::Union{Nothing,Response}
    redirect_count::Int
end

# Check the body before committing a response head to the wire: single-use
# bodies must be unsent, and a body of known size must match its Content-Length.
function _check_response_body_unsent(response::Response, request=response.request)::Nothing
    _body_allowed_for_status(response.status) || return nothing
    request !== nothing && request.method == "HEAD" && return nothing
    body = response.body
    declared = response.content_length
    # Chunked framing ignores the declared length.
    if body isa Union{AbstractString,AbstractVector{UInt8},EmptyBody} && declared >= 0 && !hasheader(response.headers, "Transfer-Encoding")
        actual = body isa AbstractString ? ncodeunits(body) : body isa EmptyBody ? 0 : length(body)
        actual == declared || throw(ProtocolError("response body length $actual does not match Content-Length $declared", _PROTOCOL_ERROR_RESPONSE_LENGTH))
        return nothing
    end
    declared == 0 && return nothing
    if body isa Union{BytesBody,CallbackBody} && body_closed(body)
        throw(ArgumentError("response body is closed: use a String or Vector{UInt8} body for a reusable response"))
    end
    if body isa BytesBody && declared > length(body)
        throw(ProtocolError("response body has fewer bytes than the declared Content-Length"))
    end
    return nothing
end

struct _IncomingResponseHead
    status::Int
    reason::String
    headers::Headers
    trailers::Headers
    content_length::Int64
    proto_major::UInt8
    proto_minor::UInt8
    close::Bool
    request::Union{Nothing,Request}
    request_url::Union{Nothing,String}
    previous::Union{Nothing,Response}
    redirect_count::Int
end

struct _IncomingResponse{B<:AbstractBody}
    head::_IncomingResponseHead
    rawbody::B
end

# Default for `Response`'s `body` keyword. A singleton (rather than the
# `nobody` vector) lets inference fold the "no keyword body" check, so a
# response built from a positional body has one concrete type.
struct _NoBodyKeyword end

function Response(
    status::Integer,
    response_body::B=EmptyBody();
    body=_NoBodyKeyword(),
    reason::AbstractString="",
    headers=(),
    trailers=(),
    content_length::Integer=Int64(-1),
    proto_major::Integer=1,
    proto_minor::Integer=1,
    close::Bool=false,
    request::Union{Nothing,Request}=nothing,
    request_url::Union{Nothing,AbstractString}=nothing,
    previous::Union{Nothing,Response}=nothing,
    redirect_count::Integer=0,
) where {B}
    positional = body isa _NoBodyKeyword || body === nobody
    actual_body = positional ? _response_body_arg(response_body) : _response_body_arg(body)
    actual_content_length = if content_length < 0
        positional ? _compat_body_length(response_body) : _compat_body_length(body)
    else
        Int64(content_length)
    end
    status < 0 && throw(ArgumentError("status must be >= 0"))
    content_length < -1 && throw(ArgumentError("content_length must be >= -1"))
    redirect_count < 0 && throw(ArgumentError("redirect_count must be >= 0"))
    (proto_major < 0 || proto_major > typemax(UInt8)) && throw(ArgumentError("proto_major must fit in UInt8"))
    (proto_minor < 0 || proto_minor > typemax(UInt8)) && throw(ArgumentError("proto_minor must fit in UInt8"))
    return Response{typeof(actual_body)}(
        Int(status),
        String(reason),
        headers === () ? Headers() : _own_headers(headers),
        trailers === () ? Headers() : _own_headers(trailers),
        actual_body,
        actual_content_length,
        UInt8(proto_major),
        UInt8(proto_minor),
        close,
        request,
        request_url === nothing ? nothing : String(request_url),
        previous,
        Int(redirect_count),
    )
end

Response() = Response(0)

Response(body::AbstractString) = Response(200, body)
Response(body::AbstractVector{UInt8}) = Response(200, body)

function Response(
    status::Integer,
    headers,
    body;
    version=nothing,
    request=nothing,
)
    proto_major, proto_minor = _compat_proto_version(version)
    return Response(
        status,
        _response_body_arg(body);
        headers=headers,
        request=request,
        proto_major=proto_major,
        proto_minor=proto_minor,
    )
end

function Response(
    status::Integer,
    headers::Headers;
    body=nobody,
    request=nothing,
    version=nothing,
)
    proto_major, proto_minor = _compat_proto_version(version)
    compat_body = _response_body_arg(body)
    return Response(
        status,
        compat_body;
        headers=headers,
        request=request,
        proto_major=proto_major,
        proto_minor=proto_minor,
    )
end

function Response(
    status::Integer,
    headers::AbstractDict;
    body=nobody,
    request=nothing,
    version=nothing,
)
    proto_major, proto_minor = _compat_proto_version(version)
    compat_body = _response_body_arg(body)
    return Response(
        status,
        compat_body;
        headers=headers,
        request=request,
        proto_major=proto_major,
        proto_minor=proto_minor,
    )
end

function Response(
    status::Integer,
    headers::Tuple;
    body=nobody,
    request=nothing,
    version=nothing,
)
    proto_major, proto_minor = _compat_proto_version(version)
    compat_body = _response_body_arg(body)
    return Response(
        status,
        compat_body;
        headers=headers,
        request=request,
        proto_major=proto_major,
        proto_minor=proto_minor,
    )
end

function Response(
    status::Integer,
    headers::AbstractVector{<:Pair};
    body=nobody,
    request=nothing,
    version=nothing,
)
    proto_major, proto_minor = _compat_proto_version(version)
    compat_body = _response_body_arg(body)
    return Response(
        status,
        compat_body;
        headers=headers,
        request=request,
        proto_major=proto_major,
        proto_minor=proto_minor,
    )
end

function Response(
    status::Integer,
    headers::AbstractVector{<:Tuple};
    body=nobody,
    request=nothing,
    version=nothing,
)
    all(item -> length(item) == 2, headers) || throw(ArgumentError("invalid header list for compat Response constructor"))
    proto_major, proto_minor = _compat_proto_version(version)
    compat_body = _response_body_arg(body)
    return Response(
        status,
        compat_body;
        headers=headers,
        request=request,
        proto_major=proto_major,
        proto_minor=proto_minor,
    )
end

@inline function _response_nocopy_exact(
    status::Int,
    reason::String,
    headers::Headers,
    trailers::Headers,
    body::B,
    content_length::Int64,
    proto_major::UInt8,
    proto_minor::UInt8,
    close::Bool,
    request::Union{Nothing,Request},
    request_url::Union{Nothing,String},
    previous::Union{Nothing,Response},
    redirect_count::Int,
)::Response{B} where {B}
    return Response{B}(
        status,
        reason,
        headers,
        trailers,
        body,
        content_length,
        proto_major,
        proto_minor,
        close,
        request,
        request_url,
        previous,
        redirect_count,
    )
end

header(message::Union{Request,Response}, key::AbstractString, default="") =
    header(message.headers, key, default)

headers(message::Union{Request,Response}, key::AbstractString)::Vector{String} =
    headers(message.headers, key)

hasheader(message::Union{Request,Response}, key::AbstractString)::Bool =
    hasheader(message.headers, key)

hasheader(message::Union{Request,Response}, key::AbstractString, value::AbstractString)::Bool =
    hasheader(message.headers, key, value)

headercontains(message::Union{Request,Response}, key::AbstractString, value::AbstractString)::Bool =
    headercontains(message.headers, key, value)

function setheader(message::Union{Request,Response}, header::Pair)
    setheader(message.headers, header)
    return message
end

function setheader(message::Union{Request,Response}, key::AbstractString, value::AbstractString)
    setheader(message.headers, key, value)
    return message
end

function defaultheader!(message::Union{Request,Response}, header::Pair)
    defaultheader!(message.headers, header)
    return message
end

function appendheader(message::Union{Request,Response}, header::Pair)
    appendheader(message.headers, header)
    return message
end

function appendheader(message::Union{Request,Response}, key::AbstractString, value::AbstractString)
    appendheader(message.headers, key, value)
    return message
end

function removeheader(message::Union{Request,Response}, key::AbstractString)
    removeheader(message.headers, key)
    return message
end

Base.getindex(message::Union{Request,Response}, key::AbstractString) = header(message, key)
Base.get(message::Union{Request,Response}, key::AbstractString, default) = get(message.headers, key, default)
Base.haskey(message::Union{Request,Response}, key::AbstractString) = haskey(message.headers, key)

function Base.getproperty(response::Response, field::Symbol)
    field === :url && return getfield(response, :request_url)
    field === :status_code && return getfield(response, :status)
    field === :version && return VersionNumber(Int(getfield(response, :proto_major)), Int(getfield(response, :proto_minor)))
    return getfield(response, field)
end

function _streaming_response(incoming::_IncomingResponse)
    head = incoming.head
    return _response_nocopy_exact(
        head.status,
        head.reason,
        head.headers,
        head.trailers,
        incoming.rawbody,
        head.content_length,
        head.proto_major,
        head.proto_minor,
        head.close,
        head.request,
        head.request_url,
        head.previous,
        head.redirect_count,
    )
end
