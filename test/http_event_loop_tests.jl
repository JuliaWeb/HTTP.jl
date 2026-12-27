module EventLoopTests

using HTTP, Reseau, Test, Logging
const TCP = Reseau.TCP
const GET = "GET / HTTP/1.1\r\nHost: x\r\n"
const FINAL = "Connection: close\r\n\r\n"
const OK = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"
const BIG = repeat("x", 256 * 1024)

connect(server) = TCP.connect(TCP.loopback_addr(HTTP.port(server)))

function exchange(server, bytes)
    c = connect(server)
    try
        isempty(bytes) || write(c, bytes)
        return String(read(c))
    finally
        close(c)
    end
end

function withserver(f, handler; kwargs...)
    s = HTTP.serve!(handler, 0; event_loop=true, kwargs...)
    try
        f(s)
    finally
        HTTP.forceclose(s)
        wait(s)
    end
end

@static if isdefined(Base, :ScopedValues)
    const SCOPE = Base.ScopedValues.ScopedValue(:outer)
    scoped(f) = Base.ScopedValues.with(f, SCOPE => :inner)
    scope() = SCOPE[]
else
    scoped(f) = f()
    scope() = :outer
end

function handler(req)
    req.target == "/throw" && return scoped(() -> error("handler failure"))
    req.target == "/invalid" && return HTTP.Response(200, ["X-Test" => "a\0b"], "bad")
    req.target == "/bad" && return nothing
    req.target == "/close" && return HTTP.Response(200, ["Connection" => "close"], "end")
    req.target == "/big" && return HTTP.Response(200, BIG)
    if req.target == "/local"
        old = get(task_local_storage(), :previous, false)
        task_local_storage(:previous, true)
        return HTTP.Response(200, old || scope() !== :outer ? "no" : "ok")
    end
    if req.target == "/stream"
        yield()
        return HTTP.Response(200, HTTP.BytesBody(b"streamed"); content_length=8)
    end
    req.method == "POST" && return HTTP.Response(200, String(req.body))
    return HTTP.Response(200, "ok")
end

@testset "Experimental event loop" begin
    @testset "explicitly disabled uses the regular server" begin
        s = HTTP.serve!(handler, 0; event_loop=false)
        try
            @test !HTTP._uses_event_loop(s)
            @test exchange(s, GET * FINAL) == OK
        finally
            close(s)
        end
    end

    @testset "scan_request and small reply guards" begin
        # Empty Expect/Upgrade headers must not bypass regular-server handling.
        for raw in (
            GET * "Expect:\r\n\r\n",
            GET * "Expect:\r\nX-A: 1\r\nExpect: 100-continue\r\n\r\n",
            GET * "Upgrade:\r\n\r\n",
            GET * "Upgrade: h2c\r\n\r\n",
            GET * "Connection: upgrade\r\n\r\n",
        )
            buf = Vector{UInt8}(codeunits(raw))
            @test HTTP._scan_request(buf, length(buf), 1024, Int64(1024)) === nothing
        end
        # Large response heads must not enlarge a runner's retained output buffer.
        out = UInt8[]
        @test HTTP._append_small_reply!(out, HTTP.Response(200, "ok"))
        @test String(out) == OK
        empty!(out)
        large_head = HTTP.Response(200, ["X-Pad" => repeat("a", HTTP._RESPONSE_WRITE_BUFFER_BYTES)], "ok")
        @test !HTTP._append_small_reply!(out, large_head)
        @test isempty(out)
    end

    if !HTTP._EVENT_LOOP_SUPPORTED
        @test_throws ArgumentError HTTP.serve!(handler, 0; event_loop=true)
        @test_throws ArgumentError HTTP.serve(handler, 0; event_loop=true)
        @test_skip HTTP._EVENT_LOOP_SUPPORTED
    else
        @testset "HTTP/1 and handover" begin
            withserver(handler) do s
                @test isopen(s) && HTTP.port(s) > 0
                @test exchange(s, GET * FINAL) == OK
                @test exchange(s, "GET / HTTP/1.0\r\n\r\n") == OK
                @test endswith(exchange(s, "GET /close HTTP/1.1\r\nHost: x\r\n\r\n"), "end")
                @test endswith(exchange(s, "HEAD / HTTP/1.1\r\nHost: x\r\n" * FINAL), "\r\n\r\n")
                @test exchange(s, GET * "\r\n" * GET * FINAL) == OK^2
                @test exchange(s, GET * FINAL * GET * FINAL) == OK
                post = "POST / HTTP/1.1\r\nHost: x\r\n"
                for body in ("ok", BIG)
                    data = post * "Content-Length: $(length(body))\r\n" * FINAL * body
                    @test endswith(exchange(s, data), "\r\n\r\n" * body)
                end
                @test exchange(s, post * "Transfer-Encoding: chunked\r\n\r\n2\r\nok\r\n0\r\n\r\n" * GET * FINAL) == OK^2
                @test startswith(exchange(s, GET * "Expect: unknown\r\n\r\n"), "HTTP/1.1 417")
                @test startswith(exchange(s, GET * "Expect:\r\n\r\n"), "HTTP/1.1 417")
                @test startswith(exchange(s, GET * "Expect:\r\nX-A: 1\r\nExpect: 100-continue\r\n\r\n"), "HTTP/1.1 417")
                @test startswith(exchange(s, post * "Content-Length: 2\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"), "HTTP/1.1 400")
                @test exchange(s, GET * "Upgrade: h2c\r\nConnection: Upgrade, close\r\n\r\n") == OK
                c = connect(s)
                try
                    write(c, "POST / HT")
                    while isempty(HTTP._server_conns(s))
                        yield()
                    end
                    write(c, "TP/1.1\r\nHost: x\r\nExpect: 100-continue\r\nContent-Length: 2\r\n\r\n")
                    interim = "HTTP/1.1 100 Continue\r\n\r\n"
                    @test String(read(c, sizeof(interim))) == interim
                    write(c, "ok" * GET * FINAL)
                    @test String(read(c)) == OK^2
                finally
                    close(c)
                end
                c = connect(s)
                try
                    write(c, "GET /stream HTTP/1.1\r\nHost: x\r\n\r\n")
                    wire = replace(OK, "2\r\n\r\nok" => "8\r\n\r\nstreamed")
                    @test String(read(c, sizeof(wire))) == wire
                    write(c, GET * FINAL)
                    @test String(read(c)) == OK
                finally
                    close(c)
                end
                for _ in 1:20
                    c = connect(s)
                    write(c, "GET / HT")
                    close(c)
                end
                @test exchange(s, GET * FINAL) == OK
            end
        end

        @testset "errors, middleware and request isolation" begin
            logger = Test.TestLogger()
            Logging.with_logger(logger) do
                withserver(HTTP.Handlers.logging_middleware(handler)) do s
                    c = connect(s)
                    try
                        for _ in 1:12
                            write(c, "GET /local HTTP/1.1\r\nHost: x\r\n\r\n")
                            @test String(read(c, sizeof(OK))) == OK
                        end
                    finally
                        close(c)
                    end
                    for path in ("throw", "invalid", "bad")
                        @test startswith(exchange(s, "GET /$path HTTP/1.1\r\nHost: x\r\n\r\n"), "HTTP/1.1 500")
                    end
                    @test exchange(s, "GET /local HTTP/1.1\r\nHost: x\r\n" * FINAL) == OK
                end
            end
            @test count(r -> r.group == :access, logger.logs) == 16
            @test any(r -> r.message == "server handler error" && r.kwargs[:target] == "/throw", logger.logs)
        end

        @testset "deadlines and limits" begin
            withserver(handler; max_header_bytes=48, max_body_bytes=1) do s
                @test startswith(exchange(s, GET * "X: $(repeat("a", 100))\r\n\r\n"), "HTTP/1.1 431")
                @test startswith(exchange(s, "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\n\r\nok"), "HTTP/1.1 413")
            end
            withserver(handler; read_header_timeout_ns=1) do s
                @test startswith(exchange(s, ""), "HTTP/1.1 408")
                @test startswith(exchange(s, "GET / HT"), "HTTP/1.1 408")
            end
            withserver(handler; read_timeout_ns=1, read_header_timeout=30) do s
                @test startswith(exchange(s, "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\na"), "HTTP/1.1 408")
            end
            withserver(handler; idle_timeout_ns=1) do s
                @test exchange(s, GET * "\r\n") == OK
            end
            withserver(req -> HTTP.Response(200, repeat("x", 8 * 1024 * 1024)); write_timeout_ns=1) do s
                c = connect(s)
                try
                    TCP.set_read_buffer!(c, 4096)
                    write(c, GET * FINAL)
                    @test sizeof(read(c)) < 8 * 1024 * 1024
                finally
                    close(c)
                end
            end
        end

        @testset "cleartext HTTP/2 and TLS" begin
            withserver(handler) do s
                c = connect(s)
                try
                    io = IOBuffer()
                    write(io, HTTP._H2_PREFACE)
                    HTTP.write_frame!(io, HTTP.SettingsFrame(false, Pair{UInt16,UInt32}[]))
                    write(c, take!(io))
                    reader = HTTP._ConnReader(c)
                    @test !HTTP.read_frame!(reader).ack
                    @test HTTP.read_frame!(reader).ack
                finally
                    close(c)
                end
            end
            tls = Reseau.TLS.listen("tcp", "127.0.0.1:0", Reseau.TLS.Config(verify_peer=false,
                cert_file=joinpath(@__DIR__, "resources", "unittests.crt"),
                key_file=joinpath(@__DIR__, "resources", "unittests.key")))
            try
                @test_throws ArgumentError HTTP.serve!(handler, tls; event_loop=true)
            finally
                close(tls)
            end
        end

        @testset "a slow reader leaves other clients free to run" begin
            large = repeat("x", 8 * 1024 * 1024)
            withserver(req -> HTTP.Response(200, req.target == "/big" ? large : "ok")) do s
                c = connect(s)
                try
                    TCP.set_read_buffer!(c, 4096)
                    write(c, "GET /big HTTP/1.1\r\nHost: x\r\n" * FINAL)
                    @test String(read(c, 12)) == "HTTP/1.1 200"
                    @test exchange(s, GET * FINAL) == OK
                finally
                    close(c)
                end
            end
            # A response whose head exceeds the retained buffer cap falls back
            # to the regular writer and still keeps the connection usable.
            withserver(req -> req.target == "/big" ?
                    HTTP.Response(200, ["X-Pad" => large], "ok") : handler(req)) do s
                c = connect(s)
                try
                    write(c, "GET /big HTTP/1.1\r\nHost: x\r\n\r\n")
                    expected = "HTTP/1.1 200 OK\r\nX-Pad: " * large * "\r\nContent-Length: 2\r\n\r\nok"
                    @test String(read(c, sizeof(expected))) == expected
                    write(c, GET * FINAL)
                    @test String(read(c)) == OK
                finally
                    close(c)
                end
            end
            # A small reply that gets a partial nonblocking send hands off the
            # remaining bytes to the regular server without repeating the head.
            withserver(handler) do s
                listener = TCP.listen(TCP.loopback_addr(0))
                client = TCP.connect(TCP.addr(listener))
                try
                    fd = Reseau.IOPoll.accept!(listener.fd.pfd, listener.fd.family, listener.fd.sotype)[1]
                    ctrl = HTTP._LoopControl(Cint[], 0, 0, Base.Event(true))
                    loop = HTTP._EventLoop.Loop(s, ctrl, listener)
                    try
                        HTTP._EventLoop.watch(loop.epoll, fd, true)
                        conn_state = HTTP._EventLoop.Connection(fd)
                        loop.connections[fd] = conn_state
                        reply = Vector{UInt8}(codeunits(OK))
                        n = GC.@preserve reply Reseau.SocketOps.send_to!(fd, pointer(reply), UInt(10), HTTP._EventLoop.MSG_NOSIGNAL)
                        @test n == 10
                        HTTP._EventLoop.finish_write!(loop, conn_state, reply, Int(n), Int64(0), false)
                        @test String(read(client, sizeof(OK))) == OK
                        write(client, GET * FINAL)
                        @test String(read(client)) == OK
                    finally
                        HTTP._EventLoop.close_loop!(loop)
                    end
                finally
                    close(client)
                    close(listener)
                end
                # An expired write deadline aborts the remaining write and closes.
                listener2 = TCP.listen(TCP.loopback_addr(0))
                client2 = TCP.connect(TCP.addr(listener2))
                try
                    fd2 = Reseau.IOPoll.accept!(listener2.fd.pfd, listener2.fd.family, listener2.fd.sotype)[1]
                    ctrl2 = HTTP._LoopControl(Cint[], 0, 0, Base.Event(true))
                    loop2 = HTTP._EventLoop.Loop(s, ctrl2, listener2)
                    try
                        HTTP._EventLoop.watch(loop2.epoll, fd2, true)
                        conn_state2 = HTTP._EventLoop.Connection(fd2)
                        loop2.connections[fd2] = conn_state2
                        reply = Vector{UInt8}(codeunits(OK))
                        n = GC.@preserve reply Reseau.SocketOps.send_to!(fd2, pointer(reply), UInt(10), HTTP._EventLoop.MSG_NOSIGNAL)
                        @test n == 10
                        HTTP._EventLoop.finish_write!(loop2, conn_state2, reply, Int(n), Int64(1), false)
                        @test String(read(client2)) == OK[1:10]
                    finally
                        HTTP._EventLoop.close_loop!(loop2)
                    end
                finally
                    close(client2)
                    close(listener2)
                end
            end
        end

        @testset "blocking serve and a caller-supplied listener" begin
            listener = TCP.listen(TCP.loopback_addr(0))
            serving = Threads.@spawn HTTP.serve(handler, listener; event_loop=true)
            c = TCP.connect(TCP.addr(listener))
            try
                write(c, GET * FINAL)
                @test String(read(c)) == OK
            finally
                close(c)
                close(listener)
            end
            @test !isopen(fetch(serving))
            @test_throws Reseau.IOPoll.NetClosingError HTTP.serve!(handler, listener; event_loop=true)
        end

        @testset "pipeline during a handler wait" begin
            entered = Base.Event()
            resume = Base.Event()
            calls = String[]
            s = HTTP.serve!(0; event_loop=true) do req
                push!(calls, req.target)
                if req.target == "/one"
                    notify(entered)
                    wait(resume)
                    return HTTP.Response(200, HTTP.BytesBody(b"/one"); content_length=4)
                end
                HTTP.Response(200, req.target)
            end
            c = connect(s)
            try
                write(c, "GET /one HTTP/1.1\r\nHost: x\r\n\r\n")
                wait(entered)
                while isempty(HTTP._server_conns(s))
                    yield()
                end
                write(c, "GET /two HTTP/1.1\r\nHost: x\r\n" * FINAL)
                notify(resume)
                head = "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\n"
                @test String(read(c)) == head * "/one" * head * "/two"
                @test calls == ["/one", "/two"]
            finally
                notify(resume)
                close(c)
                HTTP.forceclose(s)
            end
        end

        if Threads.nthreads(:default) > 1
            @testset "polling continues during a non-yielding handler" begin
                entered = Base.Event()
                release = Threads.Atomic{Bool}(false)
                s = HTTP.serve!(0; event_loop=true) do req
                    if req.target == "/spin"
                        notify(entered)
                        while !release[]
                            GC.safepoint()
                        end
                    end
                    HTTP.Response(200, "ok")
                end
                c = connect(s)
                try
                    # The main task may be pinned to the busy worker. Let a
                    # movable task check the handoff and release the handler.
                    other = Threads.@spawn begin
                        wait(entered)
                        try
                            while isempty(HTTP._server_conns(s))
                                yield()
                            end
                            exchange(s, GET * FINAL)
                        finally
                            release[] = true
                        end
                    end
                    write(c, "GET /spin HTTP/1.1\r\nHost: x\r\n" * FINAL)
                    @test fetch(other) == OK
                    @test String(read(c)) == OK
                finally
                    release[] = true
                    close(c)
                    HTTP.forceclose(s)
                end
            end
        end

        @testset "takeover and shutdown" begin
            # The connection is still waiting for its first complete head.
            # Graceful shutdown retires NEW connections even without a read timeout.
            withserver(handler) do s
                c = connect(s)
                try
                    write(c, "GET / HT")
                    while isempty(HTTP._server_conns(s))
                        yield()
                    end
                    @test HTTP._conn_state(only(HTTP._server_conns(s))) == HTTP._ConnState.NEW
                    close(s)
                    @test isempty(HTTP._server_conns(s))
                finally
                    close(c)
                end
            end

            for _ in 1:8
                s = HTTP.serve!(handler, TCP.listen(TCP.loopback_addr(0)); event_loop=true)
                @test exchange(s, GET * FINAL) == OK
                close(s)
                close(s)
                wait(s)
                @test !isopen(s)
            end
            n = 32
            entered = Channel{Nothing}(n)
            release = Base.Event()
            s = HTTP.serve!(0; event_loop=true) do req
                if req.target == "/wait"
                    put!(entered, nothing)
                    wait(release)
                end
                HTTP.Response(200, "ok")
            end
            clients = [connect(s) for _ in 1:n]
            try
                for c in clients
                    write(c, "GET /wait HTTP/1.1\r\nHost: x\r\n\r\n")
                end
                foreach(_ -> take!(entered), clients)
                @test exchange(s, GET * FINAL) == OK
                closing = Threads.@spawn close(s)
                while isopen(s)
                    yield()
                end
                notify(release)
                @test all(c -> String(read(c)) == OK, clients)
                wait(closing)
            finally
                notify(release)
                foreach(close, clients)
                HTTP.forceclose(s)
            end

            for stop in (HTTP.forceclose, s -> close(s; timeout=0))
                gate = Base.Event()
                done = Base.Event()
                s = HTTP.serve!(0; event_loop=true) do req
                    put!(entered, nothing)
                    wait(gate)
                    notify(done)
                    HTTP.Response(200, "late")
                end
                c = connect(s)
                try
                    write(c, GET * "\r\n")
                    take!(entered)
                    graceful = Threads.@spawn close(s)
                    while isopen(s)
                        yield()
                    end
                    stop(s)
                    @test isempty(read(c))
                    @test isempty(HTTP._server_conns(s))
                    wait(graceful)
                    notify(gate)
                    wait(done)
                finally
                    notify(gate)
                    close(c)
                    HTTP.forceclose(s)
                end
            end
        end
    end
end
end
