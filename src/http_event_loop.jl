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
const MOVING = -1

# Only the loop owner may touch the socket or its epoll registration. When
# detached, the handler owns reply, closing and continuation until it puts
# this object on the return queue. A continuation receives a tracked socket
# only after removal from epoll. It may never use the raw fd.
mutable struct Connection
    const fd::Cint
    deadline::Int64
    first::Bool
    detached::Bool
    watching::Bool
    closing::Bool
    reply::Vector{UInt8}
    continuation::Union{Nothing,Task}
    tracked::Union{Nothing,HTTP._ServerConn}
end

const EMPTY = UInt8[]
Connection(fd) = Connection(fd, NEVER, true, false, true, false, EMPTY, nothing, nothing)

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
    draining::Bool
    # A positive request number publishes current and owner. Exactly one
    # of the owner, standby or monitor can exchange it for POLLING or MOVING.
    @atomic request::Int
    requests::Int
    current::Union{Nothing,Connection}
    owner::Union{Nothing,Runner}
    @atomic standby::Union{Nothing,Runner}
    const runners::Vector{Runner}
    const spares::Vector{Vector{Runner}}
    # handoff protects both return queues, sleeping and the wakeup fd's
    # lifetime. pending is a hint to skip the lock on empty batches. done
    # also tells parked runners and the monitor when they may exit.
    const handoff::ReentrantLock
    returned::Vector{Connection}
    sending::Vector{Connection}
    @atomic pending::Bool
    sleeping::Bool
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
            Dict{Cint,Connection}(), Vector{EpollEvent}(undef, 128), 0, 0, NEVER, false,
            POLLING, 0, nothing, nothing, nothing, Runner[], [Runner[] for _ in 1:Threads.maxthreadid()],
            ReentrantLock(), Connection[], Connection[], false, false, false)
    catch
        doorbell === nothing || close(doorbell)
        wakeup >= 0 && SocketOps.close_socket_nothrow(wakeup)
        SocketOps.close_socket_nothrow(epoll)
        rethrow()
    end
end

# Permanent transfer to Reseau. Remove the fd from the loop before registering
# it with the shared poller. Publish it to close/forceclose before scheduling.
function promote!(loop, c, task::Task)
    c.watching && watch(loop.epoll, c.fd, false)
    delete!(loop.connections, c.fd)
    parent = loop.listener.fd
    child = TCP._new_netfd(c.fd; family=parent.family, sotype=parent.sotype, net=parent.net, is_connected=true)
    try
        IOPoll.register!(child.pfd)
        TCP._set_local_addr!(child)
        TCP._set_remote_addr!(child)
        tracked = HTTP._ServerConn(TCP.Conn(child), ReentrantLock(), nothing, HTTP._ConnState.ACTIVE, floor(Int64, time()))
        HTTP._track_conn!(loop.server, tracked)
        c.tracked = tracked
    catch
        close(child)
    end
    task.sticky = false
    schedule(task)
    return nothing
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
    promote!(loop, c, task)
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

function error_task(server, c, request, err, bt)
    return @task resume!(server, c) do tracked
        tracked === nothing && return false
        request === nothing || HTTP._log_handler_error(err, bt, request, tracked.conn)
        HTTP._try_write_server_error!(tracked.conn, request, request === nothing ? 408 : 500)
        return false
    end
end

function finish_write!(loop, c, bytes, sent, deadline)
    server = loop.server
    rest = bytes[sent+1:end]
    task = @task resume!(server, c) do tracked
        tracked === nothing && return false
        HTTP._set_write_deadline!(tracked.conn, deadline)
        write(tracked.conn, rest)
        HTTP._clear_deadlines!(server, tracked.conn)
        return !c.closing
    end
    promote!(loop, c, task)
end

@inline function deadline!(loop, c, timeout)
    c.deadline = timeout > 0 ? HTTP._deadline_after(timeout) : NEVER
    loop.alarm = min(loop.alarm, c.deadline)
end

function send!(loop, c, bytes)
    continuation = c.continuation
    if continuation !== nothing
        c.continuation = nothing
        return promote!(loop, c, continuation)
    end
    server = loop.server
    deadline = HTTP._server_write_deadline_ns(server)
    deadline != 0 && Int64(time_ns()) >= deadline && return drop!(loop, c)
    n = GC.@preserve bytes SocketOps.send_to!(c.fd, pointer(bytes), UInt(length(bytes)), MSG_NOSIGNAL)
    if n < 0
        Base.Libc.errno() == Base.Libc.EAGAIN || return drop!(loop, c)
        n = 0
    end
    n < length(bytes) && return finish_write!(loop, c, bytes, n, deadline)
    (c.closing || loop.draining) && return drop!(loop, c)
    c.first = false
    c.reply = EMPTY
    deadline!(loop, c, server.idle_timeout_ns > 0 ? server.idle_timeout_ns : server.read_timeout_ns)
    if !c.watching
        watch(loop.epoll, c.fd, true)
        c.watching = true
    end
    return nothing
end

function handle!(server, me, c, request)
    empty!(me.output)
    try
        response = HTTP._call_request_handler(server, request)
        if response isa HTTP.Response && !HTTP._is_head_request(request) &&
                HTTP._append_small_reply!(me.output, response)
            c.closing = HTTP._request_wants_close(request)
        else
            c.continuation = response_task(server, c, request, response)
        end
    catch err
        c.continuation = error_task(server, c, request, err, catch_backtrace())
    end
    return nothing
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
        if c.deadline != NEVER && Int64(time_ns()) >= c.deadline
            promote!(loop, c, error_task(server, c, nothing, nothing, nothing))
            return true
        end
    end
    request = HTTP._scan_request(input, n, server.max_header_bytes, server.max_body_bytes)
    # A fully buffered body must still pass the configured body deadline.
    if request === nothing || (request.content_length > 0 && server.read_timeout_ns > 0)
        fallback!(loop, c, input[1:n])
        return true
    end
    standby = @atomic :acquire loop.standby
    (standby === nothing || standby.tid != Threads.threadid()) && queue_standby!(loop)
    number = loop.requests += 1
    loop.current = c
    @atomic :release loop.request = number
    handle!(server, me, c, request)
    _, mine = @atomicreplace loop.request number => POLLING
    if mine
        send!(loop, c, me.output)
        return true
    end
    while (@atomic loop.request) == MOVING
        ccall(:jl_cpu_pause, Cvoid, ())
    end
    give_back!(loop, me, c)
    return false
end

# No allocation or yield while MOVING. The previous owner may already be
# waiting for us to mark its connection before it queues the reply.
function take_loop!(loop, number)
    _, won = @atomicreplace loop.request number => MOVING
    won || return false
    (loop.current::Connection).detached = true
    @atomic (loop.owner::Runner).detached = true
    @atomic loop.control.detached += 1
    @atomic loop.standby = nothing
    @atomic loop.request = POLLING
    return true
end

function give_back!(loop, me, c)
    c.continuation === nothing && (c.reply = copy(me.output))
    @lock loop.handoff begin
        if !loop.done
            push!(loop.returned, c)
            if length(loop.returned) == 1
                @atomic :release loop.pending = true
                loop.sleeping && signal(loop.wakeup, true)
            end
        elseif c.continuation !== nothing
            schedule(c.continuation::Task)
        end
        @atomic me.detached = false
        @atomic loop.control.detached -= 1
    end
    return nothing
end

function receive_replies!(loop)
    @lock loop.handoff begin
        loop.sending, loop.returned = loop.returned, loop.sending
        @atomic :release loop.pending = false
    end
    for c in loop.sending
        c.detached = false
        send!(loop, c, c.reply)
    end
    empty!(loop.sending)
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
            for _ in 1:(loop.draining ? server.backlog + 1 : 16)
                fd, _, err = SocketOps.try_accept_socket(listening)
                if fd < 0
                    err == Base.Libc.EAGAIN && break
                    TCP._is_accept_retry_errno(err) && continue
                    throw(SystemError("accept", Int(err)))
                end
                try
                    SocketOps.set_sockopt_int(fd, SocketOps.IPPROTO_TCP, SocketOps.TCP_NODELAY, 1)
                    SocketOps.set_sockopt_int(fd, SocketOps.SOL_SOCKET, SocketOps.SO_KEEPALIVE, 1)
                    watch(loop.epoll, fd, true)
                catch
                    SocketOps.close_socket_nothrow(fd)
                    rethrow()
                end
                c = Connection(fd)
                loop.connections[fd] = c
                deadline!(loop, c, server.read_header_timeout_ns > 0 ? server.read_header_timeout_ns : server.read_timeout_ns)
            end
        end
    catch err
        err isa IOPoll.NetClosingError && return nothing
        err isa SystemError || rethrow()
        HTTP._wait_after_accept_error(err, 0.0)
    end
    return nothing
end

# Sweep only when the earliest deadline passes. Moving a deadline later
# doesn't require a timer operation. Reseau times the wait on the doorbell.
function sweep!(loop, first_drain, cutoff)
    now = Int64(time_ns())
    loop.alarm = cutoff
    for c in values(loop.connections)
        c.detached && continue
        if first_drain
            # Allow one last read of data already on the way to an idle socket.
            c.deadline = min(c.deadline, now + 100_000_000)
        elseif now >= c.deadline
            if c.first && !loop.draining
                promote!(loop, c, error_task(loop.server, c, nothing, nothing, nothing))
            else
                drop!(loop, c)
            end
            continue
        end
        loop.alarm = min(loop.alarm, c.deadline)
    end
end

function park!(loop)
    # Under handoff, a reply is already queued or its producer will see
    # sleeping and ring the eventfd. Adding a ready epoll set fires at once.
    @lock loop.handoff begin
        isempty(loop.returned) || return nothing
        loop.sleeping = true
    end
    doorbell = loop.doorbell
    watch(doorbell.sysfd, loop.epoll, true)
    IOPoll.set_read_deadline!(doorbell, loop.alarm == NEVER ? Int64(0) : loop.alarm)
    @atomic loop.control.awake -= 1
    try
        IOPoll.waitread(doorbell.pd)
    catch err
        err isa IOPoll.DeadlineExceededError || rethrow()
    finally
        (@atomic loop.control.awake += 1) == 1 && notify(loop.control.wake)
        @lock loop.handoff loop.sleeping = false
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
            loop.next += 1
            fd = IOPoll._epoll_event_data(loop.events[loop.next]) % Cint
            if fd == loop.wakeup
                signal(fd, false)
            elseif fd == loop.listening && !loop.draining
                accept_ready!(loop)
            else
                c = get(loop.connections, fd, nothing)
                c === nothing && continue
                if c.detached
                    # Park a hangup or pipelined read until the reply returns.
                    watch(loop.epoll, fd, false)
                    c.watching = false
                elseif c.deadline == NEVER || Int64(time_ns()) < c.deadline
                    serve!(loop, me, c) || return false
                end
            end
        end
        # A reply or timeout may close a descriptor still listed in a batch.
        # Apply both between batches, before the kernel can reuse that number.
        batches += 1
        (batches & 15 == 0 || !Base.Partr.multiq_check_empty()) && yield()
        stop = @atomic :acquire loop.control.stop
        cutoff = stop == 0 ? NEVER : stop
        now = Int64(time_ns())
        now >= cutoff && return true
        first_drain = !loop.draining && stop != 0
        if first_drain
            loop.draining = true
            accept_ready!(loop)
            HTTP._close_listener!(loop.server)
        end
        (@atomic :acquire loop.pending) && receive_replies!(loop)
        loop.alarm = min(loop.alarm, cutoff)
        (first_drain || now >= loop.alarm) && sweep!(loop, first_drain, cutoff)
        loop.draining && isempty(loop.connections) && return true
        events = loop.events
        n = @ccall epoll_wait(loop.epoll::Cint, events::Ptr{EpollEvent}, length(events)::Cint, 0::Cint)::Cint
        n < 0 && Base.Libc.errno() == Base.Libc.EINTR && continue
        loop.ready = check(n, "epoll_wait")
        loop.next = 0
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
            @lock loop.handoff @atomic :release loop.done = true
            notify(loop.control.wake)
        end
    end
    return nothing
end

function release!(loop)
    for me in loop.runners
        notify(me.wake)
    end
    for c in values(loop.connections)
        SocketOps.close_socket_nothrow(c.fd)
    end
    for c in loop.returned
        c.continuation === nothing || schedule(c.continuation::Task)
    end
    empty!(loop.connections)
    close(loop.doorbell)
    SocketOps.close_socket_nothrow(loop.wakeup)
    SocketOps.close_socket_nothrow(loop.epoll)
    for me in loop.runners
        (@atomic me.detached) || wait(me.task)
    end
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
    control = HTTP._LoopControl(Cint[], 0, 0, 0, Base.Event(true))
    server.loop = control
    loops = Loop{F}[]
    try
        for _ in 1:Threads.nthreads(:default)
            loop = Loop(server, control, listener)
            push!(loops, loop)
            push!(control.wakeups, loop.wakeup)
        end
    catch
        foreach(release!, loops)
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
            foreach(release!, loops)
        end
    end
end

end
