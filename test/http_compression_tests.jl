using Test
using HTTP
using Random: Xoshiro

const HT = HTTP

const _TEXT = repeat("The quick brown fox jumps over the lazy dog. ", 100)

_gunzip(bytes) = String(transcode(HT.CodecZlib.GzipDecompressor, Vector{UInt8}(bytes)))

_request(accept = "gzip"; method = "GET", target = "/") =
    HT.Request(method, target; headers = accept === nothing ? HT.Headers() : HT.Headers("Accept-Encoding" => accept))

_text_response(body = _TEXT; status = 200, headers = Pair{String,String}[]) =
    HT.Response(status, body; headers = ["Content-Type" => "text/plain; charset=utf-8", headers...])

# What the middleware makes of `response`.
_compress(response; accept = "gzip", kw...) =
    HT.Handlers.compression_middleware(Returns(response); kw...)(_request(accept))

_is_gzip(response) = HT.header(response, "Content-Encoding") == "gzip"

# Reads a whole body, `n` bytes at a time.
function _read_body(body::HT.AbstractBody, n::Int = 4096)::Vector{UInt8}
    out = UInt8[]
    buf = Vector{UInt8}(undef, n)
    while (count = HT.body_read!(body, buf)) > 0
        append!(out, @view(buf[1:count]))
    end
    return out
end

# A body that gives one of `chunks` per read.
function _chunked_body(chunks; on_close = () -> nothing)
    left = collect(Vector{UInt8}, codeunits.(chunks))
    return HT.CallbackBody(on_close) do dst
        isempty(left) && return 0
        chunk = popfirst!(left)
        copyto!(dst, chunk)
        return length(chunk)
    end
end

@testset "HTTP compression middleware compresses text" begin
    for body in (_TEXT, Vector{UInt8}(_TEXT), view(Vector{UInt8}(_TEXT), :), codeunits(_TEXT), HT.BytesBody(Vector{UInt8}(_TEXT)))
        response = _compress(_text_response(body; headers = ["Content-Length" => string(length(_TEXT)), "X-Kept" => "yes"]))
        @test response.status == 200
        @test _is_gzip(response)
        @test response.body isa Vector{UInt8}
        @test _gunzip(response.body) == _TEXT
        @test length(response.body) < length(_TEXT) ÷ 10
        @test response.content_length == length(response.body)
        @test HT.header(response, "Content-Length", nothing) === nothing
        @test HT.header(response, "Vary") == "Accept-Encoding"
        @test HT.header(response, "X-Kept") == "yes"
    end

    # Error pages and other types that are text.
    for type in ("application/json", "application/problem+json", "image/svg+xml", "TEXT/HTML", " application/javascript ;charset=utf-8", "application/wasm")
        response = HT.Response(404, _TEXT; headers = ["Content-Type" => type])
        @test _is_gzip(_compress(response))
    end

    # The end of a partly read body.
    body = HT.BytesBody(Vector{UInt8}("skipped" * _TEXT))
    HT.body_read!(body, Vector{UInt8}(undef, 7))
    @test _gunzip(_compress(_text_response(body)).body) == _TEXT
    @test !HT.body_closed(body)
    @test body.next_index == 8

    smallest = _compress(_text_response(); level = 9)
    fastest = _compress(_text_response(); level = 1)
    @test _gunzip(smallest.body) == _gunzip(fastest.body) == _TEXT
    @test length(smallest.body) <= length(fastest.body)
end

@testset "HTTP compression middleware leaves other responses alone" begin
    left_alone = [
        _text_response("short"),
        _text_response(""),
        HT.Response(200, _TEXT),
        HT.Response(200, _TEXT; headers = ["Content-Type" => "image/png"]),
        HT.Response(200, _TEXT; headers = ["Content-Type" => "text/event-stream"]),
        _text_response(; headers = ["Content-Encoding" => "br"]),
        _text_response(; headers = ["Content-Encoding" => "", "X-Other" => "1", "Content-Encoding" => "br"]),
        _text_response(; headers = ["Cache-Control" => "no-store, no-transform"]),
        _text_response(; headers = ["Content-Range" => "bytes 0-4499/9000"]),
        _text_response(; status = 205),
        HT.Response(204; headers = ["Content-Type" => "text/plain"]),
        HT.Response(200, _TEXT; headers = ["Content-Type" => "text/plain"], trailers = ["Content-Digest" => "checksum"]),
    ]
    for name in ("Content-Digest", "Repr-Digest", "Digest", "Content-MD5", "Signature", "Signature-Input")
        push!(left_alone, _text_response(; headers = [name => "value"]))
    end
    for response in left_alone
        result = _compress(response)
        @test result.status == response.status
        @test result.headers === response.headers
        @test result.body === response.body
        @test result.content_length == response.content_length
    end
    @test _is_gzip(_compress(_text_response("short"); min_length = 5))
    @test !_is_gzip(_compress(_text_response("short"); min_length = 6))
    @test !_is_gzip(_compress(_text_response(""); min_length = 0))
    @test !_is_gzip(HT.Handlers.compression_middleware(Returns(_text_response()))(_request(; method = "CONNECT")))

    # However many responses are compressed, there are no more types of them than
    # the handler returns. `juliac --trim` depends on it.
    types(body) = unique(typeof(_compress(_text_response(body); accept)) for accept in ("gzip", "br"))
    @test types(_TEXT) == types("short") == [HT.Response{Union{String, Vector{UInt8}}}]
    @test types(Vector{UInt8}(_TEXT)) == [HT.Response{Vector{UInt8}}]
    @test length(types(_chunked_body(["a"]))) == 1

    # The server reports a handler that returns something else.
    @test HT.Handlers.compression_middleware(Returns("not a response"))(_request()) == "not a response"
end

@testset "HTTP compression middleware reads Accept-Encoding" begin
    accepts = [
        "gzip", "GZIP", "x-gzip", "deflate, gzip;q=1.0, *;q=0.5", "br , gzip", "*", "identity;q=0.5, gzip;q=0.5",
        "gzip;q=0.001", "gzip; q=0.8", "br;q=1, *;q=0.1", "gzip; Q=1.000", "gzip;q=1.",
    ]
    refuses = [
        nothing, "", "br", "identity", "gzip;q=0", "gzip;q=0.0, *", "*;q=0", "identity, gzip;q=0.5", "gzip;q=2",
        "gzip;q=high", "gzip;q=", "gzipped", "gzip;q=\xc0\xa0", "gzip;q=1e-1", "gzip;q=0.0001",
        "gzip;q=1.001", "gzip;q=0;q=1", "gzip;q, *", "identity, gzip;q=0.5, identity;q=0",
    ]
    for accept in accepts
        response = _compress(_text_response(); accept)
        @test _is_gzip(response)
    end
    for accept in refuses
        response = _compress(_text_response(); accept)
        @test !_is_gzip(response)
        @test response.body == _TEXT
        @test response.content_length == length(_TEXT)
        # A cache has to keep the two forms apart.
        @test HT.header(response, "Vary") == "Accept-Encoding"
    end
    # The header may be repeated.
    request = HT.Request("GET", "/"; headers = ["Accept-Encoding" => "br", "X-Other" => "1", "Accept-Encoding" => "gzip"])
    @test _is_gzip(HT.Handlers.compression_middleware(Returns(_text_response()))(request))
end

@testset "HTTP compression middleware adjusts the headers" begin
    strong = _compress(_text_response(; headers = ["ETag" => "\"abc\"", "Accept-Ranges" => "bytes"]))
    @test HT.header(strong, "ETag") == "W/\"abc\""
    @test HT.header(strong, "Accept-Ranges", nothing) === nothing
    weak = _compress(_text_response(; headers = ["ETag" => "W/\"abc\""]))
    @test HT.header(weak, "ETag") == "W/\"abc\""
    plain = _compress(_text_response(; headers = ["ETag" => "\"abc\"", "Accept-Ranges" => "bytes"]); accept = "br")
    @test HT.header(plain, "ETag") == "\"abc\""
    @test HT.header(plain, "Accept-Ranges") == "bytes"

    for (vary, expected) in (
        "Origin" => "Origin,Accept-Encoding",
        "accept-encoding, Origin" => "accept-encoding, Origin",
        "*" => "*",
    )
        response = _compress(_text_response(; headers = ["Vary" => vary]))
        @test _is_gzip(response)
        @test join(HT.headers(response, "Vary"), ",") == expected
    end

    # Handlers may return one `Response` for every request.
    shared = _text_response(; headers = ["ETag" => "\"abc\"", "Vary" => "Origin"])
    before = collect(shared.headers)
    handler = HT.Handlers.compression_middleware(Returns(shared))
    tasks = map(1:32) do i
        Threads.@spawn handler(_request(isodd(i) ? "gzip" : "identity"))
    end
    for (i, response) in enumerate(fetch.(tasks))
        @test _is_gzip(response) == isodd(i)
        @test (isodd(i) ? _gunzip(response.body) : response.body) == _TEXT
        @test HT.header(response, "ETag") == (isodd(i) ? "W/\"abc\"" : "\"abc\"")
    end
    @test collect(shared.headers) == before
    @test shared.body == _TEXT

    # A handler may skip building the body for HEAD. Its plain length cannot
    # be used for a GET that would have been compressed.
    head = HT.Response(200; headers = ["Content-Type" => "text/plain", "Content-Length" => "4500"], content_length = 4500)
    result = HT.Handlers.compression_middleware(Returns(head))(_request(; method = "HEAD"))
    @test HT.header(result, "Vary") == "Accept-Encoding"
    @test !HT.hasheader(result, "Content-Length")
    @test result.content_length == -1
    @test head.content_length == 4500
end

@testset "HTTP compression middleware compresses streamed bodies" begin
    chunks = ["first ", "second " ^ 5000]
    for n in (1, 100, 100_000)
        closed = Ref(0)
        response = _compress(_text_response(_chunked_body(chunks; on_close = () -> closed[] += 1)))
        @test _is_gzip(response)
        @test response.content_length == -1
        @test closed[] == 0
        @test _gunzip(_read_body(response.body, n)) == join(chunks)
        @test HT.body_closed(response.body)
        @test closed[] == 1
        @test HT.body_read!(response.body, Vector{UInt8}(undef, 8)) == 0
    end

    # What the source gave so far can be read before the source gives more.
    given = Ref(0)
    source = HT.CallbackBody(() -> nothing) do dst
        given[] += 1
        given[] > 3 && return 0
        chunk = codeunits("event $(given[])\n")
        copyto!(dst, chunk)
        return length(chunk)
    end
    body = _compress(HT.Response(200, source; headers = ["Content-Type" => "application/x-ndjson"])).body
    inflater = HT._ZStream()
    @test HT._inflate_init!(inflater, HT._GZIP_WINDOW_BITS) == HT._Z_OK
    try
        compressed = Vector{UInt8}(undef, 4096)
        for i in 1:3
            n = HT.body_read!(body, compressed)
            plain = Vector{UInt8}(undef, 4096)
            GC.@preserve compressed plain begin
                inflater.next_in = pointer(compressed)
                inflater.avail_in = n
                inflater.next_out = pointer(plain)
                inflater.avail_out = length(plain)
                HT._inflate!(inflater, HT._Z_SYNC_FLUSH)
            end
            @test String(plain[1:(length(plain) - inflater.avail_out)]) == "event $i\n"
            @test given[] == i
        end
    finally
        HT._inflate_end!(inflater)
    end

    # Incompressible chunks can fill the output buffer before the flush ends.
    noise = rand(Xoshiro(123), UInt8, 2 * HT._GZIP_CHUNK_BYTES)
    for declared_length in (-1, sizeof(noise))
        io = IOBuffer(noise)
        source = HT.CallbackBody(dst -> readbytes!(io, dst), () -> close(io))
        response = HT.Response(200, source; headers = ["Content-Type" => "text/plain"], content_length = declared_length)
        body = _compress(response).body
        @test _gunzip(_read_body(body, 137)) == String(copy(noise))
        @test !isopen(io)
    end

    # Closing early closes the source and ends the body.
    closed = Ref(0)
    response = _compress(_text_response(_chunked_body(["a", "b"]; on_close = () -> closed[] += 1)))
    @test HT.body_read!(response.body, Vector{UInt8}(undef, 4)) == 4
    HT.body_close!(response.body)
    HT.body_close!(response.body)
    @test closed[] == 1
    @test HT.body_read!(response.body, Vector{UInt8}(undef, 4)) == 0
    finalize(response.body.z)
    @test response.body.z.state == C_NULL

    # A close from another task can unblock a pending read. The data returned
    # by that read must not start a new gzip member or finish a partial one.
    reading = Base.Event()
    released = Base.Event()
    closes = Threads.Atomic{Int}(0)
    source = HT.CallbackBody(() -> (Threads.atomic_add!(closes, 1); notify(released))) do dst
        notify(reading)
        wait(released)
        dst[1] = 0x41
        return 1
    end
    interrupted = _compress(_text_response(source)).body
    reader = Threads.@spawn HT.body_read!(interrupted, Vector{UInt8}(undef, 64))
    wait(reading)
    @sync for _ in 1:8
        Threads.@spawn HT.body_close!(interrupted)
    end
    @test fetch(reader) == 0
    @test closes[] == 1

    # A declared length still has to be right, although it is not sent.
    declared(body, n) = HT.Response(200, body; headers = ["Content-Type" => "text/plain"], content_length = n)
    @test _gunzip(_read_body(_compress(declared(_chunked_body(["abc", "def"]), 6); min_length = 1).body)) == "abcdef"
    io = IOBuffer("abcdef")
    bounded = HT.CallbackBody(dst -> readbytes!(io, dst), () -> nothing)
    @test _gunzip(_read_body(_compress(declared(bounded, 4); min_length = 1).body)) == "abcd"
    @test read(io, String) == "ef"
    @test_throws HT.ProtocolError _read_body(_compress(declared(_chunked_body(["abc", "def"]), 7); min_length = 1).body)
    short = _text_response(_chunked_body(["abc"]); headers = ["Content-Length" => "4"])
    @test_throws HT.ProtocolError _read_body(_compress(short; min_length = 1).body)
    @test HT.header(short, "Content-Length") == "4"
    invalid = _text_response(_chunked_body(["abc"]); headers = ["Content-Length" => "bogus"])
    @test_throws HT.ParseError _compress(invalid)
    @test HT.body_closed(invalid.body)
    @test _gunzip(_compress(declared(HT.BytesBody(Vector{UInt8}("abcdef")), 4); min_length = 1).body) == "abcd"
    @test_throws HT.ProtocolError _compress(declared("abcdef", 7); min_length = 1)

    # A body that was sent before fails as it does without the middleware.
    sent = HT.BytesBody(Vector{UInt8}(_TEXT))
    HT.body_close!(sent)
    @test_throws "response body is closed" _compress(_text_response(sent))

    # A source that fails, fails the response.
    failing = HT.CallbackBody(dst -> error("source failed"), () -> nothing)
    @test_throws "source failed" _read_body(_compress(_text_response(failing)).body)
end

@testset "HTTP compression middleware on a server" begin
    mktempdir() do dir
        write(joinpath(dir, "app.js"), _TEXT)
        write(joinpath(dir, "photo.png"), _TEXT)
        router = HT.Router(HT.fileserver(dir; etag = Returns("\"v1\"")))
        HT.register!(router, "GET", "/json", req -> HT.Response(200, ["Content-Type" => "application/json"], "[\"$_TEXT\"]"))
        HT.register!(router, "HEAD", "/json", req -> HT.Response(200, ["Content-Type" => "application/json"], "[\"$_TEXT\"]"))
        HT.register!(router, "GET", "/small", req -> HT.Response(200, ["Content-Type" => "application/json"], "[]"))
        server = HT.serve!(HT.Handlers.compression_middleware(router), "127.0.0.1", 0; listenany = true)
        base = "http://127.0.0.1:$(HT.port(server))"
        try
            for protocol in (:h1, :h2)
                get(path, headers = Pair{String,String}[]; method = "GET") =
                    HT.request(method, base * path, ["Accept-Encoding" => "gzip", headers...]; decompress = false, protocol, status_exception = false)
                json = get("/json")
                @test _is_gzip(json)
                @test _gunzip(json.body) == "[\"$_TEXT\"]"
                # HTTP/2 responses are sent without a Content-Length.
                expected_length = protocol === :h1 ? string(length(json.body)) : nothing
                @test HT.header(json, "Content-Length", nothing) == expected_length
                head = get("/json"; method = "HEAD")
                @test _is_gzip(head)
                @test isempty(head.body)
                @test HT.header(head, "Content-Length", nothing) == expected_length
                @test !_is_gzip(get("/small"))

                script = get("/app.js")
                @test _is_gzip(script)
                @test _gunzip(script.body) == _TEXT
                @test HT.header(script, "ETag") == "W/\"v1\""
                cached = get("/app.js", ["If-None-Match" => HT.header(script, "ETag")])
                @test cached.status == 304
                @test HT.header(cached, "Vary") == "Accept-Encoding"
                @test HT.header(cached, "ETag") == HT.header(script, "ETag")
                @test isempty(cached.body)
                part = get("/app.js", ["Range" => "bytes=4-8"])
                @test part.status == 206
                @test !_is_gzip(part)
                @test HT.header(part, "Vary") == "Accept-Encoding"
                @test HT.header(part, "ETag") == "\"v1\""
                @test String(part.body) == "quick"
                photo = get("/photo.png")
                @test !_is_gzip(photo)
                @test String(photo.body) == _TEXT
            end
            # The client decompresses on its own.
            @test String(HT.get(base * "/app.js").body) == _TEXT
        finally
            close(server)
        end
    end
end

@testset "HTTP compression middleware arguments" begin
    @test_throws ArgumentError HT.Handlers.compression_middleware(identity; min_length = -1)
    @test_throws ArgumentError HT.Handlers.compression_middleware(identity; level = 0)
    @test_throws ArgumentError HT.Handlers.compression_middleware(identity; level = 10)
end
