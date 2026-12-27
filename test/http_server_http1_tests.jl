using Test
using HTTP
using Reseau
using Dates
using Logging

const HT = HTTP
const NC = Reseau.TCP
const ND = Reseau.HostResolvers
const IOP = Reseau.IOPoll

function _read_all_server_bytes(body::HT.AbstractBody)::Vector{UInt8}
    out = UInt8[]
    buf = Vector{UInt8}(undef, 32)
    while true
        n = HT.body_read!(body, buf)
        n == 0 && break
        append!(out, @view(buf[1:n]))
    end
    return out
end

function _run_test_operation(f::F) where {F <: Function}
    return f()
end

mutable struct _BlockingResponseBody <: HT.AbstractBody
    gate::Channel{Nothing}
    data::Vector{UInt8}
    sent::Bool
end

function HT.body_read!(body::_BlockingResponseBody, dst::Vector{UInt8})::Int
    body.sent && return 0
    take!(body.gate)
    n = min(length(dst), length(body.data))
    copyto!(dst, 1, body.data, 1, n)
    body.sent = true
    return n
end

function HT.body_close!(body::_BlockingResponseBody)
    body.sent = true
    return nothing
end

# Seekable `servecontent` source that records, at each body read, how many
# response bytes the server stream is holding in `request_buffer`.
mutable struct _HeldBytesSource <: IO
    data::IOBuffer
    stream::Union{Nothing, HT.Stream}
    held::Vector{Int}
end

function Base.seek(io::_HeldBytesSource, pos::Integer)
    seek(io.data, pos)
    return io
end

function Base.readbytes!(io::_HeldBytesSource, b::Vector{UInt8}, nb::Integer)
    push!(io.held, position(io.stream.request_buffer))
    return readbytes!(io.data, b, nb)
end

function _read_exact_server!(conn::NC.Conn, n::Int)::Vector{UInt8}
    bytes = Vector{UInt8}(undef, n)
    readbytes!(conn, bytes, n; all = true) == n || error("unexpected EOF")
    return bytes
end

function _read_until_server_marker(conn::NC.Conn, marker::AbstractString)::String
    marker_bytes = Vector{UInt8}(codeunits(String(marker)))
    bytes = UInt8[]
    while true
        push!(bytes, only(_read_exact_server!(conn, 1)))
        length(bytes) >= length(marker_bytes) || continue
        @view(bytes[(end - length(marker_bytes) + 1):end]) == marker_bytes && return String(bytes)
    end
end

function _raw_http_request(
    port::Integer,
    request::AbstractString;
    close_write::Bool = true,
)::String
    sock = ND.connect("tcp", "127.0.0.1:$(Int(port))")
    try
        write(sock, Vector{UInt8}(codeunits(String(request))))
        if close_write
            HT.@try_ignore begin
                NC.closewrite(sock)
            end
        end
        return String(read(sock))
    finally
        NC.close(sock)
    end
end

function _raw_http_request_until_close(
    port::Integer,
    request::AbstractString;
)::Tuple{String, Bool}
    sock = ND.connect("tcp", "127.0.0.1:$(Int(port))")
    try
        write(sock, Vector{UInt8}(codeunits(String(request))))
        return String(read(sock)), true
    finally
        NC.close(sock)
    end
end

@testset "HTTP server runs handlers on the interactive pool" begin
    if Threads.nthreads(:interactive) == 0
        @test true
    else
        server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            _ = request
            return HT.Response(200, string(Threads.threadpool()))
        end
        address = HT.server_addr(server)
        try
            response = HT.get(
                "http://$(address)/health";
                headers = ["Connection" => "close"],
                proxy = HT.ProxyConfig(),
            )
            @test response.status == 200
            @test String(response.body) == "interactive"
        finally
            HT.forceclose(server)
            wait(server)
        end
    end
end

@testset "HTTP server SSE helper" begin
    response = HT.sse_stream(200)
    @test response.body isa HT.SSEStream
    stream = response.body::HT.SSEStream
    @test HT.header(response.headers, "Content-Type") == "text/event-stream"
    @test HT.header(response.headers, "Cache-Control") == "no-cache"
    @test HT.body_read!(stream, UInt8[]) == 0
    close(stream)
end

@testset "HTTP server SSE roundtrip" begin
    producer_pool = Channel{Symbol}(1)
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            _ = request
            response = HT.sse_stream(200) do stream
                put!(producer_pool, Threads.threadpool())
                write(stream, HT.SSEEvent("first"))
                write(stream, HT.SSEEvent("second"; event = "update", id = "2", retry = 2500))
                write(stream, HT.SSEEvent("multi\nline\ndata"))
            end
            return response
        end
    address = HT.server_addr(server)
    try
        @test isopen(server)
        @test HT.port(server) > 0
        events = HT.SSEEvent[]
        response = HT.get("http://$(address)/"; sse_callback = event -> push!(events, event))
        @test response.status == 200
        @test response.body === HT.nobody
        @test length(events) == 3
        @test events[1].data == "first"
        @test events[1].event === nothing
        @test events[1].id === nothing
        @test events[2].data == "second"
        @test events[2].event == "update"
        @test events[2].id == "2"
        @test events[2].retry == 2500
        @test events[3].data == "multi\nline\ndata"
        expected_pool = Threads.nthreads(:interactive) > 0 ? :interactive : :default
        @test take!(producer_pool) == expected_pool
    finally
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
        @test !isopen(server)
    end
end

@testset "HTTP server SSE events stream incrementally" begin
    # Events must reach the client as they are written, not in a burst when the
    # stream closes. The producer only writes the second event after the client
    # callback has observed the first; if the transport buffers until close,
    # the producer times out and writes a sentinel instead, failing the test
    # deterministically without wall-clock assertions.
    saw_first = Channel{Nothing}(1)
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            _ = request
            return HT.sse_stream(200) do stream
                write(stream, HT.SSEEvent("one"))
                take!(saw_first)
                write(stream, HT.SSEEvent("two"))
            end
        end
    address = HT.server_addr(server)
    try
        events = String[]
        response = HT.get("http://$(address)/"; sse_callback = event -> begin
            push!(events, event.data)
            event.data == "one" && put!(saw_first, nothing)
        end)
        @test response.status == 200
        @test events == ["one", "two"]
    finally
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP server SSE stream closes when the client stops reading" begin
    # The client never reads, so events wait in the stream until they pass the
    # cap (16 MiB here); the next write closes the stream and throws IOError.
    outcome = Channel{Any}(1)
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
        _ = request
        return HT.sse_stream(200; max_len = 1024) do stream
            event = HT.SSEEvent("x" ^ 1000)
            result = :all_written
            try
                for _ in 1:50_000 # ~50 MB: more than the cap plus socket buffers
                    write(stream, event)
                end
            catch err
                result = err
            end
            put!(outcome, result)
        end
    end
    sock = ND.connect("tcp", "127.0.0.1:$(HT.port(server))")
    try
        write(sock, Vector{UInt8}(codeunits("GET / HTTP/1.1\r\nHost: x\r\n\r\n")))
        @test take!(outcome) isa Base.IOError
    finally
        NC.close(sock)
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP server SSE max_len = typemax(Int) leaves the unread cap off" begin
    # Four times typemax(Int) does not fit an Int; the cap must not wrap and
    # fall back to the 16 MiB floor.
    stream = HT.SSEStream(; max_len = typemax(Int))
    @test write(stream, HT.SSEEvent("x" ^ (17 * 1024 * 1024))) > 17 * 1024 * 1024
    close(stream)
end

@testset "HTTP server SSE rejects CR/LF injection in event/id/retry fields" begin
    # Serialize an event offline by writing it into an SSEStream and reading the
    # framed bytes back out, so we can assert on the exact wire output.
    function serialize_sse(event::HT.SSEEvent)
        stream = HT.SSEStream()
        write(stream, event)
        close(stream)
        return String(_read_all_server_bytes(stream))
    end

    # Baseline: a well-formed event serializes to exactly one wire event.
    wire = serialize_sse(HT.SSEEvent("payload"; event = "update", id = "7", retry = 1500))
    @test wire == "event: update\nid: 7\nretry: 1500\ndata: payload\n\n"

    # The keyword constructor must reject CR/LF in the single-line fields so an
    # attacker-influenced id/event cannot inject extra SSE fields or a forged
    # blank-line dispatch boundary.
    @test_throws ArgumentError HT.SSEEvent("x"; id = "1\ndata: {\"role\":\"admin\"}\n")
    @test_throws ArgumentError HT.SSEEvent("x"; id = "1\rdata: forged")
    @test_throws ArgumentError HT.SSEEvent("x"; event = "ok\nevent: forged")
    @test_throws ArgumentError HT.SSEEvent("x"; event = "ok\rfoo")
    # NUL in id is rejected (browser EventSource parsers reject such ids).
    @test_throws ArgumentError HT.SSEEvent("x"; id = "1\0bad")
    # retry must be non-negative so it can only serialize as digits.
    @test_throws ArgumentError HT.SSEEvent("x"; retry = -1)

    # Defense-in-depth: even an SSEEvent built via the raw positional
    # constructor (which bypasses keyword validation) must not be serialized
    # with line breaks in the single-line fields.
    forged_id = HT.SSEEvent("x", nothing, "1\ndata: forged", nothing, Dict{String,String}())
    @test_throws ArgumentError serialize_sse(forged_id)
    forged_event = HT.SSEEvent("x", "u\nid: 9", nothing, nothing, Dict{String,String}())
    @test_throws ArgumentError serialize_sse(forged_event)

    # A bare '\r' inside the (multi-line) data field is a valid SSE line
    # terminator on the wire, so it must be re-prefixed as a new data: line and
    # must not be emitted verbatim.
    wire_cr = serialize_sse(HT.SSEEvent("a\rb"))
    @test wire_cr == "data: a\ndata: b\n\n"
    @test !occursin('\r', wire_cr)
    # CRLF and LF in data are likewise normalized to separate data: lines.
    @test serialize_sse(HT.SSEEvent("a\r\nb\nc")) == "data: a\ndata: b\ndata: c\n\n"
end

@testset "HTTP server top-level wrapper kwargs and stream abort state" begin
    @test HT._resolve_server_timeout_ns("read_timeout_ns", 0, "read_timeout", 1.25) == 1_250_000_000
    @test_throws ArgumentError HT._resolve_server_timeout_ns("read_timeout_ns", 1, "read_timeout", 1.25)

    aborted_states = Channel{Bool}(2)
    server = HT.listen!("127.0.0.1", 0;
        listenany = true,
        read_timeout_ns = 11_000_000_000,
        read_header_timeout_ns = 22_000_000_000,
        write_timeout_ns = 33_000_000_000,
        idle_timeout_ns = 44_000_000_000,
        max_header_bytes = 512,
    ) do stream
        _ = HT.startread(stream)
        put!(aborted_states, HT.isaborted(stream))
        HT.setstatus(stream, 500)
        HT.setheader(stream, "Connection", "close")
        put!(aborted_states, HT.isaborted(stream))
        HT.startwrite(stream)
        write(stream, "aborted")
        return nothing
    end
    address = HT.server_addr(server)
    try
        @test server.read_timeout_ns == 11_000_000_000
        @test server.read_header_timeout_ns == 22_000_000_000
        @test server.write_timeout_ns == 33_000_000_000
        @test server.idle_timeout_ns == 44_000_000_000
        @test server.max_header_bytes == 512

        response = HT.get("http://$(address)/"; retry = false, status_exception = false)
        @test response.status == 500
        @test String(response.body) == "aborted"
        @test take!(aborted_states) == false
        @test take!(aborted_states) == true
    finally
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP server streams ordinary H1 response heads before body EOF" begin
    gate = Channel{Nothing}(1)
    payload = collect(codeunits("hello"))
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
        _ = request
        body = _BlockingResponseBody(gate, payload, false)
        return HT.Response(200, body; content_length = length(payload))
    end
    address = HT.server_addr(server)
    conn = ND.connect("tcp", address)
    try
        write(conn, Vector{UInt8}(codeunits("GET / HTTP/1.1\r\nHost: $(address)\r\n\r\n")))
        head = _read_until_server_marker(conn, "\r\n\r\n")
        @test occursin("HTTP/1.1 200", head)
        @test occursin("\r\n\r\n", head)
        @test !occursin("hello", head)

        put!(gate, nothing)
        rest = String(_read_exact_server!(conn, length(payload)))
        @test occursin("hello", head * rest)
    finally
        HT.@try_ignore begin
            NC.close(conn)
        end
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP server basic request handling" begin
    seen_targets = String[]
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            push!(seen_targets, request.target)
            payload = collect(codeunits("echo:" * request.target))
            return HT.Response(200, HT.BytesBody(payload); reason = "OK", content_length = length(payload))
        end
    address = HT.server_addr(server)
    client = HT.Client(transport = HT.Transport(max_idle_per_host = 4, max_idle_total = 4))
    try
        @test isopen(server)
        @test HT.port(server) > 0
        response1 = HT.get!(client, address, "/one")
        @test response1.status == 200
        @test String(_read_all_server_bytes(response1.body)) == "echo:/one"
        response2 = HT.get!(client, address, "/two")
        @test response2.status == 200
        @test String(_read_all_server_bytes(response2.body)) == "echo:/two"
        @test seen_targets == ["/one", "/two"]
    finally
        close(client.transport)
        _run_test_operation(() -> close(server))
        _run_test_operation(() -> wait(server))
        @test !isopen(server)
    end
end

@testset "HTTP server request handlers support text response bodies" begin
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
        _ = request
        return HT.Response(404, "Not found")
    end
    address = HT.server_addr(server)
    try
        response = HT.get("http://$(address)/missing"; retry = false, status_exception = false)
        @test response.status == 404
        @test String(response.body) == "Not found"
    finally
        _run_test_operation(() -> close(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP server ignores empty writes to a chunked response body" begin
    server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
        _ = HT.startread(stream)
        HT.setstatus(stream, 200)
        HT.startwrite(stream)
        write(stream, "hello")
        # Each of these used to go out as a zero-length chunk, which is the
        # last-chunk marker, so the client saw the body end after "hello".
        write(stream, UInt8[])
        write(stream, codeunits(""))
        write(stream, view(UInt8[0x61], 1:0))
        write(stream, "")
        write(stream, " world")
        return nothing
    end
    address = HT.server_addr(server)
    port = parse(Int, last(split(address, ':')))
    try
        @test String(HT.get("http://$(address)/").body) == "hello world"

        raw = _raw_http_request(
            port, "GET / HTTP/1.1\r\nHost: $(address)\r\nConnection: close\r\n\r\n"
        )
        head, body = split(raw, "\r\n\r\n"; limit = 2)
        @test occursin("transfer-encoding: chunked", lowercase(head))
        @test body == "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n"
    finally
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP server peeraddr exposes the client socket address" begin
    captured = Channel{Any}(1)
    server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
        put!(captured, HT.peeraddr(stream))
        _ = HT.startread(stream)
        HT.setstatus(stream, 200)
        HT.startwrite(stream)
        write(stream, "ok")
        return nothing
    end
    address = HT.server_addr(server)
    try
        resp = HT.get("http://$(address)/")
        @test resp.status == 200
        addr = take!(captured)
        @test addr isa NC.SocketAddr
        # The client connected over IPv4 loopback, so the server sees 127.0.0.1
        # with the client's ephemeral source port.
        @test addr.ip == (0x7f, 0x00, 0x00, 0x01)
        @test addr.port > 0

        # peeraddr is a server-stream operation: a client-side stream must
        # reject it rather than report a bogus address.
        HT.open(:GET, "http://$(address)/") do client_stream
            @test_throws ArgumentError HT.peeraddr(client_stream)
            _ = HT.startread(client_stream)
            read(client_stream)
        end
    finally
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end

    # A server stream with no live connection (e.g. one built from a buffered
    # request) reports no peer address rather than throwing.
    @test HT.peeraddr(HT.Stream(HT.Request("GET", "/"))) === nothing

    # Connections report IPv4 or IPv6 endpoints; anything else is not an address.
    v6 = NC.SocketAddrV6(ntuple(i -> i == 16 ? 0x01 : 0x00, 16), 8080)
    @test HT._ip_addr(v6) === v6
    @test HT._ip_addr(nothing) === nothing
end

@testset "HTTP server peeraddr exposes the client socket address over TLS" begin
    cert_file = joinpath(@__DIR__, "resources", "localhost-only.crt")
    key_file = joinpath(@__DIR__, "resources", "localhost-only.key")
    captured = Channel{Any}(1)
    tls_listener = Reseau.TLS.listen(
        "tcp",
        "127.0.0.1:0",
        Reseau.TLS.Config(verify_peer = false, cert_file = cert_file, key_file = key_file);
        backlog = 8,
    )
    server = HT.listen!(tls_listener) do stream
        put!(captured, HT.peeraddr(stream))
        _ = HT.startread(stream)
        HT.setstatus(stream, 200)
        HT.startwrite(stream)
        write(stream, "ok")
        return nothing
    end
    tls_addr = Reseau.TLS.addr(tls_listener)::NC.SocketAddrV4
    address = ND.join_host_port("localhost", Int(tls_addr.port))
    client = HT.Client(
        transport = HT.Transport(tls_config = Reseau.TLS.Config(verify_peer = false, verify_hostname = true)),
        prefer_http2 = false,
    )
    try
        resp = HT.get("https://$(address)/"; client = client, retry = false, status_exception = false)
        @test resp.status == 200
        addr = take!(captured)
        @test addr isa NC.SocketAddr
        @test addr.ip == (0x7f, 0x00, 0x00, 0x01)
        @test addr.port > 0
    finally
        HT.@try_ignore close(client)
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP servecontent direct conditionals and single ranges" begin
    payload = collect(codeunits("abcdef"))
    modtime = Dates.DateTime(2024, 1, 2, 3, 4, 5)

    range_headers = HT.Headers()
    HT.setheader(range_headers, "Range", "bytes=2-4")
    range_req = HT.Request("GET", "/"; headers = range_headers)
    range_resp = HT.servecontent(range_req, payload; name = "demo.txt", etag = "\"v1\"", modtime = modtime)
    @test range_resp.status == 206
    @test HT.header(range_resp.headers, "Accept-Ranges") == "bytes"
    @test HT.header(range_resp.headers, "Content-Range") == "bytes 2-4/6"
    @test HT.header(range_resp.headers, "Content-Type") == "text/plain; charset=utf-8"
    @test range_resp.content_length == 3
    @test String(_read_all_server_bytes(range_resp.body)) == "cde"

    io_range_resp = HT.servecontent(range_req, IOBuffer(copy(payload)); name = "demo.txt")
    @test io_range_resp.status == 206
    @test HT.header(io_range_resp.headers, "Content-Range") == "bytes 2-4/6"
    @test String(_read_all_server_bytes(io_range_resp.body)) == "cde"

    none_match_headers = HT.Headers()
    HT.setheader(none_match_headers, "If-None-Match", "\"v1\"")
    none_match_req = HT.Request("GET", "/"; headers = none_match_headers)
    none_match_resp = HT.servecontent(none_match_req, payload; name = "demo.txt", etag = "\"v1\"", modtime = modtime)
    @test none_match_resp.status == 304
    @test isempty(_read_all_server_bytes(none_match_resp.body))
    @test HT.header(none_match_resp.headers, "ETag") == "\"v1\""

    if_match_headers = HT.Headers()
    HT.setheader(if_match_headers, "If-Match", "\"other\"")
    if_match_req = HT.Request("GET", "/"; headers = if_match_headers)
    if_match_resp = HT.servecontent(if_match_req, payload; name = "demo.txt", etag = "\"v1\"", modtime = modtime)
    @test if_match_resp.status == 412
    @test isempty(_read_all_server_bytes(if_match_resp.body))

    # A request head can fold many lines into one long list of entity-tags; it
    # is scanned in linear time and memory.
    long_lists = (
        (HT.Request("GET", "/"; headers = ["If-None-Match" => "," ^ 20_000 * "\"v1\""]), 304),
        (HT.Request("GET", "/"; headers = ["If-Match" => "\"x\"," ^ 20_000 * "\"v1\""]), 200),
    )
    for (req, status) in long_lists
        @test HT.servecontent(req, payload; etag = "\"v1\"").status == status
        @test (@allocated HT.servecontent(req, payload; etag = "\"v1\"")) < 1_000_000
    end
    # Weak comparison ignores only a leading `W/`, and obs-text is a valid tag byte.
    for (tag, etag, status) in (("\"aW/b\"", "\"ab\"", 200), ("W/\"ab\"", "\"ab\"", 304), ("\"\xff\"", "\"\xff\"", 304))
        @test HT.servecontent(HT.Request("GET", "/"; headers = ["If-None-Match" => tag]), payload; etag = etag).status == status
    end

    invalid_range_headers = HT.Headers()
    HT.setheader(invalid_range_headers, "Range", "bytes=20-25")
    invalid_range_req = HT.Request("GET", "/"; headers = invalid_range_headers)
    invalid_range_resp = HT.servecontent(invalid_range_req, payload; name = "demo.txt")
    @test invalid_range_resp.status == 416
    @test HT.header(invalid_range_resp.headers, "Content-Range") == "bytes */6"
    @test isempty(_read_all_server_bytes(invalid_range_resp.body))

    # An unknown unit, several ranges, or a method other than GET or HEAD gets
    # the whole content (RFC 9110 §14.2).
    for (method, range) in (("GET", "items=0-1"), ("GET", "bytes=0-1,3-4"), ("POST", "bytes=2-4"))
        ignored = HT.servecontent(HT.Request(method, "/"; headers = ["Range" => range]), payload; name = "demo.txt")
        @test ignored.status == 200
        @test !HT.hasheader(ignored.headers, "Content-Range")
        @test String(_read_all_server_bytes(ignored.body)) == "abcdef"
    end
end

@testset "HTTP servecontent live HTTP/1.1 range and HEAD behavior" begin
    payload = collect(codeunits("abcdef"))
    modtime = Dates.DateTime(2024, 1, 2, 3, 4, 5)
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            return HT.servecontent(request, payload; name = "demo.txt", etag = "\"v1\"", modtime = modtime)
        end
    address = HT.server_addr(server)
    try
        range_headers = HT.Headers()
        HT.setheader(range_headers, "Range", "bytes=1-3")
        partial = HT.request("GET", "http://$(address)/"; headers = range_headers)
        @test partial.status == 206
        @test HT.header(partial.headers, "Content-Range") == "bytes 1-3/6"
        @test HT.header(partial.headers, "Content-Length") == "3"
        @test String(partial.body) == "bcd"

        head = HT.request("HEAD", "http://$(address)/"; headers = range_headers)
        @test head.status == 206
        @test HT.header(head.headers, "Content-Length") == "3"
        @test isempty(head.body)
    finally
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP fileserver accepts a root with a trailing separator" begin
    mktempdir() do dir
        write(joinpath(dir, "hello.txt"), "hello")
        server = HT.serve!(HT.fileserver(dir * "/"), "127.0.0.1", 0; listenany = true)
        try
            ok = HT.get("http://$(HT.server_addr(server))/hello.txt"; status_exception = false)
            @test ok.status == 200
            @test String(ok.body) == "hello"
            # A NUL in the path is a bad request, not a server error.
            nul = _raw_http_request(HT.port(server), "GET /%00hello.txt HTTP/1.1\r\nHost: x\r\n\r\n")
            @test startswith(nul, "HTTP/1.1 400 Bad Request\r\n")
        finally
            _run_test_operation(() -> HT.forceclose(server))
            _run_test_operation(() -> wait(server))
        end
    end
end

@testset "HTTP servefile and fileserver over HTTP/1.1" begin
    mktempdir() do dir
        hello_path = joinpath(dir, "hello.txt")
        write(hello_path, "hello world")
        blob_path = joinpath(dir, "blob.custom")
        write(blob_path, "blob")
        docs_dir = joinpath(dir, "docs")
        mkpath(docs_dir)
        write(joinpath(docs_dir, "index.html"), "<p>docs</p>")

        direct_req = HT.Request("GET", "/hello.txt")
        direct_resp = HT.servefile(direct_req, hello_path; etag = :weak_stat, cache_control = "public, max-age=60")
        try
            @test direct_resp.status == 200
            @test HT.header(direct_resp.headers, "Cache-Control") == "public, max-age=60"
            @test HT.header(direct_resp.headers, "Content-Type") == "text/plain; charset=utf-8"
            @test !isempty(HT.header(direct_resp.headers, "ETag", ""))
            @test String(_read_all_server_bytes(direct_resp.body)) == "hello world"
        finally
            HT.body_close!(direct_resp.body)
        end

        blob_resp = HT.servefile(HT.Request("GET", "/blob.custom"), blob_path)
        try
            @test blob_resp.status == 200
            @test HT.header(blob_resp.headers, "Content-Type") == "application/octet-stream"
        finally
            HT.body_close!(blob_resp.body)
        end

        conditional_source = open(hello_path, "r")
        conditional_resp = HT.Response(304, HT.EmptyBody())
        @test isopen(conditional_source)
        @test HT._finalize_servefile_source!(conditional_resp, conditional_source) === conditional_resp
        @test !isopen(conditional_source)

        streaming_source = open(hello_path, "r")
        streaming_resp = HT.servecontent(HT.Request("GET", "/hello.txt"), streaming_source; name = "hello.txt", size = filesize(hello_path), content_type = "text/plain; charset=utf-8")
        @test isopen(streaming_source)
        @test HT._finalize_servefile_source!(streaming_resp, streaming_source) === streaming_resp
        @test isopen(streaming_source)
        HT.body_close!(streaming_resp.body)
        @test !isopen(streaming_source)

        not_modified_headers = HT.Headers()
        HT.setheader(not_modified_headers, "If-None-Match", "*")
        not_modified = HT.servefile(HT.Request("GET", "/hello.txt"; headers = not_modified_headers), hello_path; etag = :weak_stat)
        @test not_modified.status == 304

        server = HT.serve!(HT.fileserver(dir; etag = :weak_stat, cache_control = "public, max-age=60"), "127.0.0.1", 0; listenany = true)
        address = HT.server_addr(server)
        try
            range_headers = HT.Headers()
            HT.setheader(range_headers, "Range", "bytes=6-10")
            partial = HT.request("GET", "http://$(address)/hello.txt"; headers = range_headers)
            @test partial.status == 206
            @test HT.header(partial.headers, "Content-Range") == "bytes 6-10/11"
            @test String(partial.body) == "world"
            @test !isempty(HT.header(partial.headers, "ETag", ""))

            dir_redirect = HT.request("GET", "http://$(address)/docs"; redirect = false, status_exception = false)
            @test dir_redirect.status == 301
            @test HT.header(dir_redirect.headers, "Location") == "/docs/"

            index_redirect = HT.request("GET", "http://$(address)/docs/index.html"; redirect = false, status_exception = false)
            @test index_redirect.status == 301
            @test HT.header(index_redirect.headers, "Location") == "/docs/"

            file_redirect = HT.request("GET", "http://$(address)/hello.txt/"; redirect = false, status_exception = false)
            @test file_redirect.status == 301
            @test HT.header(file_redirect.headers, "Location") == "/hello.txt"

            index_resp = HT.get("http://$(address)/docs/"; status_exception = false)
            @test index_resp.status == 200
            @test String(index_resp.body) == "<p>docs</p>"

            post_resp = HT.request("POST", "http://$(address)/hello.txt"; status_exception = false)
            @test post_resp.status == 405
            @test HT.header(post_resp.headers, "Allow") == "GET, HEAD"

            traversal = _raw_http_request(
                HT.port(server),
                "GET /%2e%2e/secret HTTP/1.1\r\nHost: $(address)\r\n\r\n"
            )
            @test occursin("HTTP/1.1 400 Bad Request", traversal)
        finally
            _run_test_operation(() -> HT.forceclose(server))
            _run_test_operation(() -> wait(server))
        end
    end
end

@testset "HTTP fileserver reads request paths as the router does" begin
    # A path is split on '/' before decoding, so an encoded slash is part of a
    # segment, not a separator.
    @test_throws ArgumentError HT._decoded_request_path_segments("/docs%2Findex.html")
    @test HT._decoded_request_path_segments("/my%20docs/a+b%2B.txt") == ["my docs", "a+b+.txt"]
    mktempdir() do dir
        mkpath(joinpath(dir, "admin"))
        write(joinpath(dir, "admin", "secret.txt"), "secret")
        router = HT.Router()
        HT.register!(router, "GET", "/admin/**", _ -> HT.Response(403))
        HT.register!(router, "GET", "/**", HT.fileserver(dir))
        @test router(HT.Request("GET", "/admin/secret.txt")).status == 403
        # Each other spelling of the guarded path takes the guarded route, or
        # the fileserver refuses it.
        for target in ("/%61dmin/secret.txt", "/%61dmin%2Fsecret.txt", "//admin/secret.txt",
                       "/./admin/secret.txt", "/x/../admin/secret.txt", "/admin%2fsecret.txt",
                       "/admin./secret.txt", "/admin%20/secret.txt", "/admin/secret.txt.")
            resp = router(HT.Request("GET", target))
            @test resp.status in (400, 403)
            HT.body_close!(resp.body)
        end
    end
end

@testset "HTTP fileserver Windows backslash path traversal" begin
    # Regression for the Windows path-traversal vector: each segment is
    # URL-decoded after splitting the request path on '/', so an encoded backslash (%5c),
    # a drive specifier ("C:\\..."), or a UNC prefix ("\\\\host\\share")
    # survives as a single segment that is not equal to '.' or '..'. On Windows
    # joinpath would then honor those separators / absolute forms and escape the
    # document root. The hardening below is platform-independent so it is
    # exercisable on POSIX hosts too. We test the internal segment validator and
    # the join+containment check directly for determinism.

    # The decoded forms an attacker would produce after %5c / drive / UNC
    # decoding must all be rejected at validation time.
    for bad in (
        "..\\..\\Windows\\win.ini",   # encoded backslash traversal
        "..\\secret",
        "C:\\Windows\\win.ini",       # absolute drive path
        "C:",                          # bare drive specifier
        "\\\\attacker.example\\share", # UNC path (outbound SMB/NTLM)
        "\\absolute",                  # leading backslash
        "foo\\bar",                    # embedded backslash separator
        "name:stream",                 # colon (drive / alternate data stream)
    )
        @test HT._is_unsafe_request_path_segment(bad)
    end

    # Ordinary single segments must still be accepted.
    for ok in ("hello.txt", "docs", "app.js", "a.b.c", "win.ini")
        @test !HT._is_unsafe_request_path_segment(ok)
    end

    # Full decode path: these request paths must raise (mapped to 400 by the
    # caller) rather than yielding a path that escapes the root.
    @test_throws ArgumentError HT._decoded_request_path_segments("/..%5c..%5cWindows%5cwin.ini")
    @test_throws ArgumentError HT._decoded_request_path_segments("/C:%5cWindows%5cwin.ini")
    @test_throws ArgumentError HT._decoded_request_path_segments("/%5c%5cattacker.example%5cshare%5cx")
    @test_throws ArgumentError HT._decoded_request_path_segments("/%2e%2e/secret")

    # A benign path still decodes to its segments.
    @test HT._decoded_request_path_segments("/docs/index.html") == ["docs", "index.html"]

    # The join+containment backstop keeps resolved paths within the root.
    mktempdir() do dir
        root = abspath(dir)
        @test HT._join_request_path(root, ["docs", "index.html"]) ==
              normpath(joinpath(root, "docs", "index.html"))
        @test HT._join_request_path(root, String[]) == normpath(root)
    end

    # End-to-end: the fileserver handler must return 400 for the traversal
    # request rather than reading an out-of-root file.
    mktempdir() do dir
        write(joinpath(dir, "index.html"), "<p>root</p>")
        handler = HT.fileserver(dir)
        for target in (
            "/..%5c..%5c..%5c..%5cWindows%5cwin.ini",
            "/C:%5cWindows%5cwin.ini",
            "/%5c%5cattacker.example%5cshare%5cx",
        )
            resp = handler(HT.Request("GET", target))
            @test resp.status == 400
        end
        # Sanity: a normal request is still served (the root resolves to the
        # index file).
        ok = handler(HT.Request("GET", "/"))
        @test ok.status == 200
        @test String(_read_all_server_bytes(ok.body)) == "<p>root</p>"
        HT.body_close!(ok.body)
    end
end

@testset "HTTP fileserver canonical redirects cannot become network-path references" begin
    # A request target like "//evil.example/index.html" passes request-target
    # validation (leading '/', no CTL, no ".." segments), but echoing it verbatim
    # into a canonical 301 Location yields "//evil.example/", a scheme-relative
    # network-path reference (RFC 3986 4.2) that browsers resolve to a foreign
    # authority -- an open redirect. Redirect Location values must stay rooted at
    # a single '/' so they always refer to this server's own origin.

    # Unit-level: the sanitizer collapses leading separators down to one '/'.
    @test HT._sanitize_redirect_location("//evil.example/") == "/evil.example/"
    @test HT._sanitize_redirect_location("///evil.example/") == "/evil.example/"
    @test HT._sanitize_redirect_location("/\\evil.example/") == "/evil.example/"
    @test HT._sanitize_redirect_location("\\evil.example/") == "/evil.example/"
    @test HT._sanitize_redirect_location("\\\\evil.example/") == "/evil.example/"
    @test HT._sanitize_redirect_location("//") == "/"
    @test HT._sanitize_redirect_location("///") == "/"
    @test HT._sanitize_redirect_location("\\") == "/"
    @test HT._sanitize_redirect_location("\\\\") == "/"
    # Legitimate single-rooted paths are left untouched.
    @test HT._sanitize_redirect_location("/docs/") == "/docs/"
    @test HT._sanitize_redirect_location("/hello.txt") == "/hello.txt"
    @test HT._sanitize_redirect_location("/") == "/"

    # Index-file strip branch: handled before any filesystem access, so a
    # nonexistent path still exercises the redirect deterministically/offline.
    index_strip = HT.servefile(HT.Request("GET", "//evil.example/index.html"), "/nonexistent")
    @test index_strip.status == 301
    index_loc = HT.header(index_strip.headers, "Location")
    @test index_loc == "/evil.example/"
    @test !startswith(index_loc, "//")
    @test !startswith(index_loc, "/\\")

    # Directory trailing-slash-add and file trailing-slash-strip branches.
    mktempdir() do dir
        sub = joinpath(dir, "evil.example")
        mkpath(sub)
        write(joinpath(sub, "index.html"), "<p>x</p>")

        srv = HT.fileserver(dir)

        dir_redirect = srv(HT.Request("GET", "//evil.example"))
        @test dir_redirect.status == 301
        dir_loc = HT.header(dir_redirect.headers, "Location")
        @test dir_loc == "/evil.example/"
        @test !startswith(dir_loc, "//")

        file_path = joinpath(dir, "evil.example.txt")
        write(file_path, "data")
        strip_redirect = srv(HT.Request("GET", "//evil.example.txt/"))
        @test strip_redirect.status == 301
        strip_loc = HT.header(strip_redirect.headers, "Location")
        @test strip_loc == "/evil.example.txt"
        @test !startswith(strip_loc, "//")
    end
end

@testset "HTTP fileserver SPA fallback over HTTP/1.1" begin
    mktempdir() do dir
        write(joinpath(dir, "index.html"), "<p>shell</p>")
        assets_dir = joinpath(dir, "assets")
        mkpath(assets_dir)
        write(joinpath(assets_dir, "app.js"), "console.log('ok');")

        @test_throws ArgumentError HT.fileserver(dir; spa_fallback = "../index.html")

        server = HT.serve!(HT.fileserver(dir; spa_fallback = "index.html"), "127.0.0.1", 0; listenany = true)
        address = HT.server_addr(server)
        try
            route_resp = HT.get("http://$(address)/gallery"; status_exception = false)
            @test route_resp.status == 200
            @test String(route_resp.body) == "<p>shell</p>"

            nested_resp = HT.get("http://$(address)/gallery/featured"; status_exception = false)
            @test nested_resp.status == 200
            @test String(nested_resp.body) == "<p>shell</p>"

            asset_resp = HT.get("http://$(address)/assets/app.js"; status_exception = false)
            @test asset_resp.status == 200
            @test String(asset_resp.body) == "console.log('ok');"

            missing_asset = HT.get("http://$(address)/assets/missing.js"; status_exception = false)
            @test missing_asset.status == 404

            dotted_route = HT.get("http://$(address)/gallery.v2"; status_exception = false)
            @test dotted_route.status == 404
        finally
            _run_test_operation(() -> HT.forceclose(server))
            _run_test_operation(() -> wait(server))
        end
    end
end

@testset "HTTP server request handler timeout middleware on HTTP/1.1" begin
    slow_started = Channel{HT.RequestContext}(1)
    release_slow = Channel{Nothing}(1)
    slow_handler = HT.Handlers.handlertimeout(1.0e-9)(request -> begin
        put!(slow_started, HT.get_request_context(request))
        take!(release_slow)
        return HT.Response(200, HT.BytesBody(UInt8[0x6c, 0x61, 0x74, 0x65]); content_length = 4)
    end)
    fast_handler = HT.Handlers.handlertimeout(60.0)(request -> begin
        _ = request
        return HT.Response(200, HT.BytesBody(UInt8[0x6f, 0x6b]); content_length = 2)
    end)
    handler = request -> request.target == "/fast" ? fast_handler(request) : slow_handler(request)
    server = HT.serve!(handler, "127.0.0.1", 0; listenany = true)
    address = HT.server_addr(server)
    try
        slow = HT.get("http://$(address)/slow"; status_exception = false)
        @test slow.status == 503
        @test String(slow.body) == "handler timed out"
        slow_context = take!(slow_started)
        @test HT.canceled(slow_context)
        put!(release_slow, nothing)

        fast = HT.get("http://$(address)/fast")
        @test fast.status == 200
        @test String(fast.body) == "ok"
    finally
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP server wire-level parse and continue behavior" begin
    small_header_server = HT.Server(
        address = "127.0.0.1:0",
        stream = true,
        max_header_bytes = 512,
        handler = stream -> begin
            _ = HT.startread(stream)
            HT.setstatus(stream, 200)
            HT.startwrite(stream)
            return nothing
        end,
    )
    HT.listen!(small_header_server)
    server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
        _ = HT.startread(stream)
        body = read(stream)
        HT.setstatus(stream, 200)
        HT.startwrite(stream)
        isempty(body) || write(stream, body)
        return nothing
    end
    address = HT.server_addr(server)
    small_header_address = HT.server_addr(small_header_server)
    try
        port_num = HT.port(server)
        large_header_resp, _ = _raw_http_request_until_close(HT.port(small_header_server), "GET / HTTP/1.1\r\nHost: $(small_header_address)\r\n$(repeat("Foo: Bar\r\n", 200))\r\n")
        @test occursin("HTTP/1.1 431 Request Header Fields Too Large", large_header_resp)

        invalid_resp, _ = _raw_http_request_until_close(port_num, "GET / HTP/1.1\r\n\r\n")
        @test occursin("HTTP/1.1 400 Bad Request", invalid_resp)

        no_target_resp, _ = _raw_http_request_until_close(port_num, "SOMEMETHOD HTTP/1.1\r\nContent-Length: 0\r\n\r\n")
        @test occursin("HTTP/1.1 400 Bad Request", no_target_resp)

        missing_host_resp, _ = _raw_http_request_until_close(port_num, "GET / HTTP/1.1\r\n\r\n")
        @test occursin("HTTP/1.1 400 Bad Request", missing_host_resp)

        whitespace_host_resp, _ = _raw_http_request_until_close(port_num, "GET / HTTP/1.1\r\nHost : $(address)\r\n\r\n")
        @test occursin("HTTP/1.1 400 Bad Request", whitespace_host_resp)

        duplicate_host_resp, _ = _raw_http_request_until_close(port_num, "GET / HTTP/1.1\r\nHost: $(address)\r\nHost: $(address)\r\n\r\n")
        @test occursin("HTTP/1.1 400 Bad Request", duplicate_host_resp)

        invalid_target_resp, _ = _raw_http_request_until_close(port_num, "GET foo HTTP/1.1\r\nHost: $(address)\r\n\r\n")
        @test occursin("HTTP/1.1 400 Bad Request", invalid_target_resp)

        for version in ("HTTP/0.9", "HTTP/2.0", "HTTP/3.0")
            version_resp, _ = _raw_http_request_until_close(port_num, "GET / $(version)\r\nHost: $(address)\r\nConnection: close\r\n\r\n")
            @test startswith(version_resp, "HTTP/1.1 505 HTTP Version Not Supported\r\n")
        end
        # A later HTTP/1 minor version is answered as HTTP/1.1, as Go does.
        newer_resp, _ = _raw_http_request_until_close(port_num, "GET / HTTP/1.2\r\nHost: $(address)\r\nConnection: close\r\n\r\n")
        @test startswith(newer_resp, "HTTP/1.1 200 OK\r\n")
        older_resp, _ = _raw_http_request_until_close(port_num, "GET / HTTP/1.0\r\nHost: $(address)\r\n\r\n")
        @test startswith(older_resp, "HTTP/1.0 200 OK\r\n")

        sock = ND.connect("tcp", "127.0.0.1:$(port_num)")
        try
            write(sock, Vector{UInt8}(codeunits("POST / HTTP/1.1\r\nHost: $(address)\r\nContent-Length: 15\r\nExpect: 100-continue\r\n\r\n")))
            interim = String(_read_exact_server!(sock, sizeof("HTTP/1.1 100 Continue\r\n\r\n")))
            @test interim == "HTTP/1.1 100 Continue\r\n\r\n"
            write(sock, Vector{UInt8}(codeunits("Body of Request")))
            NC.closewrite(sock)
            final = String(read(sock))
            @test occursin("HTTP/1.1 200 OK\r\n", final)
            @test occursin("Transfer-Encoding: chunked\r\n", final)
            @test occursin("Body of Request", final)
        finally
            NC.close(sock)
        end
    finally
        _run_test_operation(() -> HT.forceclose(small_header_server))
        _run_test_operation(() -> wait(small_header_server))
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP server sends no 100 Continue after the response head" for fixed in (false, true)
    # The handler sends its head before reading an Expect: 100-continue body;
    # an interim response after that would land inside the response body.
    server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
        _ = HT.startread(stream)
        fixed && HT.setheader(stream, "Content-Length", "5003")
        HT.startwrite(stream)
        # a fixed-length head is sent once the body passes the coalescing limit
        fixed && write(stream, fill(UInt8('x'), 5000))
        write(stream, read(stream))
        return nothing
    end
    sock = ND.connect("tcp", "127.0.0.1:$(HT.port(server))")
    try
        write(sock, Vector{UInt8}(codeunits("POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 3\r\nExpect: 100-continue\r\n\r\n")))
        @test startswith(_read_until_server_marker(sock, "\r\n\r\n"), "HTTP/1.1 200 OK\r\n")
        write(sock, Vector{UInt8}(codeunits("abc")))
        @test String(read(sock)) == (fixed ? "x"^5000 * "abc" : "3\r\nabc\r\n0\r\n\r\n")
    finally
        NC.close(sock)
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP server sends 100 Continue when a held fixed-length handler reads the body" begin
    # startwrite holds a small fixed-length head, so reading the body can still
    # acknowledge Expect: 100-continue; clients that wait for it would hang if
    # the final head went out first.
    server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
        _ = HT.startread(stream)
        HT.setheader(stream, "Content-Length", "3")
        HT.startwrite(stream)
        write(stream, read(stream))
        return nothing
    end
    sock = ND.connect("tcp", "127.0.0.1:$(HT.port(server))")
    try
        write(sock, Vector{UInt8}(codeunits("POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 3\r\nExpect: 100-continue\r\nConnection: close\r\n\r\n")))
        @test String(_read_exact_server!(sock, sizeof("HTTP/1.1 100 Continue\r\n\r\n"))) == "HTTP/1.1 100 Continue\r\n\r\n"
        write(sock, Vector{UInt8}(codeunits("abc")))
        final = String(read(sock))
        @test startswith(final, "HTTP/1.1 200 OK\r\n")
        @test endswith(final, "\r\n\r\nabc")
    finally
        NC.close(sock)
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP server rejects unsupported Expect headers" begin
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            _ = request
            return HT.Response(200, HT.BytesBody(UInt8[0x6f, 0x6b]); content_length = 2)
    end
    address = HT.server_addr(server)
    try
        raw, closed = _raw_http_request_until_close(HT.port(server), "POST / HTTP/1.1\r\nHost: $(address)\r\nContent-Length: 0\r\nExpect: fancy-feature\r\nConnection: close\r\n\r\n")
        @test occursin("HTTP/1.1 417", raw)
        @test closed
        # Header bytes that are not UTF-8 get the same answer, not a dropped connection.
        for value in ("\xff-continue", "\xe0\x8f\x88")
            raw, closed = _raw_http_request_until_close(HT.port(server), "POST / HTTP/1.1\r\nHost: $(address)\r\nContent-Length: 0\r\nExpect: $(value)\r\nConnection: close\r\n\r\n")
            @test occursin("HTTP/1.1 417", raw)
            @test closed
        end
    finally
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP server stream handlers suppress bodies for HEAD, 204, and 304" begin
    server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
            request = HT.startread(stream)
            if request.target == "/nocontent"
                HT.setstatus(stream, 204)
            elseif request.target == "/notmodified"
                HT.setstatus(stream, 304)
            else
                HT.setstatus(stream, 200)
            end
            HT.startwrite(stream)
            write(stream, "oops")
            return nothing
        end
    address = HT.server_addr(server)
    try
        head_raw = _raw_http_request(HT.port(server), "HEAD /head HTTP/1.1\r\nHost: $(address)\r\nConnection: close\r\n\r\n")
        @test occursin("HTTP/1.1 200 OK", head_raw)
        @test !occursin("oops", head_raw)
        @test !occursin("transfer-encoding: chunked", lowercase(head_raw))

        no_content_raw = _raw_http_request(HT.port(server), "GET /nocontent HTTP/1.1\r\nHost: $(address)\r\nConnection: close\r\n\r\n")
        @test occursin("HTTP/1.1 204 No Content", no_content_raw)
        @test !occursin("oops", no_content_raw)
        @test !occursin("transfer-encoding: chunked", lowercase(no_content_raw))

        not_modified_raw = _raw_http_request(HT.port(server), "GET /notmodified HTTP/1.1\r\nHost: $(address)\r\nConnection: close\r\n\r\n")
        @test occursin("HTTP/1.1 304 Not Modified", not_modified_raw)
        @test !occursin("oops", not_modified_raw)
        @test !occursin("transfer-encoding: chunked", lowercase(not_modified_raw))
    finally
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP server stream handlers keep an explicit Content-Length for HEAD and 304" begin
    server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
            request = HT.startread(stream)
            HT.setheader(stream, "Content-Length" => "12345")
            if request.target == "/nocontent"
                HT.setstatus(stream, 204)
            elseif request.target == "/notmodified"
                HT.setstatus(stream, 304)
            else
                HT.setstatus(stream, 200)
            end
            HT.startwrite(stream)
            return nothing
        end
    address = HT.server_addr(server)
    try
        head_raw = _raw_http_request(HT.port(server), "HEAD /head HTTP/1.1\r\nHost: $(address)\r\nConnection: close\r\n\r\n")
        @test occursin("HTTP/1.1 200 OK", head_raw)
        @test occursin("Content-Length: 12345\r\n", head_raw)
        head_parts = split(head_raw, "\r\n\r\n"; limit = 2)
        @test length(head_parts) == 2
        @test head_parts[2] == ""

        not_modified_raw = _raw_http_request(HT.port(server), "GET /notmodified HTTP/1.1\r\nHost: $(address)\r\nConnection: close\r\n\r\n")
        @test occursin("HTTP/1.1 304 Not Modified", not_modified_raw)
        @test occursin("Content-Length: 12345\r\n", not_modified_raw)
        not_modified_parts = split(not_modified_raw, "\r\n\r\n"; limit = 2)
        @test length(not_modified_parts) == 2
        @test not_modified_parts[2] == ""

        no_content_raw = _raw_http_request(HT.port(server), "GET /nocontent HTTP/1.1\r\nHost: $(address)\r\nConnection: close\r\n\r\n")
        @test occursin("HTTP/1.1 204 No Content", no_content_raw)
        @test !occursin("content-length", lowercase(no_content_raw))
    finally
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP streamhandler refuses a request body over max_body_bytes" begin
    called = Channel{Int}(4)
    handler = HT.streamhandler(; max_body_bytes = 4) do request
        put!(called, length(request.body))
        return HT.Response(200, "ok")
    end
    server = HT.listen!(handler, "127.0.0.1", 0; listenany = true)
    try
        fixed = _raw_http_request(HT.port(server), "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\nhello")
        @test startswith(fixed, "HTTP/1.1 413 Content Too Large\r\n")
        chunked = _raw_http_request(HT.port(server), "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nhey\r\n2\r\n!!\r\n0\r\n\r\n")
        @test startswith(chunked, "HTTP/1.1 413 Content Too Large\r\n")
        within = _raw_http_request(HT.port(server), "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 4\r\n\r\nhell")
        @test startswith(within, "HTTP/1.1 200 OK\r\n")
        @test take!(called) == 4
        @test !isready(called)
    finally
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
    @test_throws ArgumentError HT.streamhandler(identity; max_body_bytes = -1)
end

@testset "HTTP streamhandler closes an unsent streaming body for HEAD, 204, and 304" begin
    # An SSE body without a producer never reaches EOF, so reading it to discard
    # it would hold the handler (and graceful close) forever. The body must be
    # closed before the response head goes out.
    sent = Channel{HT.SSEStream}(3)
    bodies = HT.SSEStream[]
    server = HT.listen!(HT.streamhandler() do request
            status = request.target == "/nocontent" ? 204 : request.target == "/notmodified" ? 304 : 200
            response = HT.sse_stream(status)
            put!(sent, response.body)
            return response
        end, "127.0.0.1", 0; listenany = true)
    try
        for (method, target, status) in (("HEAD", "/", 200), ("GET", "/nocontent", 204), ("GET", "/notmodified", 304))
            response = HT.request(method, "http://$(HT.server_addr(server))$(target)";
                headers = ["Connection" => "close"], retry = false, status_exception = false)
            @test response.status == status
            body = take!(sent)
            push!(bodies, body)
            @test HT.body_closed(body)
        end
    finally
        foreach(close, bodies)
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP server closes a connection that sends no request without a response" begin
    for allow_h2c in (true, false)
        server = HT.serve!(req -> HT.Response(200, "ok"), "127.0.0.1", 0; listenany = true, allow_h2c = allow_h2c)
        try
            @test _raw_http_request(HT.port(server), "") == ""
            @test startswith(_raw_http_request(HT.port(server), "G"), "HTTP/1.1 400")
        finally
            _run_test_operation(() -> HT.forceclose(server))
            _run_test_operation(() -> wait(server))
        end
        # A peer that stays silent still gets 408 once the header deadline passes.
        server = HT.serve!(req -> HT.Response(200, "ok"), "127.0.0.1", 0;
            listenany = true, allow_h2c = allow_h2c, read_header_timeout_ns = 1)
        try
            @test startswith(_raw_http_request(HT.port(server), ""; close_write = false), "HTTP/1.1 408")
        finally
            _run_test_operation(() -> HT.forceclose(server))
            _run_test_operation(() -> wait(server))
        end
    end
end

@testset "HTTP server timeout and handler error responses" begin
    timeout_server = HT.Server(
        address = "127.0.0.1:0",
        stream = true,
        read_header_timeout_ns = 1,
        handler = stream -> begin
            _ = stream
            return nothing
        end,
    )
    HT.listen!(timeout_server)
    timeout_address = HT.server_addr(timeout_server)
    try
        sock = ND.connect("tcp", "127.0.0.1:$(HT.port(timeout_server))")
        try
            timed_out = String(read(sock))
            @test occursin("HTTP/1.1 408 Request Timeout", timed_out)
        finally
            NC.close(sock)
        end
    finally
        _run_test_operation(() -> HT.forceclose(timeout_server))
        _run_test_operation(() -> wait(timeout_server))
    end

    error_server = HT.serve!("127.0.0.1", 0; listenany = true) do request
        _ = request
        error("boom")
    end
    error_address = HT.server_addr(error_server)
    try
        response = HT.get("http://$(error_address)/"; retry = false, status_exception = false)
        @test response.status == 500
    finally
        _run_test_operation(() -> HT.forceclose(error_server))
        _run_test_operation(() -> wait(error_server))
    end

    # Handler returning a non-Response should yield a clean 500, not a connection error.
    bad_return_server = HT.serve!("127.0.0.1", 0; listenany = true) do request
        _ = request
        return "this is not a Response"
    end
    bad_return_address = HT.server_addr(bad_return_server)
    try
        response = HT.get("http://$(bad_return_address)/"; retry = false, status_exception = false)
        @test response.status == 500
    finally
        _run_test_operation(() -> HT.forceclose(bad_return_server))
        _run_test_operation(() -> wait(bad_return_server))
    end
end

@testset "HTTP server answers handler errors with 500 and logs them" begin
    # Only a failure reading the request keeps a 4xx status. A handler that
    # throws a request-style error, or sets an invalid Content-Length, has a
    # bug: the client gets 500 and the server logs it. Peer failures are not
    # logged.
    logger = Test.TestLogger()
    function request_handler(request)
        request.target == "/timeout" && throw(IOP.DeadlineExceededError())
        throw(HT.ProtocolError("handler bug"))
    end
    function stream_handler(stream)
        request = HT.startread(stream)
        if request.target == "/framing"
            HT.setheader(stream, "Content-Length" => "abc")
            write(stream, "x")
        elseif request.target == "/read"
            read(stream)
        elseif request.target == "/ws"
            HT.WebSockets.upgrade(HT.WebSockets.receive, stream)
        else
            throw(HT.ParseError("handler bug"))
        end
    end
    # Server tasks log to the logger that is current when the server starts.
    request_server, stream_server = Logging.with_logger(logger) do
        return (
            HT.serve!(request_handler, "127.0.0.1", 0; listenany = true),
            HT.listen!(stream_handler, "127.0.0.1", 0; listenany = true),
        )
    end
    try
        # The query stays out of the record: it can carry credentials.
        for (server, target) in ((request_server, "/protocol?token=SECRET"), (request_server, "/timeout"), (stream_server, "/parse"), (stream_server, "/framing"))
            raw = _raw_http_request(HT.port(server), "GET $(target) HTTP/1.1\r\nHost: x\r\n\r\n")
            @test startswith(raw, "HTTP/1.1 500 Internal Server Error\r\n")
        end
        raw = _raw_http_request(HT.port(stream_server), "POST /read HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n")
        @test startswith(raw, "HTTP/1.1 400 Bad Request\r\n")
        # A WebSocket client that drops the connection is not a handler error.
        sock = ND.connect("tcp", "127.0.0.1:$(HT.port(stream_server))")
        write(sock, Vector{UInt8}(codeunits("GET /ws HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" *
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n")))
        @test startswith(_read_until_server_marker(sock, "\r\n\r\n"), "HTTP/1.1 101 ")
        NC.close(sock)
    finally
        # Graceful close returns once every connection, and its logging, is done.
        close(request_server)
        close(stream_server)
    end
    records = filter(record -> record.message == "server handler error", logger.logs)
    @test map(record -> record.kwargs[:target], records) == ["/protocol", "/timeout", "/parse", "/framing"]
    @test all(record -> record.level == Logging.Error, records)
    @test records[1].kwargs[:exception][1] isa HT.ProtocolError
    @test records[1].kwargs[:method] == "GET"
    @test records[1].kwargs[:peer] isa Reseau.TCP.SocketAddr
end

@testset "HTTP server answers a response it cannot send with 500 and logs it" begin
    # The head is built before anything is written, so an invalid response gets
    # 500; a body that fails after the head is out is left unfinished. Both are
    # logged as handler errors.
    logger = Test.TestLogger()
    invalid = [
        "/te" => () -> HT.Response(200; headers = ["Transfer-Encoding" => "gzip"], body = "x"),
        "/value" => () -> HT.Response(200; headers = ["X-A" => "a\0b"], body = "x"),
        "/status" => () -> HT.Response(1000; body = "x"),
    ]
    server = Logging.with_logger(logger) do
        HT.serve!("127.0.0.1", 0; listenany = true) do request
            request.target == "/body" && return HT.Response(200, HT.CallbackBody(dst -> error("body failed"), () -> nothing))
            return Dict(invalid)[request.target]()
        end
    end
    try
        for (target, _) in invalid
            raw = _raw_http_request(HT.port(server), "GET $(target) HTTP/1.1\r\nHost: x\r\n\r\n")
            @test startswith(raw, "HTTP/1.1 500 Internal Server Error\r\n")
        end
        raw = _raw_http_request(HT.port(server), "GET /body HTTP/1.1\r\nHost: x\r\n\r\n")
        @test raw == "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"
    finally
        close(server)
    end
    records = filter(record -> record.message == "server handler error", logger.logs)
    @test map(record -> record.kwargs[:target], records) == ["/te", "/value", "/status", "/body"]
end

@testset "HTTP server idle timeout closes keep-alive connections" begin
    server = HT.Server(
        address = "127.0.0.1:0",
        stream = true,
        idle_timeout_ns = 1,
        handler = stream -> begin
            _ = HT.startread(stream)
            HT.setstatus(stream, 200)
            HT.startwrite(stream)
            write(stream, "ok")
            return nothing
        end,
    )
    HT.listen!(server)
    address = HT.server_addr(server)
    sock = ND.connect("tcp", "127.0.0.1:$(HT.port(server))")
    try
        request = HT.Request("GET", "/one"; host = address, body = HT.EmptyBody(), content_length = 0)
        HT.write_request!(sock, request)
        reader = HT._ConnReader(sock)
        response = HT._read_response(reader, request)
        @test response.status == 200
        @test String(_read_all_server_bytes(response.body)) == "ok"
        # Keep the response reader: it may already hold bytes past the body.
        @test readbytes!(reader, Vector{UInt8}(undef, 256)) == 0
    finally
        HT.@try_ignore begin
            NC.close(sock)
        end
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP server read deadlines follow the current phase" begin
    listener = NC.listen(NC.loopback_addr(0))
    accepted = @async NC.accept(listener)
    client = NC.connect(NC.loopback_addr(Int(NC.addr(listener).port)))
    conn = fetch(accepted)
    far_future = typemax(Int64) ÷ 4
    try
        for (options, apply) in (
            ((; idle_timeout_ns = 1), HT._set_read_deadline_for_header!),
            ((; read_header_timeout_ns = 1), HT._set_read_deadline_for_body!),
        )
            server = HT.Server(; handler = identity, options...)
            NC.set_read_deadline!(conn, Int64(1))
            NC.set_write_deadline!(conn, far_future)
            apply(server, conn)
            @test (@atomic :acquire conn.fd.pfd.pd.rd_ns) == 0
            @test (@atomic :acquire conn.fd.pfd.pd.wd_ns) == far_future
        end
        for apply in (HT._set_read_deadline_for_header!, HT._set_read_deadline_for_body!, HT._set_idle_deadline!)
            # A configured read timeout is the fallback for headers and idle.
            server = HT.Server(handler = identity, read_timeout_ns = far_future)
            NC.set_read_deadline!(conn, Int64(1))
            apply(server, conn)
            @test (@atomic :acquire conn.fd.pfd.pd.rd_ns) >= far_future
            # The default configuration leaves manually managed deadlines alone.
            NC.set_read_deadline!(conn, far_future)
            apply(HT.Server(handler = identity), conn)
            @test (@atomic :acquire conn.fd.pfd.pd.rd_ns) == far_future
        end
    finally
        close(conn)
        close(client)
        close(listener)
    end
end

@testset "HTTP server keeps the h2c probe's deadline for the first request head" begin
    server = HT.serve!(_ -> HT.Response(200, "ok"), "127.0.0.1", 0;
        listenany = true, read_header_timeout_ns = typemax(Int64) ÷ 4)
    sock = NC.connect(NC.loopback_addr(HT.port(server)))
    try
        conns = HT._server_conns(server)
        while isempty(conns)
            yield()
            conns = HT._server_conns(server)
        end
        pd = only(conns).conn.fd.pfd.pd
        waiter = IOP._poll_registration(pd).read_waiter
        # Nothing has been sent, so this is the h2c probe waiting for a byte.
        while !((@atomic :acquire waiter.state) isa Task)
            yield()
        end
        @test (@atomic :acquire pd.rd_ns) != 0
        # A header deadline armed after the probe's would already be expired.
        server.read_header_timeout_ns = 1
        write(sock, "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
        response = HT._read_response(HT._ConnReader(sock))
        @test response.status == 200
    finally
        close(sock)
        HT.forceclose(server)
        wait(server)
    end
end

@testset "HTTP server separates body, idle, and next-header reads" begin
    for tls in (false, true), ending in (:partial_header, :idle_timeout, :idle_eof)
        far_future = typemax(Int64) ÷ 4
        listener = if tls
            Reseau.TLS.listen("tcp", "127.0.0.1:0", Reseau.TLS.Config(
                verify_peer = false,
                cert_file = joinpath(@__DIR__, "resources", "localhost-only.crt"),
                key_file = joinpath(@__DIR__, "resources", "localhost-only.key"),
            ))
        else
            NC.listen("tcp", "127.0.0.1:0")
        end
        captured = Channel{HT._ServerConn}(1)
        server = HT.listen!(listener; read_header_timeout_ns = far_future, idle_timeout_ns = far_future) do stream
            put!(captured, stream.tracked)
            payload = read(stream)
            # Make the next header budget already expired when it is armed.
            # This must not affect the idle wait before the next request starts.
            stream.server.read_header_timeout_ns = 1
            HT.setheader(stream, "Content-Length", string(length(payload)))
            write(stream, payload)
        end
        sock = tls ? Reseau.TLS.connect(NC.loopback_addr(HT.port(server)), Reseau.TLS.Config(verify_peer = false)) :
                     NC.connect(NC.loopback_addr(HT.port(server)))
        try
            write(sock, "POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 2\r\n\r\n")
            tracked = take!(captured)
            tcp = tls ? tracked.conn.tcp : tracked.conn
            pd = tcp.fd.pfd.pd
            waiter = IOP._poll_registration(pd).read_waiter
            @test (@atomic :acquire pd.rd_ns) == 0
            write(sock, "ok")
            reader = HT._ConnReader(sock)
            response = HT._read_response(reader)
            @test response.status == 200
            @test String(_read_all_server_bytes(response.body)) == "ok"
            # Observe a parked real socket read, not elapsed time. A regressed
            # header deadline closes the connection instead of parking idle.
            while !((@atomic :acquire waiter.state) isa Task) &&
                  (@atomic :acquire tracked.state) != HT._ConnState.CLOSED
                yield()
            end
            @test (@atomic :acquire pd.rd_ns) >= far_future
            if (@atomic :acquire tracked.state) != HT._ConnState.CLOSED
                if ending == :partial_header
                    write(sock, "P")
                elseif ending == :idle_timeout
                    NC.set_read_deadline!(tcp, Int64(1))
                else
                    closewrite(sock)
                end
            end
            if ending == :partial_header
                response = HT._read_response(reader)
                @test response.status == 408
                @test response.close
                @test response.content_length == 0
            end
            @test readbytes!(reader, Vector{UInt8}(undef, 256)) == 0
        finally
            close(sock)
            HT.forceclose(server)
            wait(server)
        end
    end
end

@testset "HTTP server answers request body read timeouts with 408" begin
    for stream in (false, true), tls in (false, true)
        listener = if tls
            Reseau.TLS.listen("tcp", "127.0.0.1:0", Reseau.TLS.Config(
                verify_peer = false,
                cert_file = joinpath(@__DIR__, "resources", "localhost-only.crt"),
                key_file = joinpath(@__DIR__, "resources", "localhost-only.key"),
            ))
        else
            NC.listen("tcp", "127.0.0.1:0")
        end
        start = stream ? HT.listen! : HT.serve!
        # The handshake and head get a far deadline; the body deadline has passed.
        server = start(listener; read_header_timeout_ns = typemax(Int64) ÷ 4, read_timeout_ns = 1) do input
            stream || return HT.Response(200)
            read(input)
            return nothing
        end
        sock = tls ? Reseau.TLS.connect(NC.loopback_addr(HT.port(server)), Reseau.TLS.Config(verify_peer = false)) :
                     NC.connect(NC.loopback_addr(HT.port(server)))
        try
            # Only two of the ten declared body bytes are ever sent.
            write(sock, "POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 10\r\n\r\nab")
            response = HT._read_response(HT._ConnReader(sock))
            @test response.status == 408
            @test response.close
        finally
            close(sock)
            HT.forceclose(server)
            wait(server)
        end
    end
end

@testset "HTTP server preserves pipelined heads and bodies across timeout phases" begin
    for stream in (false, true), tls in (false, true)
        listener = if tls
            Reseau.TLS.listen("tcp", "127.0.0.1:0", Reseau.TLS.Config(
                verify_peer = false,
                cert_file = joinpath(@__DIR__, "resources", "localhost-only.crt"),
                key_file = joinpath(@__DIR__, "resources", "localhost-only.key"),
            ))
        else
            NC.listen("tcp", "127.0.0.1:0")
        end
        start = stream ? HT.listen! : HT.serve!
        server = start(listener; idle_timeout_ns = typemax(Int64) ÷ 4) do input
            if stream
                payload = read(input)
                HT.setheader(input, "Content-Length", string(length(payload)))
                write(input, payload)
            else
                HT.Response(200; body = input.body)
            end
        end
        sock = tls ? Reseau.TLS.connect(NC.loopback_addr(HT.port(server)), Reseau.TLS.Config(verify_peer = false)) :
                     NC.connect(NC.loopback_addr(HT.port(server)))
        try
            write(sock, "POST /one HTTP/1.1\r\nHost: localhost\r\nContent-Length: 2\r\n\r\nab" *
                        "POST /two HTTP/1.1\r\nHost: localhost\r\nContent-Length: 3\r\nConnection: close\r\n\r\ncde")
            reader = HT._ConnReader(sock)
            for expected in ("ab", "cde")
                response = HT._read_response(reader)
                @test response.status == 200
                @test String(_read_all_server_bytes(response.body)) == expected
            end
            @test readbytes!(reader, Vector{UInt8}(undef, 256)) == 0
        finally
            close(sock)
            HT.forceclose(server)
            wait(server)
        end
    end
end

@testset "HTTP server write timeout aborts stalled responses" begin
    timeout_seen = Channel{Bool}(1)
    server = HT.Server(
        address = "127.0.0.1:0",
        stream = true,
        write_timeout_ns = 1,
        handler = stream -> begin
            _ = HT.startread(stream)
            chunk = fill(UInt8('x'), 64 * 1024)
            try
                HT.setstatus(stream, 200)
                HT.startwrite(stream)
                while true
                    write(stream, chunk)
                end
            catch err
                put!(timeout_seen, err isa IOP.DeadlineExceededError)
            end
            return nothing
        end,
    )
    HT.listen!(server)
    address = HT.server_addr(server)
    sock = ND.connect("tcp", "127.0.0.1:$(HT.port(server))")
    try
        write(sock, Vector{UInt8}(codeunits("GET / HTTP/1.1\r\nHost: $(address)\r\n\r\n")))
        @test take!(timeout_seen)
        # The handler caught the failed write, so the response may be
        # truncated. The server must close the connection, not serve another
        # request on it.
        HT.@try_ignore write(sock, Vector{UInt8}(codeunits("GET / HTTP/1.1\r\nHost: $(address)\r\nConnection: close\r\n\r\n")))
        HT.@try_ignore read(sock)
        @test !isready(timeout_seen)
    finally
        HT.@try_ignore begin
            NC.close(sock)
        end
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP server ordinary handlers suppress bodies for HEAD" for start in (HT.serve!, (h, args...; kw...) -> HT.listen!(HT.streamhandler(h), args...; kw...))
    # `serve!` and `streamhandler` send the same head.
    server = start("127.0.0.1", 0; listenany = true) do request
            return HT.Response(
                200,
                HT.BytesBody(collect(codeunits("oops")));
                content_length = 4,
                request = request,
            )
        end
    address = HT.server_addr(server)
    try
        head_raw = _raw_http_request(HT.port(server), "HEAD /head HTTP/1.1\r\nHost: $(address)\r\nConnection: close\r\n\r\n")
        @test occursin("HTTP/1.1 200 OK", head_raw)
        @test occursin("Content-Length: 4\r\n", head_raw)
        @test !occursin("transfer-encoding: chunked", lowercase(head_raw))
        parts = split(head_raw, "\r\n\r\n"; limit = 2)
        @test length(parts) == 2
        @test parts[2] == ""
    finally
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP server HEAD responses send only the GET body's Content-Length" for start in (HT.serve!, (h, args...; kw...) -> HT.listen!(HT.streamhandler(h), args...; kw...))
    # A handler may skip building the body for HEAD, so an empty body says
    # nothing about the GET body's length (RFC 9110 §8.6, #1581).
    body = "hello world\n"
    server = start("127.0.0.1", 0; listenany = true) do request
        head = request.method == "HEAD"
        request.target == "/explicit" && return HT.Response(200, ["Content-Length" => "12"], head ? UInt8[] : Vector{UInt8}(body))
        request.target == "/full" && return HT.Response(200, body)
        return HT.Response(200, head ? "" : body)
    end
    function head_content_length(target)
        raw = _raw_http_request(HT.port(server), "HEAD $(target) HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
        @test startswith(raw, "HTTP/1.1 200 OK\r\n")
        @test endswith(raw, "\r\n\r\n")
        m = match(r"\r\ncontent-length: ([^\r]*)\r\n"i, raw)
        return m === nothing ? nothing : m[1]
    end
    try
        @test head_content_length("/explicit") == "12"
        @test head_content_length("/full") == "12"
        @test head_content_length("/empty") === nothing
    finally
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP server ordinary handlers end an HTTP/1.0 streaming body by closing" begin
    # HTTP/1.0 has no chunked framing: a body of unknown length is sent as is and
    # the connection closes after it, even when the client asked for keep-alive.
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
        _ = request
        sent = Ref(false)
        return HT.Response(200, HT.CallbackBody(dst -> sent[] ? 0 : (sent[] = true; copyto!(dst, 1, codeunits("hello"), 1, 5); 5), () -> nothing))
    end
    try
        keep_alive = "GET / HTTP/1.0\r\nConnection: keep-alive\r\n\r\n"
        raw = _raw_http_request(HT.port(server), keep_alive * keep_alive)
        @test !occursin("Transfer-Encoding", raw)
        @test endswith(raw, "\r\n\r\nhello")
        @test count("HTTP/1.1 200 OK", raw) == 1
    finally
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP server ordinary handlers suppress bodies for 204 and 304" begin
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            status = request.target == "/nocontent" ? 204 : 304
            return HT.Response(
                status,
                HT.BytesBody(collect(codeunits("oops")));
                content_length = 4,
                request = request,
            )
        end
    address = HT.server_addr(server)
    try
        for (target, status_line) in (
            "/nocontent" => "HTTP/1.1 204 No Content",
            "/notmodified" => "HTTP/1.1 304 Not Modified",
        )
            raw = _raw_http_request(HT.port(server), "GET $(target) HTTP/1.1\r\nHost: $(address)\r\nConnection: close\r\n\r\n")
            lower_raw = lowercase(raw)
            @test occursin(status_line, raw)
            @test !occursin("content-length", lower_raw)
            @test !occursin("transfer-encoding", lower_raw)
            @test !occursin("oops", raw)
            parts = split(raw, "\r\n\r\n"; limit = 2)
            @test length(parts) == 2
            @test parts[2] == ""
        end
    finally
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP server ordinary handlers keep an explicit Content-Length for 304" begin
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            return HT.Response(304; headers = ["Content-Length" => "12345"], request = request)
        end
    address = HT.server_addr(server)
    try
        raw = _raw_http_request(HT.port(server), "GET /notmodified HTTP/1.1\r\nHost: $(address)\r\nConnection: close\r\n\r\n")
        @test occursin("HTTP/1.1 304 Not Modified", raw)
        @test occursin("Content-Length: 12345\r\n", raw)
        @test !occursin("transfer-encoding", lowercase(raw))
        parts = split(raw, "\r\n\r\n"; limit = 2)
        @test length(parts) == 2
        @test parts[2] == ""
    finally
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP server ordinary handlers receive buffered request bodies" begin
    @test HT.Server(handler = _ -> HT.Response(200), max_body_bytes = 0).max_body_bytes == 0
    @test_throws ArgumentError HT.Server(handler = _ -> HT.Response(200), max_body_bytes = -1)

    too_large_err = try
        HT._read_all_server_request_body(HT.BytesBody(collect(codeunits("hello"))), 4)
        nothing
    catch err
        err
    end
    @test too_large_err isa HT.ProtocolError
    @test HT._server_error_status(too_large_err::HT.ProtocolError) == 413

    seen_buffered = Channel{Bool}(2)
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            put!(seen_buffered, request.body isa HT.BytesBody)
            return HT.Response(200, String(request.body))
        end
    address = HT.server_addr(server)
    client = HT.Client(transport = HT.Transport(max_idle_per_host = 1, max_idle_total = 1), cookiejar = nothing)
    try
        resp1 = HT.post(
            "http://$(address)/echo";
            headers = ["Connection" => "close"],
            body = "echo",
            client = client,
        )
        @test resp1.status == 200
        @test String(resp1.body) == "echo"
        @test take!(seen_buffered)

        resp2 = HT.post(
            "http://$(address)/again";
            headers = ["Connection" => "close"],
            body = "again",
            client = client,
        )
        @test resp2.status == 200
        @test String(resp2.body) == "again"
        @test take!(seen_buffered)
    finally
        close(client)
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP server buffers request bodies in memory that follows the bytes received" begin
    n = 1 << 20
    data = rand(UInt8, n)
    buffer_body(io, declared) = HT._buffer_server_request(
        HT.Request("POST", "/"; body = HT.FixedLengthBody(io, declared), content_length = declared), 64n)
    io = IOBuffer(data)
    @test buffer_body(io, 0).body isa HT.EmptyBody
    @test position(io) == 0
    small = data[1:16*1024]
    @test buffer_body(IOBuffer(small), length(small)).body.data == small
    # Allow room for the request and one 16 KiB body, but not a second copy.
    @test minimum(@allocated(buffer_body(IOBuffer(small), length(small))) for _ in 1:3) < 24 * 1024
    @test_throws HT.ParseError buffer_body(IOBuffer(small), length(small) + 1)
    body = HT.FixedLengthBody(IOBuffer(small), 64)
    @test_throws HT.ProtocolError HT._read_all_server_request_body(body, 63, Int64(64))
    # A partially consumed body returns only the remaining bytes.
    body = HT.FixedLengthBody(IOBuffer(small), 64)
    @test HT.body_read!(body, Vector{UInt8}(undef, 1)) == 1
    @test HT._read_all_server_request_body(body, 64, Int64(64)) == small[2:64]
    for len in (64 * 1024, 64 * 1024 + 1)
        io = IOBuffer(data)
        @test buffer_body(io, len).body.data == data[1:len]
        @test position(io) == len
    end
    @test buffer_body(IOBuffer(data), n).body.data == data
    # Doubling up to the declared length costs under twice the body.
    @test minimum(@allocated(buffer_body(IOBuffer(data), n)) for _ in 1:3) < 5n ÷ 2
    # A declared length alone does not reserve memory: this body ends after 10 bytes.
    truncated() = try
        buffer_body(IOBuffer(data[1:10]), 32n)
    catch err
        err
    end
    @test truncated() isa HT.ParseError
    @test minimum(@allocated(truncated()) for _ in 1:3) < 256 * 1024
end

@testset "HTTP server ordinary handlers reject oversized buffered request bodies" begin
    called = Channel{Bool}(2)
    server = HT.serve!("127.0.0.1", 0; listenany = true, max_body_bytes = 4) do request
            _ = request
            put!(called, true)
            return HT.Response(200, "handler ran")
        end
    address = HT.server_addr(server)
    try
        content_length_resp = HT.post(
            "http://$(address)/too-large";
            body = "hello",
            retry = false,
            status_exception = false,
        )
        @test content_length_resp.status == 413
        @test !isready(called)

        chunked_raw = _raw_http_request(
            HT.port(server),
            "POST /chunked HTTP/1.1\r\n" *
            "Host: $(address)\r\n" *
            "Transfer-Encoding: chunked\r\n" *
            "Connection: close\r\n\r\n" *
            "3\r\nhey\r\n2\r\n!!\r\n0\r\n\r\n"
        )
        @test occursin("HTTP/1.1 413 Content Too Large", chunked_raw)
        @test !isready(called)
    finally
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP server ordinary handlers answer Expect: 100-continue before reading the body" begin
    server = HT.serve!(request -> HT.Response(200, String(request.body)), "127.0.0.1", 0; listenany = true, max_body_bytes = 8)
    port_num = HT.port(server)
    expect_head(version, length) =
        "POST / $(version)\r\nHost: localhost\r\nContent-Length: $(length)\r\nExpect: 100-continue\r\nConnection: close\r\n\r\n"
    try
        raw, _ = _raw_http_request_until_close(port_num, expect_head("HTTP/1.1", 5) * "hello")
        @test startswith(raw, "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\n")
        @test endswith(raw, "\r\n\r\nhello")
        # A body over max_body_bytes is refused without asking for it.
        raw, _ = _raw_http_request_until_close(port_num, expect_head("HTTP/1.1", 50))
        @test startswith(raw, "HTTP/1.1 413 Content Too Large\r\n")
        # HTTP/1.0 clients do not know 1xx responses (RFC 9110 §10.1.1).
        raw, _ = _raw_http_request_until_close(port_num, expect_head("HTTP/1.0", 5) * "hello")
        @test startswith(raw, "HTTP/1.1 200 OK\r\n")
    finally
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP server stream handler request and response flow" begin
    server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
            _ = HT.startread(stream)
            body = String(read(stream))
            HT.setstatus(stream, 200)
            HT.setheader(stream, "Content-Type", "text/plain")
            HT.startwrite(stream)
            write(stream, isempty(body) ? "ping" : body)
            return nothing
        end
    address = HT.server_addr(server)
    try
        resp1 = HT.get("http://$(address)/")
        @test resp1.status == 200
        @test String(resp1.body) == "ping"

        resp2 = HT.post("http://$(address)/"; body = "echo")
        @test resp2.status == 200
        @test String(resp2.body) == "echo"
    finally
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP server stream handlers support IOBuffer writes" begin
    payload = "io-buffer-body"
    written = Channel{Int}(1)
    empty_written = Channel{UInt}(1)
    server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
            _ = HT.startread(stream)
            HT.setstatus(stream, 200)
            put!(empty_written, Base.unsafe_write(stream, Ptr{UInt8}(0), UInt(0)))
            buf = IOBuffer()
            write(buf, payload)
            seekstart(buf)
            put!(written, write(stream, buf))
            return nothing
        end
    address = HT.server_addr(server)
    try
        resp = HT.get("http://$(address)/")
        @test resp.status == 200
        @test String(resp.body) == payload
        @test take!(empty_written) == UInt(0)
        @test take!(written) == ncodeunits(payload)
    finally
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP stream writes accept codeunits without Base ambiguity (#1302)" begin
    # Base defines write(::IO, ::Base.CodeUnits); the Stream StridedVector
    # methods used to be ambiguous with it.
    server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
        _ = HT.startread(stream)
        HT.setstatus(stream, 200)
        HT.setheader(stream, "Content-Length" => "2")
        HT.startwrite(stream)
        write(stream, codeunits("ok"))
        return nothing
    end
    address = HT.server_addr(server)
    try
        resp = HT.get("http://$(address)/")
        @test resp.status == 200
        @test String(resp.body) == "ok"
    finally
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP stream handler error before the head is sent returns 500 (#1303)" begin
    # A small fixed-length h1 response defers its head until closewrite; a
    # handler throw before anything reaches the wire must produce a raw 500,
    # not a silent connection drop the client sees as "unexpected EOF".
    for explicit in (true, false)
        server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
            _ = HT.startread(stream)
            HT.setstatus(stream, 200)
            HT.setheader(stream, "Content-Length" => "2")
            explicit ? HT.startwrite(stream) : write(stream, "o")  # head NOT committed
            error("boom")
        end
        address = HT.server_addr(server)
        try
            resp = HT.request("GET", "http://$(address)/"; status_exception = false, retry = false)
            @test resp.status == 500
        finally
            _run_test_operation(() -> HT.forceclose(server))
            _run_test_operation(() -> wait(server))
        end
    end

    # control: once the head is committed, a handler throw must NOT emit a
    # spurious 500 after the real head
    for framing in ("Transfer-Encoding" => "chunked", "Content-Length" => "8192")
        server2 = HT.listen!("127.0.0.1", 0; listenany = true) do stream
            _ = HT.startread(stream)
            HT.setstatus(stream, 200)
            HT.setheader(stream, framing)
            HT.startwrite(stream)      # chunked: head committed to the wire here
            # fixed-length: the head is sent once the body passes the coalescing limit
            last(framing) == "8192" && write(stream, fill(UInt8('x'), 5000))
            error("boom")
        end
        address2 = HT.server_addr(server2)
        try
            outcome = try
                resp2 = HT.request("GET", "http://$(address2)/"; status_exception = false, retry = false)
                resp2.status
            catch err
                err
            end
            # truncated 200 or a client-side error are both acceptable; a 500 means
            # the server wrote a second head after the committed one
            @test outcome != 500
        finally
            _run_test_operation(() -> HT.forceclose(server2))
            _run_test_operation(() -> wait(server2))
        end
    end
end

@testset "HTTP stream handler errors get 500 even when the handler's headers are invalid" begin
    # The error response keeps the handler's headers, unless they are what
    # failed: then it is sent without them.
    logger = Test.TestLogger()
    server = Logging.with_logger(logger) do
        HT.listen!("127.0.0.1", 0; listenany = true) do stream
            request = HT.startread(stream)
            if request.target == "/invalid"
                HT.setheader(stream, "X-Bad" => "a\0b")
                write(stream, "x")
            else
                HT.setheader(stream, "X-Kept" => "1")
                error("handler failed")
            end
        end
    end
    try
        raw = _raw_http_request(HT.port(server), "GET /invalid HTTP/1.1\r\nHost: x\r\n\r\n")
        @test startswith(raw, "HTTP/1.1 500 Internal Server Error\r\n")
        @test !occursin("X-Bad", raw)
        raw = _raw_http_request(HT.port(server), "GET /kept HTTP/1.1\r\nHost: x\r\n\r\n")
        @test startswith(raw, "HTTP/1.1 500 Internal Server Error\r\n")
        @test occursin("X-Kept: 1\r\n", raw)
    finally
        close(server)
    end
    @test count(record -> record.message == "server handler error", logger.logs) == 2
end

@testset "HTTP stream responses frame the body one way" begin
    # A fixed-length response drops a Transfer-Encoding the handler set, and an
    # HTTP/1.0 exchange is never chunked.
    function stream_handler(stream)
        request = HT.startread(stream)
        if request.target == "/fixed"
            HT.setheader(stream, "Transfer-Encoding" => "gzip")
            HT.setheader(stream, "Content-Length" => "1")
        elseif request.target == "/chunked"
            HT.setheader(stream, "Transfer-Encoding" => "chunked")
        end
        write(stream, "x")
        return nothing
    end
    stream_server = HT.listen!(stream_handler, "127.0.0.1", 0; listenany = true)
    request_handler(request) = request.target == "/fixed" ?
        HT.Response(200; headers = ["Transfer-Encoding" => "gzip"], body = "x") :
        HT.Response(200, HT.CallbackBody(let sent = Ref(false)
            dst -> sent[] ? 0 : (sent[] = true; dst[1] = UInt8('x'); 1)
        end, () -> nothing))
    adapter_server = HT.listen!(HT.streamhandler(request_handler), "127.0.0.1", 0; listenany = true)
    try
        for server in (stream_server, adapter_server)
            fixed = _raw_http_request(HT.port(server), "GET /fixed HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
            @test fixed == "HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\nx"
            old_client = _raw_http_request(HT.port(server), "GET /chunked HTTP/1.0\r\n\r\n")
            @test !occursin("Transfer-Encoding", old_client)
            @test endswith(old_client, "\r\n\r\nx")
        end
    finally
        HT.forceclose(stream_server)
        HT.forceclose(adapter_server)
    end
end

@testset "HTTP stream byte I/O supports generic AbstractStrings and Chars" begin
    # Strings are written via unsafe_write; generic AbstractStrings and Chars
    # fall back to Base's per-byte path, which requires write(io, ::UInt8).
    server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
        _ = HT.startread(stream)
        body = String(read(stream))
        HT.setstatus(stream, 200)
        HT.startwrite(stream)
        if isempty(body)
            write(stream, Test.GenericString("generic"))
            write(stream, ' ')
            write(stream, 0x21)
        else
            write(stream, body)
        end
        return nothing
    end
    address = HT.server_addr(server)
    try
        resp = HT.get("http://$(address)/")
        @test resp.status == 200
        @test String(resp.body) == "generic !"

        echoed = Ref("")
        resp2 = HT.open(:POST, "http://$(address)/") do io
            write(io, Test.GenericString("client generic"))
            write(io, '!')
            _ = HT.startread(io)
            echoed[] = String(read(io))
        end
        @test resp2.status == 200
        @test echoed[] == "client generic!"
    finally
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP server stream handlers reject fixed-length mismatches before writing malformed bodies" begin
    server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
            request = HT.startread(stream)
            if request.target == "/overflow"
                HT.setheader(stream, "Content-Length", "2")
                HT.startwrite(stream)
                write(stream, "toolong")
                return nothing
            end
            HT.setheader(stream, "Content-Length", "5")
            HT.startwrite(stream)
            write(stream, "hi")
            return nothing
        end
    address = HT.server_addr(server)
    try
        overflow_raw = _raw_http_request(
            HT.port(server),
            "GET /overflow HTTP/1.1\r\nHost: $(address)\r\nConnection: close\r\n\r\n"
        )
        # The handler broke its own framing, so this is a server error.
        @test startswith(overflow_raw, "HTTP/1.1 500 Internal Server Error\r\n")
        @test !occursin("toolong", overflow_raw)
        @test !occursin("content-length: 2", lowercase(overflow_raw))

        underflow_raw = _raw_http_request(
            HT.port(server),
            "GET /underflow HTTP/1.1\r\nHost: $(address)\r\nConnection: close\r\n\r\n"
        )
        @test startswith(underflow_raw, "HTTP/1.1 500 Internal Server Error\r\n")
        @test !occursin("hi", underflow_raw)
        @test !occursin("content-length: 5", lowercase(underflow_raw))
    finally
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP startwrite streams a fixed-length body past the coalescing limit (#1384)" begin
    gate = Channel{Nothing}(1)
    states = Channel{Tuple{Bool, Int}}(1)
    server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
        large = HT.startread(stream).target == "/large"
        n = large ? 5000 : 5
        HT.setheader(stream, "Content-Length", string(2n))
        HT.startwrite(stream)
        write(stream, fill(UInt8('a'), n))
        committed = @atomic stream.head_committed
        put!(states, (committed, position(stream.request_buffer)))
        # The client opens the gate after reading the head and the first part,
        # so both reach it before the rest is written.
        large && committed && take!(gate)
        write(stream, fill(UInt8('b'), n))
        return nothing
    end
    sock = ND.connect("tcp", "127.0.0.1:$(HT.port(server))")
    try
        # A small body stays held, so it goes out with the head in one write.
        write(sock, Vector{UInt8}(codeunits("GET /small HTTP/1.1\r\nHost: localhost\r\n\r\n")))
        @test take!(states) == (false, 5)
        @test occursin("\r\nContent-Length: 10\r\n", _read_until_server_marker(sock, "\r\n\r\n"))
        @test String(_read_exact_server!(sock, 10)) == "aaaaabbbbb"
        # A body past 4 KiB is sent as it is written.
        write(sock, Vector{UInt8}(codeunits("GET /large HTTP/1.1\r\nHost: localhost\r\n\r\n")))
        @test take!(states) == (true, 0)
        @test occursin("\r\nContent-Length: 10000\r\n", _read_until_server_marker(sock, "\r\n\r\n"))
        @test _read_exact_server!(sock, 5000) == fill(UInt8('a'), 5000)
        put!(gate, nothing)
        @test _read_exact_server!(sock, 5000) == fill(UInt8('b'), 5000)
        # A complete body leaves the connection reusable.
        write(sock, Vector{UInt8}(codeunits("GET /small HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")))
        @test take!(states) == (false, 5)
        second = String(read(sock))
        @test startswith(second, "HTTP/1.1 200 OK\r\n")
        @test endswith(second, "\r\n\r\naaaaabbbbb")
    finally
        NC.close(sock)
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP fixed-length mismatches after the head is sent close the connection (#1384)" begin
    overflow_error = Channel{Any}(1)
    server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
        target = HT.startread(stream).target
        HT.setheader(stream, "Content-Length", "6000")
        HT.startwrite(stream)
        write(stream, fill(UInt8('x'), 5000))  # past the coalescing limit: the head is sent
        if target == "/overflow"
            put!(overflow_error, try
                write(stream, fill(UInt8('y'), 5000))
            catch err
                err
            end)
        end
        return nothing
    end
    try
        for target in ("/overflow", "/underflow")
            sock = ND.connect("tcp", "127.0.0.1:$(HT.port(server))")
            try
                write(sock, Vector{UInt8}(codeunits("GET $target HTTP/1.1\r\nHost: localhost\r\n\r\n")))
                head = _read_until_server_marker(sock, "\r\n\r\n")
                @test startswith(head, "HTTP/1.1 200 OK\r\n")
                @test occursin("\r\nContent-Length: 6000\r\n", head)
                @test _read_exact_server!(sock, 5000) == fill(UInt8('x'), 5000)
                # A reused connection would answer this request; a closed one cannot.
                HT.@try_ignore write(sock, Vector{UInt8}(codeunits("GET /next HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")))
                rest = try
                    read(sock)
                catch
                    UInt8[]
                end
                @test isempty(rest)
            finally
                NC.close(sock)
            end
        end
        @test take!(overflow_error) isa HT.ProtocolError
    finally
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP server answers a response body that does not match its Content-Length with 500" begin
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
        request.target == "/long" && return HT.Response(200; body = Vector{UInt8}("hello"), content_length = 3)
        request.target == "/none" && return HT.Response(200; content_length = 10)
        return HT.Response(200; body = "hello", content_length = 10)
    end
    try
        for target in ("/short", "/long", "/none")
            raw = _raw_http_request(HT.port(server), "GET $(target) HTTP/1.1\r\nHost: x\r\n\r\n")
            @test startswith(raw, "HTTP/1.1 500 Internal Server Error\r\n")
            @test !occursin("hello", raw)
        end
        # A HEAD response may describe a body it does not send.
        raw = _raw_http_request(HT.port(server), "HEAD /short HTTP/1.1\r\nHost: x\r\n\r\n")
        @test startswith(raw, "HTTP/1.1 200 OK\r\n")
        @test occursin("Content-Length: 10\r\n", raw)
    finally
        HT.forceclose(server)
        wait(server)
    end
end

@testset "HTTP server leaves a failed chunked response unterminated" begin
    server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
        HT.startread(stream)
        write(stream, "partial")
        error("late failure")
    end
    try
        raw = _raw_http_request(HT.port(server), "GET / HTTP/1.1\r\nHost: x\r\n\r\n")
        @test occursin("Transfer-Encoding: chunked\r\n", raw)
        # No last chunk: the client must not mistake the cut-off body for a complete one.
        @test endswith(raw, "\r\n\r\n7\r\npartial\r\n")
        @test_throws Exception HT.get("http://$(HT.server_addr(server))/"; retry = false)
    finally
        HT.forceclose(server)
        wait(server)
    end
end

@testset "HTTP streamhandler streams response bodies that are not in memory (#1384)" begin
    data = rand(UInt8, 8 * 1024 * 1024)
    source = _HeldBytesSource(IOBuffer(data), nothing, Int[])
    adapter = HT.streamhandler() do request
        if request.target == "/file"
            return HT.servecontent(request, source; size = length(data), content_type = "application/octet-stream")
        elseif request.target == "/short"
            # An in-memory body waits for closewrite, so a length mismatch gets
            # an error response instead of a truncated body.
            return HT.Response(200, HT.BytesBody(collect(codeunits("hi"))); content_length = 5)
        end
        return HT.Response(200; body = "small")
    end
    server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
        source.stream = stream
        adapter(stream)
        return nothing
    end
    url = "http://127.0.0.1:$(HT.port(server))"
    try
        @test HT.get("$url/file"; retry = false).body == data
        @test length(source.held) == length(data) ÷ (16 * 1024)
        @test maximum(source.held) == 0
        small = HT.get("$url/small"; retry = false)
        @test HT.header(small, "Content-Length") == "5"
        @test String(small.body) == "small"
        @test HT.get("$url/short"; retry = false, status_exception = false).status >= 400
    finally
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP server stream handler emits chunked trailers" begin
    server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
            _ = HT.startread(stream)
            _ = read(stream)
            HT.setstatus(stream, 200)
            HT.startwrite(stream)
            write(stream, "hello")
            HT.addtrailer(stream, "X-Trailer" => "ok")
            return nothing
        end
    address = HT.server_addr(server)
    try
        raw = _raw_http_request(
            HT.port(server),
            "GET / HTTP/1.1\r\nHost: $(address)\r\nConnection: close\r\n\r\n"
        )
        lower_raw = lowercase(raw)
        @test occursin("transfer-encoding: chunked", lower_raw)
        @test occursin("hello", raw)
        @test occursin("\r\n0\r\nx-trailer: ok\r\n\r\n", lower_raw)
    finally
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP server stream handlers see chunked request trailers" begin
    raw_request(address) = "POST / HTTP/1.1\r\nHost: $(address)\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n" *
                           "5\r\nhello\r\n0\r\nX-Sum: 42\r\n\r\n"
    echo(req) = HT.Response(200, "trailer=" * HT.header(req.trailers, "X-Sum", "none"))
    stream_echo = function (stream)
        req = HT.startread(stream)
        _ = read(stream)
        write(stream, "trailer=" * HT.header(req.trailers, "X-Sum", "none"))
        return nothing
    end
    for handler in (stream_echo, HT.streamhandler(echo))
        server = HT.listen!(handler, "127.0.0.1", 0; listenany = true)
        try
            raw = _raw_http_request(HT.port(server), raw_request(HT.server_addr(server)))
            @test occursin("trailer=42", raw)
        finally
            _run_test_operation(() -> HT.forceclose(server))
            _run_test_operation(() -> wait(server))
        end
    end
end

@testset "HTTP listen! reports a busy port as AddressInUseError" begin
    first_server = HT.listen!(stream -> nothing, "127.0.0.1", 0; listenany = true)
    port_num = HT.port(first_server)
    starts = (
        () -> HT.listen!(stream -> nothing, "127.0.0.1", port_num),
        () -> HT.listen!(HT.Server(address = "127.0.0.1:$(port_num)", handler = stream -> nothing, stream = true)),
    )
    try
        for start in starts
            err = try
                HT.forceclose(start())
                nothing
            catch e
                e
            end
            if err === nothing
                @test Sys.iswindows() # SO_REUSEADDR lets a second listener bind there
            else
                @test err isa HT.AddressInUseError
            end
        end
    finally
        HT.forceclose(first_server)
        wait(first_server)
    end
end

struct _AcceptErrorLogger <: Logging.AbstractLogger
    messages::Channel{String}
end
Logging.min_enabled_level(::_AcceptErrorLogger) = Logging.Error
Logging.shouldlog(::_AcceptErrorLogger, args...) = true
Logging.catch_exceptions(::_AcceptErrorLogger) = false
function Logging.handle_message(logger::_AcceptErrorLogger, level, message, args...; kwargs...)
    put!(logger.messages, string(message))
    return nothing
end

struct _FDLimit
    cur::Culong
    max::Culong
end

@testset "HTTP server keeps accepting after running out of file descriptors" begin
    if Sys.iswindows()
        @test_skip true
    else
        resource = Cint(Sys.islinux() ? 7 : 8) # RLIMIT_NOFILE
        saved = Ref(_FDLimit(0, 0))
        @test ccall(:getrlimit, Cint, (Cint, Ref{_FDLimit}), resource, saved) == 0
        logger = _AcceptErrorLogger(Channel{String}(Inf))
        server = Logging.with_logger(() -> HT.serve!(request -> HT.Response(200, "ok"), "127.0.0.1", 0), logger)
        # A server task that stops instead of retrying also wakes the test.
        errormonitor(Threads.@spawn begin
            try
                wait(server)
            catch
            end
            put!(logger.messages, "server stopped")
        end)
        port_num = HT.port(server)
        dummies = IOStream[]
        client = nothing
        message = ""
        try
            probe = open("/dev/null")
            raw_fd = fd(probe) # an Int before Julia 1.12, a RawFD after
            lowest_free = raw_fd isa Integer ? Int(raw_fd) : Int(reinterpret(Int32, raw_fd))
            close(probe)
            limit = Ref(_FDLimit(Culong(lowest_free + 16), saved[].max))
            @test ccall(:setrlimit, Cint, (Cint, Ref{_FDLimit}), resource, limit) == 0
            # Take every descriptor below the limit, then free one for the client:
            # the server's accept of that connection then fails with EMFILE.
            while true
                stream = try
                    open("/dev/null")
                catch
                    break
                end
                push!(dummies, stream)
            end
            close(pop!(dummies))
            client = NC.connect(NC.loopback_addr(port_num))
            message = take!(logger.messages)
        finally
            foreach(close, dummies)
            ccall(:setrlimit, Cint, (Cint, Ref{_FDLimit}), resource, saved)
        end
        try
            @test message == "server accept error; retrying"
            if message == "server accept error; retrying"
                @test HT.request("GET", "http://127.0.0.1:$(port_num)/"; retry = false).status == 200
            end
        finally
            client === nothing || close(client)
            HT.forceclose(server)
        end
    end
end

@testset "HTTP server shutdown rejects new requests" begin
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            _ = request
            return HT.Response(200, HT.BytesBody(UInt8[0x6f, 0x6b]); reason = "OK", content_length = 2)
        end
    address = HT.server_addr(server)
    client = HT.Client(transport = HT.Transport(max_idle_per_host = 4, max_idle_total = 4))
    try
        response = _run_test_operation(() -> HT.get!(client, address, "/live"))
        @test response.status == 200
        @test String(_read_all_server_bytes(response.body)) == "ok"
        _run_test_operation(() -> close(server))
        _run_test_operation(() -> wait(server))
        @test !isopen(server)
        close(client.transport)
        client = HT.Client(transport = HT.Transport(max_idle_per_host = 4, max_idle_total = 4))
        @test_throws Exception HT.get!(client, address, "/after-shutdown"; retry = false)
    finally
        close(client.transport)
    end
end

@testset "HTTP server close waits for active requests to finish" begin
    started = Channel{Nothing}(1)
    release = Channel{Nothing}(1)
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            _ = request
            put!(started, nothing)
            take!(release)
            return HT.Response(200, HT.BytesBody(UInt8[0x6f, 0x6b]); content_length = 2)
        end
    address = HT.server_addr(server)
    client = HT.Client(transport = HT.Transport(max_idle_per_host = 4, max_idle_total = 4))
    try
        response_task = errormonitor(Threads.@spawn HT.get!(client, address, "/slow"))
        take!(started)
        @test HT._begin_shutdown!(server)
        HT._close_listener!(server)
        HT._request_conn_shutdowns!(server)
        @test !HT._close_idle_conns!(server)
        put!(release, nothing)
        response = fetch(response_task)
        @test response.status == 200
        @test String(_read_all_server_bytes(response.body)) == "ok"
        close(server)
        @test !isopen(server)
    finally
        close(client.transport)
        isopen(server) && HT.forceclose(server)
        _run_test_operation(() -> wait(server))
    end
end

@testset "HTTP server closes keep-alive when request body is unread" begin
    server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
            request = HT.startread(stream)
            payload = collect(codeunits("ok:" * request.target))
            HT.setstatus(stream, 200)
            HT.startwrite(stream)
            write(stream, payload)
            return nothing
        end
    address = HT.server_addr(server)
    try
        post_response, post_closed = _raw_http_request_until_close(
            HT.port(server),
            "POST /one HTTP/1.1\r\nHost: $(address)\r\nContent-Length: 3\r\n\r\nabc"
        )
        @test occursin("HTTP/1.1 200", post_response)
        @test occursin("ok:/one", post_response)
        @test post_closed

        get_response, get_closed = _raw_http_request_until_close(
            HT.port(server),
            "GET /two HTTP/1.1\r\nHost: $(address)\r\nConnection: close\r\n\r\n"
        )
        @test occursin("HTTP/1.1 200", get_response)
        @test occursin("ok:/two", get_response)
        @test get_closed
    finally
        _run_test_operation(() -> HT.forceclose(server))
        _run_test_operation(() -> wait(server))
        @test !isopen(server)
    end
end

@testset "Baked responses are served repeatedly on both server APIs (#1333)" begin
    text = "Hello from a baked String body!\n"^32
    bytes = Vector{UInt8}(codeunits("Hello from a baked Vector{UInt8} body!\n"^32))
    baked_string = HT.Response(200, ["Content-Type" => "text/plain"]; body = text)
    baked_bytes = HT.Response(200, ["Content-Type" => "text/plain"]; body = bytes)
    single_use = HT.Response(200, ["Content-Type" => "text/plain"]; body = HT.BytesBody(Vector{UInt8}(codeunits("once"))))
    router = HT.Router()
    HT.register!(router, "GET", "/string", req -> baked_string)
    HT.register!(router, "GET", "/bytes", req -> baked_bytes)
    HT.register!(router, "GET", "/once", req -> single_use)
    HT.register!(router, "HEAD", "/once", req -> single_use)
    handler_server = HT.serve!(router, "127.0.0.1", 0; listenany = true)
    stream_server = HT.listen!(HT.streamhandler(router), "127.0.0.1", 0; listenany = true)
    try
        for server in (handler_server, stream_server)
            address = HT.server_addr(server)
            for _ in 1:2
                response = HT.get("http://$(address)/string"; headers = ["Connection" => "close"], proxy = HT.ProxyConfig())
                @test response.status == 200
                @test String(response.body) == text
                response = HT.get("http://$(address)/bytes"; headers = ["Connection" => "close"], proxy = HT.ProxyConfig())
                @test response.status == 200
                @test String(response.body) == String(copy(bytes))
            end
        end
        # A streaming body is single-use: the second send is refused before the
        # head is written, so the client gets a clean 500 instead of a
        # truncated body on a dropped connection.
        address = HT.server_addr(handler_server)
        response = HT.get("http://$(address)/once"; headers = ["Connection" => "close"], proxy = HT.ProxyConfig())
        @test response.status == 200
        @test String(response.body) == "once"
        response = HT.get("http://$(address)/once"; headers = ["Connection" => "close"], proxy = HT.ProxyConfig(), status_exception = false)
        @test response.status == 500
        response = HT.request("HEAD", "http://$(address)/once"; proxy = HT.ProxyConfig(), retry = false, status_exception = false)
        @test response.status == 200
        @test isempty(String(response.body))
    finally
        HT.forceclose(handler_server)
        HT.forceclose(stream_server)
        wait(handler_server)
        wait(stream_server)
    end
end

@testset "Servers leave a shared response unchanged" begin
    # Concurrent requests share one response object, so per-request state
    # stored on it (the request, the close flag) leaks between them: a HEAD
    # could send the body and a GET could lose it.
    shared = HT.Response(200; headers = ["X-Shared" => "1"], body = "0123456789")
    request_server = HT.serve!(req -> shared, "127.0.0.1", 0; listenany = true)
    stream_handler = HT.streamhandler(req -> shared)
    # A failed write must close only its own connection.
    failing_server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
        close(stream.tracked.conn)
        stream_handler(stream)
    end
    stream_server = HT.listen!(stream_handler, "127.0.0.1", 0; listenany = true)
    try
        @test isempty(_raw_http_request(HT.port(failing_server), "GET / HTTP/1.1\r\nHost: x\r\n\r\n"))
        for server in (request_server, stream_server)
            head_raw = _raw_http_request(HT.port(server), "HEAD / HTTP/1.1\r\nHost: x\r\n\r\n")
            @test startswith(head_raw, "HTTP/1.1 200 OK\r\n")
            @test endswith(head_raw, "\r\n\r\n")
            get_raw = _raw_http_request(HT.port(server), "GET / HTTP/1.1\r\nHost: x\r\n\r\n")
            @test endswith(get_raw, "\r\n\r\n0123456789")
            @test !occursin("connection: close", lowercase(get_raw))
        end
        @test shared.request === nothing
        @test !shared.close
        @test shared.content_length == 10
        @test collect(shared.headers) == ["X-Shared" => "1"]
    finally
        for server in (request_server, failing_server, stream_server)
            HT.forceclose(server)
            wait(server)
        end
    end
end

@testset "HTTP fixed-length stream responses across the coalescing boundary" begin
    for tls in (false, true)
        listener = if tls
            Reseau.TLS.listen("tcp", "127.0.0.1:0", Reseau.TLS.Config(
                verify_peer = false,
                cert_file = joinpath(@__DIR__, "resources", "localhost-only.crt"),
                key_file = joinpath(@__DIR__, "resources", "localhost-only.key"),
            ))
        else
            NC.listen("tcp", "127.0.0.1:0")
        end
        peers = Channel{Any}(16)
        server = HT.listen!(listener) do stream
            n = parse(Int, HT.startread(stream).target[2:end])
            HT.setheader(stream, "Content-Length", string(n))
            # Multiple handler writes must still produce exactly one body.
            write(stream, fill(UInt8('a'), n ÷ 2))
            write(stream, fill(UInt8('b'), n - n ÷ 2))
            HT.closewrite(stream)
            HT.closewrite(stream)
            put!(peers, HT.peeraddr(stream))
        end
        client = HT.Client(transport = HT.Transport(
            tls_config = Reseau.TLS.Config(verify_peer = false)), prefer_http2 = false)
        scheme = tls ? "https" : "http"
        url = "$scheme://127.0.0.1:$(HT.port(server))"
        try
            first_peer = nothing
            for n in (0, 2, 4095, 4096, 4097, 128 * 1024)
                response = HT.get("$url/$n"; client = client, retry = false)
                @test response.status == 200
                @test HT.header(response, "Content-Length") == string(n)
                @test String(response.body) == "a"^(n ÷ 2) * "b"^(n - n ÷ 2)
                peer = take!(peers)
                first_peer === nothing && (first_peer = peer)
                @test peer == first_peer
            end
            response = HT.request("HEAD", "$url/4096"; client = client, retry = false)
            @test HT.header(response, "Content-Length") == "4096"
            @test isempty(String(response.body))
            @test take!(peers) == first_peer
        finally
            close(client)
            HT.forceclose(server)
            wait(server)
        end
    end
end

@testset "HTTP failed stream writes cannot send a replacement response" for n in (2, 4097, nothing)
    states = Channel{Any}(1)
    server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
        if n !== nothing
            HT.setheader(stream, "Content-Length", string(n))
            write(stream, fill(UInt8('x'), n))
        end
        close(stream.tracked.conn)
        err = try
            n === nothing ? write(stream, "chunk") : HT.closewrite(stream)
        catch e
            e
        end
        retry_result = try
            HT.closewrite(stream)
        catch e
            e
        end
        put!(states, (err, @atomic(stream.head_committed), @atomic(stream.write_closed), retry_result))
    end
    try
        raw = _raw_http_request_until_close(HT.port(server), "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")[1]
        @test isempty(raw)
        err, committed, closed, retry_result = take!(states)
        @test err isa Exception
        @test committed
        @test closed
        @test retry_result === nothing
    finally
        HT.forceclose(server)
        wait(server)
    end
end

@testset "HTTP server reads what the client still sends before closing after an error response" begin
    listener = NC.listen(NC.loopback_addr(0); backlog = 16)
    try
        port = Int((NC.addr(listener)::NC.SocketAddrV4).port)
        accepted = Task(() -> NC.accept(listener))
        schedule(accepted)
        client = NC.connect(NC.loopback_addr(port))
        server_conn = fetch(accepted)::NC.Conn
        try
            # Request bytes the server never read, then the client's half-close.
            write(client, Vector{UInt8}(codeunits("unread request body")))
            NC.closewrite(client)
            HT._try_write_server_error!(server_conn, nothing, 413)
            # The server read and dropped them, up to the client's close, so closing
            # it now sends no reset that could drop the 413 before the client reads it.
            @test readbytes!(server_conn, Vector{UInt8}(undef, 64); all = false) == 0
            @test startswith(String(read(client)), "HTTP/1.1 413 ")
        finally
            HT.@try_ignore NC.close(client)
            HT.@try_ignore NC.close(server_conn)
        end
    finally
        HT.@try_ignore NC.close(listener)
    end
end

@testset "HTTP server resets the connection when a close-delimited body fails" begin
    # A response to HTTP/1.0 without Content-Length ends when the connection
    # closes. After a clean close the client takes a failed body for the whole
    # response (RFC 9112 §8), so the server resets the connection instead.
    function failing_body()
        sent = Ref(false)
        return HT.CallbackBody(dst -> begin
            sent[] && error("body failed")
            sent[] = true
            copyto!(dst, codeunits("partial"))
            return 7
        end, () -> nothing)
    end
    function stream_handler(stream)
        HT.startread(stream)
        HT.startwrite(stream)
        write(stream, "partial")
        error("body failed")
    end
    for tls in (false, true), (start, handler) in ((HT.serve!, _ -> HT.Response(200, failing_body())), (HT.listen!, stream_handler))
        listener = if tls
            Reseau.TLS.listen("tcp", "127.0.0.1:0", Reseau.TLS.Config(
                verify_peer = false,
                cert_file = joinpath(@__DIR__, "resources", "localhost-only.crt"),
                key_file = joinpath(@__DIR__, "resources", "localhost-only.key"),
            ))
        else
            NC.listen("tcp", "127.0.0.1:0")
        end
        logger = Test.TestLogger()
        server = Logging.with_logger(() -> start(handler, listener), logger)
        sock = tls ? Reseau.TLS.connect(NC.loopback_addr(HT.port(server)), Reseau.TLS.Config(verify_peer = false)) :
                     NC.connect(NC.loopback_addr(HT.port(server)))
        try
            write(sock, "GET / HTTP/1.0\r\nHost: localhost\r\n\r\n")
            # Windows drops unread bytes on a reset, so the error can come
            # before the head is read.
            outcome = try
                response = HT._read_response(HT._ConnReader(sock))
                String(_read_all_server_bytes(response.body))
            catch err
                err
            end
            @test outcome isa (tls ? Reseau.TLS.TLSError : Base.SystemError)
        finally
            HTTP.@try_ignore close(sock)
            close(server)
        end
        @test count(record -> record.message == "server handler error", logger.logs) == 1
    end
end

@testset "HTTP server graceful close deadline" begin
    server = HT.serve!(req -> HT.Response(200, "ok"), "127.0.0.1", 0; listenany = true)
    try
        for bad in (-0.1, NaN, Inf, -Inf)
            @test_throws ArgumentError close(server; timeout = bad)
            @test isopen(server)
        end
    finally
        close(server; timeout = floatmax(Float64))
    end

    for timeout in (nothing, 30.0, 0.01, 0.0)
        started, release = Base.Event(), Base.Event()
        server = HT.serve!("127.0.0.1", 0; listenany = true) do req
            notify(started)
            wait(release)
            return HT.Response(200, "drained")
        end
        address = HT.server_addr(server)
        client = @async try
            HT.get("http://$(address)/"; retry = false)
        catch err
            err
        end
        try
            wait(started)
            closing = @async close(server; timeout)
            if timeout === nothing || timeout == 30.0
                while HT._server_state(server) == HT._ServerState.RUNNING
                    yield()
                end
                @test !istaskdone(closing)
                notify(release)
                response = fetch(client)
                @test response.status == 200
                @test String(response.body) == "drained"
            else
                # The peer must observe a closed socket before the handler returns.
                @test fetch(client) isa Exception
            end
            wait(closing)
            @test HT._server_state(server) == HT._ServerState.CLOSED
            @test close(server; timeout = 0) === nothing
        finally
            notify(release)
            HT.forceclose(server)
            wait(client)
        end
    end
end
