using Test
using HTTP
using Logging
using Reseau

const HT = HTTP

function _read_all_handler_bytes(body::HT.AbstractBody)::Vector{UInt8}
    out = UInt8[]
    buf = Vector{UInt8}(undef, 64)
    while true
        n = HT.body_read!(body, buf)
        n == 0 && break
        append!(out, @view(buf[1:n]))
    end
    return out
end

_read_all_handler_bytes(body::AbstractVector{UInt8}) = Vector{UInt8}(body)

function _response_with_text(text::AbstractString; status::Integer = 200)::HT.Response
    bytes = collect(codeunits(String(text)))
    return HT.Response(status, HT.BytesBody(bytes); content_length = length(bytes))
end

function _streamhandler_echo_request(req)
    body_text = String(_read_all_handler_bytes(req.body))
    return _response_with_text(isempty(body_text) ? "ping" : body_text)
end

_router_hello_request(req) = _response_with_text("hello:" * HT.getparam(req, "name"))

function _router_echo_request(req)
    payload = String(_read_all_handler_bytes(req.body))
    return _response_with_text("echo:" * HT.getparam(req, "name") * ":" * payload)
end

function _router_stream_request(stream)
    req = HT.startread(stream)
    payload = read(stream, String)
    HT.setstatus(stream, 200)
    HT.setheader(stream, "Content-Type", "text/plain")
    write(stream, "stream:" * HT.getparam(req, "name") * ":" * payload)
    return nothing
end

@testset "HTTP handlers router direct matching" begin
    called = Ref(false)
    middle = handler -> req -> begin
        called[] = true
        return handler(req)
    end
    router = HT.Router(_ -> 0, _ -> -1, middle)

    HT.register!(router, "/test", _ -> 1)
    @test router(HT.Request("GET", "/test")) == 1
    @test called[]

    HT.register!(router, "/path/to/greatness", _ -> 2)
    @test router(HT.Request("GET", "/path/to/greatness")) == 2

    HT.register!(router, "/next/path/to/greatness", _ -> 3)
    @test router(HT.Request("GET", "/next/path/to/greatness")) == 3

    HT.register!(router, "GET", "/sget", _ -> 4)
    HT.register!(router, "POST", "/spost", _ -> 5)
    HT.register!(router, "POST", "/tpost", _ -> 6)
    HT.register!(router, "GET", "/tpost", _ -> 7)
    @test router(HT.Request("GET", "/sget")) == 4
    called[] = false
    @test router(HT.Request("POST", "/sget")) == -1
    @test !called[]
    @test router(HT.Request("GET", "/spost")) == -1
    @test router(HT.Request("POST", "/spost")) == 5
    @test router(HT.Request("POST", "/tpost")) == 6
    @test router(HT.Request("GET", "/tpost")) == 7

    HT.register!(router, "/test/*", _ -> 8)
    HT.register!(router, "/test/sarv/ghotra", _ -> 9)
    HT.register!(router, "/test/*/ghotra/seven", _ -> 10)
    @test router(HT.Request("GET", "/test/sarv")) == 8
    @test router(HT.Request("GET", "/test/sarv/ghotra")) == 9
    @test router(HT.Request("GET", "/test/sarv/ghotra/seven")) == 10
    @test router(HT.Request("GET", "/test/foo")) == 8

    HT.register!(router, "/api/issue/{issue_id}", req -> HT.getparams(req)["issue_id"])
    @test router(HT.Request("GET", "/api/issue/871")) == "871"

    widget_id_router = HT.Router()
    HT.register!(widget_id_router, "/api/widgets/{id}", req -> HT.getparam(req, "id"))
    @test widget_id_router(HT.Request("GET", "/api/widgets/11")) == "11"

    widget_name_router = HT.Router()
    HT.register!(widget_name_router, "/api/widgets/{name}", req -> (HT.getparam(req, "name"), HT.getroute(req)))
    @test widget_name_router(HT.Request("GET", "/api/widgets/11")) == ("11", "/api/widgets/{name}")

    acme_router = HT.Router(_ -> 0, _ -> -1, middle)
    HT.register!(acme_router, "/api/widgets/acme/{id:[a-z]+}", req -> HT.getparam(req, "id"))
    called[] = false
    @test acme_router(HT.Request("GET", "/api/widgets/acme/11")) == 0
    @test acme_router(HT.Request("GET", "/api/widgets/acme/abc123")) == 0
    @test !called[]
    @test acme_router(HT.Request("GET", "/api/widgets/acme/abc")) == "abc"

    numeric_router = HT.Router(_ -> 0, _ -> -1, middle)
    HT.register!(numeric_router, "/users/{id:[0-9]+}", req -> HT.getparam(req, "id"))
    @test numeric_router(HT.Request("GET", "/users/123")) == "123"
    @test numeric_router(HT.Request("GET", "/users/123abc")) == 0
    @test numeric_router(HT.Request("GET", "/users/abc123")) == 0

    HT.register!(router, "/test/**", _ -> 11)
    @test router(HT.Request("GET", "/test/foo/foobar")) == 11
    @test router(HT.Request("GET", "/test/foo/foobar/baz")) == 11
    @test router(HT.Request("GET", "/test/foo/foobar/baz/sailor")) == 11
    @test_throws ErrorException HT.register!(router, "/test/**/foo", _ -> 11)

    subwidget_router = HT.Router()
    HT.register!(subwidget_router, "/api/widgets/{name:[a-z]+}/subwidgetsbyname", _ -> 12)
    HT.register!(subwidget_router, "/api/widgets/{id:[0-9]+}/subwidgetsbyid", _ -> 13)
    HT.register!(subwidget_router, "/api/widgets/{id}", _ -> 14)
    HT.register!(subwidget_router, "/api/widgets/{subId}/subwidget", _ -> 15)
    HT.register!(subwidget_router, "/api/widgets/{subName}/subwidgetname", _ -> 16)
    @test subwidget_router(HT.Request("GET", "/api/widgets/abc/subwidgetsbyname")) == 12
    @test subwidget_router(HT.Request("GET", "/api/widgets/123/subwidgetsbyid")) == 13
    @test subwidget_router(HT.Request("GET", "/api/widgets/234")) == 14
    @test subwidget_router(HT.Request("GET", "/api/widgets/abc/subwidget")) == 15
    @test subwidget_router(HT.Request("GET", "/api/widgets/abc/subwidgetname")) == 16

    query_router = HT.Router()
    HT.register!(query_router, "/api/widgets/{name}", req -> (HT.getparam(req, "name"), HT.getroute(req)))
    @test query_router(HT.Request("GET", "/api/widgets/55?expand=true")) == ("55", "/api/widgets/{name}")
    @test query_router(HT.Request("GET", "http://example.test/api/widgets/77?expand=true")) == ("77", "/api/widgets/{name}")
end

@testset "HTTP router matches percent-decoded segments" begin
    router = HT.Router(_ -> "404", _ -> "405")
    HT.register!(router, "GET", "/admin/**", _ -> "admin")
    HT.register!(router, "GET", "/my%20files/**", _ -> "files")
    HT.register!(router, "GET", "/users/{id}", req -> "user:" * HT.getparam(req, "id"))
    HT.register!(router, "GET", "/n/{id:[0-9]+}", req -> "n:" * HT.getparam(req, "id"))
    HT.register!(router, "GET", "/**", _ -> "public")
    # Handlers such as `fileserver` read the decoded path, so every spelling of
    # a segment must take the same route.
    for target in ("/admin/x", "/%61dmin/x", "/%61%64%6D%69%6E/x", "http://h/%61dmin/x")
        @test router(HT.Request("GET", target)) == "admin"
    end
    @test router(HT.Request("GET", "/my%20%66iles/x")) == "files"
    # Patterns see the decoded segment; variables keep the text as sent.
    @test router(HT.Request("GET", "/n/%31%32")) == "n:%31%32"
    @test router(HT.Request("GET", "/users/a%20b,c%2Cd")) == "user:a%20b,c%2Cd"
    # An encoded slash stays inside its segment.
    @test router(HT.Request("GET", "/users/a%2Fb")) == "user:a%2Fb"
    @test router(HT.Request("GET", "/admin%2Fx")) == "public"
    # A segment that does not decode is matched as written.
    @test router(HT.Request("GET", "/users/100%")) == "user:100%"
    @test_throws ArgumentError HT.register!(router, "GET", "/a/%2A", _ -> "")
end

@testset "HTTP handlers cookie middleware" begin
    headers = HT.Headers()
    HT.setheader(headers, "Cookie", "abc=def; mode=test")
    req = HT.Request("GET", "/"; headers = headers)
    cookies = HT.Handlers.cookie_middleware(req -> HT.getcookies(req))(req)
    @test length(cookies) == 2
    @test cookies[1].name == "abc"
    @test cookies[1].value == "def"
    @test cookies[2].name == "mode"
    @test cookies[2].value == "test"
    @test HT.getcookies(req) === cookies
    # Without the middleware, `getcookies` reads the header itself.
    plain = HT.Request("GET", "/"; headers = copy(headers))
    @test [(c.name, c.value) for c in HT.getcookies(plain)] == [("abc", "def"), ("mode", "test")]
    @test isempty(HT.getcookies(HT.Request("GET", "/")))
end

@testset "HTTP handlers request timeout middleware" begin
    handler_pool = Channel{Symbol}(1)
    fast = HT.Handlers.handlertimeout(5.0)(req -> begin
        _ = req
        put!(handler_pool, Threads.threadpool())
        return _response_with_text("ok")
    end)
    fast_resp = fast(HT.Request("GET", "/"))
    @test fast_resp.status == 200
    @test String(_read_all_handler_bytes(fast_resp.body)) == "ok"
    expected_pool = Threads.nthreads(:interactive) > 0 ? :interactive : :default
    @test take!(handler_pool) == expected_pool

    slow_started = Channel{HT.RequestContext}(1)
    release_slow = Channel{Nothing}(1)
    slow = HT.Handlers.handlertimeout(1.0e-9; status = 504, body = "custom timeout")(req -> begin
        put!(slow_started, HT.get_request_context(req))
        take!(release_slow)
        return _response_with_text("late")
    end)
    slow_resp = slow(HT.Request("GET", "/"))
    @test slow_resp.status == 504
    @test HT.header(slow_resp.headers, "Content-Type") == "text/plain; charset=utf-8"
    @test String(_read_all_handler_bytes(slow_resp.body)) == "custom timeout"
    slow_context = take!(slow_started)
    @test HT.canceled(slow_context)
    put!(release_slow, nothing)

    # Canceling the request, as the server does when the client goes away,
    # reaches a handler that is already running.
    request = HT.Request("GET", "/")
    running = Channel{HT.RequestContext}(1)
    finish = Channel{Nothing}(1)
    watched = HT.Handlers.handlertimeout(60.0)(req -> begin
        put!(running, HT.get_request_context(req))
        take!(finish)
        return _response_with_text("done")
    end)
    watched_task = errormonitor(Threads.@spawn watched(request))
    handler_context = take!(running)
    @test !HT.canceled(handler_context)
    HT.cancel!(HT.get_request_context(request))
    @test HT.canceled(handler_context)
    put!(finish, nothing)
    @test fetch(watched_task).status == 200

    # A request canceled before the middleware runs starts its handler canceled.
    gone = HT.Request("GET", "/")
    HT.cancel!(HT.get_request_context(gone); message = "client gone")
    gone_context = Channel{HT.RequestContext}(1)
    late = HT.Handlers.handlertimeout(60.0)(req -> begin
        put!(gone_context, HT.get_request_context(req))
        return _response_with_text("done")
    end)
    @test late(gone).status == 200
    late_context = take!(gone_context)
    @test HT.canceled(late_context)
    @test HT._cancel_message(late_context) == "client gone"
end

function _logging_stream_request(stream)
    HT.startread(stream)
    HT.setstatus(stream, 201)
    HT.setheader(stream, "Content-Type", "text/plain")
    write(stream, "stream-body")
    return nothing
end

@testset "HTTP handlers logging middleware" begin
    # Successful request through the current logger at the default level.
    ok = HT.Handlers.logging_middleware(_ -> _response_with_text("ok"))
    resp = @test_logs (:info, r"^GET /hello\?q=1 200 [0-9.]+ms$") ok(HT.Request("GET", "/hello?q=1"))
    @test resp.status == 200
    @test String(_read_all_handler_bytes(resp.body)) == "ok"

    # Explicit logger: the record carries the structured fields and the
    # handler's response is returned unchanged.
    logger = Test.TestLogger()
    baked = _response_with_text("ok")
    logged = HT.Handlers.logging_middleware(_ -> baked; logger = logger)
    @test logged(HT.Request("GET", "/hello")) === baked
    record = only(logger.logs)
    @test record.level == Logging.Info
    @test record.group == :access
    @test record._module === HT.Handlers
    @test record.kwargs[:method] == "GET"
    @test record.kwargs[:target] == "/hello"
    @test record.kwargs[:status] == 200
    @test record.kwargs[:elapsed_ms] isa Float64
    @test record.kwargs[:elapsed_ms] >= 0
    @test record.kwargs[:length] == 2
    @test record.message == "GET /hello 200 $(record.kwargs[:elapsed_ms])ms"
    @test !haskey(record.kwargs, :peer)
    @test !haskey(record.kwargs, :exception)

    # Non-200 response at a custom level; an empty body has length 0.
    logger = Test.TestLogger(; min_level = Logging.Debug)
    not_found = HT.Handlers.logging_middleware(_ -> HT.Response(404); logger = logger, level = Logging.Debug)
    @test not_found(HT.Request("DELETE", "/missing")).status == 404
    record = only(logger.logs)
    @test record.level == Logging.Debug
    @test record.group == :access
    @test startswith(record.message, "DELETE /missing 404 ")
    @test record.kwargs[:status] == 404
    @test record.kwargs[:length] == 0
    not_found_current = HT.Handlers.logging_middleware(_ -> HT.Response(404); level = Logging.Debug)
    @test_logs (:debug, r"^DELETE /missing 404 [0-9.]+ms$") min_level = Logging.Debug not_found_current(HT.Request("DELETE", "/missing"))
    @test_logs min_level = Logging.Info not_found_current(HT.Request("DELETE", "/missing"))

    # A streaming body has no cheaply known length.
    logger = Test.TestLogger()
    streaming = HT.Response(200, HT.CallbackBody(_ -> 0, () -> nothing))
    @test HT.Handlers.logging_middleware(_ -> streaming; logger = logger)(HT.Request("GET", "/stream")) === streaming
    @test only(logger.logs).kwargs[:length] === nothing

    # A throwing handler is logged at Error with the exception and rethrown.
    logger = Test.TestLogger()
    failing = HT.Handlers.logging_middleware(_ -> error("boom"); logger = logger)
    @test_throws ErrorException failing(HT.Request("POST", "/boom"))
    record = only(logger.logs)
    @test record.level == Logging.Error
    @test record.group == :access
    @test startswith(record.message, "POST /boom 500 ")
    @test record.kwargs[:method] == "POST"
    @test record.kwargs[:target] == "/boom"
    @test record.kwargs[:status] == 500
    @test record.kwargs[:length] === nothing
    err, backtrace = record.kwargs[:exception]
    @test err isa ErrorException
    @test err.msg == "boom"
    @test backtrace isa Vector
    @test_logs (:error, r"^POST /boom 500 [0-9.]+ms$") @test_throws ErrorException HT.Handlers.logging_middleware(_ -> error("boom"))(HT.Request("POST", "/boom"))

    # The server answers 500 for any error a request handler throws, even a ParseError.
    logger = Test.TestLogger()
    rejecting = HT.Handlers.logging_middleware(_ -> throw(HT.ParseError("bad request")); logger = logger)
    @test_throws HT.ParseError rejecting(HT.Request("GET", "/bad"))
    @test only(logger.logs).kwargs[:status] == 500
    @test only(logger.logs).kwargs[:exception][1] isa HT.ParseError

    # A thrown non-Exception value is logged as a 500 and rethrown.
    logger = Test.TestLogger()
    odd = HT.Handlers.logging_middleware(_ -> throw("not an exception"); logger = logger)
    thrown = try
        odd(HT.Request("GET", "/odd"))
        nothing
    catch err
        err
    end
    @test thrown == "not an exception"
    @test only(logger.logs).level == Logging.Error
    @test only(logger.logs).kwargs[:status] == 500
    @test only(logger.logs).kwargs[:exception][1] == "not an exception"

    # The server answers 500 when a handler returns something other than a
    # Response; the record says so and the value is passed through.
    logger = Test.TestLogger()
    wrong = HT.Handlers.logging_middleware(_ -> "not a response"; logger = logger)
    @test wrong(HT.Request("GET", "/wrong")) == "not a response"
    record = only(logger.logs)
    @test record.level == Logging.Info
    @test startswith(record.message, "GET /wrong 500 ")
    @test record.kwargs[:status] == 500
    @test record.kwargs[:length] === nothing
end

@testset "HTTP handlers logging middleware live servers" begin
    # serve! request handlers: records have no peer address.
    logger = Test.TestLogger()
    router = HT.Router()
    HT.register!(router, "GET", "/hello/{name}", _router_hello_request)
    server = HT.serve!(HT.Handlers.logging_middleware(router; logger = logger), "127.0.0.1", 0; listenany = true)
    address = HT.server_addr(server)
    try
        hello = HT.get("http://$(address)/hello/jane")
        @test hello.status == 200
        @test String(_read_all_handler_bytes(hello.body)) == "hello:jane"
        missing_route = HT.get("http://$(address)/missing"; status_exception = false)
        @test missing_route.status == 404
    finally
        HT.forceclose(server)
        wait(server)
    end
    @test length(logger.logs) == 2
    @test logger.logs[1].level == Logging.Info
    @test logger.logs[1].kwargs[:method] == "GET"
    @test logger.logs[1].kwargs[:target] == "/hello/jane"
    @test logger.logs[1].kwargs[:status] == 200
    @test logger.logs[1].kwargs[:length] == ncodeunits("hello:jane")
    @test !haskey(logger.logs[1].kwargs, :peer)
    @test logger.logs[2].kwargs[:target] == "/missing"
    @test logger.logs[2].kwargs[:status] == 404

    # streamhandler adapts a logged request handler.
    logger = Test.TestLogger()
    server = HT.listen!(HT.streamhandler(HT.Handlers.logging_middleware(_streamhandler_echo_request; logger = logger)), "127.0.0.1", 0; listenany = true)
    address = HT.server_addr(server)
    try
        resp = HT.post("http://$(address)/echo"; body = "payload")
        @test resp.status == 200
        @test String(_read_all_handler_bytes(resp.body)) == "payload"
    finally
        HT.forceclose(server)
        wait(server)
    end
    record = only(logger.logs)
    @test record.kwargs[:method] == "POST"
    @test record.kwargs[:target] == "/echo"
    @test record.kwargs[:status] == 200
    @test record.kwargs[:length] == ncodeunits("payload")
    @test !haskey(record.kwargs, :peer)

    # listen! stream handlers: records carry the written length and the peer.
    logger = Test.TestLogger()
    server = HT.listen!(HT.Handlers.logging_middleware(_logging_stream_request; logger = logger), "127.0.0.1", 0; listenany = true)
    address = HT.server_addr(server)
    try
        resp = HT.get("http://$(address)/stream")
        @test resp.status == 201
        @test String(_read_all_handler_bytes(resp.body)) == "stream-body"
    finally
        # The record is logged once the response is finished, which can be
        # after the client has it; a graceful close waits for the handler.
        close(server)
    end
    record = only(logger.logs)
    @test record.level == Logging.Info
    @test startswith(record.message, "GET /stream 201 ")
    @test record.kwargs[:method] == "GET"
    @test record.kwargs[:target] == "/stream"
    @test record.kwargs[:status] == 201
    @test record.kwargs[:length] == ncodeunits("stream-body")
    @test record.kwargs[:peer] isa Reseau.TCP.SocketAddr
    @test startswith(string(record.kwargs[:peer]), "127.0.0.1:")

    # A throwing stream handler is logged at Error and the server answers 500.
    logger = Test.TestLogger()
    server = HT.listen!(HT.Handlers.logging_middleware(_ -> error("stream boom"); logger = logger), "127.0.0.1", 0; listenany = true)
    address = HT.server_addr(server)
    try
        resp = HT.get("http://$(address)/stream"; status_exception = false, retry = false)
        @test resp.status == 500
    finally
        HT.forceclose(server)
        wait(server)
    end
    record = only(logger.logs)
    @test record.level == Logging.Error
    @test startswith(record.message, "GET /stream 500 ")
    @test record.kwargs[:status] == 500
    @test record.kwargs[:length] == 0
    @test record.kwargs[:peer] isa Reseau.TCP.SocketAddr
    @test record.kwargs[:exception][1] isa ErrorException

    # A request-style error that a stream handler throws itself is still a 500.
    logger = Test.TestLogger()
    server = HT.listen!(HT.Handlers.logging_middleware(_ -> throw(HT.ParseError("handler bug")); logger = logger), "127.0.0.1", 0; listenany = true)
    try
        resp = HT.get("http://$(HT.server_addr(server))/parse"; status_exception = false, retry = false)
        @test resp.status == 500
    finally
        HT.forceclose(server)
        wait(server)
    end
    @test only(logger.logs).kwargs[:status] == 500

    # A fixed-length h1 response head is deferred until closewrite, so a
    # handler that throws after writing part of the body never gets its status
    # on the wire: the server answers 500 and the record reports that.
    logger = Test.TestLogger()
    server = HT.listen!(HT.Handlers.logging_middleware(stream -> begin
        HT.startread(stream)
        HT.setstatus(stream, 202)
        HT.setheader(stream, "Content-Length", "100")
        write(stream, "partial")
        error("late failure")
    end; logger = logger), "127.0.0.1", 0; listenany = true)
    address = HT.server_addr(server)
    try
        resp = HT.get("http://$(address)/deferred"; status_exception = false, retry = false)
        @test resp.status == 500
    finally
        HT.forceclose(server)
        wait(server)
    end
    record = only(logger.logs)
    @test record.level == Logging.Error
    @test startswith(record.message, "GET /deferred 500 ")
    @test record.kwargs[:status] == 500
    @test record.kwargs[:length] == ncodeunits("partial")
    @test record.kwargs[:exception][1] isa ErrorException

    # A body shorter than its Content-Length fails when the response is
    # finished: the record shows the 500 the client gets, not a 200.
    logger = Test.TestLogger()
    server = HT.listen!(HT.Handlers.logging_middleware(stream -> begin
        HT.startread(stream)
        HT.setheader(stream, "Content-Length", "10")
        write(stream, "short")
    end; logger = logger), "127.0.0.1", 0; listenany = true)
    try
        resp = HT.get("http://$(HT.server_addr(server))/short"; status_exception = false, retry = false)
        @test resp.status == 500
    finally
        HT.forceclose(server)
        wait(server)
    end
    record = only(logger.logs)
    @test record.level == Logging.Error
    @test record.kwargs[:status] == 500
    @test record.kwargs[:exception][1] isa HT.ProtocolError

    # A chunked response head reaches the wire on the first write, so the
    # record keeps the status the client saw.
    logger = Test.TestLogger()
    server = HT.listen!(HT.Handlers.logging_middleware(stream -> begin
        HT.startread(stream)
        HT.setstatus(stream, 202)
        write(stream, "partial")
        error("late failure")
    end; logger = logger), "127.0.0.1", 0; listenany = true)
    address = HT.server_addr(server)
    try
        # The body is cut off mid-stream; the client sees either a truncated
        # 202 or a transport error, and the record is what matters here.
        outcome = try
            HT.get("http://$(address)/committed"; status_exception = false, retry = false)
        catch err
            err
        end
        @test outcome isa Exception || outcome.status == 202
    finally
        HT.forceclose(server)
        wait(server)
    end
    record = only(logger.logs)
    @test record.level == Logging.Error
    @test startswith(record.message, "GET /committed 202 ")
    @test record.kwargs[:status] == 202
    @test record.kwargs[:length] == ncodeunits("partial")
    @test record.kwargs[:exception][1] isa ErrorException
end

@testset "HTTP streamhandler helper" begin
    server = HT.listen!(HT.streamhandler(_streamhandler_echo_request), "127.0.0.1", 0; listenany = true)
    address = HT.server_addr(server)
    try
        resp = HT.get("http://$(address)/")
        @test resp.status == 200
        @test String(_read_all_handler_bytes(resp.body)) == "ping"

        resp = HT.post("http://$(address)/"; body = "echo")
        @test resp.status == 200
        @test String(_read_all_handler_bytes(resp.body)) == "echo"
    finally
        HT.forceclose(server)
        wait(server)
    end
end

@testset "HTTP streamhandler reused String response body" begin
    # A String body is stored as-is, so the same Response can answer every
    # request (#1333); before, the first send consumed it and the second got 500.
    baked = HT.Response(200, ["Content-Type" => "text/plain"]; body = "baked string body")
    server = HT.listen!(HT.streamhandler(_ -> baked), "127.0.0.1", 0; listenany = true)
    address = HT.server_addr(server)
    try
        resp = HT.get("http://$(address)/")
        @test resp.status == 200
        @test String(_read_all_handler_bytes(resp.body)) == "baked string body"

        reused = HT.get("http://$(address)/"; status_exception = false, retry = false)
        @test reused.status == 200
        @test String(_read_all_handler_bytes(reused.body)) == "baked string body"
    finally
        HT.forceclose(server)
        wait(server)
    end
end

@testset "HTTP streamhandler ignores closed bodies when no body is written" begin
    for (method, status, bytes) in (
        ("GET", 200, UInt8[]),
        ("GET", 204, collect(codeunits("ignored body"))),
        ("HEAD", 200, collect(codeunits("head body"))),
    )
        body = HT.BytesBody(bytes)
        HT.body_close!(body)
        baked = HT.Response(status, body; content_length = length(bytes))
        server = HT.listen!(HT.streamhandler(_ -> baked), "127.0.0.1", 0; listenany = true)
        address = HT.server_addr(server)
        try
            resp = HT.request(method, "http://$(address)/"; status_exception = false, retry = false)
            @test resp.status == status
            @test isempty(_read_all_handler_bytes(resp.body))
        finally
            HT.forceclose(server)
            wait(server)
        end
    end
end

@testset "HTTP streamhandler ignores closed body with Content-Length: 0 header" begin
    body = HT.CallbackBody(_ -> 0, () -> nothing)
    HT.body_close!(body)
    baked = HT.Response(200, ["Content-Length" => "0"], body)
    server = HT.listen!(HT.streamhandler(_ -> baked), "127.0.0.1", 0; listenany = true)
    address = HT.server_addr(server)
    try
        resp = HT.get("http://$(address)/"; status_exception = false, retry = false)
        @test resp.status == 200
        @test isempty(_read_all_handler_bytes(resp.body))
    finally
        HT.forceclose(server)
        wait(server)
    end
end

@testset "HTTP router live request handler server" begin
    router = HT.Router()
    HT.register!(router, "GET", "/hello/{name}", _router_hello_request)
    HT.register!(router, "QUERY", "/search/{name}", _router_echo_request)
    HT.register!(router, "POST", "/echo/{name}", _router_echo_request)

    server = HT.serve!(router, "127.0.0.1", 0; listenany = true)
    address = HT.server_addr(server)
    try
        hello = HT.get("http://$(address)/hello/jane?lang=en")
        @test hello.status == 200
        @test String(_read_all_handler_bytes(hello.body)) == "hello:jane"

        query = HT.query("http://$(address)/search/jane"; body = (q = "ping",))
        @test query.status == 200
        @test String(_read_all_handler_bytes(query.body)) == "echo:jane:q=ping"

        echo = HT.post("http://$(address)/echo/jane"; body = "ping")
        @test echo.status == 200
        @test String(_read_all_handler_bytes(echo.body)) == "echo:jane:ping"

        missing_method = HT.request("PUT", "http://$(address)/hello/jane"; status_exception = false)
        @test missing_method.status == 405

        missing_route = HT.get("http://$(address)/missing"; status_exception = false)
        @test missing_route.status == 404
    finally
        HT.forceclose(server)
        wait(server)
    end
end

@testset "HTTP router live stream handler server" begin
    router = HT.Router()
    HT.register!(router, "POST", "/stream/{name}", _router_stream_request)

    server = HT.listen!(router, "127.0.0.1", 0; listenany = true)
    address = HT.server_addr(server)
    try
        resp = HT.post("http://$(address)/stream/sam"; body = "pong")
        @test resp.status == 200
        @test String(_read_all_handler_bytes(resp.body)) == "stream:sam:pong"

        wrong_method = HT.get("http://$(address)/stream/sam"; status_exception = false)
        @test wrong_method.status == 405
    finally
        HT.forceclose(server)
        wait(server)
    end
end

@testset "invokelatest = true lets a server see methods defined after it starts" begin
    # `@eval` defines each late handler in a newer world than the server task's.
    for invokelatest in (false, true)
        router = HT.Router()
        stream_router = HT.Router()
        # Server tasks inherit the logger, which keeps the expected 500s out of the test log.
        server, stream_server = Logging.with_logger(Logging.NullLogger()) do
            HT.serve!(router, "127.0.0.1", 0; listenany = true, invokelatest),
            HT.listen!(stream_router, "127.0.0.1", 0; listenany = true, invokelatest)
        end
        @test server.invokelatest == invokelatest
        try
            HT.register!(router, "GET", "/late", @eval req -> HT.Response(200, "late"))
            HT.register!(stream_router, "GET", "/late", @eval stream -> begin
                HT.setstatus(stream, 200)
                write(stream, "late stream")
                nothing
            end)
            for protocol in (:h1, :h2)
                resp = HT.get("http://$(HT.server_addr(server))/late"; protocol, status_exception = false, retry = false)
                @test resp.status == (invokelatest ? 200 : 500)
                invokelatest && @test String(resp.body) == "late"
                resp = HT.get("http://$(HT.server_addr(stream_server))/late"; protocol, status_exception = false, retry = false)
                @test resp.status == (invokelatest ? 200 : 500)
                invokelatest && @test String(resp.body) == "late stream"
            end
        finally
            HT.forceclose(server)
            HT.forceclose(stream_server)
            wait(server)
            wait(stream_server)
        end
    end
end

@testset "Access log status matches non-Exception handler failures" begin
    for stream in (false, true), protocol in (:h1, :h2)
        logger = Test.TestLogger()
        handler = HT.Handlers.logging_middleware(_ -> throw(:boom); logger = logger)
        server = stream ? HT.listen!(handler, "127.0.0.1", 0; listenany = true) :
                          HT.serve!(handler, "127.0.0.1", 0; listenany = true)
        client = HT.Client()
        try
            response = HT.get(client, "http://$(HT.server_addr(server))/"; protocol = protocol, retry = false, status_exception = false)
            @test response.status == 500
        finally
            close(client)
            HT.forceclose(server)
            wait(server)
        end
        record = only(logger.logs)
        @test record.kwargs[:status] == 500
        @test record.kwargs[:exception][1] === :boom
    end
end

mutable struct _StaticDispatchCounter
    n::Int
end

(h::_StaticDispatchCounter)(req) = (h.n += 1; "count:$(h.n)")

@testset "HTTP router static_dispatch" begin
    calls = Ref(0)
    count_calls = handler -> req -> begin
        calls[] += 1
        return handler(req)
    end
    inner = HT.Router(_ -> "inner404", _ -> "inner405", HT.Handlers.static_dispatch())
    HT.register!(inner, "GET", "/api/inner/{id}", req -> "inner:" * HT.getparam(req, "id"))
    router = HT.Router(_ -> "404", _ -> "405", HT.Handlers.static_dispatch(count_calls))
    HT.register!(router, "GET", "/users/{id}", req -> "user:" * HT.getparam(req, "id") * ":" * HT.getroute(req))
    HT.register!(router, "POST", "/echo") do req
        return "echo:" * String(_read_all_handler_bytes(req.body))
    end
    HT.register!(router, "/fail", _ -> throw(ArgumentError("handler failed")))
    HT.register!(router, "/api/**", inner)

    @test HT.Handlers.gethandler(router, HT.Request("GET", "/users/7"))[1] isa HT.Handlers._HandlerFn
    @test router(HT.Request("GET", "/users/7")) == "user:7:/users/{id}"
    @test calls[] == 1
    # A buffered request body takes the other compiled pointer; any other
    # request body type goes through ordinary dispatch.
    @test router(HT.Request("POST", "/echo", HT.Headers(), HT.BytesBody(collect(codeunits("ping"))))) == "echo:ping"
    @test router(HT.Request("POST", "/echo", HT.Headers(), "pong")) == "echo:pong"
    @test router(HT.Request("GET", "/api/inner/9")) == "inner:9"
    @test router(HT.Request("GET", "/api/other")) == "inner404"
    @test router(HT.Request("GET", "/missing")) == "404"
    # A mutable handler is called by reference, not through a copy.
    counter = _StaticDispatchCounter(0)
    HT.register!(router, "GET", "/count", counter)
    @test router(HT.Request("GET", "/count")) == "count:1"
    @test router(HT.Request("GET", "/count")) == "count:2"
    @test counter.n == 2
    @test router(HT.Request("DELETE", "/users/7")) == "405"
    @test_throws ArgumentError router(HT.Request("GET", "/fail"))

    # A thrown value and an ordinary result can have the same type.
    failure = ErrorException("route failed")
    result = HT.Handlers.static_dispatch()(_ -> failure)
    @test result(HT.Request("GET", "/")) === failure
    failing = HT.Handlers.static_dispatch()(_ -> throw(failure))
    @test_throws failure failing(HT.Request("GET", "/"))

    # Precompiled routes have no callable pointers.
    h = HT.Handlers._HandlerFn(_ -> 1)
    stale = HT.Handlers._HandlerFn(h.handler, C_NULL, C_NULL)
    @test h(HT.Request("GET", "/")) == 1
    err = try
        stale(HT.Request("GET", "/"))
        nothing
    catch e
        e
    end
    @test err isa ArgumentError && occursin("precompilation", err.msg)

    # A matched stream reaches the server error path without calling the request handler.
    server = Logging.with_logger(Test.TestLogger()) do
        HT.listen!(router, "127.0.0.1", 0; listenany = true)
    end
    try
        response = HT.get("http://$(HT.server_addr(server))/users/7"; retry = false, status_exception = false)
        @test response.status == 500
    finally
        HT.forceclose(server)
        wait(server)
    end
end

@testset "HTTP static routes keep overlapping calls separate" begin
    router = HT.Router(HT.Handlers.default404, HT.Handlers.default405, HT.Handlers.static_dispatch())
    entered = Channel{Nothing}(2)
    release = Channel{Nothing}(2)
    HT.register!(router, "GET", "/{id}") do req
        put!(entered, nothing)
        take!(release)
        return HT.getparam(req, "id")
    end
    tasks = [Threads.@spawn(router(HT.Request("GET", path))) for path in ("/first", "/second")]
    for task in tasks
        Base.bind(entered, task)
    end
    try
        take!(entered)
        take!(entered)
    finally
        put!(release, nothing)
        put!(release, nothing)
    end
    @test fetch.(tasks) == ["first", "second"]
end

@testset "HTTP router static_dispatch live server" begin
    router = HT.Router(HT.Handlers.default404, HT.Handlers.default405, HT.Handlers.static_dispatch())
    HT.register!(router, "GET", "/hello/{name}", _router_hello_request)
    HT.register!(router, "POST", "/echo/{name}", _router_echo_request)
    server = HT.serve!(router, "127.0.0.1", 0; listenany = true)
    client = HT.Client()
    try
        address = HT.server_addr(server)
        for protocol in (:h1, :h2)
            hello = HT.get(client, "http://$(address)/hello/jane"; protocol = protocol)
            @test String(_read_all_handler_bytes(hello.body)) == "hello:jane"
            echo = HT.post(client, "http://$(address)/echo/jane"; body = "ping", protocol = protocol)
            @test String(_read_all_handler_bytes(echo.body)) == "echo:jane:ping"
            @test HT.get(client, "http://$(address)/missing"; protocol = protocol, status_exception = false).status == 404
            @test HT.request(client, "PUT", "http://$(address)/hello/jane"; protocol = protocol, status_exception = false).status == 405
        end
    finally
        close(client)
        HT.forceclose(server)
        wait(server)
    end
end
