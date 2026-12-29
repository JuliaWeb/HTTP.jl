module EventLoopTests

using HTTP, Reseau, Test, Logging
const TCP = Reseau.TCP
const TLS = Reseau.TLS
const TLS_CONFIG = TLS.Config(
    cert_file=joinpath(@__DIR__, "resources", "unittests.crt"),
    key_file=joinpath(@__DIR__, "resources", "unittests.key"),
    alpn_protocols=["h2", "http/1.1"],
)
const GET = "GET / HTTP/1.1\r\nHost: x\r\n"
const FINAL = "Connection: close\r\n\r\n"
const OK = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"
const BIG = repeat("x", 256 * 1024)

is_tls(server) = server.listener isa TLS.Listener
function connect(server)
    c = TCP.connect(TCP.loopback_addr(HTTP.port(server)))
    is_tls(server) || return c
    c = TLS.client(c, TLS.Config(verify_peer=false, verify_hostname=false, alpn_protocols=["http/1.1"]))
    TLS.handshake!(c)
    return c
end
listener(tls) = tls ? TLS.listen("tcp", "127.0.0.1:0", TLS_CONFIG) : TCP.listen(TCP.loopback_addr(0))
url(server, path="/") = "http$(is_tls(server) ? "s" : "")://127.0.0.1:$(HTTP.port(server))$path"

function wait_for_active_connection(server)
    while isempty(HTTP._server_conns(server))
        yield()
    end
    tracked = only(HTTP._server_conns(server))
    while HTTP._conn_state(tracked) == HTTP._ConnState.NEW
        yield()
    end
    @test HTTP._conn_state(tracked) == HTTP._ConnState.ACTIVE
end

function exchange(server, bytes)
    c = connect(server)
    try
        isempty(bytes) || write(c, bytes)
        return String(read(c))
    finally
        close(c)
    end
end

function withserver(f, handler; tls=false, start=HTTP.serve!, kwargs...)
    s = start(handler, listener(tls); kwargs...)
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

@testset "Event-loop HTTP server" begin
    @testset "deprecated event_loop keyword still works and threadpool selects pool" begin
        s = @test_logs (:warn, r"event_loop.*deprecated") match_mode=:any HTTP.serve!(handler, 0; event_loop=true)
        try
            @test exchange(s, GET * FINAL) == OK
        finally
            close(s)
        end
        @test_throws ArgumentError HTTP.serve!(handler, 0; threadpool=:bogus)
        for req_pool in (:interactive, :default)
            expected = req_pool === :interactive && Threads.nthreads(:interactive) > 0 ? :interactive : :default
            s2 = HTTP.serve!(req -> HTTP.Response(200, string(Threads.threadpool())), 0; threadpool=req_pool)
            try
                resp = HTTP.get("http://127.0.0.1:$(HTTP.port(s2))/")
                @test String(resp.body) == string(expected)
            finally
                close(s2)
            end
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

    @testset "finding the end of a head" begin
        arrived(text, start=1) = HTTP._head_arrived(Vector{UInt8}(text), start, sizeof(text))
        @test arrived("a\r\n\r\n") && arrived("a\r\n\r\nbody\n") && arrived("a\nb\r\n\r\nc")
        @test !arrived("") && !arrived("a\r\n") && !arrived("a\n\n") && !arrived("a\r\n\r") && !arrived("\r\n\r\n", 2)
    end

    @testset "large timeouts do not overflow to expired deadlines" begin
        @test HTTP._deadline_after(typemax(Int64)) == typemax(Int64)
        @test HTTP._deadline_after(Int64(0)) == 0
    end

    for tls in (false, true)
        @testset "HTTP/1 and handover, tls=$tls" begin
            withserver(handler; tls) do s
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
                    yield()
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
                # Heads that arrive in pieces, whatever the split.
                whole = replace(GET, "/ " => "/a ") * FINAL
                for at in (1, 4, 20, sizeof(GET) - 1, sizeof(whole) - 3, sizeof(whole) - 2, sizeof(whole) - 1)
                    c = connect(s)
                    write(c, whole[1:at])
                    yield()
                    write(c, whole[at+1:end])
                    @test String(read(c)) == OK
                    close(c)
                end
                c = connect(s)
                for byte in codeunits(whole)
                    write(c, [byte])
                end
                @test String(read(c)) == OK
                close(c)
                # What cannot become a request is refused at once.
                @test startswith(exchange(s, "garbage\r\n"), "HTTP/1.1 400")
                @test startswith(exchange(s, "GET / HTTP/1.1\n"), "HTTP/1.1 400")
                for _ in 1:20
                    c = connect(s)
                    write(c, "GET / HT")
                    close(c)
                end
                @test exchange(s, GET * FINAL) == OK
            end
        end

        @testset "errors, middleware and request isolation, tls=$tls" begin
            logger = Test.TestLogger()
            Logging.with_logger(logger) do
                withserver(HTTP.Handlers.logging_middleware(handler); tls) do s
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
                    local_get = "GET /local HTTP/1.1\r\nHost: x\r\n"
                    @test exchange(s, local_get * FINAL) == OK
                    @test exchange(s, local_get * "\r\n" * local_get * FINAL) == OK^2
                end
            end
            @test count(r -> r.group == :access, logger.logs) == 18
            @test any(r -> r.message == "server handler error" && r.kwargs[:target] == "/throw", logger.logs)
        end

        @testset "deadlines and limits, tls=$tls" begin
            withserver(handler; tls, max_header_bytes=48, max_body_bytes=1) do s
                @test startswith(exchange(s, GET * "X: $(repeat("a", 100))\r\n\r\n"), "HTTP/1.1 431")
                @test startswith(exchange(s, GET * "X: $(repeat("a", 100))"), "HTTP/1.1 431")
                @test startswith(exchange(s, GET * "X: bad\n"), "HTTP/1.1 400")
                @test startswith(exchange(s, "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\n\r\nok"), "HTTP/1.1 413")
            end
            # The header timeout covers a TLS handshake too, so it cannot be tiny.
            withserver(handler; tls, read_header_timeout=0.3) do s
                @test startswith(exchange(s, ""), "HTTP/1.1 408")
                @test startswith(exchange(s, "GET / HT"), "HTTP/1.1 408")
                # Seeing EOF can precede removal of the closed connection.
                while !isempty(HTTP._server_conns(s))
                    yield()
                end
                # It does not cover the time between requests, but does the next head.
                c = connect(s)
                write(c, GET * "\r\n")
                @test String(read(c, sizeof(OK))) == OK
                while HTTP._conn_state(only(HTTP._server_conns(s))) != HTTP._ConnState.IDLE
                    yield()
                end
                idle = only(HTTP._server_conns(s)).conn
                @test (@atomic Reseau.TCP._pfd(idle).pd.rd_ns) == 0
                write(c, "GET / HT")
                @test startswith(String(read(c)), "HTTP/1.1 408")
                close(c)
            end
            if tls
                withserver(handler; tls, read_header_timeout=0.2) do s
                    c = TCP.connect(TCP.loopback_addr(HTTP.port(s)))
                    @test eof(c)
                    close(c)
                end
            end
            withserver(handler; tls, read_timeout_ns=1, read_header_timeout=30) do s
                @test startswith(exchange(s, "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\na"), "HTTP/1.1 408")
            end
            withserver(handler; tls, idle_timeout_ns=1) do s
                @test exchange(s, GET * "\r\n") == OK
            end
            tls || withserver(req -> HTTP.Response(200, repeat("x", 8 * 1024 * 1024)); write_timeout_ns=1) do s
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

        @testset "HTTP/2, tls=$tls" begin
            gate = Base.Event()
            entered = Channel{Nothing}(5)
            function h2_handler(req)
                if req.target == "/wait"
                    put!(entered, nothing)
                    wait(gate)
                end
                req.target == "/throw" && error("handler failure")
                return HTTP.Response(200, req.target * String(req.body))
            end
            Logging.with_logger(Logging.NullLogger()) do
                withserver(h2_handler; tls) do s
                    get(path, body="") = HTTP.post(url(s, path), [], body; protocol=:h2, require_ssl_verification=false, status_exception=false)
                    @test get("/a").version == v"2"
                    @test String(get("/a", "b").body) == "/ab"
                    @test length(get("/", BIG).body) == length(BIG) + 1
                    @test get("/throw").status == 500
                    # A stream whose handler waits holds up no other one.
                    waiting = [Threads.@spawn(String(get("/wait").body)) for _ in 1:5]
                    @test all(String(get("/$i").body) == "/$i" for i in 1:50)
                    foreach(_ -> take!(entered), waiting)
                    @test !any(istaskdone, waiting)
                    # Closing waits for them.
                    closing = Threads.@spawn close(s)
                    while isopen(s)
                        yield()
                    end
                    @test !istaskdone(closing)
                    notify(gate)
                    @test all(t -> fetch(t) == "/wait", waiting)
                    wait(closing)
                    @test isempty(HTTP._server_conns(s))
                end
            end
        end

        @testset "stream handlers and WebSockets, tls=$tls" begin
            function streaming(stream)
                if HTTP.WebSockets.isupgrade(stream.message)
                    return HTTP.WebSockets.upgrade(ws -> foreach(m -> HTTP.WebSockets.send(ws, m), ws), stream)
                end
                HTTP.startread(stream)
                body = String(read(stream))
                HTTP.startwrite(stream)
                foreach(i -> write(stream, "$i$body "), 1:3)
            end
            withserver(streaming; tls, start=HTTP.listen!) do s
                for protocol in (:h1, :h2)
                    r = HTTP.post(url(s), [], "x"; protocol, require_ssl_verification=false)
                    @test String(r.body) == "1x 2x 3x "
                end
                HTTP.WebSockets.open(replace(url(s), "http" => "ws"); require_ssl_verification=false) do ws
                    for m in ("a", BIG, "")
                        HTTP.WebSockets.send(ws, m)
                        @test HTTP.WebSockets.receive(ws) == m
                    end
                end
            end
        end

        @testset "WebSocket callbacks, tls=$tls" begin
            WS = HTTP.WebSockets
            open_ws(f, s) = WS.open(f, replace(url(s), "http" => "ws"); require_ssl_verification=false)
            sockets, closed = Channel{Any}(100), Channel{Any}(100)
            function onmessage(ws, msg)
                msg == "fail" && error("callback failure")
                msg == "bye" && return close(ws)
                msg == "wait" && yield()
                WS.send(ws, msg isa String ? "echo " * msg : msg)
            end
            s = HTTP.listen!(listener(tls)) do stream
                put!(sockets, WS.upgrade(stream; onmessage, onclose=ws -> put!(closed, ws)))
            end
            # Surface an accept task failure to anyone waiting for an upgrade.
            bind(sockets, s.serve_task)
            try
                # In order, whatever the callback does, and any size.
                open_ws(s) do ws
                    foreach(m -> WS.send(ws, m), ("a", "wait", "b", BIG, ""))
                    @test [WS.receive(ws) for _ in 1:5] == ["echo a", "echo wait", "echo b", "echo " * BIG, "echo "]
                    WS.send(ws, UInt8[1, 2])
                    @test WS.receive(ws) == UInt8[1, 2]
                    # Fragments are one message.
                    WS.send(ws, ["x", "y", "z"])
                    @test WS.receive(ws) == "echo xyz"
                    # Other tasks can send at any time.
                    server_side = take!(sockets)
                    foreach(i -> Threads.@spawn(WS.send(server_side, "push$i")), 1:20)
                    @test sort([WS.receive(ws) for _ in 1:20]) == sort(["push$i" for i in 1:20])
                    @test !isready(closed)
                end
                @test take!(closed) isa WS.WebSocket
                for (message, status) in ("bye" => 1000, "fail" => 1011)
                    Logging.with_logger(Logging.NullLogger()) do
                        open_ws(s) do ws
                            WS.send(ws, message)
                            err = try WS.receive(ws) catch e; e end
                            @test err isa WS.WebSocketError && err.message.code == status
                        end
                    end
                    take!(sockets); take!(closed)
                end
                # Quiet clients hear that the server closes.
                clients = [Threads.@spawn(open_ws(s) do ws
                    try
                        WS.receive(ws)
                        return 0
                    catch err
                        err isa WS.WebSocketError || rethrow()
                        return err.message.code
                    end
                end) for _ in 1:5]
                foreach(_ -> take!(sockets), clients)
                close(s)
                @test isempty(HTTP._server_conns(s))
                @test fetch.(clients) == fill(1001, 5)
                @test length([take!(closed) for _ in 1:5]) == 5
            finally
                HTTP.forceclose(s)
            end
        end
    end

    @testset "cleartext HTTP/2" begin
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
    end

    @testset "blocking serve and a caller-supplied listener" begin
        l = TCP.listen(TCP.loopback_addr(0))
        serving = Threads.@spawn HTTP.serve(handler, l)
        c = TCP.connect(TCP.addr(l))
        try
            write(c, GET * FINAL)
            @test String(read(c)) == OK
        finally
            close(c)
            close(l)
        end
        @test !isopen(fetch(serving))
        @test_throws Reseau.IOPoll.NetClosingError HTTP.serve!(handler, l)
    end

    @testset "pipeline during a handler wait" begin
        entered = Base.Event()
        resume = Base.Event()
        calls = String[]
        s = HTTP.serve!(0) do req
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
            s = HTTP.serve!(0; threadpool=:default) do req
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
        # Graceful shutdown closes it even without a read timeout.
        withserver(handler) do s
            c = connect(s)
            try
                write(c, "GET / HT")
                wait_for_active_connection(s)
                close(s)
                @test isempty(read(c))
            finally
                close(c)
            end
        end

        for _ in 1:8
            s = HTTP.serve!(handler, TCP.listen(TCP.loopback_addr(0)))
            @test exchange(s, GET * FINAL) == OK
            close(s)
            close(s)
            wait(s)
            @test !isopen(s)
        end
        n = 32
        entered = Channel{Nothing}(n)
        release = Base.Event()
        s = HTTP.serve!(0) do req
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
            s = HTTP.serve!(0) do req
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

    @testset "closing the supplied listener drains idle connections" begin
        l = listener(false)
        s = HTTP.serve!(handler, l)
        client = connect(s)
        try
            write(client, GET * "\r\n")
            @test String(read(client, sizeof(OK))) == OK
            close(l)
            wait(s)
            @test eof(client)
            @test isempty(HTTP._server_conns(s))
        finally
            close(client)
            HTTP.forceclose(s)
        end
    end

    @testset "drain finishes the current handler and stops the pipeline" begin
        entered = Channel{String}(2)
        release = Base.Event()
        s = HTTP.serve!(0) do request
            put!(entered, request.target)
            wait(release)
            HTTP.Response(200, "ok")
        end
        client = connect(s)
        try
            write(client, GET * "\r\nGET /next HTTP/1.1\r\nHost: x\r\n" * FINAL)
            @test take!(entered) == "/"
            closing = Threads.@spawn close(s)
            while isopen(s)
                yield()
            end
            notify(release)
            @test String(read(client)) == OK
            wait(closing)
            @test !isready(entered)
            @test isempty(HTTP._server_conns(s))
        finally
            notify(release)
            close(client)
            HTTP.forceclose(s)
        end
    end

    @testset "shutdown reaches partial pipelines and HTTP/2 setup" begin
        for prefix in (GET * "\r\n" * "GET / HT", String(copy(HTTP._H2_PREFACE)), "PRI * HTTP/2.0\r\n\r\n")
            s = HTTP.serve!(handler, 0)
            client = connect(s)
            try
                write(client, prefix)
                if startswith(prefix, "GET")
                    @test String(read(client, sizeof(OK))) == OK
                else
                    wait_for_active_connection(s)
                end
                close(s)
                @test isempty(HTTP._server_conns(s))
            finally
                close(client)
                HTTP.forceclose(s)
            end
        end
    end

    @testset "callback close stops queued messages and preserves the close code" begin
        WS = HTTP.WebSockets
        seen, closed = Channel{String}(3), Channel{Any}(2)
        onmessage = function (ws, msg)
            put!(seen, msg)
            throw(WS.WebSocketError(WS.CloseFrameBody(1008, "declined")))
        end
        s = HTTP.listen!(0) do stream
            WS.upgrade(stream; onmessage, onclose=ws -> put!(closed, ws))
        end
        try
            WS.open(replace(url(s), "http" => "ws")) do ws
                frames = UInt8[]
                for msg in ("first", "second")
                    frame = WS.WsFrame(opcode=UInt8(WS.WsOpcode.TEXT), payload=Vector{UInt8}(msg),
                        fin=true, masked=true, masking_key=(0x01, 0x02, 0x03, 0x04))
                    append!(frames, WS.ws_encode_frame(frame))
                end
                write(ws.stream, frames)
                err = try WS.receive(ws) catch ex; ex end
                @test err isa WS.WebSocketError && err.message.code == 1008
            end
            server_side = take!(closed)
            @test_throws ArgumentError WS.receive(server_side)
            @test take!(seen) == "first"
            @test !isready(seen)
            @test !isready(closed)
        finally
            HTTP.forceclose(s)
        end
    end

    @testset "force close during upgrade waits for application registration before onclose" begin
        WS = HTTP.WebSockets
        upgraded, release = Base.Event(), Base.Event()
        registered = Channel{Nothing}(1)
        closed = Channel{Bool}(2)
        s = HTTP.listen!(0) do stream
            WS.upgrade(stream; onmessage=Returns(nothing), onclose=ws -> put!(closed, isready(registered)))
            notify(upgraded)
            wait(release)
            put!(registered, nothing)
        end
        ws = WS.open(replace(url(s), "http" => "ws"))
        try
            wait(upgraded)
            HTTP.forceclose(s)
            @test isempty(HTTP._server_conns(s))
            @test !isready(closed)
            notify(release)
            @test take!(closed)
            @test !isready(closed)
        finally
            notify(release)
            close(ws)
            HTTP.forceclose(s)
        end
    end

    @testset "force close retires a WebSocket once after its last callback" begin
        WS = HTTP.WebSockets
        started, release = Base.Event(), Base.Event()
        closed = Channel{Bool}(2)
        s = HTTP.listen!(0) do stream
            WS.upgrade(stream; onmessage = (ws, msg) -> begin
                notify(started)
                wait(release)
            end, onclose = ws -> put!(closed, WS.isclosed(ws)))
        end
        ws = WS.open(replace(url(s), "http" => "ws"))
        try
            WS.send(ws, "block")
            wait(started)
            @sync begin
                Threads.@spawn close(s)
                Threads.@spawn close(s; timeout=0)
                Threads.@spawn HTTP.forceclose(s)
            end
            @test isempty(HTTP._server_conns(s))
            @test !isready(closed)
            notify(release)
            @test take!(closed)
            @test !isready(closed)
        finally
            notify(release)
            close(ws)
            HTTP.forceclose(s)
        end
    end

    @testset "listen!(server) pool and stream request isolation" begin
        s = HTTP.Server(address="127.0.0.1:0", stream=true, handler=stream -> begin
            previous = get(task_local_storage(), :prior, false)
            task_local_storage(:prior, true)
            HTTP.startread(stream)
            HTTP.startwrite(stream)
            write(stream, previous ? "leaked" : string(Threads.threadpool()))
        end)
        HTTP.listen!(s; threadpool=:default)
        try
            response = exchange(s, GET * "\r\n" * GET * FINAL)
            @test count("default", response) == 2
            @test !occursin("leaked", response)
        finally
            close(s)
        end
    end

end

end
