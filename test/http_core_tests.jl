using Test
using HTTP
using Reseau

const HT = HTTP

@testset "HTTP header names, hosts, and methods change case without copies" begin
    # Character by character, as `canonical_header_key` is documented.
    function canonical_reference(key)
        out = IOBuffer()
        upper_next = true
        for c in key
            c = isascii(c) ? (upper_next ? uppercase(c) : lowercase(c)) : c
            print(out, c)
            upper_next = c == '-'
        end
        return String(take!(out))
    end
    for s in ("", "user-agent", "User-Agent", "CONTENT-TYPE", "x-ÄB-cD", "straße", "STRASSE",
              SubString("_Content-Type_", 2, 13), "a\xffB")
        if isvalid(s)
            @test HT._fast_lowercase(s) == lowercase(s)
            @test HT._fast_uppercase(s) == uppercase(s)
        else
            # Base throws on invalid UTF-8, which peers can send; fold ASCII only.
            @test HT._fast_lowercase(s) == "a\xffb"
            @test HT._fast_uppercase(s) == "A\xffB"
        end
        @test HT._ascii_lowercase_string(s) == String(map(c -> isascii(c) ? lowercase(c) : c, collect(s)))
        @test HT.canonical_header_key(s) == canonical_reference(s)
    end
    for (lower, canonical) in HT._LOWERCASE_CANONICAL_HEADER_KEYS
        @test canonical_reference(lower) == canonical
    end
    lower_name() = HT._fast_lowercase("user-agent")
    canonical_name() = HT.canonical_header_key("content-type")
    method() = HT._method_upper("GET")
    lower_name(); canonical_name(); method()
    @test minimum(@allocated(lower_name()) for _ in 1:3) < 32
    @test minimum(@allocated(canonical_name()) for _ in 1:3) < 32
    @test minimum(@allocated(method()) for _ in 1:3) < 32
end

@testset "Header text that is not UTF-8 is compared and shown without throwing" begin
    bad = "\xff"
    @test HT._response_content_encoding(HT.Headers(["Content-Encoding" => "gzip$(bad)"]), nothing) === nothing
    @test HT._response_content_encoding(HT.Headers(["Content-Encoding" => "GZIP"]), nothing) === :gzip
    @test HT._multipart_subtype_and_boundary("multipart/form-data$(bad); boundary=x") == ("form-data$(bad)", "x")
    @test HT._multipart_subtype_and_boundary("Multipart/Form-Data; Boundary$(bad)=x") === nothing
    @test !HT.WebSockets._ws_header_value_has_token("up$(bad)grade", "upgrade")
    @test HT.WebSockets._ws_header_value_has_token("x$(bad), Upgrade", "upgrade")
    @test HT.WebSockets._response_has_token(HT.Headers(["Upgrade" => "web$(bad)socket, WebSocket"]), "Upgrade", "websocket")
    @test HT.WebSockets._pmce_parse_extension_header("Permessage-Deflate$(bad); A$(bad)=1") ==
          [("permessage-deflate$(bad)", Dict("a$(bad)" => "1"))]
    @test HT._escape_terminal_control_chars("a$(bad)\e") == "a\\xFF\\e"
    @test sprint(show, HT.Response(200; reason = "R$(bad)")) == "Response(HTTP.Response 200 R\\xFF, 0 headers, no body)"
    # Overlong UTF-8: Base `strip`, `isspace`, and `tryparse(Int, _)` throw on it.
    long = "\xe0\x8f\x88"
    @test HT._strip_ows(" \ta$(long) \t") == "a$(long)"
    @test HT._strip_ows(" \t ") == ""
    @test [(c.name, c.value) for c in HT.Cookies.readsetcookies(HT.Headers(["Set-Cookie" => "a=b; Max-Age=$(long)", "Set-Cookie" => "$(long)"]))] == [("a", "b")]
    @test isempty(HT.Cookies.readcookies(HT.Headers(["Cookie" => "$(long)=1"]), ""))
    @test HT._response_content_encoding(HT.Headers(["Content-Encoding" => "$(long)gzip"]), nothing) === nothing
    @test HT._keepalive_timeout_hint_ns(HT.Headers(["Keep-Alive" => "timeout=$(long)"])) == -1
    @test HT._parse_retry_after_delay_ns("$(long)") === nothing
    @test HT._parse_sse_retry("$(long)") === nothing
    @test HT._parse_single_range("bytes=0-$(long)", Int64(10)) === :invalid
    @test HT._parse_http_date("$(long)") === nothing
    @test HT._multipart_subtype_and_boundary("multipart/form-data; boundary=$(long)") == ("form-data", "$(long)")
    @test HT.WebSockets._pmce_parse_window_bits("$(long)") === nothing
    @test !HT.WebSockets._ws_valid_handshake_key("$(long)")
    @test occursin("<x$(bad)-compressed", sprint(show, MIME"text/plain"(), HT.Response(200, ["Content-Encoding" => "x$(bad)"]; body = "hi")))
end

@testset "HTTP core headers" begin
    @test HT.canonical_header_key("content-type") == "Content-Type"
    @test HT.canonical_header_key("X-CUSTOM-HEADER") == "X-Custom-Header"
    @test HT.canonical_header_key("x-forwarded-for") == "X-Forwarded-For"
    @test HT.canonical_header_key("accept-query") == "Accept-Query"
    headers = HT.Headers()
    HT.setheader(headers, "content-type", "application/json")
    HT.appendheader(headers, "x-forwarded-for", "127.0.0.1")
    HT.appendheader(headers, "x-forwarded-for", "127.0.0.2")
    @test HT.hasheader(headers, "Content-Type")
    @test HT.header(headers, "content-type") == "application/json"
    @test eltype(typeof(headers)) == Pair{String, String}
    @test length(headers) == 2
    @test headers[1] == ("content-type" => "application/json")
    @test headers[2] == ("x-forwarded-for" => "127.0.0.1,127.0.0.2")
    @test collect(headers) == [
        "content-type" => "application/json",
        "x-forwarded-for" => "127.0.0.1,127.0.0.2",
    ]
    @test HT.headers(headers, "x-forwarded-for") == ["127.0.0.1,127.0.0.2"]
    copied = HT.headers(headers, "x-forwarded-for")
    push!(copied, "127.0.0.3")
    @test HT.headers(headers, "x-forwarded-for") == ["127.0.0.1,127.0.0.2"]
    HT.defaultheader!(headers, "content-type" => "text/plain")
    @test HT.header(headers, "Content-Type") == "application/json"
    HT.setheader(headers, "x-forwarded-for", "127.0.0.9")
    @test HT.headers(headers, "x-forwarded-for") == ["127.0.0.9"]
    HT.removeheader(headers, "x-forwarded-for")
    @test !HT.hasheader(headers, "x-forwarded-for")

    duplicates = HT.Headers()
    push!(duplicates, "X-Test" => "one")
    push!(duplicates, "X-Other" => "keep")
    push!(duplicates, "X-Test" => "two")
    HT.setheader(duplicates, "x-test", "zero")
    @test collect(duplicates) == ["x-test" => "zero", "X-Other" => "keep"]

    remove_all = HT.Headers()
    push!(remove_all, "X-Test" => "one")
    push!(remove_all, "X-Other" => "keep")
    push!(remove_all, "X-Test" => "two")
    HT.removeheader(remove_all, "x-test")
    @test collect(remove_all) == ["X-Other" => "keep"]

    empty_value = HT.Headers(["X-Empty" => ""])
    @test HT.header(empty_value, "X-Empty") == ""
    @test !HT.hasheader(empty_value, "X-Empty")
    for container in (empty_value, HT.Request("GET", "/", empty_value), HT.Response(200, empty_value))
        @test haskey(container, "x-empty")
        @test get(container, "x-empty", "fallback") == ""
        @test get(container, "X-EMPTY", nothing) == ""
        @test get(container, "X-Missing", "fallback") == "fallback"
        @test get(container, "X-Missing", nothing) === nothing
    end


    headers = HT.Headers(var"content-type" = "application/json")
    @test headers == HTTP.Headers(["content-type" => "application/json"])
    headers["content-type"] = "replaced"
    @test headers["Content-Type"] == "replaced"

    headers2 = HT.Headers(:a => "a", b = "b")
    @test headers2 == HT.Headers(["a" => "a", "b" => "b"])

    merge!(headers, headers2)
    @test headers == HTTP.Headers(["content-type" => "replaced", "a" => "a", "b" => "b"])

    # overlapping key: append! uses replace semantics — no duplicate entries
    headers3 = HT.Headers(["Content-Type" => "text/plain", "X-Keep" => "yes"])
    merge!(headers3, HT.Headers(["Content-Type" => "application/json", "X-New" => "1"]))
    @test headers3["Content-Type"] == "application/json"  # replaced, not duplicated
    @test headers3["X-Keep"] == "yes"                     # preserved
    @test headers3["X-New"] == "1"                        # added
    @test length(collect(headers3)) == 3                   # exactly 3 entries, no duplicate

    # Set-Cookie is exempt: each entry is a distinct cookie, never overwritten
    headers4 = HT.Headers(["Set-Cookie" => "a=1", "X-Other" => "v"])
    merge!(headers4, HT.Headers(["Set-Cookie" => "b=2", "X-Other" => "w"]))
    cookies = [v for (k, v) in collect(headers4) if k == "Set-Cookie"]
    @test length(cookies) == 2          # both cookies preserved
    @test "a=1" in cookies
    @test "b=2" in cookies
    @test headers4["X-Other"] == "w"   # non-cookie header replaced
    @test length(collect(headers4)) == 3  # Set-Cookie×2 + X-Other×1

    # append! uses appendheader semantics: comma-merges when last entry has same key
    headers5 = HT.Headers(["Accept" => "text/html"])
    append!(headers5, HT.Headers(["Accept" => "application/json"]))
    @test headers5["Accept"] == "text/html,application/json"  # comma-merged
    @test length(collect(headers5)) == 1  # merged into single entry
    # non-adjacent same key: pushed as new entry (appendheader only merges the last entry)
    headers5b = HT.Headers(["Accept" => "text/html", "X-Tag" => "v"])
    append!(headers5b, HT.Headers(["Accept" => "application/json"]))
    @test length([v for (k, v) in collect(headers5b) if k == "Accept"]) == 2  # not merged
    # Set-Cookie via append! is always pushed (never merged)
    headers6 = HT.Headers(["Set-Cookie" => "x=1"])
    append!(headers6, HT.Headers(["Set-Cookie" => "y=2"]))
    @test length([v for (k, v) in collect(headers6) if k == "Set-Cookie"]) == 2
end

@testset "Headers keep each name's spelling and match names in any case" begin
    source = ["content-type" => "text/plain", "x-test" => "one", "X-TEST" => "two"]
    headers = HT.Headers(source)
    # Same normalization as `mkheaders` and `Request`: adjacent duplicates join,
    # and the joined entry keeps its first spelling.
    @test collect(headers) == ["content-type" => "text/plain", "x-test" => "one,two"]
    @test collect(headers) == collect(HT.Request("GET", "/", source).headers)
    @test collect(headers) == collect(HT.Headers(Pair{String,Any}[k => v for (k, v) in source]))
    @test source == ["content-type" => "text/plain", "x-test" => "one", "X-TEST" => "two"]
    @test HT.header(headers, "CONTENT-TYPE") == "text/plain"
    @test HT.headers(headers, "x-test") == ["one,two"]
    @test haskey(headers, "X-TEST")
    for message in (HT.Request("GET", "/", headers), HT.Response(200, headers))
        @test HT.header(message, "content-type") == "text/plain"
    end
    # Set-Cookie is never joined, whatever its spelling.
    @test collect(HT.Headers(["set-cookie" => "a=1", "Set-Cookie" => "b=2"])) == ["set-cookie" => "a=1", "Set-Cookie" => "b=2"]
    HT.setheader(headers, "X-TEST", "replacement")
    @test HT.headers(headers, "x-test") == ["replacement"]
    @test collect(headers) == ["content-type" => "text/plain", "X-TEST" => "replacement"]
    @test source[2] == ("x-test" => "one")
    copied = copy(headers)
    HT.removeheader(copied, "CONTENT-TYPE")
    @test !haskey(copied, "content-type")
    @test haskey(headers, "content-type")
    hinted = HT.Headers(8)
    @test isempty(hinted)
    push!(hinted, "x-test" => "value")
    @test HT.header(hinted, "X-Test") == "value"

    # Some servers treat header names as case-sensitive data (#1377), so every
    # input form keeps the caller's spelling.
    for input in (Dict("providerId" => "abc-123"), ["providerId" => "abc-123"], ("providerId" => "abc-123",))
        @test collect(HT.Headers(input)) == ["providerId" => "abc-123"]
    end
    mixed = HT.Headers(["x-a" => "1", "X-B" => "2", "X-A" => "3", "Connection" => "keep-alive, Upgrade"])
    @test HT.header_keys(mixed) == ["x-a", "X-B", "Connection"]
    many = HT.Headers(["x-$(i)" => "value" for i in 1:10_000])
    append!(many, ["X-$(i)" => "again" for i in 1:10_000])
    @test HT.header_keys(many) == ["x-$(i)" for i in 1:10_000]
    @test HT.headers(mixed, "X-a") == ["1", "3"]
    @test HT.headercontains(mixed, "connection", "upgrade")
    HT.removeheader(mixed, "X-A")
    @test collect(mixed) == ["X-B" => "2", "Connection" => "keep-alive, Upgrade"]
    cookies = merge!(HT.Headers(["Set-Cookie" => "a=1"]), ["set-cookie" => "b=2"])
    @test collect(cookies) == ["Set-Cookie" => "a=1", "set-cookie" => "b=2"]
end

@testset "appendheader joins duplicates with a bare comma (RFC 9110 §5.3)" begin
    # Two adjacent duplicates: joined with "," and no whitespace. AWS SigV4 and
    # Azure SharedKey canonicalization both require exactly this form, so any
    # OWS here breaks request signing for duplicated headers.
    two = HT.Headers()
    HT.appendheader(two, "X-Dup", "a")
    HT.appendheader(two, "X-Dup", "b")
    @test collect(two) == ["X-Dup" => "a,b"]

    # Three adjacent duplicates.
    three = HT.Headers()
    HT.appendheader(three, "X-Dup", "a")
    HT.appendheader(three, "X-Dup", "b")
    HT.appendheader(three, "X-Dup", "c")
    @test collect(three) == ["X-Dup" => "a,b,c"]

    # mkheaders goes through appendheader and must produce the same join.
    @test collect(HT.mkheaders(["X-Dup" => "a", "X-Dup" => "b", "X-Dup" => "c"])) ==
          ["X-Dup" => "a,b,c"]
    @test collect(HT.mkheaders(Dict("X-Dup" => ["a", "b"]))) == ["X-Dup" => "a,b"]
    plain_pairs = ["X-A" => "1", "X-B" => "2"]
    adopted = HT.mkheaders(plain_pairs)
    @test collect(adopted) == ["X-A" => "1", "X-B" => "2"]
    push!(plain_pairs, "X-C" => "3")
    @test collect(adopted) == ["X-A" => "1", "X-B" => "2"]

    # Non-adjacent duplicates are NOT merged: appendheader only ever merges
    # into the immediately preceding entry.
    nonadjacent = HT.Headers()
    HT.appendheader(nonadjacent, "X-Dup", "a")
    HT.appendheader(nonadjacent, "X-Other", "z")
    HT.appendheader(nonadjacent, "X-Dup", "b")
    @test collect(nonadjacent) == ["X-Dup" => "a", "X-Other" => "z", "X-Dup" => "b"]

    # Set-Cookie is never merged, adjacent or not.
    cookies = HT.Headers()
    HT.appendheader(cookies, "Set-Cookie", "a=1")
    HT.appendheader(cookies, "Set-Cookie", "b=2")
    @test collect(cookies) == ["Set-Cookie" => "a=1", "Set-Cookie" => "b=2"]
end

@testset "appendheader joins Cookie values with a semicolon (RFC 6265 §5.4)" begin
    cookie = HT.Headers()
    HT.appendheader(cookie, "Cookie", "a=1")
    HT.appendheader(cookie, "cookie", "b=2")
    @test collect(cookie) == ["Cookie" => "a=1; b=2"]
    request = HT.Request("GET", "/"; headers = ["Cookie" => "a=1", "Cookie" => "b=2"])
    @test [(c.name, c.value) for c in HT.Cookies.cookies(request)] == [("a", "1"), ("b", "2")]
end

@testset "Tuple header collections" begin
    for items in ((), ("x-a" => "one",), ("x-a" => "one", "x-b" => "two"),
                  ("x-a" => "one", "x-b" => "two", "x-c" => "three"),
                  (("x-a", "one"), ("x-b", "two")),
                  ("x-a" => "one", ("x-b", "two")))
        expected = HT.mkheaders(collect(items))
        @test HT.mkheaders(items) == expected
        @test HT.Headers(items) == expected
        @test HT.Request("GET", "/", items).headers == expected
        @test HT.Response(200, items).headers == expected
        @test HT.mkheaders(items; extra="value") == HT.Headers(collect(expected)..., "extra" => "value")
    end
    @test HT.mkheaders(("x-a", "one")) == HT.Headers("x-a" => "one")
    @test HT.Headers(("x-a", "one")) == HT.Headers("x-a" => "one")
    @test HT.Headers("x-a" => "one", ("x-b", "two")) == HT.Headers("x-a" => "one", "x-b" => "two")
end

@testset "HTTP core header tokens" begin
    headers = HT.Headers()
    HT.setheader(headers, "Connection", "keep-alive, Upgrade")
    push!(headers, "X-Other" => "keep")
    push!(headers, "Connection" => " close")
    @test HT.headercontains(headers, "connection", "upgrade")
    @test HT.headercontains(headers, "connection", "keep-alive")
    @test HT.headercontains(headers, "connection", "close")
    @test HT.headercontains(headers, "connection", "  UPGRADE\t")
    @test !HT.headercontains(headers, "connection", "te")

    exact = HT.Headers()
    push!(exact, "Connection" => "keep-alive")
    push!(exact, "X-Other" => "keep")
    push!(exact, "Connection" => "close")
    @test HT.hasheader(exact, "connection", "close")
end

@testset "HTTP core request context" begin
    ctx = HT.RequestContext()
    @test (@atomic :acquire ctx.cancel_callbacks) === nothing
    HT._remove_cancel_callback!(ctx, () -> nothing)
    @test (@atomic :acquire ctx.cancel_callbacks) === nothing
    @test !HT.canceled(ctx)
    @test !HT.expired(ctx)
    @test !haskey(ctx, :route)
    @test get(ctx, :route, nothing) === nothing
    ctx[:route] = "/health"
    ctx[:params] = Dict("id" => "7")
    @test haskey(ctx, :route)
    @test ctx[:route] == "/health"
    @test get(ctx, :params, nothing) == Dict("id" => "7")
    @test get(() -> "fallback", ctx, :missing) == "fallback"
    empty!(ctx)
    @test !haskey(ctx, :route)
    HT.set_deadline!(ctx, typemax(Int64))
    @test !HT.expired(ctx)
    HT.set_deadline!(ctx, 1)
    @test HT.expired(ctx)
    HT.cancel!(ctx; message = "manual")
    @test HT.canceled(ctx)
end

@testset "callbacks run once when registration races with cancellation" begin
    ctx = HT.RequestContext()
    start = Base.Event()
    calls = [Threads.Atomic{Int}(0) for _ in 1:16]
    @sync begin
        for counter in calls
            Threads.@spawn begin
                wait(start)
                HT._on_cancel!(ctx, () -> Threads.atomic_add!(counter, 1))
            end
        end
        Threads.@spawn begin
            wait(start)
            HT.cancel!(ctx)
        end
        notify(start)
    end
    HT.cancel!(ctx)
    @test all(counter -> counter[] == 1, calls)
end

@testset "HTTP core bodies" begin
    body = HT.BytesBody(UInt8[0x41, 0x42, 0x43])
    @test length(body) == 3
    @test !isempty(body)
    @test body[1] == 0x41
    @test body[3] == 0x43
    @test collect(body) == UInt8[0x41, 0x42, 0x43]
    @test copy(body) == UInt8[0x41, 0x42, 0x43]
    @test convert(Vector{UInt8}, body) == UInt8[0x41, 0x42, 0x43]
    @test Array(body) == UInt8[0x41, 0x42, 0x43]
    @test Vector{UInt8}(body) == UInt8[0x41, 0x42, 0x43]
    dst = Vector{UInt8}(undef, 2)
    n = HT.body_read!(body, dst)
    @test n == 2
    @test dst == UInt8[0x41, 0x42]
    @test length(body) == 1
    @test collect(body) == UInt8[0x43]
    n = HT.body_read!(body, dst)
    @test n == 1
    @test dst[1] == 0x43
    n = HT.body_read!(body, dst)
    @test n == 0
    @test isempty(body)
    HT.body_close!(body)
    @test HT.body_closed(body)
    # An empty body offers the same collection view as an empty BytesBody.
    for empty in (HT.EmptyBody(), HT.BytesBody(UInt8[]))
        @test isempty(empty)
        @test length(empty) == 0
        @test collect(empty) == UInt8[]
        @test copy(empty) == UInt8[]
        @test convert(Vector{UInt8}, empty) == UInt8[]
        @test Array(empty) == UInt8[]
        @test Vector{UInt8}(empty) == UInt8[]
        @test String(empty) == ""
        @test_throws BoundsError empty[1]
    end
    cb_closed = Ref(false)
    cb_reads = Ref(0)
    cb = HT.CallbackBody(
        dst_buf -> begin
            cb_reads[] += 1
            isempty(dst_buf) && return 0
            dst_buf[1] = 0x5a
            return 1
        end,
        () -> begin
            cb_closed[] = true
            return nothing
        end,
    )
    cb_buf = Vector{UInt8}(undef, 1)
    @test HT.body_read!(cb, cb_buf) == 1
    @test cb_buf[1] == 0x5a
    HT.body_close!(cb)
    HT.body_close!(cb)
    @test HT.body_closed(cb)
    @test cb_closed[]
    @test cb_reads[] == 1
end

@testset "HTTP core request/response construction" begin
    headers = HT.Headers()
    HT.setheader(headers, "content-type", "text/plain")
    req = HT.Request("POST", "/upload"; headers = headers, content_length = 4, host = "localhost")
    res = HT.Response(201; reason = "Created", headers = headers, request = req)
    HT.defaultheader!(req, "Accept" => "*/*")
    @test req.method == "POST"
    @test req.target == "/upload"
    @test req.content_length == 4
    @test req.host == "localhost"
    @test HT.header(req.headers, "content-type") == "text/plain"
    @test req["Accept"] == "*/*"
    @test res.status == 201
    @test res.reason == "Created"
    @test res.request === req
    HT.setheader(headers, "content-type", "application/json")
    @test HT.header(req.headers, "content-type") == "text/plain"
    @test HT.header(res.headers, "content-type") == "text/plain"

    compat_req = HT.Request(
        "PUT",
        "/compat",
        ["X-Test" => "1"],
        "body";
        version=v"1.0",
        context=Dict(:route => "/compat"),
    )
    @test compat_req.version == v"1.0.0"
    @test compat_req.context[:route] == "/compat"
    @test HT.get_request_context(compat_req) isa HT.RequestContext
    @test HT.get_request_context(compat_req) !== compat_req.context
    @test compat_req.body isa HT.BytesBody
    @test compat_req.content_length == 4

    compat_res = HT.Response(202, ["X-Reply" => "yes"], "ok"; version=v"1.0", request=compat_req)
    @test compat_res.version == v"1.0.0"
    @test compat_res.status_code == 202
    @test HT.header(compat_res.headers, "X-Reply") == "yes"
    @test compat_res.request === compat_req
    @test compat_res.body isa String
    @test compat_res.content_length == 2

    keyword_body_res = HT.Response(200; headers=["X-Body" => "keyword"], body="ok")
    @test keyword_body_res.status == 200
    @test HT.header(keyword_body_res.headers, "X-Body") == "keyword"
    @test keyword_body_res.body isa String
    @test keyword_body_res.content_length == 2

    keyword_empty_res = HT.Response(204; body=nothing)
    @test keyword_empty_res.status == 204
    @test keyword_empty_res.body isa HT.EmptyBody

    bytes = UInt8[0x00, 0x01]
    byte_res = HT.Response(200, bytes)
    @test byte_res.body === bytes
    @test byte_res.body[1] == 0x00
    @test collect(byte_res.body) == bytes
    @test byte_res.content_length == 2

    keyword_byte_res = HT.Response(200; body=bytes)
    @test keyword_byte_res.body === bytes
    @test keyword_byte_res.content_length == 2

    compat_byte_res = HT.Response(200, ["Content-Type" => "application/octet-stream"], bytes)
    @test compat_byte_res.body === bytes
    @test compat_byte_res.content_length == 2
end

@testset "HTTP core compatibility aliases" begin
    @test HT.TimeoutError === HT.HTTPTimeoutError
    # Two-arg constructor (legacy compatibility) defaults elapsed_ns to 0.
    legacy = HT.TimeoutError("read", Int64(1))
    @test legacy isa HT.HTTPError
    @test legacy.operation == "read"
    @test legacy.timeout_ns == 1
    @test legacy.elapsed_ns == 0
    @test HT.escape("a b") == "a%20b"
end

@testset "HTTP core transport error wrappers" begin
    # New error types are subtypes of HTTPError so callers can pattern-match
    # on `e isa HTTP.HTTPError` without depending on Reseau internals.
    @test HT.ConnectError <: HT.HTTPError
    @test HT.DNSError <: HT.HTTPError
    @test HT.TLSHandshakeError <: HT.HTTPError
    @test HT.TLSTransportError <: HT.HTTPError
    @test HT.AddressInUseError <: HT.HTTPError

    addr = "127.0.0.1:1"
    cause = ErrorException("boom")
    @test HT.ConnectError(addr, cause).address == addr
    @test HT.ConnectError(addr, cause).cause === cause
    @test HT.DNSError("host.invalid", cause).hostname == "host.invalid"
    @test HT.TLSHandshakeError(cause).cause === cause
    @test HT.TLSTransportError(cause).cause === cause
    @test HT.AddressInUseError(addr).address == addr

    # A bare TLSError at the boundary arose on an established connection
    # (handshake failures are typed TLSHandshakeError at the dial sites), so
    # it wraps as TLSTransportError, not TLSHandshakeError (#1353).
    tls_error = Reseau.TLS.TLSError("read", Int32(-1), "boom", nothing)
    wrapped_tls_error = HT._wrap_client_transport_error(tls_error)
    @test wrapped_tls_error isa HT.TLSTransportError
    @test (wrapped_tls_error::HT.TLSTransportError).cause === tls_error
    @test HT._wrap_client_transport_error(wrapped_tls_error) === wrapped_tls_error
    @test occursin("http tls transport error", sprint(showerror, wrapped_tls_error))
    @test occursin("http tls handshake error", sprint(showerror, HT.TLSHandshakeError(tls_error)))

    # An OpError-wrapped TLSError comes from the dial path and stays a
    # handshake error.
    op_error = Reseau.HostResolvers.OpError("dial", "tcp", nothing, nothing, tls_error)
    @test HT._wrap_client_transport_error(op_error) isa HT.TLSHandshakeError

    # A TLS read deadline is a timeout, as on TCP, also when the transport
    # passed it up as a TLSTransportError.
    tls_timeout = Reseau.TLS.TLSError("read", Int32(0), "i/o timeout", Reseau.IOPoll.DeadlineExceededError())
    @test HT._wrap_client_transport_error(tls_timeout) isa HT.TimeoutError
    @test HT._wrap_client_transport_error(HT.TLSTransportError(tls_timeout)) isa HT.TimeoutError

    bytes = UInt8[0x41]
    @test HT._response_body_arg(bytes) === bytes

    # TimeoutError carries operation, timeout_ns, and elapsed_ns.
    err = HT.TimeoutError("connect", Int64(2_000_000_000), Int64(1_999_000_000))
    @test err.operation == "connect"
    @test err.timeout_ns == 2_000_000_000
    @test err.elapsed_ns == 1_999_000_000
    msg = sprint(showerror, err)
    @test occursin("connect", msg)
    @test occursin("budget", msg)
    @test occursin("elapsed", msg)
end

@testset "HTTP core headers display" begin
    headers = HT.Headers([
        "Authorization" => "Bearer super-secret",
        "Proxy-Authorization" => "Basic dXNlcjpwYXNz",
        "Cookie" => "session=secret-cookie",
        "Set-Cookie" => "id=secret-id",
        "Content-Type" => "text/plain",
    ])

    # Sensitive header values must be masked in both the compact (2-arg) and
    # text/plain (3-arg) show forms, so they never leak into stacktraces,
    # logging output, or the REPL.
    compact = sprint(show, headers)
    @test occursin("HTTP.Headers([", compact)
    @test occursin("\"Authorization\" => \"******\"", compact)
    @test occursin("\"Proxy-Authorization\" => \"******\"", compact)
    @test occursin("\"Cookie\" => \"******\"", compact)
    @test occursin("\"Set-Cookie\" => \"******\"", compact)
    @test occursin("\"Content-Type\" => \"text/plain\"", compact)
    @test !occursin("secret", compact)
    @test !occursin("dXNlcjpwYXNz", compact)

    plain = sprint(io -> show(io, MIME"text/plain"(), headers))
    @test occursin("5-element", plain)
    @test occursin("\"Authorization\" => \"******\"", plain)
    @test occursin("\"Proxy-Authorization\" => \"******\"", plain)
    @test occursin("\"Cookie\" => \"******\"", plain)
    @test occursin("\"Set-Cookie\" => \"******\"", plain)
    @test occursin("\"Content-Type\" => \"text/plain\"", plain)
    @test !occursin("secret", plain)
    @test !occursin("dXNlcjpwYXNz", plain)

    # Redaction is case-insensitive.
    lower = HT.Headers()
    push!(lower.entries, "authorization" => "Bearer raw-secret")
    @test occursin("\"authorization\" => \"******\"", sprint(show, lower))
    @test !occursin("raw-secret", sprint(io -> show(io, MIME"text/plain"(), lower)))

    # Redaction is display-only; programmatic access returns the real value.
    @test HT.header(headers, "Authorization") == "Bearer super-secret"

    # Empty collections render without a trailing colon or entries.
    @test sprint(show, HT.Headers()) == "HTTP.Headers([])"
    @test endswith(sprint(io -> show(io, MIME"text/plain"(), HT.Headers())), "0-element HTTP.Headers")
end

@testset "HTTP core request/response display" begin
    request_headers = HT.Headers()
    HT.setheader(request_headers, "Authorization", "Bearer super-secret")
    HT.setheader(request_headers, "Content-Type", "text/plain")
    request = HT.Request(
        "POST",
        "/submit";
        headers=request_headers,
        body=HT.BytesBody(collect(codeunits("hello world"))),
        host="example.com",
        content_length=11,
    )

    compact = sprint(show, request)
    @test occursin("HTTP.Request POST example.com/submit", compact)
    @test occursin("2 headers", compact)
    @test occursin("11-byte body", compact)
    @test !occursin("super-secret", compact)

    plain = sprint(io -> show(io, MIME"text/plain"(), request))
    @test occursin("POST /submit HTTP/1.1", plain)
    @test occursin("Host: example.com", plain)
    @test occursin("Authorization: ******", plain)
    @test occursin("Content-Type: text/plain\r\n\r\nhello world", plain)
    @test occursin("hello world", plain)
    @test !occursin("super-secret", plain)

    compact_plain = sprint(io -> show(IOContext(io, :compact => true), MIME"text/plain"(), request))
    @test compact_plain == compact

    large_body = repeat("a", HT._DEFAULT_MESSAGE_SHOW_BODY_NBYTES + 5)
    limited_request = HT.Request(
        "POST",
        "/large";
        headers=HT.Headers(["Content-Type" => "text/plain"]),
        body=HT.BytesBody(collect(codeunits(large_body))),
        host="example.com",
        content_length=ncodeunits(large_body),
    )
    limited_plain = sprint(io -> show(io, MIME"text/plain"(), limited_request))
    @test occursin("[truncated after $(HT._DEFAULT_MESSAGE_SHOW_BODY_NBYTES) of $(ncodeunits(large_body)) bytes]", limited_plain)
    full_print = sprint(print, limited_request)
    @test !occursin("[truncated after", full_print)
    @test occursin(large_body, full_print)

    reads = Ref(0)
    callback_request = HT.Request(
        "POST",
        "/stream";
        body=HT.CallbackBody(
            dst -> begin
                reads[] += 1
                isempty(dst) && return 0
                dst[1] = UInt8('x')
                return 1
            end,
            () -> nothing,
        ),
        content_length=7,
    )
    callback_print = sprint(print, callback_request)
    @test occursin("<7-byte streaming body omitted>", callback_print)
    @test reads[] == 0

    compressed_headers = HT.Headers()
    HT.setheader(compressed_headers, "Content-Encoding", "gzip")
    compressed_response = HT.Response(
        200,
        UInt8[0x1f, 0x8b, 0x08, 0x00];
        headers=compressed_headers,
        content_length=4,
    )
    compressed_plain = sprint(io -> show(io, MIME"text/plain"(), compressed_response))
    @test occursin("<gzip-compressed 4-byte body omitted>", compressed_plain)

    response_headers = HT.Headers()
    HT.setheader(response_headers, "Set-Cookie", "session=secret")
    response = HT.Response(
        201,
        Vector{UInt8}(codeunits("created"));
        reason="Created",
        headers=response_headers,
        content_length=7,
    )
    response_compact = sprint(show, response)
    @test occursin("HTTP.Response 201 Created", response_compact)
    @test occursin("1 header", response_compact)
    response_plain = sprint(io -> show(io, MIME"text/plain"(), response))
    @test occursin("HTTP/1.1 201 Created", response_plain)
    @test occursin("Set-Cookie: ******", response_plain)
    @test occursin("Set-Cookie: ******\r\n\r\ncreated", response_plain)
    @test occursin("created", response_plain)
    @test !occursin("session=secret", response_plain)

    hostile_response = HT.Response(
        200,
        Vector{UInt8}(codeunits("\e[31mred\nnext\a"));
        reason="\e]0;pwned\aOK",
        content_length=14,
    )
    hostile_compact = sprint(show, hostile_response)
    @test !occursin('\e', hostile_compact)
    @test !occursin('\a', hostile_compact)
    @test occursin("\\e]0;pwned\\x07OK", hostile_compact)
    hostile_plain = sprint(io -> show(io, MIME"text/plain"(), hostile_response))
    @test !occursin('\e', hostile_plain)
    @test !occursin('\a', hostile_plain)
    @test occursin("HTTP/1.1 200 \\e]0;pwned\\x07OK", hostile_plain)
    @test occursin("\\e[31mred\\nnext\\x07", hostile_plain)

    empty_request = HT.Request("GET", "/"; headers=HT.Headers(["Accept-Encoding" => "gzip, deflate"]), host="example.com", content_length=0)
    empty_request_plain = sprint(io -> show(io, MIME"text/plain"(), empty_request))
    @test !endswith(empty_request_plain, "\r\n")
    @test !endswith(empty_request_plain, "\n")

    empty_response = HT.Response(204; headers=HT.Headers(["Connection" => "close"]), content_length=0)
    empty_response_plain = sprint(io -> show(io, MIME"text/plain"(), empty_response))
    @test !endswith(empty_response_plain, "\r\n")
    @test !endswith(empty_response_plain, "\n")
end

@testset "HTTP request display shows the Host line the HTTP/1 writer sends" begin
    # The display used to drop Host when the caller set a non-empty Host header
    # and `request.host` was also set, and it never moved a stored Host first.
    # It must match the writer: one Host line, first, with the same value.
    head_lines(text) = split(first(split(text, "\r\n\r\n")), "\r\n")[2:end]
    cases = [
        (["Host" => "override.example", "X-A" => "1"], "dial.example"),
        (["X-A" => "1", "Host" => "late.example"], "dial.example"),
        (["X-A" => "1", "Host" => "late.example"], nothing),
        (["x-a" => "1", "hOsT" => "mixed.example"], "dial.example"),
        (["Host" => "one.example", "X-A" => "1", "Host" => "two.example"], "dial.example"),
        (["Host" => "", "X-A" => "1"], "dial.example"),
        (["Host" => "", "X-A" => "1"], nothing),
        (["X-A" => "1"], "dial.example"),
        (["X-A" => "1"], nothing),
    ]
    for (headers, host) in cases
        request = HT.Request("GET", "/"; headers = headers, host = host, body = HT.EmptyBody(), content_length = 0)
        io = IOBuffer()
        HT.write_request!(io, request)
        wire = head_lines(String(take!(io)))
        # The writer also adds `Content-Length: 0`; everything else must match.
        expected = filter(!startswith("Content-Length:"), wire)
        @test head_lines(sprint(io -> show(io, MIME"text/plain"(), request))) == expected
        @test head_lines(sprint(print, request)) == expected
    end
    request = HT.Request("GET", "/"; headers = ["Host" => "override.example", "X-A" => "1"], host = "dial.example")
    @test startswith(sprint(io -> show(io, MIME"text/plain"(), request)), "GET / HTTP/1.1\r\nHost: override.example\r\nX-A: 1")
    # Display works on a copy; the caller's headers keep their order.
    late = HT.Request("GET", "/"; headers = ["X-A" => "1", "Host" => "late.example"], host = "dial.example")
    @test head_lines(sprint(io -> show(io, MIME"text/plain"(), late))) == ["Host: late.example", "X-A: 1"]
    @test collect(late.headers) == ["X-A" => "1", "Host" => "late.example"]
end

@testset "Mutating-name header aliases (#1277)" begin
    @test HT.setheader! === HT.setheader
    @test HT.appendheader! === HT.appendheader
    @test HT.removeheader! === HT.removeheader
    headers = HT.Headers()
    @test HT.setheader!(headers, "X-Test" => "1") === headers
    @test HT.appendheader!(headers, "X-Test", "2") === headers
    @test HT.headers(headers, "X-Test") == ["1,2"]
    @test HT.setheader!(headers, "X-Other", "a") === headers
    @test HT.removeheader!(headers, "x-test") === headers
    @test !HT.hasheader(headers, "X-Test")
    @test HT.header(headers, "X-Other") == "a"
    request = HT.Request("GET", "/"; host = "example.test", body = HT.EmptyBody(), content_length = 0)
    @test HT.setheader!(request, "X-Req" => "1") === request
    @test HT.appendheader!(request, "X-Req", "2") === request
    @test HT.header(request, "X-Req") == "1,2"
    @test HT.removeheader!(request, "X-Req") === request
    @test !HT.hasheader(request.headers, "X-Req")
    if isdefined(Base, :ispublic)
        @test Base.ispublic(HTTP, :setheader!)
        @test Base.ispublic(HTTP, :appendheader!)
        @test Base.ispublic(HTTP, :removeheader!)
    end
end

@testset "String response bodies are stateless and reusable (#1333)" begin
    text = "hello"^3
    response = HT.Response(200; headers = ["Content-Type" => "text/plain"], body = text)
    @test response.body === text
    @test response.content_length == ncodeunits(text)
    @test HT.Response(200, text).body === text
    @test HT.Response(text).body === text
    @test HT.Response(200, SubString("xhellox", 2, 6)).body == "hello"
    @test HT.Response(200, ["X-A" => "1"], text).body === text
    first_io = IOBuffer()
    HT.write_response!(first_io, response)
    first_bytes = take!(first_io)
    second_io = IOBuffer()
    HT.write_response!(second_io, response)
    @test take!(second_io) == first_bytes
    @test endswith(String(first_bytes), "\r\n\r\n" * text)

    # Streaming bodies stay single-use, and a reuse fails before the head is
    # written: nothing reaches the wire, so a server can still answer cleanly.
    spent = HT.Response(200; body = HT.BytesBody(Vector{UInt8}(codeunits("once"))))
    io = IOBuffer()
    HT.write_response!(io, spent)
    @test endswith(String(take!(io)), "\r\n\r\nonce")
    again = IOBuffer()
    @test_throws HT.ProtocolError HT.write_response!(again, spent)
    @test position(again) == 0
    HT.body_close!(spent.body)
    @test_throws ArgumentError HT.write_response!(again, spent)
    @test position(again) == 0
    # An in-memory body that does not match its Content-Length is refused
    # before the head is written too.
    @test_throws HT.ProtocolError HT.write_response!(again, HT.Response(200; body = "hello", content_length = 10))
    @test_throws HT.ProtocolError HT.write_response!(again, HT.Response(200; body = Vector{UInt8}("hello"), content_length = 0))
    @test position(again) == 0
    # A closed body that declared no payload is still fine to send.
    empty_closed = HT.Response(200; body = HT.BytesBody(UInt8[]), content_length = 0)
    HT.body_close!(empty_closed.body)
    HT.write_response!(IOBuffer(), empty_closed)
    @test HT.body_closed(empty_closed.body)
end

@testset "Body suppression bypasses the single-use response guard" begin
    for (method, status) in (("HEAD", 200), ("GET", 204), ("GET", 304))
        body = HT.BytesBody(UInt8[1])
        HT.body_close!(body)
        response = HT.Response(status, body; request = HT.Request(method, "/"))
        @test HT._check_response_body_unsent(response) === nothing
        wire = IOBuffer()
        HT.write_response!(wire, response)
        @test endswith(String(take!(wire)), "\r\n\r\n")
    end
end

@testset "deadline watch wakes waits whose deadline passed" begin
    watch = HT._DeadlineWatch()
    near = Threads.Condition()
    far = Threads.Condition()
    far_task = errormonitor(Threads.@spawn lock(() -> HT._wait_until!(watch, far, typemax(Int64)), far))
    while !istaskdone(far_task) && lock(() -> isempty(watch.conds), watch.lock)
        yield()
    end
    # An absolute deadline that has passed: the watcher wakes this wait, keeps
    # the far one, and re-arms for it.
    lock(() -> HT._wait_until!(watch, near, Int64(1)), near)
    lock(watch.lock)
    try
        @test watch.deadlines == [typemax(Int64)]
        @test watch.armed_ns == typemax(Int64)
        @test watch.timer !== nothing
    finally
        unlock(watch.lock)
    end
    # Events too.
    HT._wait_until!(watch, Threads.Event(), Int64(1))
    # Closing the watch wakes the far wait and ends the watcher.
    HT._close_deadline_watch!(watch)
    fetch(far_task)
    while lock(() -> watch.timer !== nothing, watch.lock)
        yield()
    end
    @test lock(() -> isempty(watch.conds) && !watch.wake_all, watch.lock)
    # A wait that starts on a closed watch still ends at its deadline: it starts
    # a new watcher, which ends with it.
    HT._close_deadline_watch!(watch)
    lock(() -> HT._wait_until!(watch, near, Int64(1)), near)
    HT._wait_until!(watch, Threads.Event(), Int64(1))
    while lock(() -> watch.timer !== nothing, watch.lock)
        yield()
    end
    @test lock(() -> isempty(watch.conds) && !watch.wake_all, watch.lock)
end

@testset "deadline watch wakes every wait when its watcher fails" begin
    watch = HT._DeadlineWatch()
    far = Threads.Condition()
    far_task = errormonitor(Threads.@spawn lock(() -> HT._wait_until!(watch, far, typemax(Int64)), far))
    while !istaskdone(far_task) && lock(() -> isempty(watch.conds), watch.lock)
        yield()
    end
    # Break the registration table, so the watcher's next round throws while it
    # holds the watch lock, then fire its timer.
    lock(watch.lock)
    try
        empty!(watch.deadlines)
        @test Reseau.IOPoll.schedule_timer!(watch.timer::Reseau.IOPoll.TimerState, Int64(1))
    finally
        unlock(watch.lock)
    end
    # The failing watcher wakes the wait and leaves the watch without a watcher.
    fetch(far_task)
    while lock(() -> watch.timer !== nothing, watch.lock)
        yield()
    end
    lock(watch.lock)
    try
        @test isempty(watch.conds)
        @test isempty(watch.deadlines)
        @test watch.armed_ns == 0
    finally
        unlock(watch.lock)
    end
    # Later waits get a new watcher and still end at their deadline.
    lock(() -> HT._wait_until!(watch, far, Int64(1)), far)
    @test lock(() -> isempty(watch.conds), watch.lock)
end
