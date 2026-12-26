using Test
using HTTP
using Reseau

const HT = HTTP
const NC = Reseau.TCP
const ND = Reseau.HostResolvers
const IP = Reseau.IOPoll
const TL = Reseau.TLS

if !isdefined(@__MODULE__, :_http_windows_ci)
    @inline function _http_windows_ci()::Bool
        return Sys.iswindows() && get(ENV, "GITHUB_ACTIONS", "false") == "true"
    end
end

function _read_all_transport_body_bytes(body::HT.AbstractBody)::Vector{UInt8}
    out = UInt8[]
    buf = Vector{UInt8}(undef, 32)
    while true
        n = HT.body_read!(body, buf)
        n == 0 && break
        append!(out, @view(buf[1:n]))
    end
    return out
end

function _write_all_tcp!(conn::NC.Conn, bytes::Vector{UInt8})::Nothing
    total = 0
    while total < length(bytes)
        n = write(conn, bytes[(total + 1):end])
        n > 0 || error("expected write progress")
        total += n
    end
    return nothing
end

function _write_response_to_conn!(conn::NC.Conn, request::HT.Request; body_text::String, close_conn::Bool = false)::Nothing
    payload = collect(codeunits(body_text))
    return _write_response_bytes_to_conn!(conn, request; body_bytes = payload, close_conn = close_conn)
end

function _write_response_bytes_to_conn!(conn::NC.Conn, request::HT.Request; body_bytes::Vector{UInt8}, headers::HT.Headers = HT.Headers(), close_conn::Bool = false)::Nothing
    headers_copy = copy(headers)
    close_conn && HT.setheader(headers_copy, "Connection", "close")
    response = HT.Response(
        200,
        HT.BytesBody(body_bytes);
        reason = "OK",
        headers = headers_copy,
        content_length = length(body_bytes),
        close = close_conn,
        request = request,
    )
    io = IOBuffer()
    HT.write_response!(io, response)
    _write_all_tcp!(conn, take!(io))
    return nothing
end

function _gzip_bytes_transport(text::String)::Vector{UInt8}
    return transcode(HTTP.CodecZlib.GzipCompressor, collect(codeunits(text)))
end

function _deflate_bytes_transport(text::String)::Vector{UInt8}
    return transcode(HTTP.CodecZlib.ZlibCompressor, collect(codeunits(text)))
end

function _wait_task!(task::Task)
    fetch(task)
    return nothing
end

function _wait_for_transport_waiter!(transport::HT.Transport, key::String)::Nothing
    lock(transport.lock)
    try
        while isempty(get(() -> HT._ConnWaiter[], transport.waiters, key))
            wait(transport.waiter_condition)
        end
    finally
        unlock(transport.lock)
    end
    return nothing
end

function _wait_for_transport_waiter_or_task!(transport::HT.Transport, key::String, task::Task)::Bool
    lock(transport.lock)
    try
        while isempty(get(() -> HT._ConnWaiter[], transport.waiters, key)) && !istaskdone(task)
            wait(transport.waiter_condition)
        end
        return !isempty(get(() -> HT._ConnWaiter[], transport.waiters, key))
    finally
        unlock(transport.lock)
    end
end

function _transport_debug(msg::AbstractString)
    _ = msg
    return nothing
end

@testset "_read_all_response_bytes caps eager preallocation" begin
    payload = collect(codeunits("ok"))
    body = HT.BytesBody(payload)
    bytes = HT._read_all_response_bytes(body, HT._MAX_EAGER_RESPONSE_PREALLOC + 1)
    @test bytes == payload
end

@testset "_read_all_response_bytes grows toward a large declared length" begin
    payload = rand(UInt8, 10 * 1024 * 1024)
    read_all(data, hint) = HT._read_all_response_bytes(HT.BytesBody(data), Int64(hint))
    @test read_all(payload, length(payload)) == payload
    # About 2.5 times the body in all, against more than 3 times with doubling,
    # and an exact-size result (`summarysize` shows capacity from Julia 1.11).
    @test @allocated(read_all(payload, length(payload))) < 2.7 * length(payload)
    VERSION >= v"1.11" && @test Base.summarysize(read_all(payload, length(payload))) < length(payload) + 4096
    # A body longer or shorter than declared is read in full.
    @test read_all(payload, 2 * 1024 * 1024) == payload
    short = payload[1:(3 * 1024 * 1024)]
    @test read_all(short, length(payload)) == short
end

@testset "HTTP transport constructor validates max_conns_per_host" begin
    @test_throws ArgumentError HT.Transport(max_conns_per_host = -1)
end

@testset "HTTP request head is written without reading the body" begin
    # `roundtrip!` sends the head itself and reads the response right after;
    # only the body is left to the upload task (#1582).
    plan = HT._ProxyPlan(HT._ProxyPlanMode.DIRECT, nothing, "example.com", "http://example.com")
    for (content_length, chunked) in ((5, false), (-1, true))
        body = HT.CallbackBody(dst -> error("the head was written with the body"), () -> nothing)
        request = HT.Request("PUT", "/upload"; host = "example.com", body = body, content_length = content_length)
        io = IOBuffer()
        use_chunked, _ = HT._send_request_head!(IOBuffer(), io, request, plan)
        @test use_chunked == chunked
        head = HT.read_request(IOBuffer(take!(io)))
        @test head.method == "PUT"
        @test head.content_length == content_length
    end
end

@testset "HTTP transport waiter wakes on its signal or at its deadline" begin
    transport = HT.Transport()
    try
        # A waiter with a deadline far away waits on its signal, registered with
        # the transport's deadline watch, and wakes when it is promoted.
        waiter = HT._ConnWaiter("http://waiter.test")
        lock(() -> HT._enqueue_waiter_locked!(transport, waiter), transport.lock)
        task = errormonitor(Threads.@spawn HT._wait_for_conn!(transport, waiter, typemax(Int64)))
        while !istaskdone(task) && lock(() -> isempty(transport.deadline_watch.conds), transport.deadline_watch.lock)
            yield()
        end
        lock(() -> HT._remove_waiter_locked!(transport, waiter.key, waiter), transport.lock)
        @atomic :release waiter.state = HT._CONN_WAITER_DIAL
        HT._notify_waiter!(waiter)
        @test fetch(task) === :dial
        @test isempty(transport.deadline_watch.conds)

        # The deadline watch alone wakes a waiter whose deadline passes: the clock
        # reads before the deadline first, then after it.
        waiter = HT._ConnWaiter("http://waiter.test")
        lock(() -> HT._enqueue_waiter_locked!(transport, waiter), transport.lock)
        clock_reads = Ref(0)
        clock_ns = () -> (clock_reads[] += 1) == 1 ? Int64(0) : Int64(20)
        @test_throws Reseau.IOPoll.DeadlineExceededError HT._wait_for_conn!(transport, waiter, Int64(10); clock_ns = clock_ns)
        @test clock_reads[] == 2
        @test (@atomic waiter.state) == HT._CONN_WAITER_CANCELED
        @test !haskey(transport.waiters, waiter.key)
        @test isempty(transport.deadline_watch.conds)
    finally
        close(transport)
    end
    # Closing the transport wakes the watcher, which ends once it finds no registration.
    watch = transport.deadline_watch
    while lock(() -> watch.timer !== nothing, watch.lock)
        yield()
    end
    @test lock(() -> isempty(watch.conds) && !watch.wake_all, watch.lock)
end

@testset "cancel! ends an HTTP/1 request waiting for a pooled connection" begin
    # At max_conns_per_host a request waits for a connection to free up.
    # `cancel!` must end that wait at once with the request's CanceledError.
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    address = ND.join_host_port("127.0.0.1", Int((NC.addr(listener)::NC.SocketAddrV4).port))
    accepted = Channel{NC.Conn}(1)
    server_task = errormonitor(Threads.@spawn put!(accepted, NC.accept(listener)))
    transport = HT.Transport(max_conns_per_host = 1)
    plan = HT._proxy_plan(transport.proxy, false, address)
    held = nothing
    server_conn = nothing
    try
        held = HT._acquire_conn!(transport, plan, address, false, nothing)
        server_conn = take!(accepted)
        request = HT.Request("GET", "/waits"; host = address)
        ctx = HT.get_request_context(request)
        task = Threads.@spawn try
            HT.roundtrip!(transport, address, request)
        catch err
            err
        finally
            lock(() -> notify(transport.waiter_condition), transport.lock)
        end
        @test _wait_for_transport_waiter_or_task!(transport, plan.pool_key, task)
        HT.cancel!(ctx; message = "user gave up")
        # The request leaves the queue before `cancel!` returns, so the
        # connection freed below goes to no one.
        @test lock(() -> !haskey(transport.waiters, plan.pool_key), transport.lock)
        HT._close_owned_conn!(transport, held::HT.Conn)
        held = nothing
        err = fetch(task)
        @test err isa HT.CanceledError
        @test err isa HT.CanceledError && err.message == "user gave up"
        @test lock(() -> HT._conn_slots_locked(transport, plan.pool_key) == 0, transport.lock)
        @test isempty(HT._cancel_callbacks!(ctx).list)

        # A context canceled before the wait fails it at once; a waiter already
        # handed a slot to dial keeps it.
        ctx = HT.RequestContext()
        HT.cancel!(ctx; message = "already canceled")
        waiter = HT._ConnWaiter(plan.pool_key)
        lock(() -> HT._enqueue_waiter_locked!(transport, waiter), transport.lock)
        @test_throws HT.CanceledError("already canceled") HT._wait_for_conn!(transport, waiter, Int64(0), ctx)
        @test lock(() -> !haskey(transport.waiters, plan.pool_key), transport.lock)
        waiter = HT._ConnWaiter(plan.pool_key)
        @atomic :release waiter.state = HT._CONN_WAITER_DIAL
        @test HT._wait_for_conn!(transport, waiter, Int64(0), ctx) === :dial
        @test isempty(HT._cancel_callbacks!(ctx).list)
        _wait_task!(server_task)
    finally
        held === nothing || HT._close_owned_conn!(transport, held::HT.Conn)
        server_conn === nothing || HTTP.@try_ignore NC.close(server_conn::NC.Conn)
        close(transport)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP client transport handles duplicate concurrent requests" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    server_task = errormonitor(Threads.@spawn begin
        for _ in 1:2
            conn = NC.accept(listener)
            try
                request = HT.read_request(HT._ConnReader(conn))
                _read_all_transport_body_bytes(request.body)
                _write_response_to_conn!(conn, request; body_text = "ok", close_conn = true)
            finally
                HTTP.@try_ignore NC.close(conn)
            end
        end
        return nothing
    end)
    transport = HT.Transport(max_idle_per_host = 4, max_idle_total = 4)
    try
        req1 = HT.Request("GET", "/one"; host = address, body = HT.EmptyBody(), content_length = 0)
        req2 = HT.Request("GET", "/two"; host = address, body = HT.EmptyBody(), content_length = 0)
        task1 = errormonitor(Threads.@spawn HT.roundtrip!(transport, address, req1))
        task2 = errormonitor(Threads.@spawn HT.roundtrip!(transport, address, req2))
        @test _wait_task!(task1) === nothing
        @test _wait_task!(task2) === nothing
        res1 = fetch(task1)
        res2 = fetch(task2)
        @test String(_read_all_transport_body_bytes(res1.body)) == "ok"
        @test String(_read_all_transport_body_bytes(res2.body)) == "ok"
        _wait_task!(server_task)
    finally
        close(transport)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "_ConnReader uses buffered reads for HTTP/1 parsing" begin
    raw = collect(codeunits("POST /upload HTTP/1.1\r\nHost: example.test\r\nContent-Length: 5\r\n\r\nhello"))
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 1)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    client = nothing
    conn = nothing
    try
        client = ND.connect("tcp", address)
        conn = NC.accept(listener)
        offset = 1
        while offset <= length(raw)
            stop = min(offset + 7, length(raw))
            write(client, raw[offset:stop])
            offset = stop + 1
        end
        HTTP.@try_ignore NC.closewrite(client)
        reader = HT._ConnReader(conn, 32)
        request = HT.read_request(reader)
        @test request.method == "POST"
        @test request.target == "/upload"
        @test request.content_length == 5
        @test String(_read_all_transport_body_bytes(request.body)) == "hello"
    finally
        client === nothing || HTTP.@try_ignore NC.close(client)
        conn === nothing || HTTP.@try_ignore NC.close(conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "_ConnReader reads a byte through the refill path" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 1)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    client = nothing
    conn = nothing
    try
        client = ND.connect("tcp", address)
        conn = NC.accept(listener)
        write(client, UInt8('x'))
        @test HT._read_u8(HT._ConnReader(conn, 1)) == UInt8('x')
    finally
        client === nothing || HTTP.@try_ignore NC.close(client)
        conn === nothing || HTTP.@try_ignore NC.close(conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

if _http_windows_ci()
    @testset "HTTP client transport keep-alive reuse" begin
        @test_skip true
    end

    @testset "HTTP client transport no reuse on Connection close" begin
        @test_skip true
    end

    @testset "HTTP client transport keep-alive reuse with gzip decompression" begin
        @test_skip true
    end

    @testset "HTTP client transport keep-alive reuse with deflate decompression" begin
        @test_skip true
    end

    @testset "HTTP client transport hands off waiting acquire under host cap" begin
        @test_skip true
    end

    @testset "HTTP client transport wakes waiter to redial after early close under host cap" begin
        @test_skip true
    end

    @testset "HTTP client transport waiter honors request deadline under host cap" begin
        @test_skip true
    end

    @testset "HTTP client transport skips interim 1xx responses" begin
        @test_skip true
    end

    @testset "HTTP client transport closes request body after send" begin
        @test_skip true
    end

    @testset "HTTP client transport does not reuse conn after early response close" begin
        @test_skip true
    end

    @testset "HTTP client transport retries idempotent request on stale reused conn" begin
        @test_skip true
    end

    @testset "HTTP client transport force-fresh acquire replaces reused conns" begin
        @test_skip true
    end

    @testset "HTTP client transport retries stale PUT and DELETE requests" begin
        @test_skip true
    end
else
@testset "HTTP client transport keep-alive reuse" begin
    _transport_debug("keep-alive reuse: start")
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    lock_obj = ReentrantLock()
    accept_count = Ref(0)
    paths = String[]
    server_task = errormonitor(Threads.@spawn begin
        _transport_debug("keep-alive reuse: server waiting accept")
        conn = NC.accept(listener)
        _transport_debug("keep-alive reuse: server accepted")
        lock(lock_obj)
        try
            accept_count[] += 1
        finally
            unlock(lock_obj)
        end
        try
            for _ in 1:2
                _transport_debug("keep-alive reuse: server read_request begin")
                request = HT.read_request(HT._ConnReader(conn))
                _transport_debug("keep-alive reuse: server read_request done")
                push!(paths, request.target)
                _read_all_transport_body_bytes(request.body)
                _write_response_to_conn!(conn, request; body_text = "ok")
                _transport_debug("keep-alive reuse: server response written")
            end
        finally
            HTTP.@try_ignore NC.close(conn)
        end
        return nothing
    end)
    transport = HT.Transport(max_idle_per_host = 4, max_idle_total = 4)
    try
        _transport_debug("keep-alive reuse: client req1 begin")
        _transport_debug("keep-alive reuse: client req1 build request")
        req1 = HT.Request("GET", "/one"; host = address, body = HT.EmptyBody(), content_length = 0)
        _transport_debug("keep-alive reuse: client req1 build done")
        _transport_debug("keep-alive reuse: client req1 roundtrip call")
        res1 = HT.roundtrip!(transport, address, req1)
        _transport_debug("keep-alive reuse: client req1 roundtrip done")
        @test String(_read_all_transport_body_bytes(res1.body)) == "ok"
        _transport_debug("keep-alive reuse: client req2 begin")
        req2 = HT.Request("GET", "/two"; host = address, body = HT.EmptyBody(), content_length = 0)
        res2 = HT.roundtrip!(transport, address, req2)
        _transport_debug("keep-alive reuse: client req2 roundtrip done")
        @test String(_read_all_transport_body_bytes(res2.body)) == "ok"
        _transport_debug("keep-alive reuse: waiting server task")
        _wait_task!(server_task)
        _transport_debug("keep-alive reuse: server task done")
        @test accept_count[] == 1
        @test paths == ["/one", "/two"]
        @test HT.idle_connection_count(transport; key = "http://$address") == 1
        HT.close_idle_connections!(transport)
        @test HT.idle_connection_count(transport) == 0
    finally
        close(transport)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP client transport no reuse on Connection close" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    lock_obj = ReentrantLock()
    accept_count = Ref(0)
    server_task = errormonitor(Threads.@spawn begin
        for _ in 1:2
            conn = NC.accept(listener)
            lock(lock_obj)
            try
                accept_count[] += 1
            finally
                unlock(lock_obj)
            end
            try
                request = HT.read_request(HT._ConnReader(conn))
                _read_all_transport_body_bytes(request.body)
                _write_response_to_conn!(conn, request; body_text = "bye", close_conn = true)
            finally
                HTTP.@try_ignore NC.close(conn)
            end
        end
        return nothing
    end)
    transport = HT.Transport(max_idle_per_host = 4, max_idle_total = 4)
    try
        req1 = HT.Request("GET", "/a"; host = address, body = HT.EmptyBody(), content_length = 0)
        res1 = HT.roundtrip!(transport, address, req1)
        @test String(_read_all_transport_body_bytes(res1.body)) == "bye"
        req2 = HT.Request("GET", "/b"; host = address, body = HT.EmptyBody(), content_length = 0)
        res2 = HT.roundtrip!(transport, address, req2)
        @test String(_read_all_transport_body_bytes(res2.body)) == "bye"
        _wait_task!(server_task)
        @test accept_count[] == 2
        @test HT.idle_connection_count(transport) == 0
    finally
        close(transport)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP client transport keep-alive reuse with gzip decompression" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    base_url = "http://$(address)"
    accept_count = Ref(0)
    paths = String[]
    server_task = errormonitor(Threads.@spawn begin
        conn = NC.accept(listener)
        accept_count[] += 1
        try
            for _ in 1:2
                request = HT.read_request(HT._ConnReader(conn))
                push!(paths, request.target)
                _read_all_transport_body_bytes(request.body)
                headers = HT.Headers()
                HT.setheader(headers, "Content-Encoding", "gzip")
                _write_response_bytes_to_conn!(
                    conn,
                    request;
                    body_bytes = _gzip_bytes_transport("gzip-ok"),
                    headers = headers,
                )
            end
        finally
            HTTP.@try_ignore NC.close(conn)
        end
        return nothing
    end)
    transport = HT.Transport(max_idle_per_host = 4, max_idle_total = 4)
    client = HT.Client(transport = transport)
    try
        res1 = HT.get("$(base_url)/one"; client = client)
        @test String(res1.body) == "gzip-ok"
        res2 = HT.get("$(base_url)/two"; client = client)
        @test String(res2.body) == "gzip-ok"
        _wait_task!(server_task)
        @test accept_count[] == 1
        @test paths == ["/one", "/two"]
        @test HT.idle_connection_count(transport; key = "http://$address") == 1
    finally
        close(client)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP client transport keep-alive reuse with deflate decompression" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    base_url = "http://$(address)"
    accept_count = Ref(0)
    paths = String[]
    server_task = errormonitor(Threads.@spawn begin
        conn = NC.accept(listener)
        accept_count[] += 1
        try
            for _ in 1:2
                request = HT.read_request(HT._ConnReader(conn))
                push!(paths, request.target)
                _read_all_transport_body_bytes(request.body)
                headers = HT.Headers()
                HT.setheader(headers, "Content-Encoding", "deflate")
                _write_response_bytes_to_conn!(
                    conn,
                    request;
                    body_bytes = _deflate_bytes_transport("deflate-ok"),
                    headers = headers,
                )
            end
        finally
            HTTP.@try_ignore NC.close(conn)
        end
        return nothing
    end)
    transport = HT.Transport(max_idle_per_host = 4, max_idle_total = 4)
    client = HT.Client(transport = transport)
    try
        res1 = HT.get("$(base_url)/one"; client = client)
        @test String(res1.body) == "deflate-ok"
        res2 = HT.get("$(base_url)/two"; client = client)
        @test String(res2.body) == "deflate-ok"
        _wait_task!(server_task)
        @test accept_count[] == 1
        @test paths == ["/one", "/two"]
        @test HT.idle_connection_count(transport; key = "http://$address") == 1
    finally
        close(client)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP client transport hands off waiting acquire under host cap" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    accept_count = Ref(0)
    paths = String[]
    server_task = errormonitor(Threads.@spawn begin
        conn = NC.accept(listener)
        accept_count[] += 1
        try
            req1 = HT.read_request(HT._ConnReader(conn))
            push!(paths, req1.target)
            _read_all_transport_body_bytes(req1.body)
            _write_response_to_conn!(conn, req1; body_text = "first")
            req2 = HT.read_request(HT._ConnReader(conn))
            push!(paths, req2.target)
            _read_all_transport_body_bytes(req2.body)
            _write_response_to_conn!(conn, req2; body_text = "second", close_conn = true)
        finally
            HTTP.@try_ignore NC.close(conn)
        end
        return nothing
    end)
    transport = HT.Transport(max_idle_per_host = 1, max_idle_total = 1, max_conns_per_host = 1)
    try
        req1 = HT.Request("GET", "/one"; host = address, body = HT.EmptyBody(), content_length = 0)
        res1 = HT.roundtrip!(transport, address, req1)
        @test res1.status == 200

        req2 = HT.Request("GET", "/two"; host = address, body = HT.EmptyBody(), content_length = 0)
        res2_task = errormonitor(Threads.@spawn HT.roundtrip!(transport, address, req2))

        _wait_for_transport_waiter!(transport, "http://$address")

        @test String(_read_all_transport_body_bytes(res1.body)) == "first"

        res2 = fetch(res2_task)
        @test res2.status == 200
        @test String(_read_all_transport_body_bytes(res2.body)) == "second"
        _wait_task!(server_task)
        @test accept_count[] == 1
        @test paths == ["/one", "/two"]
        @test HT.idle_connection_count(transport) == 0
    finally
        close(transport)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP client transport wakes waiter to redial after early close under host cap" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    accept_count = Ref(0)
    same_conn_second_request = Ref(false)
    first_body = fill(UInt8('x'), 4096)
    server_task = errormonitor(Threads.@spawn begin
        conn1 = NC.accept(listener)
        accept_count[] += 1
        try
            req1 = HT.read_request(HT._ConnReader(conn1))
            _read_all_transport_body_bytes(req1.body)
            _write_response_bytes_to_conn!(conn1, req1; body_bytes = first_body)
            try
                req_maybe = HT.read_request(HT._ConnReader(conn1))
                same_conn_second_request[] = true
                _read_all_transport_body_bytes(req_maybe.body)
                _write_response_to_conn!(conn1, req_maybe; body_text = "unexpected")
            catch err
                if !(err isa EOFError || err isa SystemError || err isa Reseau.IOPoll.DeadlineExceededError || err isa Reseau.IOPoll.NetClosingError || err isa HT.ParseError || err isa HT.ProtocolError)
                    rethrow(err)
                end
            end
        finally
            HTTP.@try_ignore NC.close(conn1)
        end
        conn2 = NC.accept(listener)
        accept_count[] += 1
        try
            req2 = HT.read_request(HT._ConnReader(conn2))
            _read_all_transport_body_bytes(req2.body)
            _write_response_to_conn!(conn2, req2; body_text = "second-response", close_conn = true)
        finally
            HTTP.@try_ignore NC.close(conn2)
        end
        return nothing
    end)
    transport = HT.Transport(max_idle_per_host = 1, max_idle_total = 1, max_conns_per_host = 1)
    try
        req1 = HT.Request("GET", "/one"; host = address, body = HT.EmptyBody(), content_length = 0)
        res1 = HT.roundtrip!(transport, address, req1)
        @test res1.status == 200

        req2 = HT.Request("GET", "/two"; host = address, body = HT.EmptyBody(), content_length = 0)
        res2_task = errormonitor(Threads.@spawn HT.roundtrip!(transport, address, req2))

        _wait_for_transport_waiter!(transport, "http://$address")

        first_byte = Vector{UInt8}(undef, 1)
        @test HT.body_read!(res1.body, first_byte) == 1
        HT.body_close!(res1.body)

        res2 = fetch(res2_task)
        @test res2.status == 200
        @test String(_read_all_transport_body_bytes(res2.body)) == "second-response"
        _wait_task!(server_task)
        @test accept_count[] == 2
        @test !same_conn_second_request[]
        @test HT.idle_connection_count(transport) == 0
    finally
        close(transport)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP client transport waiter honors request deadline under host cap" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    accept_count = Ref(0)
    second_request_seen = Ref(false)
    server_task = errormonitor(Threads.@spawn begin
        conn = NC.accept(listener)
        accept_count[] += 1
        try
            req1 = HT.read_request(HT._ConnReader(conn))
            _read_all_transport_body_bytes(req1.body)
            _write_response_to_conn!(conn, req1; body_text = "first")
            try
                req2 = HT.read_request(HT._ConnReader(conn))
                second_request_seen[] = true
                _read_all_transport_body_bytes(req2.body)
            catch err
                if !(err isa EOFError || err isa SystemError || err isa Reseau.IOPoll.DeadlineExceededError || err isa Reseau.IOPoll.NetClosingError || err isa HT.ParseError || err isa HT.ProtocolError)
                    rethrow(err)
                end
            end
        finally
            HTTP.@try_ignore NC.close(conn)
        end
        return nothing
    end)
    transport = HT.Transport(max_idle_per_host = 1, max_idle_total = 1, max_conns_per_host = 1)
    try
        req1 = HT.Request("GET", "/one"; host = address, body = HT.EmptyBody(), content_length = 0)
        res1 = HT.roundtrip!(transport, address, req1)
        @test res1.status == 200

        req2 = HT.Request("GET", "/two"; host = address, body = HT.EmptyBody(), content_length = 0)
        HT.set_deadline!(HT.get_request_context(req2), Int64(1))
        err = try
            HT.roundtrip!(transport, address, req2)
            nothing
        catch caught
            caught
        end
        @test err isa Reseau.IOPoll.DeadlineExceededError

        HT.body_close!(res1.body)
        _wait_task!(server_task)
        @test accept_count[] == 1
        @test !second_request_seen[]
        @test HT.idle_connection_count(transport) == 0
    finally
        close(transport)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP client transport skips interim 1xx responses" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    server_task = errormonitor(Threads.@spawn begin
        conn = NC.accept(listener)
        try
            request = HT.read_request(HT._ConnReader(conn))
            _read_all_transport_body_bytes(request.body)
            payload = collect(codeunits("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"))
            _write_all_tcp!(conn, payload)
        finally
            HTTP.@try_ignore NC.close(conn)
        end
        return nothing
    end)
    transport = HT.Transport(max_idle_per_host = 4, max_idle_total = 4)
    try
        req = HT.Request("POST", "/one"; host = address, body = HT.BytesBody(UInt8[0x78]), content_length = 1)
        res = HT.roundtrip!(transport, address, req)
        @test res.status == 200
        @test String(_read_all_transport_body_bytes(res.body)) == "ok"
        _wait_task!(server_task)
    finally
        close(transport)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP client transport bounds interim 1xx responses by max_header_bytes" begin
    hint = "HTTP/1.1 103 Early Hints\r\nLink: </style.css>; rel=preload\r\n\r\n"  # 61 bytes
    for (count, ok) in ((16, true), (17, false))
        listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
        address = ND.join_host_port("127.0.0.1", Int((NC.addr(listener)::NC.SocketAddrV4).port))
        server_task = errormonitor(Threads.@spawn begin
            conn = NC.accept(listener)
            try
                HT.read_request(HT._ConnReader(conn))
                HTTP.@try_ignore _write_all_tcp!(conn, collect(codeunits(repeat(hint, count) * "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")))
            finally
                HTTP.@try_ignore NC.close(conn)
            end
            return nothing
        end)
        transport = HT.Transport(max_header_bytes = 1000, max_line_bytes = 1000)
        try
            req = HT.Request("GET", "/hints"; host = address, body = HT.EmptyBody(), content_length = 0)
            if ok
                res = HT.roundtrip!(transport, address, req)
                @test res.status == 200
                @test String(_read_all_transport_body_bytes(res.body)) == "ok"
            else
                @test_throws "informational responses exceed configured max_header_bytes" HT.roundtrip!(transport, address, req)
            end
            _wait_task!(server_task)
        finally
            close(transport)
            HTTP.@try_ignore NC.close(listener)
        end
    end
end

@testset "HTTP client transport waits for 100-continue before sending body" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    body_requested = Channel{Nothing}(1)
    server_task = errormonitor(Threads.@spawn begin
        conn = NC.accept(listener)
        reader = HT._ConnReader(conn)
        try
            request = HT.read_request(reader)
            @test !isready(body_requested)
            _write_all_tcp!(conn, collect(codeunits("HTTP/1.1 100 Continue\r\n\r\n")))
            @test String(_read_all_transport_body_bytes(request.body)) == "hello"
            take!(body_requested)
            _write_response_to_conn!(conn, request; body_text = "done", close_conn = true)
        finally
            HTTP.@try_ignore NC.close(conn)
        end
        return nothing
    end)
    transport = HT.Transport(max_idle_per_host = 4, max_idle_total = 4)
    try
        headers = HT.Headers()
        HT.setheader(headers, "Expect", "100-continue")
        body_sent = Ref(false)
        body = HT.CallbackBody(
            dst -> begin
                body_sent[] && return 0
                put!(body_requested, nothing)
                bytes = collect(codeunits("hello"))
                copyto!(dst, 1, bytes, 1, length(bytes))
                body_sent[] = true
                return length(bytes)
            end,
            () -> nothing,
        )
        req = HT.Request("POST", "/continue"; host = address, headers = headers, body = body, content_length = 5)
        res = HT.roundtrip!(transport, address, req)
        @test res.status == 200
        @test String(_read_all_transport_body_bytes(res.body)) == "done"
        _wait_task!(server_task)
    finally
        close(transport)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP client transport closes the body when the request head cannot be written" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    transport = HT.Transport(; proxy = HT.ProxyConfig())
    reads = Ref(0)
    closes = Ref(0)
    body = HT.CallbackBody(dst -> (reads[] += 1; 0), () -> (closes[] += 1))
    headers = HT.Headers()
    HT.appendheader(headers, "Bad Name" => "x")
    request = HT.Request("POST", "/upload"; host = address, headers = headers, body = body, content_length = 1)
    try
        @test_throws HT.ProtocolError HT.roundtrip!(transport, address, request)
        @test reads[] == 0
        @test closes[] == 1
    finally
        close(transport)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP client transport stops a 100-continue upload when the final response comes first" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    server_task = errormonitor(Threads.@spawn begin
        conn = NC.accept(listener)
        try
            request = HT.read_request(HT._ConnReader(conn))
            @test HT.header(request.headers, "Expect") == "100-continue"
            _write_all_tcp!(conn, collect(codeunits("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")))
        finally
            HTTP.@try_ignore NC.close(conn)
        end
        return nothing
    end)
    transport = HT.Transport(; proxy = HT.ProxyConfig())
    reads = Ref(0)
    body_closed = Base.Event()
    body = HT.CallbackBody(dst -> (reads[] += 1; 0), () -> notify(body_closed))
    headers = HT.Headers()
    HT.setheader(headers, "Expect", "100-continue")
    request = HT.Request("POST", "/upload"; host = address, headers = headers, body = body, content_length = 5)
    try
        response = HT.roundtrip!(transport, address, request)
        @test response.status == 401
        # The upload task wakes on the final response and ends without the body.
        wait(body_closed)
        @test reads[] == 0
        _wait_task!(server_task)
    finally
        close(transport)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP client sends a 100-continue body once the wait times out" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    # The server never sends `100 Continue`; it reads the body and answers.
    server_task = errormonitor(Threads.@spawn begin
        conn = NC.accept(listener)
        try
            request = HT.read_request(HT._ConnReader(conn))
            @test String(_read_all_transport_body_bytes(request.body)) == "hello"
            _write_response_to_conn!(conn, request; body_text = "done", close_conn = true)
        finally
            HTTP.@try_ignore NC.close(conn)
        end
        return nothing
    end)
    try
        response = HT.post("http://$(address)/upload", ["Expect" => "100-continue"], "hello";
            expect_continue_timeout = 0.05, protocol = :h1, proxy = HT.ProxyConfig(), retry = false)
        @test response.status == 200
        @test String(response.body) == "done"
        _wait_task!(server_task)
    finally
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP client transport returns early final responses before upload completes" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    close_count = Ref(0)
    body_closed = Base.Event()
    stage = Ref(1)
    second_chunk_started = Channel{Nothing}(1)
    release_second_chunk = Channel{Nothing}(1)
    callback_body = HT.CallbackBody(
        dst -> begin
            if stage[] == 1
                bytes = collect(codeunits("hello"))
                copyto!(dst, 1, bytes, 1, length(bytes))
                stage[] = 2
                return length(bytes)
            end
            if stage[] == 2
                isready(second_chunk_started) || put!(second_chunk_started, nothing)
                take!(release_second_chunk)
                bytes = collect(codeunits("world"))
                copyto!(dst, 1, bytes, 1, length(bytes))
                stage[] = 3
                return length(bytes)
            end
            return 0
        end,
        () -> begin
            close_count[] += 1
            notify(body_closed)
            return nothing
        end,
    )
    server_task = errormonitor(Threads.@spawn begin
        conn = NC.accept(listener)
        try
            request = HT.read_request(HT._ConnReader(conn))
            take!(second_chunk_started)
            _write_response_bytes_to_conn!(conn, request; body_bytes = collect(codeunits("early")), close_conn = true)
        finally
            HTTP.@try_ignore NC.close(conn)
        end
        return nothing
    end)
    transport = HT.Transport(max_idle_per_host = 4, max_idle_total = 4)
    try
        req = HT.Request("POST", "/early"; host = address, body = callback_body, content_length = 10)
        res_task = errormonitor(Threads.@spawn HT.roundtrip!(transport, address, req))
        res = fetch(res_task)
        isready(release_second_chunk) || put!(release_second_chunk, nothing)
        wait(body_closed)
        @test res.status == 200
        @test String(_read_all_transport_body_bytes(res.body)) == "early"
        @test close_count[] == 1
        _wait_task!(server_task)
    finally
        isready(release_second_chunk) || put!(release_second_chunk, nothing)
        close(transport)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP client transport returns a response sent before the server closed mid-upload" begin
    # The server answers once it has the head and closes with the body unread,
    # so the client's upload fails with a reset or broken pipe. Rounds cover the
    # writer failing before and after the response is read.
    cert_file = joinpath(@__DIR__, "resources", "unittests.crt")
    key_file = joinpath(@__DIR__, "resources", "unittests.key")
    answer = collect(codeunits("HTTP/1.1 413 Content Too Large\r\nConnection: close\r\nContent-Length: 8\r\n\r\ntoo big!"))
    payload = zeros(UInt8, 32 * 1024 * 1024)
    rounds = 10
    for secure in (false, true)
        listener = secure ?
            TL.listen("tcp", "127.0.0.1:0", TL.Config(verify_peer = false, cert_file = cert_file, key_file = key_file); backlog = 8) :
            ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
        port = Int(((secure ? TL.addr(listener) : NC.addr(listener))::NC.SocketAddrV4).port)
        address = ND.join_host_port("127.0.0.1", port)
        server_task = errormonitor(Threads.@spawn begin
            for _ in 1:rounds
                conn = secure ? TL.accept(listener) : NC.accept(listener)
                try
                    secure && TL.handshake!(conn)
                    HT.read_request(HT._ConnReader(conn))
                    write(conn, answer)
                finally
                    HTTP.@try_ignore close(conn)
                end
            end
        end)
        transport = secure ? HT.Transport(tls_config = TL.Config(verify_peer = false, verify_hostname = false)) : HT.Transport()
        try
            for _ in 1:rounds
                req = HT.Request("POST", "/upload"; host = address, body = HT.BytesBody(payload), content_length = length(payload))
                res = HT.roundtrip!(transport, address, req; secure = secure)
                @test res.status == 413
                @test String(_read_all_transport_body_bytes(res.body)) == "too big!"
            end
            _wait_task!(server_task)
            @test HT.idle_connection_count(transport) == 0
        finally
            close(transport)
            HTTP.@try_ignore close(listener)
        end
    end
end

@testset "HTTP upload failure and cancellation release the body and connection" begin
    for action in (:fail, :cancel)
        listener = NC.listen(NC.loopback_addr(0))
        address = "127.0.0.1:$(Int(NC.addr(listener).port))"
        transport = HT.Transport(; proxy = HT.ProxyConfig(), max_conns_per_host = 1)
        context = HT.RequestContext()
        body_started = Base.Event()
        release_body = Base.Event()
        body_closed = Base.Event()
        close_count = Ref(0)
        body = HT.CallbackBody(
            dst -> begin
                notify(body_started)
                wait(release_body)
                action == :fail && error("upload source failed")
                dst[1] = 0x78
                return 1
            end,
            () -> begin
                close_count[] += 1
                notify(body_closed)
            end,
        )
        peer = errormonitor(Threads.@spawn begin
            conn = NC.accept(listener)
            try
                request = HT.read_request(HT._ConnReader(conn))
                @test request.method == "POST"
                @test isempty(read(conn))
            finally
                close(conn)
            end
        end)
        request = HT.Request("POST", "/upload"; host = address, body = body,
            content_length = 1, context = context)
        upload = errormonitor(Threads.@spawn try
            HT.roundtrip!(transport, address, request)
        catch err
            err
        end)
        try
            wait(body_started)
            if action == :cancel
                HT.cancel!(context)
            else
                notify(release_body)
            end
            @test fetch(upload) isa Exception
            notify(release_body)
            wait(body_closed)
            @test close_count[] == 1
            @test isempty(HT._cancel_callbacks!(context).list)
            @test isempty(transport.conns_per_host)
            fetch(peer)
        finally
            notify(release_body)
            close(transport)
            close(listener)
        end
    end
end

@testset "HTTP client transport closes request body after send" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    body_data = collect(codeunits("ping"))
    body_index = Ref(1)
    close_count = Ref(0)
    callback_body = HT.CallbackBody(
        dst -> begin
            idx = body_index[]
            idx > length(body_data) && return 0
            n = min(length(dst), length(body_data) - idx + 1)
            copyto!(dst, 1, body_data, idx, n)
            body_index[] += n
            return n
        end,
        () -> begin
            close_count[] += 1
            return nothing
        end,
    )
    server_task = errormonitor(Threads.@spawn begin
        conn = NC.accept(listener)
        try
            request = HT.read_request(HT._ConnReader(conn))
            @test String(_read_all_transport_body_bytes(request.body)) == "ping"
            _write_response_to_conn!(conn, request; body_text = "done", close_conn = true)
        finally
            HTTP.@try_ignore NC.close(conn)
        end
        return nothing
    end)
    transport = HT.Transport(max_idle_per_host = 4, max_idle_total = 4)
    try
        req = HT.Request("POST", "/close"; host = address, body = callback_body, content_length = 4)
        res = HT.roundtrip!(transport, address, req)
        @test res.status == 200
        @test String(_read_all_transport_body_bytes(res.body)) == "done"
        _wait_task!(server_task)
        @test close_count[] == 1
    finally
        close(transport)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP client transport redials after early close on bounded body" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    accept_count = Ref(0)
    paths = String[]
    same_conn_second_request = Ref(false)
    first_body = fill(UInt8('a'), 32 * 1024)
    server_task = errormonitor(Threads.@spawn begin
        conn = NC.accept(listener)
        accept_count[] += 1
        try
            req1 = HT.read_request(HT._ConnReader(conn))
            push!(paths, req1.target)
            _read_all_transport_body_bytes(req1.body)
            _write_response_bytes_to_conn!(conn, req1; body_bytes = first_body)
            try
                req2 = HT.read_request(HT._ConnReader(conn))
                same_conn_second_request[] = true
                push!(paths, req2.target)
                _read_all_transport_body_bytes(req2.body)
                _write_response_to_conn!(conn, req2; body_text = "unexpected")
            catch err
                if !(err isa EOFError || err isa SystemError || err isa Reseau.IOPoll.DeadlineExceededError || err isa Reseau.IOPoll.NetClosingError || err isa HT.ParseError || err isa HT.ProtocolError)
                    rethrow(err)
                end
            end
        finally
            HTTP.@try_ignore NC.close(conn)
        end
        conn2 = NC.accept(listener)
        accept_count[] += 1
        try
            req2 = HT.read_request(HT._ConnReader(conn2))
            push!(paths, req2.target)
            _read_all_transport_body_bytes(req2.body)
            _write_response_to_conn!(conn2, req2; body_text = "second", close_conn = true)
        finally
            HTTP.@try_ignore NC.close(conn2)
        end
        return nothing
    end)
    transport = HT.Transport(max_idle_per_host = 4, max_idle_total = 4)
    try
        req1 = HT.Request("GET", "/one"; host = address, body = HT.EmptyBody(), content_length = 0)
        res1 = HT.roundtrip!(transport, address, req1)
        first_byte = Vector{UInt8}(undef, 1)
        @test HT.body_read!(res1.body, first_byte) == 1
        HT.body_close!(res1.body)
        req2 = HT.Request("GET", "/two"; host = address, body = HT.EmptyBody(), content_length = 0)
        res2 = HT.roundtrip!(transport, address, req2)
        @test res2.status == 200
        @test String(_read_all_transport_body_bytes(res2.body)) == "second"
        _wait_task!(server_task)
        @test accept_count[] == 2
        @test !same_conn_second_request[]
        @test paths == ["/one", "/two"]
    finally
        close(transport)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP client transport respects request Connection close" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    accept_count = Ref(0)
    server_task = errormonitor(Threads.@spawn begin
        for _ in 1:2
            conn = NC.accept(listener)
            accept_count[] += 1
            try
                request = HT.read_request(HT._ConnReader(conn))
                _read_all_transport_body_bytes(request.body)
                _write_response_to_conn!(conn, request; body_text = "ok")
                probe = Vector{UInt8}(undef, 1)
                @test readbytes!(conn, probe, 1; all = true) == 0
            finally
                HTTP.@try_ignore NC.close(conn)
            end
        end
        return nothing
    end)
    transport = HT.Transport(max_idle_per_host = 4, max_idle_total = 4)
    try
        headers = HT.Headers()
        HT.setheader(headers, "Connection", "close")
        req1 = HT.Request("GET", "/one"; host = address, headers = headers, body = HT.EmptyBody(), content_length = 0)
        res1 = HT.roundtrip!(transport, address, req1)
        @test String(_read_all_transport_body_bytes(res1.body)) == "ok"
        req2 = HT.Request("GET", "/two"; host = address, headers = headers, body = HT.EmptyBody(), content_length = 0)
        res2 = HT.roundtrip!(transport, address, req2)
        @test String(_read_all_transport_body_bytes(res2.body)) == "ok"
        _wait_task!(server_task)
        @test accept_count[] == 2
        @test HT.idle_connection_count(transport) == 0
    finally
        close(transport)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP client transport does not reuse conn after early response close" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    accept_count = Ref(0)
    same_conn_second_request = Ref(false)
    first_body = fill(UInt8('x'), 4096)
    server_task = errormonitor(Threads.@spawn begin
        conn1 = NC.accept(listener)
        accept_count[] += 1
        try
            req1 = HT.read_request(HT._ConnReader(conn1))
            _read_all_transport_body_bytes(req1.body)
            _write_response_bytes_to_conn!(conn1, req1; body_bytes = first_body)
            try
                req_maybe = HT.read_request(HT._ConnReader(conn1))
                same_conn_second_request[] = true
                _read_all_transport_body_bytes(req_maybe.body)
                _write_response_to_conn!(conn1, req_maybe; body_text = "unexpected")
            catch err
                if !(err isa EOFError || err isa SystemError || err isa Reseau.IOPoll.DeadlineExceededError || err isa Reseau.IOPoll.NetClosingError || err isa HT.ParseError || err isa HT.ProtocolError)
                    rethrow(err)
                end
            end
        finally
            HTTP.@try_ignore NC.close(conn1)
        end
        conn2 = NC.accept(listener)
        accept_count[] += 1
        try
            req2 = HT.read_request(HT._ConnReader(conn2))
            _read_all_transport_body_bytes(req2.body)
            _write_response_to_conn!(conn2, req2; body_text = "second-response", close_conn = true)
        finally
            HTTP.@try_ignore NC.close(conn2)
        end
        return nothing
    end)
    transport = HT.Transport(max_idle_per_host = 4, max_idle_total = 4)
    try
        req1 = HT.Request("GET", "/one"; host = address, body = HT.EmptyBody(), content_length = 0)
        res1 = HT.roundtrip!(transport, address, req1)
        first_byte = Vector{UInt8}(undef, 1)
        @test HT.body_read!(res1.body, first_byte) == 1
        HT.body_close!(res1.body)
        @test HT.idle_connection_count(transport) == 0

        req2 = HT.Request("GET", "/two"; host = address, body = HT.EmptyBody(), content_length = 0)
        res2 = HT.roundtrip!(transport, address, req2)
        @test res2.status == 200
        @test String(_read_all_transport_body_bytes(res2.body)) == "second-response"
        _wait_task!(server_task)
        @test accept_count[] == 2
        @test !same_conn_second_request[]
    finally
        close(transport)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP client transport retries idempotent request on stale reused conn" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    accept_count = Ref(0)
    methods = String[]
    paths = String[]
    bodies = String[]
    first_conn_closed = Channel{Nothing}(1)
    server_task = errormonitor(Threads.@spawn begin
        conn1 = NC.accept(listener)
        accept_count[] += 1
        try
            req1 = HT.read_request(HT._ConnReader(conn1))
            push!(methods, req1.method)
            push!(paths, req1.target)
            push!(bodies, String(_read_all_transport_body_bytes(req1.body)))
            _write_response_to_conn!(conn1, req1; body_text = "warmup")
        finally
            HTTP.@try_ignore NC.close(conn1)
            put!(first_conn_closed, nothing)
        end
        conn2 = NC.accept(listener)
        accept_count[] += 1
        try
            req2 = HT.read_request(HT._ConnReader(conn2))
            push!(methods, req2.method)
            push!(paths, req2.target)
            push!(bodies, String(_read_all_transport_body_bytes(req2.body)))
            _write_response_to_conn!(conn2, req2; body_text = "retried", close_conn = true)
        finally
            HTTP.@try_ignore NC.close(conn2)
        end
        return nothing
    end)
    transport = HT.Transport(max_idle_per_host = 4, max_idle_total = 4)
    try
        req1 = HT.Request("GET", "/warmup"; host = address, body = HT.EmptyBody(), content_length = 0)
        res1 = HT.roundtrip!(transport, address, req1)
        @test String(_read_all_transport_body_bytes(res1.body)) == "warmup"
        take!(first_conn_closed)
        req2 = HT.Request(
            "QUERY",
            "/retry";
            host = address,
            body = HT.BytesBody(collect(codeunits("select=1"))),
            content_length = 8,
        )
        res2 = HT.roundtrip!(transport, address, req2)
        @test res2.status == 200
        @test String(_read_all_transport_body_bytes(res2.body)) == "retried"
        _wait_task!(server_task)
        @test accept_count[] == 2
        @test methods == ["GET", "QUERY"]
        @test paths == ["/warmup", "/retry"]
        @test bodies == ["", "select=1"]
    finally
        close(transport)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP client transport force-fresh acquire replaces reused conns" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    address = ND.join_host_port("127.0.0.1", Int((NC.addr(listener)::NC.SocketAddrV4).port))
    accepted = Channel{NC.Conn}(3)
    server_task = Threads.@spawn begin
        for _ in 1:3
            put!(accepted, NC.accept(listener))
        end
        return nothing
    end
    transport = HT.Transport(max_idle_per_host = 1, max_idle_total = 1, max_conns_per_host = 1)
    plan = HT._proxy_plan(transport.proxy, false, address)
    server_conns = NC.Conn[]
    first_conn = nothing
    fresh_conn = nothing
    replacement_conn = nothing
    try
        first_conn = HT._acquire_conn!(transport, plan, address, false, nothing)
        push!(server_conns, take!(accepted))

        acquire_task = Threads.@spawn try
            HT._acquire_conn!(
                transport,
                plan,
                address,
                false,
                nothing;
                force_fresh = true,
            )
        finally
            lock(transport.lock)
            try
                notify(transport.waiter_condition)
            finally
                unlock(transport.lock)
            end
        end
        queued = _wait_for_transport_waiter_or_task!(transport, plan.pool_key, acquire_task)
        if !queued
            unexpected_conn = fetch(acquire_task)
            HT._close_owned_conn!(transport, unexpected_conn::HT.Conn)
        end
        @test queued

        # The normal handoff path offers `first_conn` to the waiter. A
        # force-fresh acquire must transfer that counted slot to a fresh dial.
        HT._put_idle_conn!(transport, first_conn::HT.Conn)
        first_conn = nothing
        fresh_conn = fetch(acquire_task)
        @test !(fresh_conn::HT.Conn).reused
        @test lock(transport.lock) do
            HT._conn_slots_locked(transport, plan.pool_key) == 1 && isempty(transport.waiters)
        end
        push!(server_conns, take!(accepted))
        @test length(server_conns) == 2

        # Exercise the other acquisition branch. This time the force-fresh
        # caller finds a reused connection already parked in the idle pool.
        HT._put_idle_conn!(transport, fresh_conn::HT.Conn)
        fresh_conn = nothing
        replacement_conn = HT._acquire_conn!(
            transport,
            plan,
            address,
            false,
            nothing,
            Int64(1);
            force_fresh = true,
        )
        @test !(replacement_conn::HT.Conn).reused
        @test lock(transport.lock) do
            HT._conn_slots_locked(transport, plan.pool_key) == 1 && isempty(transport.waiters)
        end
        push!(server_conns, take!(accepted))
        @test length(server_conns) == 3
        _wait_task!(server_task)
    finally
        first_conn === nothing || HT._close_owned_conn!(transport, first_conn::HT.Conn)
        fresh_conn === nothing || HT._close_owned_conn!(transport, fresh_conn::HT.Conn)
        replacement_conn === nothing || HT._close_owned_conn!(transport, replacement_conn::HT.Conn)
        for conn in server_conns
            HTTP.@try_ignore NC.close(conn)
        end
        close(transport)
        HTTP.@try_ignore NC.close(listener)
        HTTP.@try_ignore wait(server_task)
    end
end

@testset "HTTP client transport keeps a fresh idle conn while evicting an expired peer" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    address = ND.join_host_port("127.0.0.1", Int((NC.addr(listener)::NC.SocketAddrV4).port))
    accepted = Channel{NC.Conn}(2)
    server_task = Threads.@spawn begin
        for _ in 1:2
            put!(accepted, NC.accept(listener))
        end
        return nothing
    end
    transport = HT.Transport(
        max_idle_per_host = 2,
        max_idle_total = 2,
        max_conns_per_host = 2,
        idle_timeout_ns = 1,
    )
    plan = HT._proxy_plan(transport.proxy, false, address)
    stale_conn = nothing
    fresh_conn = nothing
    acquired_conn = nothing
    server_conns = NC.Conn[]
    try
        stale_conn = HT._acquire_conn!(transport, plan, address, false, nothing)
        push!(server_conns, take!(accepted))
        fresh_conn = HT._acquire_conn!(transport, plan, address, false, nothing)
        push!(server_conns, take!(accepted))
        _wait_task!(server_task)

        HT._put_idle_conn!(transport, stale_conn::HT.Conn)
        HT._put_idle_conn!(transport, fresh_conn::HT.Conn)
        (stale_conn::HT.Conn).last_used_ns = 0
        (fresh_conn::HT.Conn).last_used_ns = typemax(Int64)
        (fresh_conn::HT.Conn).last_used_wall_ns = typemax(Int64)

        acquired_conn = HT._acquire_conn!(transport, plan, address, false, nothing)
        @test acquired_conn === fresh_conn
        @test HT._conn_closed(stale_conn::HT.Conn)
        @test (@atomic transport.idle_total) == 0
        @test lock(transport.lock) do
            HT._conn_slots_locked(transport, plan.pool_key) == 1
        end

        HT._close_owned_conn!(transport, acquired_conn::HT.Conn)
        acquired_conn = nothing
        fresh_conn = nothing
        @test lock(transport.lock) do
            HT._conn_slots_locked(transport, plan.pool_key) == 0
        end
    finally
        acquired_conn === nothing || HT._close_owned_conn!(transport, acquired_conn::HT.Conn)
        fresh_conn === nothing || HT._close_owned_conn!(transport, fresh_conn::HT.Conn)
        stale_conn === nothing || HT._close_owned_conn!(transport, stale_conn::HT.Conn)
        close(transport)
        for conn in server_conns
            HTTP.@try_ignore NC.close(conn)
        end
        HTTP.@try_ignore NC.close(listener)
        HTTP.@try_ignore wait(server_task)
    end
end

@testset "HTTP client transport counts time suspended as idle time" begin
    # While a machine is suspended (a Fly.io Machine, a sleeping laptop), its
    # monotonic clock stops and its wall clock keeps counting. Over one Fly.io
    # suspend they advanced 25 s and 551 s. A connection idle that long is past
    # the default 90 s limit and must not be reused: the peer or a NAT has
    # dropped it without a FIN or RST, so the socket still looks open.
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    address = ND.join_host_port("127.0.0.1", Int((NC.addr(listener)::NC.SocketAddrV4).port))
    accepted = Channel{NC.Conn}(1)
    server_task = Threads.@spawn put!(accepted, NC.accept(listener))
    transport = HT.Transport()
    plan = HT._proxy_plan(transport.proxy, false, address)
    suspended_conn = nothing
    acquired_conn = nothing
    server_conn = nothing
    try
        suspended_conn = HT._acquire_conn!(transport, plan, address, false, nothing)
        server_conn = take!(accepted)
        _wait_task!(server_task)
        HT._put_idle_conn!(transport, suspended_conn::HT.Conn)
        (suspended_conn::HT.Conn).last_used_ns -= 25_000_000_000
        (suspended_conn::HT.Conn).last_used_wall_ns -= 551_000_000_000

        # A new connection completes in the listener's backlog without an accept.
        acquired_conn = HT._acquire_conn!(transport, plan, address, false, nothing)
        @test acquired_conn !== suspended_conn
        @test HT._conn_closed(suspended_conn::HT.Conn)
        @test (@atomic transport.idle_total) == 0
    finally
        acquired_conn === nothing || HT._close_owned_conn!(transport, acquired_conn::HT.Conn)
        suspended_conn === nothing || suspended_conn === acquired_conn ||
            HT._close_owned_conn!(transport, suspended_conn::HT.Conn)
        close(transport)
        server_conn === nothing || HTTP.@try_ignore NC.close(server_conn::NC.Conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP client transport releases a slot after an earlier raw close" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    address = ND.join_host_port("127.0.0.1", Int((NC.addr(listener)::NC.SocketAddrV4).port))
    accepted = Channel{NC.Conn}(1)
    server_task = Threads.@spawn put!(accepted, NC.accept(listener))
    transport = HT.Transport(max_idle_per_host = 1, max_idle_total = 1, max_conns_per_host = 1)
    plan = HT._proxy_plan(transport.proxy, false, address)
    conn = nothing
    server_conn = nothing
    try
        conn = HT._acquire_conn!(transport, plan, address, false, nothing)
        server_conn = take!(accepted)
        _wait_task!(server_task)
        @test HT._close_conn!(conn::HT.Conn)
        HT._close_owned_conn!(transport, conn::HT.Conn)
        conn = nothing
        @test lock(transport.lock) do
            HT._conn_slots_locked(transport, plan.pool_key) == 0
        end
    finally
        conn === nothing || HT._close_owned_conn!(transport, conn::HT.Conn)
        close(transport)
        server_conn === nothing || HTTP.@try_ignore NC.close(server_conn::NC.Conn)
        HTTP.@try_ignore NC.close(listener)
        HTTP.@try_ignore wait(server_task)
    end
end

@testset "HTTP client transport retries replayable requests on stale connections" begin
    for (method, payload) in (("PUT", "payload"), ("DELETE", ""), ("GET", ""))
        listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
        address = ND.join_host_port("127.0.0.1", Int((NC.addr(listener)::NC.SocketAddrV4).port))
        first_conn_closed = Channel{Nothing}(1)
        seen = Tuple{String,String}[]
        server_task = Threads.@spawn begin
            conn1 = NC.accept(listener)
            try
                warmup = HT.read_request(HT._ConnReader(conn1))
                push!(seen, (warmup.method, String(_read_all_transport_body_bytes(warmup.body))))
                _write_response_to_conn!(conn1, warmup; body_text = "warmup")
            finally
                HTTP.@try_ignore NC.close(conn1)
                put!(first_conn_closed, nothing)
            end

            conn2 = NC.accept(listener)
            try
                retried = HT.read_request(HT._ConnReader(conn2))
                push!(seen, (retried.method, String(_read_all_transport_body_bytes(retried.body))))
                _write_response_to_conn!(conn2, retried; body_text = "recovered", close_conn = true)
            finally
                HTTP.@try_ignore NC.close(conn2)
            end
            return nothing
        end
        transport = HT.Transport(max_idle_per_host = 1, max_idle_total = 1)
        try
            warmup = HT.Request("GET", "/warmup"; host = address, body = HT.EmptyBody(), content_length = 0)
            warmup_response = HT.roundtrip!(transport, address, warmup)
            @test String(_read_all_transport_body_bytes(warmup_response.body)) == "warmup"
            take!(first_conn_closed)

            close_count = Ref(0)
            body = method == "GET" ?
                HT.CallbackBody(dst -> error("an empty HTTP/1 body must not be read"), () -> (close_count[] += 1)) :
                isempty(payload) ? HT.EmptyBody() : HT.BytesBody(collect(codeunits(payload)))
            request = HT.Request(method, "/retry"; host = address, body = body, content_length = ncodeunits(payload))
            response = HT.roundtrip!(transport, address, request)
            @test String(_read_all_transport_body_bytes(response.body)) == "recovered"
            _wait_task!(server_task)
            @test seen == [("GET", ""), (method, payload)]
            method == "GET" && @test close_count[] == 1
        finally
            close(transport)
            HTTP.@try_ignore NC.close(listener)
            HTTP.@try_ignore wait(server_task)
        end
    end
end

end

@testset "HTTP client transport treats not-pollable reused errors as retryable" begin
    @test HT._retryable_method("QUERY")
    @test HT._retryable_request(HT.Request("PUT", "/"; body = HT.BytesBody(UInt8[0x78]), content_length = 1))
    @test HT._retryable_request(HT.Request("DELETE", "/"; body = HT.EmptyBody(), content_length = 0))
    @test HT._retryable_reused_conn_error(Reseau.IOPoll.NotPollableError())
end

@testset "HTTP client transport types TLS dial failures as handshake errors (#1353)" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    address = ND.join_host_port("127.0.0.1", Int((NC.addr(listener)::NC.SocketAddrV4).port))
    server_task = errormonitor(Threads.@spawn begin
        conn = NC.accept(listener)
        try
            # Not a TLS server: answer the ClientHello with plaintext so the
            # client's record parsing fails during the handshake.
            _write_all_tcp!(conn, collect(codeunits("HTTP/1.1 400 Bad Request\r\ncontent-length: 0\r\n\r\n")))
        finally
            HTTP.@try_ignore NC.close(conn)
        end
        return nothing
    end)
    transport = HT.Transport(tls_config = Reseau.TLS.Config(verify_peer = false, verify_hostname = true))
    try
        req = HT.Request("GET", "/handshake"; host = address, body = HT.EmptyBody(), content_length = 0)
        err = try
            HT.roundtrip!(transport, address, req; secure = true, server_name = "localhost")
            nothing
        catch e
            e
        end
        @test err isa HT.TLSHandshakeError
        @test (err::HT.TLSHandshakeError).cause isa Reseau.TLS.TLSError
        _wait_task!(server_task)
    finally
        close(transport)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP client TLS handshake past the connect deadline is a timeout" begin
    # The TCP connect has no deadline and the connect deadline has already
    # passed, so the handshake's first write fails.
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    address = ND.join_host_port("127.0.0.1", Int((NC.addr(listener)::NC.SocketAddrV4).port))
    server_task = errormonitor(Threads.@spawn begin
        for _ in 1:2
            conn = NC.accept(listener)
            HTTP.@try_ignore read(conn)
            HTTP.@try_ignore NC.close(conn)
        end
        return nothing
    end)
    tls_config = TL.Config(verify_peer = false, verify_hostname = false)
    transport = HT.Transport(tls_config = tls_config)
    try
        plan = HT._proxy_plan(transport.proxy, true, address)
        h1_err = try
            HT._new_conn!(transport, plan, address, true, "localhost", transport.host_resolver, Int64(1), Int64(5_000_000_000))
            nothing
        catch e
            e
        end
        h2_err = try
            HT.connect_h2!(address; secure = true, tls_config = tls_config, connect_deadline_ns = Int64(1))
            nothing
        catch e
            e
        end
        for err in (h1_err, h2_err)
            @test err isa TL.TLSHandshakeTimeoutError
            @test HT.isrecoverable(err)
            wrapped = HT._wrap_client_transport_error(err, "request")
            @test wrapped isa HT.TimeoutError && wrapped.operation == "tls_handshake"
        end
        _wait_task!(server_task)
    finally
        close(transport)
        HTTP.@try_ignore NC.close(listener)
    end
    # The request deadline is a request timeout when it came first.
    deadline_err = TL.TLSError("handshake", Int32(0), "i/o timeout", Reseau.IOPoll.DeadlineExceededError())
    @test HT._tls_setup_error(deadline_err, Int64(5), Int64(100), Int64(200)) isa TL.TLSHandshakeTimeoutError
    request_err = HT._tls_setup_error(deadline_err, Int64(5), Int64(100), Int64(100))
    @test request_err isa Reseau.IOPoll.DeadlineExceededError
    @test HT._wrap_client_transport_error(request_err, "request").operation == "request"
    @test HT._tls_setup_error(TL.TLSError("handshake", Int32(0), "bad certificate", nothing), Int64(5), Int64(100), Int64(0)) isa HT.TLSHandshakeError
end

@testset "HTTP client transport classifies TLS-wrapped reused errors by cause (#1353)" begin
    # A dead reused TLS connection surfaces reads/writes as TLSError wrapping
    # the underlying transport failure (e.g. an RST as SystemError); classify
    # by the cause so the reused-connection retry engages.
    @test HT._retryable_reused_conn_error(
        Reseau.TLS.TLSError("read", Int32(0), "unexpected TLS failure", SystemError("read", 0)),
    )
    @test HT._retryable_reused_conn_error(
        Reseau.TLS.TLSError("read", Int32(0), "unexpected EOF", EOFError()),
    )
    # Reproduce Reseau's private mid-record EOF sentinel. Production code must
    # classify the public TLSError message instead of naming this private type.
    unexpected_eof_cause = ErrorException("opaque TLS record EOF cause")
    @test HT._retryable_reused_conn_error(
        Reseau.TLS.TLSError("read", Int32(0), "unexpected EOF", unexpected_eof_cause),
    )
    # Causeless TLS protocol failures and deadline expiries are not dead-conn
    # signatures.
    @test !HT._retryable_reused_conn_error(
        Reseau.TLS.TLSError("read", Int32(0), "bad record mac", nothing),
    )
    @test !HT._retryable_reused_conn_error(
        Reseau.TLS.TLSError("read", Int32(0), "i/o timeout", Reseau.IOPoll.DeadlineExceededError()),
    )
end

@testset "HTTP public client APIs wrap established TLS record truncation" begin
    cert_file = joinpath(@__DIR__, "resources", "unittests.crt")
    key_file = joinpath(@__DIR__, "resources", "unittests.key")
    listener = TL.listen(
        "tcp",
        "127.0.0.1:0",
        TL.Config(
            verify_peer = false,
            cert_file = cert_file,
            key_file = key_file,
        );
        backlog = 8,
    )
    port = Int((TL.addr(listener)::NC.SocketAddrV4).port)
    address = ND.join_host_port("localhost", port)
    partial_record = UInt8[0x17, 0x03, 0x03, 0x00, 0x10, 0x00]
    server_task = Threads.@spawn begin
        for _ in 1:4
            tls_conn = nothing
            try
                tls_conn = TL.accept(listener)
                TL.handshake!(tls_conn::TL.Conn)
                request = HT.read_request(HT._ConnReader(tls_conn::TL.Conn))
                if startswith(request.target, "/body")
                    write(tls_conn::TL.Conn, "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n")
                    flush(tls_conn::TL.Conn)
                end
                tcp = TL.net_conn(tls_conn::TL.Conn)::NC.Conn
                _write_all_tcp!(tcp, partial_record)
                HTTP.@try_ignore NC.close(tcp)
            finally
                tls_conn === nothing || HTTP.@try_ignore TL.close(tls_conn::TL.Conn)
            end
        end
        return nothing
    end
    transport = HT.Transport(
        tls_config = TL.Config(verify_peer = false, verify_hostname = false),
        max_idle_per_host = 1,
        max_idle_total = 1,
    )
    client = HT.Client(transport = transport, cookiejar = nothing, prefer_http2 = false)
    try
        for api in (:roundtrip, :open), phase in (:head, :body)
            target = "/$(phase)-$(api)"
            err = if api === :roundtrip
                response = nothing
                try
                    request = HT.Request("GET", target; host = address, body = HT.EmptyBody(), content_length = 0)
                    response = HT.roundtrip!(transport, address, request; secure = true, server_name = "localhost")
                    phase === :body && HT.body_read!(response.body, Vector{UInt8}(undef, 5))
                    nothing
                catch caught
                    caught
                finally
                    response === nothing || HTTP.@try_ignore HT.body_close!(response.body)
                end
            else
                stream = HT.open(
                    :GET,
                    "https://$(address)$(target)";
                    client = client,
                    protocol = :h1,
                    retry = false,
                )
                try
                    HT.startread(stream)
                    phase === :body && read(stream)
                    nothing
                catch caught
                    caught
                finally
                    close(stream)
                end
            end
            @test err isa HT.TLSTransportError
            @test (err::HT.TLSTransportError).cause isa TL.TLSError
        end
        _wait_task!(server_task)
    finally
        close(client)
        HTTP.@try_ignore TL.close(listener)
        HTTP.@try_ignore wait(server_task)
    end
end

@testset "HTTP client transport survives a fully poisoned idle pool (#1353)" begin
    # Pooled connections can die in correlated batches (dialed together, then
    # discarded together by the peer while parked). The reused-connection retry
    # must keep retrying while failures land on reused connections — through
    # every dead pooled connection — until it reaches a fresh dial, instead of
    # giving up after a single retry.
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    accept_count = Ref(0)
    paths = String[]
    both_warmups_read = Channel{Nothing}(2)
    warmup_conns_closed = Channel{Nothing}(1)
    server_task = errormonitor(Threads.@spawn begin
        # Hold both warmup responses until both requests have arrived so the
        # client provably opens two separate connections.
        conn1 = NC.accept(listener)
        accept_count[] += 1
        req1 = HT.read_request(HT._ConnReader(conn1))
        push!(paths, req1.target)
        put!(both_warmups_read, nothing)
        conn2 = NC.accept(listener)
        accept_count[] += 1
        req2 = HT.read_request(HT._ConnReader(conn2))
        push!(paths, req2.target)
        put!(both_warmups_read, nothing)
        # Keep-alive responses so the client parks both connections.
        _write_response_to_conn!(conn1, req1; body_text = "warmup1")
        _write_response_to_conn!(conn2, req2; body_text = "warmup2")
        # Correlated death: discard both parked connections at once.
        take!(warmup_conns_closed)
        HTTP.@try_ignore NC.close(conn1)
        HTTP.@try_ignore NC.close(conn2)
        conn3 = NC.accept(listener)
        accept_count[] += 1
        try
            req3 = HT.read_request(HT._ConnReader(conn3))
            push!(paths, req3.target)
            _write_response_to_conn!(conn3, req3; body_text = "recovered", close_conn = true)
        finally
            HTTP.@try_ignore NC.close(conn3)
        end
        return nothing
    end)
    transport = HT.Transport(max_idle_per_host = 4, max_idle_total = 4)
    try
        warmup1 = errormonitor(Threads.@spawn begin
            req = HT.Request("GET", "/warmup1"; host = address, body = HT.EmptyBody(), content_length = 0)
            res = HT.roundtrip!(transport, address, req)
            String(_read_all_transport_body_bytes(res.body))
        end)
        warmup2 = errormonitor(Threads.@spawn begin
            take!(both_warmups_read)  # conn1's request is in: this dials conn2
            req = HT.Request("GET", "/warmup2"; host = address, body = HT.EmptyBody(), content_length = 0)
            res = HT.roundtrip!(transport, address, req)
            String(_read_all_transport_body_bytes(res.body))
        end)
        @test fetch(warmup1) == "warmup1"
        @test fetch(warmup2) == "warmup2"
        take!(both_warmups_read)
        put!(warmup_conns_closed, nothing)
        # Both parked connections are now dead; the FINs may take a moment to
        # be delivered, but reads observe them either way once we try to reuse.
        req = HT.Request("GET", "/poisoned"; host = address, body = HT.EmptyBody(), content_length = 0)
        res = HT.roundtrip!(transport, address, req)
        @test res.status == 200
        @test String(_read_all_transport_body_bytes(res.body)) == "recovered"
        _wait_task!(server_task)
        @test accept_count[] == 3
        @test paths == ["/warmup1", "/warmup2", "/poisoned"]
    finally
        close(transport)
        HTTP.@try_ignore NC.close(listener)
    end
end

if _http_windows_ci()
    @testset "HTTP client transport forces a fresh final retry during concurrent handoff" begin
        @test_skip true
    end
else
@testset "HTTP client transport forces a fresh final retry during concurrent handoff" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    address = ND.join_host_port("127.0.0.1", Int((NC.addr(listener)::NC.SocketAddrV4).port))
    first_request_read = Channel{Nothing}(1)
    blocker_parked = Channel{Nothing}(1)
    accept_count = Ref(0)
    paths = String[]
    server_task = Threads.@spawn begin
        conn_a = NC.accept(listener)
        accept_count[] += 1
        conn_b = nothing
        try
            warmup = HT.read_request(HT._ConnReader(conn_a))
            push!(paths, warmup.target)
            _read_all_transport_body_bytes(warmup.body)
            put!(first_request_read, nothing)

            conn_b = NC.accept(listener)
            accept_count[] += 1
            blocker = HT.read_request(HT._ConnReader(conn_b::NC.Conn))
            push!(paths, blocker.target)
            _read_all_transport_body_bytes(blocker.body)

            # Return A first so it becomes the victim's reused connection.
            _write_response_to_conn!(conn_a, warmup; body_text = "warmup")
            victim = HT.read_request(HT._ConnReader(conn_a))
            push!(paths, victim.target)
            _read_all_transport_body_bytes(victim.body)

            # Return B while the victim is blocked on A. After B is parked,
            # close both connections before allowing the victim to retry.
            _write_response_to_conn!(conn_b::NC.Conn, blocker; body_text = "blocker")
            take!(blocker_parked)
            HTTP.@try_ignore NC.close(conn_b::NC.Conn)
            conn_b = nothing
            HTTP.@try_ignore NC.close(conn_a)

            conn_c = NC.accept(listener)
            accept_count[] += 1
            try
                recovered = HT.read_request(HT._ConnReader(conn_c))
                push!(paths, recovered.target)
                _read_all_transport_body_bytes(recovered.body)
                _write_response_to_conn!(conn_c, recovered; body_text = "recovered", close_conn = true)
            finally
                HTTP.@try_ignore NC.close(conn_c)
            end
        finally
            conn_b === nothing || HTTP.@try_ignore NC.close(conn_b::NC.Conn)
            HTTP.@try_ignore NC.close(conn_a)
        end
        return nothing
    end
    transport = HT.Transport(
        max_idle_per_host = 1,
        max_idle_total = 2,
        max_conns_per_host = 2,
    )
    blocker_task = nothing
    try
        warmup_task = errormonitor(Threads.@spawn begin
            request = HT.Request("GET", "/warmup"; host = address, body = HT.EmptyBody(), content_length = 0)
            response = HT.roundtrip!(transport, address, request)
            return String(_read_all_transport_body_bytes(response.body))
        end)
        take!(first_request_read)
        blocker_task = errormonitor(Threads.@spawn begin
            request = HT.Request("GET", "/blocker"; host = address, body = HT.EmptyBody(), content_length = 0)
            response = HT.roundtrip!(transport, address, request)
            body = String(_read_all_transport_body_bytes(response.body))
            put!(blocker_parked, nothing)
            return body
        end)
        @test fetch(warmup_task) == "warmup"

        victim = HT.Request("GET", "/victim"; host = address, body = HT.EmptyBody(), content_length = 0)
        response = HT.roundtrip!(transport, address, victim)
        @test String(_read_all_transport_body_bytes(response.body)) == "recovered"
        @test fetch(blocker_task::Task) == "blocker"
        _wait_task!(server_task)
        @test accept_count[] == 3
        @test paths == ["/warmup", "/blocker", "/victim", "/victim"]
    finally
        isready(blocker_parked) || put!(blocker_parked, nothing)
        close(transport)
        HTTP.@try_ignore NC.close(listener)
        HTTP.@try_ignore wait(server_task)
    end
end
end

@testset "close_idle_connections! clears the default and per-client pools" begin
    server = HTTP.serve!("127.0.0.1", 0) do req
        return HTTP.Response(200, "ok")
    end
    try
        url = "http://127.0.0.1:$(HTTP.port(server))/"
        # A default-client GET leaves a reusable idle connection in the pool.
        HTTP.get(url)
        client = HTTP._DEFAULT_CLIENT[]
        @test client !== nothing
        @test HT.idle_connection_count(client.transport) >= 1
        # No-arg form closes the default client's idle connections.
        @test HTTP.close_idle_connections!() === nothing
        @test HT.idle_connection_count(client.transport) == 0
        # The Client overload delegates to its transport.
        @test HTTP.close_idle_connections!(client) === nothing
    finally
        close(server)
    end
end

@testset "local_addr binds outbound connections to a source IP (#834)" begin
    # Normalizer: IP-literal strings become ephemeral-port endpoints; ready-made
    # SocketEndpoints pass through; junk is rejected (Go net.Dialer.LocalAddr model).
    n = HT._normalize_local_addr
    @test n(nothing) === nothing
    a4 = n("127.0.0.1")
    @test a4 isa NC.SocketAddrV4 && a4.ip == (0x7f, 0x00, 0x00, 0x01) && a4.port == 0x0000
    a6 = n("::1")
    @test a6 isa NC.SocketAddrV6 && a6.port == 0x0000
    fixed = NC.SocketAddrV4((10, 0, 0, 1), 5555)
    @test n(fixed) === fixed
    @test_throws ArgumentError n("not-an-ip")
    @test_throws ArgumentError n("")
    @test_throws ArgumentError n(12345)

    server = HTTP.serve!("127.0.0.1", 0) do req
        return HTTP.Response(200, "bound")
    end
    try
        url = "http://127.0.0.1:$(HTTP.port(server))/"

        # Client-level binding to a valid local source succeeds.
        client = HTTP.Client(local_addr = "127.0.0.1")
        resp = HTTP.get(url; client = client)
        @test resp.status == 200
        @test String(resp.body) == "bound"

        # Transport-level binding is the canonical form and behaves identically.
        tclient = HTTP.Client(transport = HTTP.Transport(local_addr = "127.0.0.1"))
        @test HTTP.get(url; client = tclient).status == 200

        # Binding to an address not assigned to any interface must fail at bind()
        # (EADDRNOTAVAIL) — proof the source address is actually applied, not ignored.
        @test_throws Exception HTTP.get(
            url;
            client = HTTP.Client(local_addr = "203.0.113.7"),  # TEST-NET-3, never local
            retry = false,
            connect_timeout = 5,
        )

        # local_addr is ambiguous alongside an explicit transport.
        @test_throws ArgumentError HTTP.Client(transport = HTTP.Transport(), local_addr = "127.0.0.1")
    finally
        HTTP.forceclose(server)
        wait(server)
    end
end

@testset "Keep-Alive timeout hint parsing (#1155)" begin
    hint = value -> HT._keepalive_timeout_hint_ns(HT.Headers("Keep-Alive" => value))
    @test hint("timeout=5") == 5_000_000_000
    @test hint("timeout=5, max=100") == 5_000_000_000
    @test hint("max=100, timeout=7") == 7_000_000_000
    @test hint("Timeout = 3") == 3_000_000_000
    @test hint("timeout=\"4\"") == 4_000_000_000
    @test hint("timeout=0") == 0
    @test hint("max=100") == -1
    @test hint("timeout=abc") == -1
    @test hint("timeout=-5") == -1
    @test hint("timeout=+5") == -1
    @test hint("timeout=1.5") == -1
    @test hint("timeout=") == -1
    @test hint("timeout") == -1
    @test hint("") == -1
    @test HT._keepalive_timeout_hint_ns(HT.Headers()) == -1
    @test hint("timeout=99999999999999999999") == HT._KEEPALIVE_TIMEOUT_MAX_S * 1_000_000_000
    # Multiple header lines: the first well-formed timeout wins.
    multi = HT.Headers("Keep-Alive" => "max=5", "Keep-Alive" => "timeout=2")
    @test HT._keepalive_timeout_hint_ns(multi) == 2_000_000_000
end

@testset "HTTP client transport evicts an idle conn past its server keep-alive window (#1155)" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    address = ND.join_host_port("127.0.0.1", Int((NC.addr(listener)::NC.SocketAddrV4).port))
    accepted = Channel{NC.Conn}(2)
    server_task = Threads.@spawn begin
        for _ in 1:2
            put!(accepted, NC.accept(listener))
        end
        return nothing
    end
    # The pool-wide idle timeout is disabled, so only the per-connection
    # server hint can expire a pooled connection here.
    transport = HT.Transport(
        max_idle_per_host = 2,
        max_idle_total = 2,
        max_conns_per_host = 2,
        idle_timeout_ns = 0,
    )
    plan = HT._proxy_plan(transport.proxy, false, address)
    stale_conn = nothing
    fresh_conn = nothing
    acquired_conn = nothing
    server_conns = NC.Conn[]
    try
        stale_conn = HT._acquire_conn!(transport, plan, address, false, nothing)
        push!(server_conns, take!(accepted))
        fresh_conn = HT._acquire_conn!(transport, plan, address, false, nothing)
        push!(server_conns, take!(accepted))
        _wait_task!(server_task)

        HT._put_idle_conn!(transport, stale_conn::HT.Conn)
        HT._put_idle_conn!(transport, fresh_conn::HT.Conn)
        (stale_conn::HT.Conn).keepalive_timeout_ns = 1
        (stale_conn::HT.Conn).last_used_ns = 0
        (fresh_conn::HT.Conn).keepalive_timeout_ns = 1
        (fresh_conn::HT.Conn).last_used_ns = typemax(Int64)
        (fresh_conn::HT.Conn).last_used_wall_ns = typemax(Int64)

        acquired_conn = HT._acquire_conn!(transport, plan, address, false, nothing)
        @test acquired_conn === fresh_conn
        @test HT._conn_closed(stale_conn::HT.Conn)
        @test (@atomic transport.idle_total) == 0

        HT._close_owned_conn!(transport, acquired_conn::HT.Conn)
        acquired_conn = nothing
        fresh_conn = nothing
    finally
        acquired_conn === nothing || HT._close_owned_conn!(transport, acquired_conn::HT.Conn)
        fresh_conn === nothing || HT._close_owned_conn!(transport, fresh_conn::HT.Conn)
        stale_conn === nothing || HT._close_owned_conn!(transport, stale_conn::HT.Conn)
        close(transport)
        for conn in server_conns
            HTTP.@try_ignore NC.close(conn)
        end
        HTTP.@try_ignore NC.close(listener)
        HTTP.@try_ignore wait(server_task)
    end
end

@testset "HTTP client transport honors the server Keep-Alive timeout hint end to end (#1155)" begin
    for (hint, expect_reuse, expect_bound_ns) in (
        ("timeout=5, max=100", true, 4_000_000_000),
        ("max=100", true, 0),
        ("timeout=1", false, 0),
    )
        listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
        laddr = NC.addr(listener)::NC.SocketAddrV4
        address = ND.join_host_port("127.0.0.1", Int(laddr.port))
        response_bytes = collect(codeunits("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nKeep-Alive: $(hint)\r\n\r\nok"))
        server_task = errormonitor(Threads.@spawn begin
            nconns = 0
            served = 0
            while served < 2
                conn = NC.accept(listener)
                nconns += 1
                served_here = 0
                reader = HT._ConnReader(conn)
                try
                    while served < 2
                        request = HT.read_request(reader)
                        _read_all_transport_body_bytes(request.body)
                        _write_all_tcp!(conn, response_bytes)
                        served += 1
                        served_here += 1
                    end
                catch err
                    # A non-reusable client closes between requests.
                    served_here > 0 || rethrow()
                finally
                    HTTP.@try_ignore NC.close(conn)
                end
            end
            return nconns
        end)
        transport = HT.Transport(max_idle_per_host = 2, max_idle_total = 2)
        try
            for i in 1:2
                request = HT.Request("GET", "/$(i)"; host = address, body = HT.EmptyBody(), content_length = 0)
                response = HT.roundtrip!(transport, address, request)
                @test String(_read_all_transport_body_bytes(response.body)) == "ok"
                HT.body_close!(response.body)
                if expect_reuse
                    @test HT.idle_connection_count(transport) == 1
                    pooled = lock(transport.lock) do
                        first(first(values(transport.idle)))
                    end
                    @test pooled.keepalive_timeout_ns == expect_bound_ns
                else
                    @test HT.idle_connection_count(transport) == 0
                end
            end
            @test fetch(server_task) == (expect_reuse ? 1 : 2)
        finally
            close(transport)
            HTTP.@try_ignore NC.close(listener)
            HTTP.@try_ignore wait(server_task)
        end
    end
end

@testset "HTTP client transport skips an idle conn the server already closed" begin
    # Servers such as MinIO close idle keep-alive connections without a
    # Keep-Alive hint. A POST is not retried on a dead reused connection, so
    # the pool must not hand that connection out. Live idle conns stay reused.
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    address = ND.join_host_port("127.0.0.1", Int((NC.addr(listener)::NC.SocketAddrV4).port))
    response_bytes = collect(codeunits("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"))
    first_closed = Channel{Nothing}(1)
    server_task = errormonitor(Threads.@spawn begin
        nconns = 0
        for requests_on_conn in (1, 2)
            conn = NC.accept(listener)
            nconns += 1
            reader = HT._ConnReader(conn)
            try
                for _ in 1:requests_on_conn
                    request = HT.read_request(reader)
                    _read_all_transport_body_bytes(request.body)
                    _write_all_tcp!(conn, response_bytes)
                end
            finally
                HTTP.@try_ignore NC.close(conn)
                nconns == 1 && put!(first_closed, nothing)
            end
        end
        return nconns
    end)
    transport = HT.Transport(max_idle_per_host = 2, max_idle_total = 2)
    try
        for (i, method) in enumerate(("GET", "POST", "POST"))
            body = method == "GET" ? HT.EmptyBody() : HT.BytesBody(UInt8[0x78])
            request = HT.Request(method, "/$(i)"; host = address, body = body, content_length = method == "GET" ? 0 : 1)
            response = HT.roundtrip!(transport, address, request)
            @test String(_read_all_transport_body_bytes(response.body)) == "ok"
            HT.body_close!(response.body)
            if i == 1
                # Loopback delivers the server's FIN before its close returns.
                take!(first_closed)
                @test HT.idle_connection_count(transport) == 1
            end
        end
        # One conn for the GET; the POSTs share a second one.
        @test fetch(server_task) == 2
    finally
        close(transport)
        HTTP.@try_ignore NC.close(listener)
        HTTP.@try_ignore wait(server_task)
    end
end

@testset "HTTP client transport skips an idle TLS conn the server already closed" begin
    # Over TLS the server's close_notify may sit in the TLS buffer rather than
    # the socket, and records without application data (session tickets) must
    # not make a live idle connection look used. The idle check asks TLS.
    cert_file = joinpath(@__DIR__, "resources", "unittests.crt")
    key_file = joinpath(@__DIR__, "resources", "unittests.key")
    listener = TL.listen("tcp", "127.0.0.1:0", TL.Config(verify_peer = false, cert_file = cert_file, key_file = key_file); backlog = 8)
    address = ND.join_host_port("localhost", Int((TL.addr(listener)::NC.SocketAddrV4).port))
    response_bytes = collect(codeunits("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"))
    first_closed = Channel{Nothing}(1)
    server_task = errormonitor(Threads.@spawn begin
        nconns = 0
        for requests_on_conn in (1, 2)
            tls_conn = TL.accept(listener)
            nconns += 1
            try
                TL.handshake!(tls_conn)
                reader = HT._ConnReader(tls_conn)
                for _ in 1:requests_on_conn
                    request = HT.read_request(reader)
                    _read_all_transport_body_bytes(request.body)
                    write(tls_conn, response_bytes)
                    flush(tls_conn)
                end
            finally
                # close sends close_notify before closing the socket.
                HTTP.@try_ignore TL.close(tls_conn)
                nconns == 1 && put!(first_closed, nothing)
            end
        end
        return nconns
    end)
    transport = HT.Transport(tls_config = TL.Config(verify_peer = false, verify_hostname = false), max_idle_per_host = 2, max_idle_total = 2)
    try
        for (i, method) in enumerate(("GET", "POST", "POST"))
            body = method == "GET" ? HT.EmptyBody() : HT.BytesBody(UInt8[0x78])
            request = HT.Request(method, "/$(i)"; host = address, body = body, content_length = method == "GET" ? 0 : 1)
            response = HT.roundtrip!(transport, address, request; secure = true, server_name = "localhost")
            @test String(_read_all_transport_body_bytes(response.body)) == "ok"
            HT.body_close!(response.body)
            i == 1 && take!(first_closed)
        end
        # One conn for the GET; the POSTs share a second one.
        @test fetch(server_task) == 2
    finally
        close(transport)
        HTTP.@try_ignore NC.close(listener)
        HTTP.@try_ignore wait(server_task)
    end
end

# --- Response header limits (issue #1362) -------------------------------------

@testset "HTTP transport constructor validates header limits" begin
    transport = HT.Transport()
    try
        @test HT._HTTP1_DEFAULT_MAX_LINE_BYTES == 64 * 1024
        @test transport.max_line_bytes == 64 * 1024
        @test transport.max_header_bytes == 1024 * 1024
    finally
        close(transport)
    end
    # A header-block limit below the default per-line limit pulls the per-line
    # limit down with it instead of rejecting the lone keyword.
    small = HT.Transport(max_header_bytes = 16 * 1024)
    try
        @test small.max_line_bytes == 16 * 1024
        @test small.max_header_bytes == 16 * 1024
    finally
        close(small)
    end
    large = HT.Transport(max_line_bytes = 2 * 1024 * 1024, max_header_bytes = 4 * 1024 * 1024)
    try
        @test large.max_line_bytes == 2 * 1024 * 1024
        @test large.max_header_bytes == 4 * 1024 * 1024
    finally
        close(large)
    end
    @test_throws ArgumentError HT.Transport(max_line_bytes = 0)
    @test_throws ArgumentError HT.Transport(max_line_bytes = -1)
    @test_throws ArgumentError HT.Transport(max_header_bytes = 0)
    @test_throws ArgumentError HT.Transport(max_header_bytes = -1)
    # The per-line limit can never usefully exceed the header-block limit.
    @test_throws ArgumentError HT.Transport(max_line_bytes = 2 * 1024 * 1024)
    @test_throws ArgumentError HT.Transport(max_line_bytes = 64 * 1024, max_header_bytes = 16 * 1024)
end

# Mock origin for the header-limit tests: accept one connection, read one
# request, write `response_bytes` verbatim, and close. The write is
# best-effort because a client that rejects the response mid-header closes its
# end before the whole payload has been delivered.
function _serve_one_raw_response(response_bytes::Vector{UInt8})
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    server_task = errormonitor(Threads.@spawn begin
        conn = NC.accept(listener)
        try
            request = HT.read_request(HT._ConnReader(conn))
            _read_all_transport_body_bytes(request.body)
            HTTP.@try_ignore _write_all_tcp!(conn, response_bytes)
        finally
            HTTP.@try_ignore NC.close(conn)
        end
        return nothing
    end)
    return listener, address, server_task
end

function _raw_response_bytes(header_lines::Vector{String}, body::String)::Vector{UInt8}
    io = IOBuffer()
    write(io, "HTTP/1.1 200 OK\r\n")
    for line in header_lines
        write(io, line, "\r\n")
    end
    write(io, "Content-Length: ", string(ncodeunits(body)), "\r\nConnection: close\r\n\r\n", body)
    return take!(io)
end

# One GET through a fresh `Transport(; kwargs...)` against a mock origin that
# replies with `response_bytes`. Returns the response, its body text, and the
# exception the roundtrip raised (or `nothing`).
function _roundtrip_raw_response(response_bytes::Vector{UInt8}; kwargs...)
    listener, address, server_task = _serve_one_raw_response(response_bytes)
    transport = HT.Transport(; kwargs...)
    result = (response = nothing, body = "", error = nothing)
    try
        request = HT.Request("GET", "/"; host = address, body = HT.EmptyBody(), content_length = 0)
        try
            response = HT.roundtrip!(transport, address, request)
            body = String(_read_all_transport_body_bytes(response.body))
            result = (response = response, body = body, error = nothing)
        catch err
            result = (response = nothing, body = "", error = err)
        end
    finally
        close(transport)
        _wait_task!(server_task)
        HTTP.@try_ignore NC.close(listener)
    end
    return result
end

if _http_windows_ci()
    @testset "HTTP client transport accepts long response header lines" begin
        @test_skip true
    end

    @testset "HTTP client transport still bounds response header lines" begin
        @test_skip true
    end

    @testset "HTTP client transport bounds the response header block" begin
        @test_skip true
    end
else
@testset "HTTP client transport accepts long response header lines" begin
    # Issue #1362: a 9,695-byte Content-Security-Policy line seen in the wild
    # failed under the old 8 KiB per-line default while curl and Python
    # accepted the response.
    csp_prefix = "Content-Security-Policy: "
    csp_value = repeat("a", 9_695 - ncodeunits(csp_prefix))
    csp_line = csp_prefix * csp_value
    @test ncodeunits(csp_line) == 9_695
    response_bytes = _raw_response_bytes([csp_line], "ok")

    accepted = _roundtrip_raw_response(response_bytes)
    @test accepted.error === nothing
    if accepted.response !== nothing
        @test accepted.response.status == 200
        @test HT.header(accepted.response, "Content-Security-Policy") == csp_value
        @test accepted.body == "ok"
    end

    # The old default is still reachable through the knob, and it rejects the
    # same response: max_line_bytes lowers the limit.
    lowered = _roundtrip_raw_response(response_bytes; max_line_bytes = 8 * 1024)
    @test lowered.error isa HT.ProtocolError
    if lowered.error isa HT.ProtocolError
        @test lowered.error.code == HT._PROTOCOL_ERROR_LINE_TOO_LONG
        @test lowered.error.message == "HTTP/1 line exceeds configured max_line_bytes"
    end
end

@testset "HTTP client transport still bounds response header lines" begin
    limit = HT._HTTP1_DEFAULT_MAX_LINE_BYTES
    prefix = "X-Long: "
    # The limit counts the CRLF terminator: a line of exactly `limit` bytes on
    # the wire is accepted, one more byte is rejected.
    at_limit = prefix * repeat("b", limit - 2 - ncodeunits(prefix))
    over_limit = prefix * repeat("b", limit - 1 - ncodeunits(prefix))
    @test ncodeunits(at_limit) + 2 == limit
    @test ncodeunits(over_limit) + 2 == limit + 1

    accepted = _roundtrip_raw_response(_raw_response_bytes([at_limit], "ok"))
    @test accepted.error === nothing
    if accepted.response !== nothing
        @test accepted.response.status == 200
        @test ncodeunits(HT.header(accepted.response, "X-Long")) == limit - 2 - ncodeunits(prefix)
        @test accepted.body == "ok"
    end

    rejected = _roundtrip_raw_response(_raw_response_bytes([over_limit], "ok"))
    @test rejected.error isa HT.ProtocolError
    if rejected.error isa HT.ProtocolError
        @test rejected.error.code == HT._PROTOCOL_ERROR_LINE_TOO_LONG
        @test rejected.error.message == "HTTP/1 line exceeds configured max_line_bytes"
    end

    # Raising max_line_bytes accepts the longer line.
    raised = _roundtrip_raw_response(_raw_response_bytes([over_limit], "ok"); max_line_bytes = 2 * limit)
    @test raised.error === nothing
    if raised.response !== nothing
        @test raised.response.status == 200
        @test raised.body == "ok"
    end
end

@testset "HTTP client transport bounds the response header block" begin
    # Ten ~1 KiB header lines: each fits the per-line limit, together they
    # exceed a 4 KiB max_header_bytes.
    lines = ["X-Filler-$(i): " * repeat("c", 1000) for i in 1:10]
    response_bytes = _raw_response_bytes(lines, "ok")

    rejected = _roundtrip_raw_response(response_bytes; max_header_bytes = 4 * 1024)
    @test rejected.error isa HT.ProtocolError
    if rejected.error isa HT.ProtocolError
        @test rejected.error.code == HT._PROTOCOL_ERROR_HEADERS_TOO_LARGE
        @test rejected.error.message == "HTTP/1 headers exceed configured max_header_bytes"
    end

    accepted = _roundtrip_raw_response(response_bytes)
    @test accepted.error === nothing
    if accepted.response !== nothing
        @test accepted.response.status == 200
        @test HT.header(accepted.response, "X-Filler-10") == repeat("c", 1000)
        @test accepted.body == "ok"
    end
end
@testset "HTTP transport limits cover informational heads and trailers" begin
    final = String(_raw_response_bytes(["X-Final: " * "x"^128], "ok"))
    informational = Vector{UInt8}(codeunits("HTTP/1.1 103 Early Hints\r\nLink: </style.css>\r\n\r\n" * final))
    accepted = _roundtrip_raw_response(informational; max_line_bytes = 256)
    @test accepted.error === nothing
    @test accepted.body == "ok"
    rejected = _roundtrip_raw_response(informational; max_line_bytes = 64)
    @test rejected.error isa HT.ProtocolError
    @test rejected.error.code == HT._PROTOCOL_ERROR_LINE_TOO_LONG

    chunked = Vector{UInt8}(codeunits("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n2\r\nok\r\n0\r\nX-Trailer: " * "x"^128 * "\r\n\r\n"))
    accepted = _roundtrip_raw_response(chunked; max_line_bytes = 256)
    @test accepted.error === nothing
    @test accepted.body == "ok"
    @test HT.header(accepted.response.trailers, "X-Trailer") == "x"^128
    rejected = _roundtrip_raw_response(chunked; max_line_bytes = 64)
    @test rejected.error isa HT.ProtocolError
    @test rejected.error.code == HT._PROTOCOL_ERROR_LINE_TOO_LONG
    rejected = _roundtrip_raw_response(chunked; max_header_bytes = 128)
    @test rejected.error isa HT.ProtocolError
end

end
