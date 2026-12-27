# One runner polls, reads, calls the handler and writes. It can lose the loop
# only during the handler. A standby on its thread runs if the handler yields.
# A monitor can take over a CPU-bound handler from another free thread.
module _EventLoop

import ..HTTP
using Reseau: TCP, IOPoll, SocketOps
using Reseau.IOPoll: EPOLLIN, EPOLL_CTL_ADD, EPOLL_CTL_DEL, EpollEvent

const NEVER = typemax(Int64)
const MAX_SPARES = 16
const MSG_NOSIGNAL = Cint(0x4000)
const POLLING = 0

# The polling task alone may touch the raw socket or change its epoll
# registration. Once transferred to Reseau, only the connection task uses
# the socket, through tracked. Nothing ever returns to the raw fd.
mutable struct Connection
    const fd::Cint
    deadline::Int64
    first::Bool
    tracked::Union{Nothing,HTTP._ServerConn}
end
Connection(fd) = Connection(fd, NEVER, true, nothing)

# Scratch space stays with the task even when another task takes the loop.
# detached tells teardown which tasks may outlive a forced close.
mutable struct Runner
    const input::Vector{UInt8}
    const output::Vector{UInt8}
    const wake::Base.Event
    @atomic detached::Bool
    tid::Int
    task::Task
    Runner() = new(Vector{UInt8}(undef, HTTP._CONN_READER_DEFAULT_BUFFER_BYTES),
        sizehint!(UInt8[], 4096), Base.Event(true), false, 0)
end

mutable struct Loop{F}
    const server::HTTP.Server{F}
    const control::HTTP._LoopControl
    const listener::TCP.Listener
    const listening::Cint
    const epoll::Cint
    const wakeup::Cint
    const doorbell::IOPoll.FD
    const connections::Dict{Cint,Connection}
    const events::Vector{EpollEvent}
    next::Int
    ready::Int
    alarm::Int64
    accept_delay_s::Float64
    draining::Bool
    # A positive request number publishes current and owner. Exactly one
    # of the owner, standby or monitor can exchange that number for POLLING.
    @atomic request::Int
    requests::Int
    current::Union{Nothing,Connection}
    owner::Union{Nothing,Runner}
    # Only the runner still named here can claim a yielded request. A
    # migration can leave a previously scheduled standby on the old thread.
    @atomic standby::Union{Nothing,Runner}
    const runners::Vector{Runner}
    const spares::Vector{Vector{Runner}}
    # done releases the standby tasks and lets the monitor begin teardown.
    @atomic done::Bool
end

check(n, op) = n == -1 ? throw(SystemError(op, Int(Base.Libc.errno()))) : n
epoll_create() = check(@ccall(epoll_create1(IOPoll.EPOLL_CLOEXEC::Cint)::Cint), "epoll_create1")

function watch(epoll::Cint, fd::Cint, add::Bool)
    event = Ref(IOPoll._make_epoll_event(EPOLLIN, UInt64(fd)))
    op = add ? EPOLL_CTL_ADD : EPOLL_CTL_DEL
    check(@ccall(epoll_ctl(epoll::Cint, op::Cint, fd::Cint, event::Ref{EpollEvent})::Cint), "epoll_ctl")
    return nothing
end

function signal(fd::Cint, writing::Bool)
    counter = Ref{UInt64}(1)
    GC.@preserve counter begin
        ptr = Ptr{UInt8}(Base.unsafe_convert(Ptr{UInt64}, counter))
        writing ? SocketOps.write_once!(fd, ptr, UInt(8)) : SocketOps.read_once!(fd, ptr, UInt(8))
    end
    return nothing
end

function Loop(server::HTTP.Server{F}, control, listener) where {F}
    epoll = epoll_create()
    wakeup = Cint(-1)
    doorbell = nothing
    try
        flags = IOPoll.EFD_NONBLOCK | IOPoll.EFD_CLOEXEC
        wakeup = check(@ccall(eventfd(0::Cuint, flags::Cint)::Cint), "eventfd")
        watch(epoll, wakeup, true)
        listening = IOPoll._with_fd_ref(listener.fd.pfd) do fd
            watch(epoll, fd, true)
            fd
        end
        # Reseau watches this second epoll set. It is empty under load, so
        # ready clients don't wake both the runner and the shared poller.
        doorbell = IOPoll.FD(epoll_create(); is_stream=false, zero_read_is_eof=false)
        IOPoll.register!(doorbell)
        return Loop{F}(server, control, listener, listening, epoll, wakeup, doorbell,
            Dict{Cint,Connection}(), Vector{EpollEvent}(undef, 128), 0, 0, NEVER, 0.0, false,
            POLLING, 0, nothing, nothing, nothing, Runner[], [Runner[] for _ in 1:Threads.maxthreadid()],
            false)
    catch
        doorbell === nothing || close(doorbell)
        wakeup >= 0 && SocketOps.close_socket_nothrow(wakeup)
        SocketOps.close_socket_nothrow(epoll)
        rethrow()
    end
end

# Permanent transfer to Reseau. Remove the fd from the loop before registering
# it with the shared poller. Publish it to close/forceclose before scheduling.
function adopt!(loop, c, state=HTTP._ConnState.ACTIVE)
    watch(loop.epoll, c.fd, false)
    delete!(loop.connections, c.fd)
    parent = loop.listener.fd
    child = TCP._new_netfd(c.fd; family=parent.family, sotype=parent.sotype, net=parent.net, is_connected=true)
    try
        IOPoll.register!(child.pfd)
        TCP._set_local_addr!(child)
        TCP._set_remote_addr!(child)
        tracked = HTTP._ServerConn(TCP.Conn(child), ReentrantLock(), nothing, state, floor(Int64, time()))
        HTTP._track_conn!(loop.server, tracked)
        c.tracked = tracked
    catch
        HTTP.@try_ignore close(child)
    end
    return nothing
end

function promote!(loop, c, task::Task, mine::Bool=true; state=HTTP._ConnState.ACTIVE)
    mine && adopt!(loop, c, state)
    task.sticky = false
    schedule(task)
    return mine
end

function drop!(loop, c)
    delete!(loop.connections, c.fd)
    SocketOps.close_socket_nothrow(c.fd)
    return nothing
end

function fallback!(loop, c, prefix)
    server = loop.server
    task = @task begin
        tracked = c.tracked
        if tracked !== nothing
            conn = tracked.conn::TCP.Conn
            try
                c.deadline == NEVER || HTTP._set_read_deadline!(conn, c.deadline)
            catch
                HTTP._finalize_server_conn!(server, tracked)
                return nothing
            end
            if c.first
                HTTP._serve_conn!(server, tracked, conn, prefix)
            else
                HTTP._serve_h1_conn!(server, tracked, HTTP._ServerPrefaceConn(prefix, conn), true)
            end
        end
    end
    # Only the regular reader knows when the first head is complete. Until
    # then graceful shutdown must be able to retire a stalled connection.
    promote!(loop, c, task; state=HTTP._ConnState.NEW)
end

# A task packages the concrete response type for the regular writer. It runs
# once the owner has supplied the socket, or just releases the body if a
# forced close won the race. Never repeat the handler or resend a partial head.
function resume!(f::F, server, c) where {F}
    tracked = c.tracked
    if tracked === nothing
        f(nothing)
        return nothing
    end
    keep = false
    try
        keep = f(tracked) && !HTTP._server_shutting_down(server)
    catch err
        HTTP._is_conn_write_error(err) || rethrow()
    finally
        keep || HTTP._finalize_server_conn!(server, tracked)
    end
    keep && HTTP._serve_h1_conn!(server, tracked, tracked.conn::TCP.Conn, false, nothing, true)
    return nothing
end

function response_task(server, c, request, response)
    return @task begin
        tracked = c.tracked
        if tracked === nothing
            response isa HTTP.Response && HTTP._close_response_body!(response)
        else
            # Only the request metadata is needed to write the response. A
            # buffered BytesBody would widen the reader's request union beyond
            # the types that juliac can dispatch statically.
            metadata = HTTP._stream_request_metadata(request)
            HTTP._serve_h1_conn!(server, tracked, tracked.conn::TCP.Conn, false, (metadata, response))
        end
    end
end

# A handler can throw any Julia value. Give the task a fixed capture type
# so juliac can resolve its constructor without knowing the exception type.
struct HandlerFailure{B}
    exception::Any
    backtrace::B
end

function error_task(server, c, request=nothing, failure=nothing)
    return @task resume!(server, c) do tracked
        tracked === nothing && return false
        failure === nothing || HTTP._log_handler_error(failure.exception, failure.backtrace, request, tracked.conn)
        HTTP._try_write_server_error!(tracked.conn, request, request === nothing ? 408 : 500)
        return false
    end
end

function finish_write!(loop, c, bytes, sent, deadline, closing)
    server = loop.server
    rest = bytes[sent+1:end]
    task = @task resume!(server, c) do tracked
        tracked === nothing && return false
        HTTP._set_write_deadline!(tracked.conn, deadline)
        write(tracked.conn, rest)
        HTTP._clear_deadlines!(server, tracked.conn)
        return !closing
    end
    promote!(loop, c, task)
end

@inline function deadline!(loop, c, timeout)
    c.deadline = timeout > 0 ? HTTP._deadline_after(timeout) : NEVER
    loop.alarm = min(loop.alarm, c.deadline)
end

function send!(loop, c, bytes, closing)
    server = loop.server
    deadline = HTTP._server_write_deadline_ns(server)
    n = GC.@preserve bytes SocketOps.send_to!(c.fd, pointer(bytes), UInt(length(bytes)), MSG_NOSIGNAL)
    if n < 0
        Base.Libc.errno() == Base.Libc.EAGAIN || return drop!(loop, c)
        n = 0
    end
    n < length(bytes) && return finish_write!(loop, c, bytes, n, deadline, closing)
    (closing || loop.draining) && return drop!(loop, c)
    c.first = false
    deadline!(loop, c, server.idle_timeout_ns > 0 ? server.idle_timeout_ns : server.read_timeout_ns)
    return nothing
end

# If another runner won the loop it is registering this connection with
# Reseau. The event publishes tracked to this task, even when the handler
# finished before the registration did.
@inline function retain!(loop, me, number)
    _, mine = @atomicreplace loop.request number => POLLING
    if !mine
        wait(me.wake)
        @atomic me.detached = false
    end
    return mine
end

# Returns false if another task now owns the batch, including the next index.
function serve!(loop, me, c)::Bool
    input = me.input
    n = GC.@preserve input SocketOps.read_once!(c.fd, pointer(input), UInt(length(input)))
    if n <= 0
        n < 0 && Base.Libc.errno() == Base.Libc.EAGAIN || drop!(loop, c)
        return true
    end
    server = loop.server
    if !c.first
        header_limit = server.read_header_timeout_ns > 0 ? server.read_header_timeout_ns : server.read_timeout_ns
        deadline!(loop, c, header_limit)
    end
    request = HTTP._scan_request(input, n, server.max_header_bytes, server.max_body_bytes)
    # A fully buffered body must still pass the configured body deadline.
    if request === nothing || (request.content_length > 0 && server.read_timeout_ns > 0)
        fallback!(loop, c, input[1:n])
        return true
    end
    return handle!(loop, me, c, request)
end

# Specialize on the body before creating tasks that capture the request.
function handle!(loop, me, c, request::HTTP.Request{B})::Bool where {B}
    server = loop.server
    standby = @atomic :acquire loop.standby
    (standby === nothing || standby.tid != Threads.threadid()) && queue_standby!(loop)
    number = loop.requests += 1
    loop.current = c
    @atomic :release loop.request = number
    response = try
        HTTP._call_request_handler(server, request)
    catch err
        task = error_task(server, c, request, HandlerFailure(err, catch_backtrace()))
        return promote!(loop, c, task, retain!(loop, me, number))
    end
    mine = retain!(loop, me, number)
    if mine && response isa HTTP.Response && !HTTP._is_head_request(request)
        empty!(me.output)
        small = try
            HTTP._append_small_reply!(me.output, response)
        catch err
            task = error_task(server, c, request, HandlerFailure(err, catch_backtrace()))
            return promote!(loop, c, task)
        end
        if small
            send!(loop, c, me.output, HTTP._request_wants_close(request))
            return true
        end
    end
    return promote!(loop, c, response_task(server, c, request, response), mine)
end

# A connection whose handler blocked stays with the regular server. A client
# doing repeated I/O then pays for the handover only on its first wait.
# The winner owns the batch and the old runner's socket. Register that socket
# before resuming polling, so shutdown cannot miss a connection in transit.
function take_loop!(loop, number)
    _, won = @atomicreplace loop.request number => POLLING
    won || return false
    old = loop.owner::Runner
    @atomic old.detached = true
    @atomic loop.standby = nothing
    adopt!(loop, loop.current::Connection)
    notify(old.wake)
    return true
end

# Only the owner adds tasks. A standby is pinned until it takes the loop.
# Each spare list is accessed only on its own thread, without yielding.
function track!(loop, me)
    runners = loop.runners
    length(runners) >= MAX_SPARES && filter!(r -> !istaskdone(r.task), runners)
    push!(runners, me)
    return me
end

function start_runner!(loop)
    me = Runner()
    me.task = @task run_loop(loop, me)
    me.task.sticky = false
    track!(loop, me)
    schedule(me.task)
end

function stand_by(loop, me)
    while !(@atomic :acquire loop.done)
        number = @atomic loop.request
        _, chosen = @atomicreplace loop.standby me => nothing
        if chosen && number > 0 && take_loop!(loop, number)
            run_loop(loop, me)
            (@atomic :acquire loop.done) && return nothing
            current_task().sticky = true
            me.tid = Threads.threadid()
        end
        spares = loop.spares[me.tid]
        length(spares) < MAX_SPARES || return nothing
        push!(spares, me)
        wait(me.wake)
    end
    return nothing
end

@noinline function queue_standby!(loop)
    tid = Threads.threadid()
    spares = loop.spares[tid]
    if isempty(spares)
        s = Runner()
        s.tid = tid
        s.task = let runner = s
            @task stand_by(loop, runner)
        end
        ccall(:jl_set_task_tid, Cint, (Any, Cint), s.task, tid - 1)
        track!(loop, s)
    else
        s = pop!(spares)
    end
    @atomic :release loop.standby = s
    istaskstarted(s.task) ? notify(s.wake) : schedule(s.task)
    return nothing
end

# Only a request seen on two successive ticks can lose the loop to the
# monitor. The awake count parks the monitor when every loop waits for I/O.
function monitor(loops, control)
    last = zeros(Int, length(loops))
    while true
        (@atomic control.awake) == 0 && wait(control.wake)
        IOPoll.sleep(0.002)
        active = false
        for (i, loop) in enumerate(loops)
            (@atomic :acquire loop.done) && continue
            active = true
            number = @atomic loop.request
            if number > 0 && number == last[i] && take_loop!(loop, number)
                start_runner!(loop)
                number = 0
            end
            last[i] = number
        end
        active || return nothing
    end
end

function accept_ready!(loop)
    server = loop.server
    try
        # All loops share the Reseau listener. Its reference protects accept
        # against concurrent close and descriptor reuse. Bound each batch.
        IOPoll._with_fd_ref(loop.listener.fd.pfd) do listening
            for _ in 1:16
                (@atomic :acquire loop.control.stop) == 0 || break
                fd, _, err = SocketOps.try_accept_socket(listening)
                if fd < 0
                    err == Base.Libc.EAGAIN && break
                    TCP._is_accept_retry_errno(err) && continue
                    throw(SystemError("accept", Int(err)))
                end
                HTTP.@try_ignore SocketOps.set_sockopt_int(fd, SocketOps.IPPROTO_TCP, SocketOps.TCP_NODELAY, 1)
                HTTP.@try_ignore SocketOps.set_sockopt_int(fd, SocketOps.SOL_SOCKET, SocketOps.SO_KEEPALIVE, 1)
                try
                    watch(loop.epoll, fd, true)
                catch
                    SocketOps.close_socket_nothrow(fd)
                    rethrow()
                end
                loop.accept_delay_s = 0.0
                c = Connection(fd)
                loop.connections[fd] = c
                deadline!(loop, c, server.read_header_timeout_ns > 0 ? server.read_header_timeout_ns : server.read_timeout_ns)
            end
        end
    catch err
        err isa IOPoll.NetClosingError && return nothing
        err isa SystemError || rethrow()
        loop.accept_delay_s = HTTP._wait_after_accept_error(err, loop.accept_delay_s)
    end
    return nothing
end

# Sweep only when the earliest deadline passes. Moving a deadline later
# doesn't require a timer operation. Reseau times the wait on the doorbell.
function sweep!(loop, cutoff)
    now = Int64(time_ns())
    loop.alarm = cutoff
    for c in values(loop.connections)
        if now >= c.deadline
            if c.first && !loop.draining
                promote!(loop, c, error_task(loop.server, c))
            else
                drop!(loop, c)
            end
            continue
        end
        loop.alarm = min(loop.alarm, c.deadline)
    end
end

function park!(loop)
    # Adding a ready epoll set fires at once, including a stop signal
    # received between the nonblocking poll and this registration.
    doorbell = loop.doorbell
    watch(doorbell.sysfd, loop.epoll, true)
    # Closing a caller-supplied listener removes it silently from epoll.
    # Only the last loop to park needs a periodic wake to notice that close.
    last = (@atomic loop.control.awake -= 1) == 0
    deadline = last ? min(loop.alarm, HTTP._deadline_after(1_000_000_000)) : loop.alarm
    try
        IOPoll.set_read_deadline!(doorbell, deadline == NEVER ? Int64(0) : deadline)
        IOPoll.waitread(doorbell.pd)
    catch err
        err isa IOPoll.DeadlineExceededError || rethrow()
    finally
        (@atomic loop.control.awake += 1) == 1 && notify(loop.control.wake)
        watch(doorbell.sysfd, loop.epoll, false)
    end
    return nothing
end

function poll!(loop, me)
    current_task().sticky = false
    loop.owner = me
    batches = 0
    while true
        while loop.next < loop.ready
            stop = @atomic :acquire loop.control.stop
            stop != 0 && Int64(time_ns()) >= stop && return true
            loop.next += 1
            fd = IOPoll._epoll_event_data(loop.events[loop.next]) % Cint
            if fd == loop.wakeup
                signal(fd, false)
            elseif fd == loop.listening && stop == 0
                accept_ready!(loop)
            else
                c = get(loop.connections, fd, nothing)
                c === nothing && continue
                if c.deadline == NEVER || Int64(time_ns()) < c.deadline
                    serve!(loop, me, c) || return false
                end
            end
        end
        # Apply timeouts between batches. Closing a still-listed descriptor
        # mid-batch could deliver its event to a new socket with that number.
        batches += 1
        (batches & 15 == 0 || !Base.Partr.multiq_check_empty()) && yield()
        stop = @atomic :acquire loop.control.stop
        if stop == 0 && !isopen(loop.listener)
            stop!(loop.server, Int64(0))
            stop = @atomic :acquire loop.control.stop
        end
        cutoff = stop == 0 ? NEVER : stop
        now = Int64(time_ns())
        now >= cutoff && return true
        if !loop.draining && stop != 0
            loop.draining = true
            HTTP._close_listener!(loop.server)
        end
        loop.alarm = min(loop.alarm, cutoff)
        now >= loop.alarm && sweep!(loop, cutoff)
        loop.draining && isempty(loop.connections) && return true
        events = loop.events
        n = @ccall epoll_wait(loop.epoll::Cint, events::Ptr{EpollEvent}, length(events)::Cint, 0::Cint)::Cint
        n < 0 && Base.Libc.errno() == Base.Libc.EINTR && continue
        loop.ready = check(n, "epoll_wait")
        loop.next = 0
        # Finish work already readable at shutdown. Do not wait for new
        # requests or turn the shutdown grace period into a header deadline.
        n == 0 && loop.draining && return true
        n == 0 && park!(loop)
    end
end

function run_loop(loop, me)
    finished = true
    try
        finished = poll!(loop, me)
    catch
        stop!(loop.server, Int64(time_ns()))
        rethrow()
    finally
        if finished
            @atomic :release loop.done = true
            notify(loop.control.wake)
        end
    end
    return nothing
end

function close_loop!(loop)
    for me in loop.runners
        notify(me.wake)
    end
    for c in values(loop.connections)
        SocketOps.close_socket_nothrow(c.fd)
    end
    empty!(loop.connections)
    close(loop.doorbell)
    SocketOps.close_socket_nothrow(loop.wakeup)
    SocketOps.close_socket_nothrow(loop.epoll)
    return nothing
end

function wait_runners!(loop)
    for me in loop.runners
        (@atomic me.detached) || wait(me.task)
    end
    return nothing
end

function stop!(server, deadline)
    control = server.loop::HTTP._LoopControl
    @lock server.lock begin
        old = @atomic control.stop
        cutoff = deadline == 0 ? NEVER : deadline
        @atomic :release control.stop = old == 0 ? cutoff : min(cutoff, old)
        for fd in control.wakeups
            signal(fd, true)
        end
    end
    return nothing
end

function start!(server::HTTP.Server{F}, listener) where {F}
    control = HTTP._LoopControl(Cint[], 0, 0, Base.Event(true))
    server.loop = control
    loops = Loop{F}[]
    try
        for _ in 1:Threads.nthreads(:default)
            loop = Loop(server, control, listener)
            push!(loops, loop)
            push!(control.wakeups, loop.wakeup)
        end
    catch
        foreach(close_loop!, loops)
        rethrow()
    end
    return HTTP._start_server_task!(server) do ready
        HTTP._mark_server_listening!(server, listener)
        @atomic control.awake = length(loops)
        for loop in loops
            start_runner!(loop)
        end
        notify(ready)
        try
            monitor(loops, control)
        finally
            HTTP._close_listener!(server)
            @lock server.lock empty!(control.wakeups)
            foreach(close_loop!, loops)
            foreach(wait_runners!, loops)
        end
    end
end

end
