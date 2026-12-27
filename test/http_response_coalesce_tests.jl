using Test, HTTP, Reseau

mutable struct ResponseWriteProbe <: IO
    bytes::IOBuffer
    writes::Int
    short::Bool
end
ResponseWriteProbe(; short=false) = ResponseWriteProbe(IOBuffer(), 0, short)
function Base.unsafe_write(io::ResponseWriteProbe, p::Ptr{UInt8}, n::UInt)
    io.writes += 1
    count = io.short && n > 0 ? n - 1 : n
    unsafe_write(io.bytes, p, count)
    return count
end
Base.write(io::ResponseWriteProbe, b::UInt8) = unsafe_write(io, Ref(b), UInt(1))

@testset "HTTP/1 reusable response bodies share the head write" begin
    for n in (0, 2, 4096, 4097, 16384, 16385, 131072), as_string in (false, true)
        body = as_string ? "x"^n : fill(UInt8('x'), n)
        response = HTTP.Response(200, body)
        io = ResponseWriteProbe()
        HTTP.write_response!(io, response)
        expected = "HTTP/1.1 200 OK\r\nContent-Length: $n\r\n\r\n" * "x"^n
        @test String(take!(io.bytes)) == expected
        @test io.writes == (n <= 16384 ? 1 : 2)
        HTTP.write_response!(io, response)
        @test String(take!(io.bytes)) == expected
        @test body == (as_string ? "x"^n : fill(UInt8('x'), n))
    end
    response = HTTP.Response(200, "é")
    io = ResponseWriteProbe()
    HTTP.write_response!(io, response)
    @test String(take!(io.bytes)) == "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\né"
    @test io.writes == 1
    io = ResponseWriteProbe()
    HTTP.write_response!(io, HTTP.Response(200, view(UInt8[1,2,3,4], 2:3)))
    @test take!(io.bytes)[end-1:end] == UInt8[2,3]
    @test io.writes == 1
    io = ResponseWriteProbe()
    HTTP.write_response!(io, HTTP.Response(200, SubString("hello", 2, 4)))
    @test String(take!(io.bytes)) == "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nell"
    @test io.writes == 1
    for status in (200, 204, 304)
        io = ResponseWriteProbe()
        HTTP.write_response!(io, HTTP.Response(status, "body"), HTTP.Request("HEAD", "/"))
        @test endswith(String(take!(io.bytes)), "\r\n\r\n")
        @test io.writes == 1
    end
    for status in (204, 304)
        io = ResponseWriteProbe()
        HTTP.write_response!(io, HTTP.Response(status, "body"))
        @test endswith(String(take!(io.bytes)), "\r\n\r\n")
        @test io.writes == 1
    end
    io = ResponseWriteProbe()
    HTTP.write_response!(io, HTTP.Response(200, "body"; headers=["Transfer-Encoding"=>"chunked"]))
    @test endswith(String(take!(io.bytes)), "\r\n\r\n4\r\nbody\r\n0\r\n\r\n")
    io = ResponseWriteProbe()
    @test_throws HTTP.ProtocolError HTTP.write_response!(io, HTTP.Response(200, "bad"; content_length=4))
    @test io.writes == 0
    for declared in (2, 4)
        io = ResponseWriteProbe()
        response = HTTP.Response(200, UInt8[1,2,3])
        response.content_length = declared
        @test_throws HTTP.ProtocolError HTTP.write_response!(io, response)
        @test io.writes == 0
    end
    io = ResponseWriteProbe()
    body = UInt8[1,2,3]
    response = HTTP.Response(200, body)
    push!(body, 4)
    @test_throws HTTP.ProtocolError HTTP.write_response!(io, response)
    @test io.writes == 0
    @test_throws HTTP.ProtocolError HTTP.write_response!(ResponseWriteProbe(short=true), HTTP.Response(200, "body"))
end

@testset "HTTP/1 connection write buffer reuses storage without retaining large heads" begin
    buffer = UInt8[]
    bodies = [fill(UInt8('x'), n) for n in (2, 1024, 16384, 16, 0, 16385, 2)]
    responses = [HTTP.Response(200, body) for body in bodies]
    for _ in 1:2, response in responses
        io = ResponseWriteProbe()
        head, chunked, trailers, allows_body = HTTP._response_head(response, false)
        HTTP._write_response_parts!(io, head, response, chunked, trailers, allows_body, buffer)
        n = response.content_length
        @test String(take!(io.bytes)) == "HTTP/1.1 200 OK\r\nContent-Length: $n\r\n\r\n" * "x"^n
        @test io.writes == (n <= 16384 ? 1 : 2)
        @test response.body == fill(UInt8('x'), n)
    end
    saved_buffer = copy(buffer)
    saved_pointer = pointer(buffer)
    large = HTTP.Response(200, "body"; headers=["X-Large" => "a"^33000])
    io = ResponseWriteProbe()
    head, chunked, trailers, allows_body = HTTP._response_head(large, false)
    expected = vcat(head, codeunits("body"))
    HTTP._write_response_parts!(io, head, large, chunked, trailers, allows_body, buffer)
    @test take!(io.bytes) == expected
    @test io.writes == 1
    @test buffer == saved_buffer
    @test pointer(buffer) == saved_pointer
    response = HTTP.Response(200, "body")
    head, chunked, trailers, allows_body = HTTP._response_head(response, false, false, buffer)
    @test head === buffer
    @test pointer(buffer) == saved_pointer
    io = ResponseWriteProbe()
    HTTP._write_response_parts!(io, head, response, chunked, trailers, allows_body, buffer)
    @test String(take!(io.bytes)) == "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nbody"
    @test io.writes == 1
    large_head, _, _, _ = HTTP._response_head(large, false, false, buffer)
    @test large_head !== buffer
    @test pointer(buffer) == saved_pointer
    head, chunked, trailers, allows_body = HTTP._response_head(response, false)
    @test_throws HTTP.ProtocolError HTTP._write_response_parts!(
        ResponseWriteProbe(short=true), head, response, chunked, trailers, allows_body, buffer,
    )
end

@testset "HTTP serve sends reusable responses over TCP and TLS" begin
    for tls in (false, true)
        listener = tls ? Reseau.TLS.listen("tcp", "127.0.0.1:0", Reseau.TLS.Config(
            cert_file=joinpath(@__DIR__, "resources", "localhost-only.crt"),
            key_file=joinpath(@__DIR__, "resources", "localhost-only.key"),
        )) : Reseau.TCP.listen("tcp", "127.0.0.1:0")
        responses = Dict(n => HTTP.Response(200, "x"^n) for n in (0, 2, 4096, 4097, 131072))
        server = HTTP.serve!(r -> responses[parse(Int, r.target[2:end])], listener)
        client = HTTP.Client(transport=HTTP.Transport(tls_config=Reseau.TLS.Config(verify_peer=false)), prefer_http2=false)
        url = "$(tls ? "https" : "http")://127.0.0.1:$(HTTP.port(server))"
        try
            for _ in 1:2, n in (2, 4096, 0, 4097, 131072, 2)
                response = HTTP.get("$url/$n"; client, retry=false)
                @test response.status == 200
                @test String(response.body) == "x"^n
            end
            head = HTTP.request("HEAD", "$url/4096"; client, retry=false)
            @test isempty(head.body)
            @test HTTP.header(head,"Content-Length") == "4096"
            @test all(r.body == "x"^n for (n,r) in responses)
        finally
            close(client)
            HTTP.forceclose(server)
            wait(server)
        end
    end
end

@testset "HTTP/1 fast response head edge cases" begin
    # Header values with leading/trailing OWS or CR/LF fall back to normalization.
    r_ows = HTTP.Response(200, "ok"; headers=["X-Test" => "  padded  "])
    head, chunked, trailers, allows_body = HTTP._response_head(r_ows, false)
    @test String(head) == "HTTP/1.1 200 OK\r\nX-Test: padded\r\nContent-Length: 2\r\n\r\n"
    @test !chunked && isempty(trailers) && allows_body

    # Invalid header names and control bytes still throw ProtocolError.
    @test_throws HTTP.ProtocolError HTTP._response_head(HTTP.Response(200, "ok"; headers=["Bad Name" => "v"]), false)
    @test_throws HTTP.ProtocolError HTTP._response_head(HTTP.Response(200, "ok"; headers=["X-Bad" => "a\0b"]), false)

    # Compare against the general writer, which handles an explicit length.
    for status in (200, 201, 400, 404, 418, 500, 599), reason in ("", "Custom phrase")
        r = HTTP.Response(status, "tea"; reason, headers=["X-Test" => "a", "X-Test" => "b"])
        head, _, _, _ = HTTP._response_head(r, false)
        HTTP.setheader(r.headers, "Content-Length", "3")
        @test head == first(HTTP._response_head(r, false))
    end
    @test_throws HTTP.ProtocolError HTTP._response_head(HTTP.Response(200, "ok"; reason="a\rb"), false)
    r = HTTP.Response(200, "ok"; headers=["X-Test" => "a\r\nb"])
    @test occursin("X-Test: a  b\r\n", String(first(HTTP._response_head(r, false))))
    @test HTTP.header(r.headers, "X-Test") == "a\r\nb"

    # Connection: close and HTTP/1.0 peers fall back properly.
    r_close = HTTP.Response(200, "ok"; headers=["Connection" => "close"])
    head_close, _, _, _ = HTTP._response_head(r_close, false)
    @test occursin("Connection: close\r\n", String(head_close))
    head_10, _, _, _ = HTTP._response_head(HTTP.Response(200, "ok"), false, true)
    @test startswith(String(head_10), "HTTP/1.1 200 OK\r\n")
end
