using Test
using HTTP
using Reseau
using Dates

const HT = HTTP
const ND = Reseau.HostResolvers
const NC = Reseau.TCP

function _read_all_h2_server(body::HT.AbstractBody)::Vector{UInt8}
    out = UInt8[]
    buf = Vector{UInt8}(undef, 64)
    while true
        n = HT.body_read!(body, buf)
        n == 0 && break
        append!(out, @view(buf[1:n]))
    end
    return out
end

function _write_all_h2_server_raw!(conn::NC.Conn, bytes::Vector{UInt8})
    total = 0
    while total < length(bytes)
        n = write(conn, bytes[(total + 1):end])
        n > 0 || error("expected write progress")
        total += n
    end
    return nothing
end

function _write_frame_h2_server_raw!(conn::NC.Conn, frame::HT.AbstractFrame)
    io = IOBuffer()
    framer = io
    HT.write_frame!(framer, frame)
    _write_all_h2_server_raw!(conn, take!(io))
    return nothing
end

function _read_h2_server_frame!(conn::NC.Conn, reader::IO)
    _ = conn
    return HT.read_frame!(reader)
end

function _open_raw_h2_server_conn(
        address::String;
        settings::Vector{Pair{UInt16, UInt32}} = Pair{UInt16, UInt32}[],
    )
    conn = ND.connect("tcp", address)
    reader = HT._ConnReader(conn)
    _write_all_h2_server_raw!(conn, HT._H2_PREFACE)
    _write_frame_h2_server_raw!(conn, HT.SettingsFrame(false, settings))
    first = _read_h2_server_frame!(conn, reader)
    second = _read_h2_server_frame!(conn, reader)
    frames = (first, second)
    count(frame -> frame isa HT.SettingsFrame && !(frame::HT.SettingsFrame).ack, frames) == 1 || error("expected server SETTINGS frame")
    count(frame -> frame isa HT.SettingsFrame && (frame::HT.SettingsFrame).ack, frames) == 1 || error("expected server SETTINGS ACK frame")
    return conn, reader
end

function _write_h2_server_request_headers!(
        conn::NC.Conn,
        encoder::HT.Encoder,
        stream_id::UInt32,
        address::String,
        path::String;
        method::String = "GET",
        headers::Vector{HT.HeaderField} = HT.HeaderField[],
        end_stream::Bool = true,
    )
    fields = HT.HeaderField[
        HT.HeaderField(":method", method, false),
        HT.HeaderField(":scheme", "http", false),
        HT.HeaderField(":authority", address, false),
        HT.HeaderField(":path", path, false),
    ]
    append!(fields, headers)
    _write_frame_h2_server_raw!(conn, HT.HeadersFrame(stream_id, end_stream, true, HT.encode_header_block(encoder, fields)))
    return nothing
end

function _read_h2_server_header_block!(conn::NC.Conn, reader::IO)
    first = _read_h2_server_frame!(conn, reader)
    while first isa HT.WindowUpdateFrame || first isa HT.SettingsFrame || first isa HT.PingFrame
        first = _read_h2_server_frame!(conn, reader)
    end
    first isa HT.HeadersFrame || error("expected headers frame, got $(typeof(first))")
    headers_frame = first::HT.HeadersFrame
    fragments = copy(headers_frame.header_block_fragment)
    frames = HT.AbstractFrame[headers_frame]
    end_headers = headers_frame.end_headers
    while !end_headers
        frame = _read_h2_server_frame!(conn, reader)
        frame isa HT.ContinuationFrame || error("expected continuation frame, got $(typeof(frame))")
        cont = frame::HT.ContinuationFrame
        cont.stream_id == headers_frame.stream_id || error("unexpected continuation stream")
        append!(fragments, cont.header_block_fragment)
        push!(frames, cont)
        end_headers = cont.end_headers
    end
    return headers_frame, fragments, frames
end

function _read_h2_server_data_frame!(conn::NC.Conn, reader::IO)::HT.DataFrame
    while true
        frame = _read_h2_server_frame!(conn, reader)
        frame isa HT.DataFrame && return frame::HT.DataFrame
        frame isa HT.WindowUpdateFrame && continue
        frame isa HT.SettingsFrame && continue
        frame isa HT.PingFrame && continue
        error("expected data frame, got $(typeof(frame))")
    end
end

function _read_h2_server_frame_until!(conn::NC.Conn, reader::IO, predicate)
    _ = conn
    for _ in 1:64
        frame = HT.read_frame!(reader)
        predicate(frame) && return frame
    end
    error("expected HTTP/2 frame was not found")
end

function _read_h2_server_text_response!(conn::NC.Conn, reader::IO, decoder::HT.Decoder, stream_id::UInt32)::String
    body = UInt8[]
    saw_headers = false
    while true
        frame = _read_h2_server_frame_until!(conn, reader, f -> begin
            f isa HT.HeadersFrame && (f::HT.HeadersFrame).stream_id == stream_id && return true
            f isa HT.DataFrame && (f::HT.DataFrame).stream_id == stream_id && return true
            f isa HT.RSTStreamFrame && (f::HT.RSTStreamFrame).stream_id == stream_id && return true
            return false
        end)
        if frame isa HT.HeadersFrame
            headers_frame = frame::HT.HeadersFrame
            decoded = HT.decode_header_block(decoder, headers_frame.header_block_fragment)
            @test any(field -> field.name == ":status" && field.value == "200", decoded)
            saw_headers = true
            headers_frame.end_stream && break
            continue
        end
        if frame isa HT.RSTStreamFrame
            error("unexpected RST_STREAM for stream $stream_id")
        end
        data_frame = frame::HT.DataFrame
        append!(body, data_frame.data)
        data_frame.end_stream && break
    end
    @test saw_headers
    return String(body)
end

# Drain server frames for a set of expected stream ids, decoding *every* HEADERS
# block (so the shared client HPACK decoder stays in sync across interleaved
# streams) and accumulating each stream's body until its END_STREAM. Returns a
# Dict mapping stream id => decoded text body once all expected ids complete.
function _drain_h2_server_responses!(conn::NC.Conn, reader::IO, decoder::HT.Decoder, expected::Set{UInt32})
    bodies = Dict{UInt32, Vector{UInt8}}(id => UInt8[] for id in expected)
    done = Set{UInt32}()
    while length(done) < length(expected)
        frame = HT.read_frame!(reader)
        if frame isa HT.HeadersFrame
            hf = frame::HT.HeadersFrame
            # Decode regardless of stream to keep the decoder in sync.
            decoded = HT.decode_header_block(decoder, hf.header_block_fragment)
            if hf.stream_id in expected
                @test any(field -> field.name == ":status" && field.value == "200", decoded)
                hf.end_stream && push!(done, hf.stream_id)
            end
        elseif frame isa HT.DataFrame
            df = frame::HT.DataFrame
            if df.stream_id in expected
                append!(bodies[df.stream_id], df.data)
                df.end_stream && push!(done, df.stream_id)
            end
        elseif frame isa HT.RSTStreamFrame && (frame::HT.RSTStreamFrame).stream_id in expected
            error("unexpected RST_STREAM for stream $((frame::HT.RSTStreamFrame).stream_id)")
        end
    end
    return Dict(id => String(bodies[id]) for id in expected)
end

@testset "HTTP/2 server stream cancellation errors" begin
    reset_error = HT._h2_server_stream_exception(HT._H2_SERVER_STREAM_RESET)
    closed_error = HT._h2_server_stream_exception(HT._H2_SERVER_STREAM_CONN_CLOSED)
    @test reset_error.message == "HTTP/2 stream reset by peer"
    @test closed_error.message == "HTTP/2 connection is closed"
end

@testset "HTTP/2 server request handling" begin
    handler_pools = Channel{Symbol}(2)
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            put!(handler_pools, Threads.threadpool())
            payload = collect(codeunits("h2:" * request.target))
            return HT.Response(200, HT.BytesBody(payload); content_length = length(payload), proto_major = 2, proto_minor = 0)
        end
    address = HT.server_addr(server)
    conn = HT.connect_h2!(address; secure = false)
    try
        req1 = HT.Request("GET", "/one"; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
        req2 = HT.Request("GET", "/two"; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
        res1 = HT.h2_roundtrip!(conn, req1)
        res2 = HT.h2_roundtrip!(conn, req2)
        @test res1.status == 200
        @test res2.status == 200
        @test String(_read_all_h2_server(res1.body)) == "h2:/one"
        @test String(_read_all_h2_server(res2.body)) == "h2:/two"
        expected_pool = Threads.nthreads(:interactive) > 0 ? :interactive : :default
        @test take!(handler_pools) == expected_pool
        @test take!(handler_pools) == expected_pool
    finally
        close(conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server request handlers support text response bodies" begin
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
        _ = request
        return HT.Response(404, "Not found"; proto_major = 2, proto_minor = 0)
    end
    address = HT.server_addr(server)
    conn = HT.connect_h2!(address; secure = false)
    try
        req = HT.Request("GET", "/missing"; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
        res = HT.h2_roundtrip!(conn, req)
        @test res.status == 404
        @test String(_read_all_h2_server(res.body)) == "Not found"
    finally
        close(conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server SSE events stream incrementally" begin
    # The producer only writes the second event after the client receives the
    # first. Holding one AbstractBody chunk until the next read or EOF makes the
    # producer emit the sentinel instead and fails without a latency assertion.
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
    conn = HT.connect_h2!(address; secure = false)
    try
        request = HT.Request("GET", "/"; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
        response = HT.h2_roundtrip!(conn, request)
        first_buffer = Vector{UInt8}(undef, 64)
        first_count = HT.body_read!(response.body, first_buffer)
        first_event = String(first_buffer[1:first_count])
        first_event == "data: one\n\n" && put!(saw_first, nothing)
        remaining = String(_read_all_h2_server(response.body))
        @test response.status == 200
        @test first_event * remaining == "data: one\n\ndata: two\n\n"
    finally
        close(conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server writes unread BytesBody response bytes directly" begin
    payload = collect(codeunits("abcdef"))
    returned_body = Ref{Union{Nothing,HT.BytesBody}}(nothing)
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
        _ = request
        body = HT.BytesBody(copy(payload))
        scratch = Vector{UInt8}(undef, 2)
        @test HT.body_read!(body, scratch) == 2
        @test scratch == UInt8[0x61, 0x62]
        returned_body[] = body
        return HT.Response(200, body; content_length = 4, proto_major = 2, proto_minor = 0)
    end
    address = HT.server_addr(server)
    conn = HT.connect_h2!(address; secure = false)
    try
        req = HT.Request("GET", "/bytesbody"; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
        res = HT.h2_roundtrip!(conn, req)
        @test res.status == 200
        @test String(_read_all_h2_server(res.body)) == "cdef"
        @test returned_body[] !== nothing
        returned = returned_body[]::HT.BytesBody
        @test HT.body_closed(returned)
        @test HT.body_read!(returned, Vector{UInt8}(undef, 1)) == 0
    finally
        close(conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server handles empty and closed BytesBody responses" begin
    closed_body = Ref{Union{Nothing,HT.BytesBody}}(nothing)
    empty_body = Ref{Union{Nothing,HT.BytesBody}}(nothing)
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
        if request.target == "/closed"
            body = HT.BytesBody(UInt8[0x78])
            HT.body_close!(body)
            closed_body[] = body
            return HT.Response(200, body; content_length = 0, proto_major = 2, proto_minor = 0)
        end
        body = HT.BytesBody(UInt8[])
        empty_body[] = body
        return HT.Response(200, body; content_length = 0, proto_major = 2, proto_minor = 0)
    end
    address = HT.server_addr(server)
    conn = HT.connect_h2!(address; secure = false)
    try
        for target in ("/closed", "/empty")
            req = HT.Request("GET", target; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
            res = HT.h2_roundtrip!(conn, req)
            @test res.status == 200
            @test isempty(_read_all_h2_server(res.body))
        end
        @test closed_body[] !== nothing
        @test empty_body[] !== nothing
        @test HT.body_closed(closed_body[]::HT.BytesBody)
        @test HT.body_closed(empty_body[]::HT.BytesBody)
    finally
        close(conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server peeraddr exposes the client socket address" begin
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
    conn = HT.connect_h2!(address; secure = false)
    try
        req = HT.Request("GET", "/"; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
        res = HT.h2_roundtrip!(conn, req)
        @test res.status == 200
        addr = take!(captured)
        @test addr isa NC.SocketAddr
        @test addr.ip == (0x7f, 0x00, 0x00, 0x01)
        @test addr.port > 0
    finally
        close(conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server resets a stream whose handler breaks its Content-Length" begin
    server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
        _ = HT.startread(stream)
        HT.setheader(stream, "Content-Length", "5")
        HT.startwrite(stream)
        write(stream, "hi")
        return nothing
    end
    address = HT.server_addr(server)
    conn = HT.connect_h2!(address; secure = false)
    try
        req = HT.Request("GET", "/"; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
        # The reset can arrive before or after the response head.
        err = try
            _read_all_h2_server(HT.h2_roundtrip!(conn, req).body)
            nothing
        catch caught
            caught
        end
        # The head has gone out, so the server error is a stream reset rather than a 500.
        @test err isa HT.H2StreamResetError
        @test HT._h2_error_code_name(err.error_code) == "INTERNAL_ERROR"
    finally
        close(conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server writes vector responses with trailers" begin
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
        _ = request
        trailers = HT.Headers()
        HT.setheader(trailers, "X-Trailer", "done")
        return HT.Response(200, UInt8[0x6f, 0x6b]; trailers = trailers, content_length = 2, proto_major = 2, proto_minor = 0)
    end
    address = HT.server_addr(server)
    conn, reader = _open_raw_h2_server_conn(address)
    encoder = HT.Encoder()
    decoder = HT.Decoder()
    try
        _write_h2_server_request_headers!(conn, encoder, UInt32(1), address, "/vector-trailers")
        headers_frame, header_block, _ = _read_h2_server_header_block!(conn, reader)
        decoded_headers = HT.decode_header_block(decoder, header_block)
        @test any(field -> field.name == ":status" && field.value == "200", decoded_headers)
        @test !headers_frame.end_stream

        data_frame = _read_h2_server_frame!(conn, reader)
        while data_frame isa HT.WindowUpdateFrame || data_frame isa HT.SettingsFrame || data_frame isa HT.PingFrame
            data_frame = _read_h2_server_frame!(conn, reader)
        end
        @test data_frame isa HT.DataFrame
        @test String((data_frame::HT.DataFrame).data) == "ok"
        @test !(data_frame::HT.DataFrame).end_stream

        trailer_frame, trailer_block, _ = _read_h2_server_header_block!(conn, reader)
        decoded_trailers = HT.decode_header_block(decoder, trailer_block)
        @test any(field -> field.name == "x-trailer" && field.value == "done", decoded_trailers)
        @test trailer_frame.end_stream
    finally
        HTTP.@try_ignore NC.close(conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server servecontent supports ranges and conditionals" begin
    payload = collect(codeunits("abcdef"))
    modtime = Dates.DateTime(2024, 1, 2, 3, 4, 5)
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            return HT.servecontent(request, payload; name = "demo.txt", etag = "\"v1\"", modtime = modtime)
        end
    address = HT.server_addr(server)
    conn = HT.connect_h2!(address; secure = false)
    try
        range_headers = HT.Headers()
        HT.setheader(range_headers, "Range", "bytes=2-4")
        range_req = HT.Request("GET", "/"; host = address, headers = range_headers, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
        range_res = HT.h2_roundtrip!(conn, range_req)
        @test range_res.status == 206
        @test HT.header(range_res.headers, "Content-Range") == "bytes 2-4/6"
        @test HT.header(range_res.headers, "Content-Length") == "3"
        @test String(_read_all_h2_server(range_res.body)) == "cde"

        none_match_headers = HT.Headers()
        HT.setheader(none_match_headers, "If-None-Match", "\"v1\"")
        none_match_req = HT.Request("GET", "/"; host = address, headers = none_match_headers, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
        none_match_res = HT.h2_roundtrip!(conn, none_match_req)
        @test none_match_res.status == 304
        @test isempty(_read_all_h2_server(none_match_res.body))
    finally
        close(conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server fileserver serves files and redirects canonically" begin
    mktempdir() do dir
        write(joinpath(dir, "hello.txt"), "hello world")
        docs_dir = joinpath(dir, "docs")
        mkpath(docs_dir)
        write(joinpath(docs_dir, "index.html"), "<p>docs</p>")

        server = HT.serve!(HT.fileserver(dir; etag = :weak_stat), "127.0.0.1", 0; listenany = true)
        address = HT.server_addr(server)
        conn = HT.connect_h2!(address; secure = false)
        try
            range_headers = HT.Headers()
            HT.setheader(range_headers, "Range", "bytes=6-10")
            range_req = HT.Request("GET", "/hello.txt"; host = address, headers = range_headers, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
            range_res = HT.h2_roundtrip!(conn, range_req)
            @test range_res.status == 206
            @test HT.header(range_res.headers, "Content-Range") == "bytes 6-10/11"
            @test !isempty(HT.header(range_res.headers, "ETag", ""))
            @test String(_read_all_h2_server(range_res.body)) == "world"

            redirect_req = HT.Request("GET", "/docs"; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
            redirect_res = HT.h2_roundtrip!(conn, redirect_req)
            @test redirect_res.status == 301
            @test HT.header(redirect_res.headers, "Location") == "/docs/"
            @test isempty(_read_all_h2_server(redirect_res.body))

            index_req = HT.Request("GET", "/docs/"; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
            index_res = HT.h2_roundtrip!(conn, index_req)
            @test index_res.status == 200
            @test String(_read_all_h2_server(index_res.body)) == "<p>docs</p>"
        finally
            close(conn)
            HT.forceclose(server)
            HTTP.@try_ignore wait(server.serve_task::Task)
        end
    end
end

@testset "HTTP/2 server fileserver supports SPA fallback" begin
    mktempdir() do dir
        write(joinpath(dir, "index.html"), "<p>shell</p>")
        assets_dir = joinpath(dir, "assets")
        mkpath(assets_dir)
        write(joinpath(assets_dir, "app.js"), "console.log('ok');")

        server = HT.serve!(HT.fileserver(dir; spa_fallback = "index.html"), "127.0.0.1", 0; listenany = true)
        address = HT.server_addr(server)
        conn = HT.connect_h2!(address; secure = false)
        try
            route_req = HT.Request("GET", "/gallery"; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
            route_res = HT.h2_roundtrip!(conn, route_req)
            @test route_res.status == 200
            @test String(_read_all_h2_server(route_res.body)) == "<p>shell</p>"

            asset_req = HT.Request("GET", "/assets/app.js"; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
            asset_res = HT.h2_roundtrip!(conn, asset_req)
            @test asset_res.status == 200
            @test String(_read_all_h2_server(asset_res.body)) == "console.log('ok');"

            missing_asset_req = HT.Request("GET", "/assets/missing.js"; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
            missing_asset_res = HT.h2_roundtrip!(conn, missing_asset_req)
            @test missing_asset_res.status == 404
            @test isempty(_read_all_h2_server(missing_asset_res.body))

            dotted_route_req = HT.Request("GET", "/gallery.v2"; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
            dotted_route_res = HT.h2_roundtrip!(conn, dotted_route_req)
            @test dotted_route_res.status == 404
            @test isempty(_read_all_h2_server(dotted_route_res.body))
        finally
            close(conn)
            HT.forceclose(server)
            HTTP.@try_ignore wait(server.serve_task::Task)
        end
    end
end

@testset "HTTP/2 server request handler timeout middleware" begin
    slow_started = Channel{HT.RequestContext}(1)
    release_slow = Channel{Nothing}(1)
    slow_handler = HT.Handlers.handlertimeout(1.0e-9)(request -> begin
        put!(slow_started, HT.get_request_context(request))
        take!(release_slow)
        return HT.Response(200, HT.BytesBody(UInt8[0x6c, 0x61, 0x74, 0x65]); content_length = 4, proto_major = 2, proto_minor = 0)
    end)
    fast_handler = HT.Handlers.handlertimeout(60.0)(request -> begin
        _ = request
        return HT.Response(200, HT.BytesBody(UInt8[0x6f, 0x6b]); content_length = 2, proto_major = 2, proto_minor = 0)
    end)
    handler = request -> request.target == "/fast" ? fast_handler(request) : slow_handler(request)
    server = HT.serve!(handler, "127.0.0.1", 0; listenany = true)
    address = HT.server_addr(server)
    conn = HT.connect_h2!(address; secure = false)
    try
        slow_req = HT.Request("GET", "/slow"; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
        slow_res = HT.h2_roundtrip!(conn, slow_req)
        @test slow_res.status == 503
        @test String(_read_all_h2_server(slow_res.body)) == "handler timed out"
        slow_context = take!(slow_started)
        @test HT.canceled(slow_context)
        put!(release_slow, nothing)

        fast_req = HT.Request("GET", "/fast"; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
        fast_res = HT.h2_roundtrip!(conn, fast_req)
        @test fast_res.status == 200
        @test String(_read_all_h2_server(fast_res.body)) == "ok"
    finally
        close(conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server cancels the request context of a reset or disconnected stream" begin
    contexts = Channel{HT.RequestContext}(2)
    release = Channel{Nothing}(2)
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
        put!(contexts, HT.get_request_context(request))
        take!(release)
        return HT.Response(200)
    end
    address = HT.server_addr(server)
    conn = nothing
    try
        conn, reader = _open_raw_h2_server_conn(address)
        encoder = HT.Encoder()
        _write_h2_server_request_headers!(conn::NC.Conn, encoder, UInt32(1), address, "/reset")
        reset_context = take!(contexts)
        _write_frame_h2_server_raw!(conn::NC.Conn, HT.RSTStreamFrame(UInt32(1), HT._H2_ERROR_CANCEL))
        # The server handles frames in order, so this ACK follows the reset.
        _write_frame_h2_server_raw!(conn::NC.Conn, HT.PingFrame(false, ntuple(UInt8, 8)))
        _read_h2_server_frame_until!(conn::NC.Conn, reader, f -> f isa HT.PingFrame && (f::HT.PingFrame).ack)
        @test HT.canceled(reset_context)

        _write_h2_server_request_headers!(conn::NC.Conn, encoder, UInt32(3), address, "/disconnect")
        closed_context = take!(contexts)
        @test !HT.canceled(closed_context)
        NC.close(conn::NC.Conn)
        # The server stops tracking the connection after it fails its streams.
        while !isempty(HT._server_conns(server))
            yield()
        end
        @test HT.canceled(closed_context)
    finally
        put!(release, nothing)
        put!(release, nothing)
        conn === nothing || HTTP.@try_ignore NC.close(conn::NC.Conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 stream reset keeps a handler's own earlier cancel" begin
    contexts = Channel{HT.RequestContext}(1)
    release = Channel{Nothing}(1)
    callback_runs = Threads.Atomic{Int}(0)
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
        context = HT.get_request_context(request)
        HT._on_cancel!(context, () -> (Threads.atomic_add!(callback_runs, 1); nothing))
        HT.cancel!(context; message = "handler gave up")
        put!(contexts, context)
        take!(release)
        return HT.Response(200)
    end
    address = HT.server_addr(server)
    conn = nothing
    try
        conn, reader = _open_raw_h2_server_conn(address)
        _write_h2_server_request_headers!(conn::NC.Conn, HT.Encoder(), UInt32(1), address, "/give-up")
        context = take!(contexts)
        _write_frame_h2_server_raw!(conn::NC.Conn, HT.RSTStreamFrame(UInt32(1), HT._H2_ERROR_CANCEL))
        # The server handles frames in order, so this ACK follows the reset.
        _write_frame_h2_server_raw!(conn::NC.Conn, HT.PingFrame(false, ntuple(UInt8, 8)))
        _read_h2_server_frame_until!(conn::NC.Conn, reader, f -> f isa HT.PingFrame && (f::HT.PingFrame).ack)
        @test HT._cancel_message(context) == "handler gave up"
        @test callback_runs[] == 1
    finally
        put!(release, nothing)
        conn === nothing || HTTP.@try_ignore NC.close(conn::NC.Conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 stream reset does not wait on a proxied request's upstream writes" begin
    # The upstream answers the handshake, then reports the RST_STREAM that the
    # proxied request sends it once canceled.
    upstream_listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    upstream_address = ND.join_host_port("127.0.0.1", Int((NC.addr(upstream_listener)::NC.SocketAddrV4).port))
    upstream_reset = Channel{UInt32}(1)
    upstream_task = errormonitor(Threads.@spawn begin
        upstream = NC.accept(upstream_listener)
        try
            upstream_reader = HT._ConnReader(upstream)
            readbytes!(upstream_reader, Vector{UInt8}(undef, length(HT._H2_PREFACE)))
            _write_frame_h2_server_raw!(upstream, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
            reset = _read_h2_server_frame_until!(upstream, upstream_reader, f -> f isa HT.RSTStreamFrame)
            put!(upstream_reset, (reset::HT.RSTStreamFrame).error_code)
        finally
            NC.close(upstream)
        end
    end)
    client = HT.Client()
    contexts = Channel{HT.RequestContext}(1)
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
        context = HT.get_request_context(request)
        put!(contexts, context)
        HTTP.@try_ignore HT.get("http://$(upstream_address)/proxied"; protocol = :h2, client = client, retry = false, context = context)
        return HT.Response(200)
    end
    address = HT.server_addr(server)
    conn = nothing
    upstream_conn = nothing
    try
        conn, reader = _open_raw_h2_server_conn(address)
        _write_h2_server_request_headers!(conn::NC.Conn, HT.Encoder(), UInt32(1), address, "/proxy")
        context = take!(contexts)
        # The proxied request is in flight once it registers its cancel callback.
        while lock(() -> isempty(HT._cancel_callbacks!(context).list), HT._cancel_callbacks!(context).lock)
            yield()
        end
        upstream_conn = lock(() -> only(only(values(client.h2_conns))), client.h2_lock)
        # Holding the upstream write lock stands in for an upload stuck on a full socket.
        lock((upstream_conn::HT.H2Connection).write_lock)
        _write_frame_h2_server_raw!(conn::NC.Conn, HT.RSTStreamFrame(UInt32(1), HT._H2_ERROR_CANCEL))
        _write_frame_h2_server_raw!(conn::NC.Conn, HT.PingFrame(false, ntuple(UInt8, 8)))
        # The server handles frames in order, so this ACK follows the reset.
        _read_h2_server_frame_until!(conn::NC.Conn, reader, f -> f isa HT.PingFrame && (f::HT.PingFrame).ack)
        @test HT.canceled(context)
        unlock((upstream_conn::HT.H2Connection).write_lock)
        upstream_conn = nothing
        @test take!(upstream_reset) == HT._H2_ERROR_CANCEL
    finally
        upstream_conn === nothing || unlock((upstream_conn::HT.H2Connection).write_lock)
        conn === nothing || HTTP.@try_ignore NC.close(conn::NC.Conn)
        close(client)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
        HTTP.@try_ignore NC.close(upstream_listener)
        HTTP.@try_ignore wait(upstream_task)
    end
end

@testset "HTTP/2 ordinary handlers reject oversized buffered request bodies" begin
    called = Channel{Bool}(1)
    server = HT.serve!("127.0.0.1", 0; listenany = true, max_body_bytes = 4) do request
            _ = request
            put!(called, true)
            return HT.Response(200, HT.BytesBody(collect(codeunits("handler ran"))); content_length = 11, proto_major = 2, proto_minor = 0)
        end
    address = HT.server_addr(server)
    conn = nothing
    try
        conn, reader = _open_raw_h2_server_conn(address)
        encoder = HT.Encoder()
        decoder = HT.Decoder()
        headers = HT.HeaderField[HT.HeaderField("content-length", "5", false)]
        _write_h2_server_request_headers!(conn::NC.Conn, encoder, UInt32(1), address, "/too-large"; method = "POST", headers = headers, end_stream = false)
        headers_frame, header_block, _ = _read_h2_server_header_block!(conn::NC.Conn, reader)
        @test (headers_frame::HT.HeadersFrame).stream_id == UInt32(1)
        decoded_headers = HT.decode_header_block(decoder, header_block)
        @test any(field -> field.name == ":status" && field.value == "413", decoded_headers)
        @test !isready(called)
    finally
        conn === nothing || HTTP.@try_ignore NC.close(conn::NC.Conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server accepts legal request trailers" begin
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            buf = Vector{UInt8}(undef, 8)
            body_bytes = UInt8[]
            while true
                n = HT.body_read!(request.body, buf)
                n == 0 && break
                append!(body_bytes, @view(buf[1:n]))
            end
            body = String(body_bytes)
            trailer = HT.header(request.trailers, "X-Trailer", "")
            payload = collect(codeunits(body * "|" * trailer))
            return HT.Response(200, HT.BytesBody(payload); content_length = length(payload), proto_major = 2, proto_minor = 0)
        end
    address = HT.server_addr(server)
    conn, reader = _open_raw_h2_server_conn(address)
    encoder = HT.Encoder()
    decoder = HT.Decoder()
    try
        _write_h2_server_request_headers!(conn, encoder, UInt32(1), address, "/trailers"; method = "POST", end_stream = false)
        _write_frame_h2_server_raw!(conn, HT.DataFrame(UInt32(1), false, collect(codeunits("ok"))))
        trailer_block = HT.encode_header_block(encoder, HT.HeaderField[HT.HeaderField("x-trailer", "done", false)])
        _write_frame_h2_server_raw!(conn, HT.HeadersFrame(UInt32(1), true, true, trailer_block))
        headers_frame, header_block, _ = _read_h2_server_header_block!(conn, reader)
        decoded_headers = HT.decode_header_block(decoder, header_block)
        @test any(field -> field.name == ":status" && field.value == "200", decoded_headers)
        data_frame = _read_h2_server_frame!(conn, reader)
        while data_frame isa HT.WindowUpdateFrame || data_frame isa HT.SettingsFrame || data_frame isa HT.PingFrame
            data_frame = _read_h2_server_frame!(conn, reader)
        end
        @test data_frame isa HT.DataFrame
        @test String((data_frame::HT.DataFrame).data) == "ok|done"
        @test (data_frame::HT.DataFrame).end_stream
    finally
        HTTP.@try_ignore NC.close(conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 stream handler sees request trailers" begin
    # The trailers are sent only once the handler runs, after its stream exists.
    started = Channel{Bool}(1)
    seen = Channel{String}(1)
    server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
        req = HT.startread(stream)
        put!(started, true)
        _ = read(stream)
        put!(seen, HT.header(req.trailers, "X-Trailer", "none"))
        HT.setstatus(stream, 200)
        HT.startwrite(stream)
        return nothing
    end
    address = HT.server_addr(server)
    conn, _ = _open_raw_h2_server_conn(address)
    encoder = HT.Encoder()
    try
        _write_h2_server_request_headers!(conn, encoder, UInt32(1), address, "/trailers"; method = "POST", end_stream = false)
        _write_frame_h2_server_raw!(conn, HT.DataFrame(UInt32(1), false, collect(codeunits("ok"))))
        take!(started)
        trailer_block = HT.encode_header_block(encoder, HT.HeaderField[HT.HeaderField("x-trailer", "done", false)])
        _write_frame_h2_server_raw!(conn, HT.HeadersFrame(UInt32(1), true, true, trailer_block))
        @test take!(seen) == "done"
    finally
        HTTP.@try_ignore NC.close(conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server receives many request trailers split across CONTINUATION frames" begin
    # A client picks how many trailer fields it sends, up to the server's
    # `max_header_bytes`, so the server copies them in one pass: wire order,
    # and the repeated name below stays its own entry, as over HTTP/1. The
    # block spans many CONTINUATION frames, and END_STREAM on its HEADERS
    # frame must not end the body before the block is decoded, or the handler
    # sees no trailers.
    n = 60_000
    fields = [HT.HeaderField("x-t$(i)", string(i), false) for i in 1:n]
    push!(fields, HT.HeaderField("x-t1", "again", false))
    received = Channel{Vector{Pair{String,String}}}(1)
    server = HT.serve!("127.0.0.1", 0; listenany = true, max_header_bytes = 16 * 1024 * 1024) do request
            buf = Vector{UInt8}(undef, 8)
            while HT.body_read!(request.body, buf) > 0
            end
            put!(received, collect(request.trailers))
            return HT.Response(200, HT.BytesBody(UInt8[]); content_length = 0, proto_major = 2, proto_minor = 0)
        end
    address = HT.server_addr(server)
    conn, reader = _open_raw_h2_server_conn(address)
    encoder = HT.Encoder()
    decoder = HT.Decoder()
    try
        _write_h2_server_request_headers!(conn, encoder, UInt32(1), address, "/many-trailers"; method = "POST", end_stream = false)
        _write_frame_h2_server_raw!(conn, HT.DataFrame(UInt32(1), false, collect(codeunits("ok"))))
        chunks = [collect(chunk) for chunk in Iterators.partition(HT.encode_header_block(encoder, fields), 16_384)]
        @test length(chunks) > 1
        _write_frame_h2_server_raw!(conn, HT.HeadersFrame(UInt32(1), true, false, chunks[1]))
        for i in 2:length(chunks)
            _write_frame_h2_server_raw!(conn, HT.ContinuationFrame(UInt32(1), i == length(chunks), chunks[i]))
        end
        trailers = take!(received)
        @test length(trailers) == n + 1
        @test trailers[1] == ("X-T1" => "1")
        @test trailers[n] == ("X-T$(n)" => string(n))
        @test trailers[end] == ("X-T1" => "again")
        _, header_block, _ = _read_h2_server_header_block!(conn, reader)
        @test any(field -> field.name == ":status" && field.value == "200", HT.decode_header_block(decoder, header_block))
    finally
        HTTP.@try_ignore NC.close(conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server rejects invalid request trailer pseudo-headers" begin
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            _ = request
            return HT.Response(200, HT.BytesBody(UInt8[0x6f, 0x6b]); content_length = 2, proto_major = 2, proto_minor = 0)
        end
    address = HT.server_addr(server)
    conn = nothing
    try
        conn, reader = _open_raw_h2_server_conn(address)
        encoder = HT.Encoder()
        _write_h2_server_request_headers!(conn, encoder, UInt32(1), address, "/bad-trailer"; end_stream = false)
        bad_trailer_block = HT.encode_header_block(encoder, HT.HeaderField[HT.HeaderField(":path", "/oops", false)])
        _write_frame_h2_server_raw!(conn, HT.HeadersFrame(UInt32(1), true, true, bad_trailer_block))
        saw_goaway = false
        saw_exception = false
        goaway_error_code = UInt32(0)
        while true
            frame_or_err = try
                HT.read_frame!(reader)
            catch err
                err
            end
            if frame_or_err isa HT.GoAwayFrame
                saw_goaway = true
                goaway_error_code = (frame_or_err::HT.GoAwayFrame).error_code
                break
            end
            if frame_or_err isa Exception
                saw_exception = true
                break
            end
        end
        @test saw_goaway || saw_exception
        saw_goaway && @test goaway_error_code == UInt32(0x1)
    finally
        conn === nothing || HTTP.@try_ignore NC.close(conn::NC.Conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server fragments large response headers" begin
    large_value = repeat("h", 50_000)
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            _ = request
            headers = HT.Headers()
            HT.setheader(headers, "X-Large", large_value)
            return HT.Response(200, HT.EmptyBody(); headers = headers, content_length = 0, proto_major = 2, proto_minor = 0)
        end
    address = HT.server_addr(server)
    conn, reader = _open_raw_h2_server_conn(address)
    encoder = HT.Encoder()
    decoder = HT.Decoder()
    try
        _write_h2_server_request_headers!(conn, encoder, UInt32(1), address, "/large-headers")
        headers_frame, fragments, frames = _read_h2_server_header_block!(conn, reader)
        @test headers_frame.end_stream
        @test !headers_frame.end_headers
        @test count(frame -> frame isa HT.ContinuationFrame, frames) > 0
        decoded = HT.decode_header_block(decoder, fragments)
        @test any(field -> field.name == ":status" && field.value == "200", decoded)
        @test any(field -> field.name == "x-large" && field.value == large_value, decoded)
    finally
        HTTP.@try_ignore NC.close(conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server fragments large response trailers" begin
    large_trailer = repeat("t", 50_000)
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            _ = request
            trailers = HT.Headers()
            HT.setheader(trailers, "X-Large-Trailer", large_trailer)
            body = HT.BytesBody(collect(codeunits("ok")))
            return HT.Response(200, body; trailers = trailers, content_length = 2, proto_major = 2, proto_minor = 0)
        end
    address = HT.server_addr(server)
    conn, reader = _open_raw_h2_server_conn(address)
    encoder = HT.Encoder()
    decoder = HT.Decoder()
    try
        _write_h2_server_request_headers!(conn, encoder, UInt32(1), address, "/large-trailers")
        headers_frame, header_block, _ = _read_h2_server_header_block!(conn, reader)
        decoded_headers = HT.decode_header_block(decoder, header_block)
        @test any(field -> field.name == ":status" && field.value == "200", decoded_headers)
        data_frame = _read_h2_server_frame!(conn, reader)
        @test data_frame isa HT.DataFrame
        @test !(data_frame::HT.DataFrame).end_stream
        @test String((data_frame::HT.DataFrame).data) == "ok"
        trailer_frame, trailer_block, trailer_frames = _read_h2_server_header_block!(conn, reader)
        @test trailer_frame.end_stream
        @test count(frame -> frame isa HT.ContinuationFrame, trailer_frames) > 0
        decoded_trailers = HT.decode_header_block(decoder, trailer_block)
        @test any(field -> field.name == "x-large-trailer" && field.value == large_trailer, decoded_trailers)
    finally
        HTTP.@try_ignore NC.close(conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server reuses HPACK encoder state across responses" begin
    repeated_value = repeat("r", 512)
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            _ = request
            headers = HT.Headers()
            HT.setheader(headers, "X-Reused", repeated_value)
            return HT.Response(200, HT.EmptyBody(); headers = headers, content_length = 0, proto_major = 2, proto_minor = 0)
        end
    address = HT.server_addr(server)
    conn, reader = _open_raw_h2_server_conn(address)
    encoder = HT.Encoder()
    decoder = HT.Decoder()
    try
        _write_h2_server_request_headers!(conn, encoder, UInt32(1), address, "/one")
        _, block1, _ = _read_h2_server_header_block!(conn, reader)
        _ = HT.decode_header_block(decoder, block1)
        _write_h2_server_request_headers!(conn, encoder, UInt32(3), address, "/two")
        _, block2, _ = _read_h2_server_header_block!(conn, reader)
        decoded2 = HT.decode_header_block(decoder, block2)
        @test any(field -> field.name == "x-reused" && field.value == repeated_value, decoded2)
        @test length(block2) < length(block1)
    finally
        HTTP.@try_ignore NC.close(conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server honors peer header table size settings" begin
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            _ = request
            headers = HT.Headers()
            HT.setheader(headers, "X-Reused", "same")
            return HT.Response(200, HT.EmptyBody(); headers = headers, content_length = 0, proto_major = 2, proto_minor = 0)
        end
    address = HT.server_addr(server)
    conn, reader = _open_raw_h2_server_conn(address; settings = Pair{UInt16, UInt32}[UInt16(0x1) => UInt32(0)])
    encoder = HT.Encoder()
    decoder = HT.Decoder()
    try
        _write_h2_server_request_headers!(conn, encoder, UInt32(1), address, "/one")
        _, block1, _ = _read_h2_server_header_block!(conn, reader)
        decoded1 = HT.decode_header_block(decoder, block1)
        @test any(field -> field.name == "x-reused" && field.value == "same", decoded1)
        @test isempty(decoder.table.entries)

        _write_h2_server_request_headers!(conn, encoder, UInt32(3), address, "/two")
        _, block2, _ = _read_h2_server_header_block!(conn, reader)
        decoded2 = HT.decode_header_block(decoder, block2)
        @test any(field -> field.name == "x-reused" && field.value == "same", decoded2)
        @test isempty(decoder.table.entries)
    finally
        HTTP.@try_ignore NC.close(conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server clamps peer header table size settings" begin
    send_state = HT._H2SendWindowState()
    HT._apply_h2_peer_settings!(
        send_state,
        ReentrantLock(),
        Pair{UInt16,UInt32}[UInt16(0x1) => typemax(UInt32), UInt16(0x6) => typemax(UInt32)],
    )
    @test send_state.header_encoder.max_table_size_limit == HT._MAX_ENCODER_DYNAMIC_TABLE_SIZE
    @test send_state.header_encoder.table.max_size == HT._MAX_ENCODER_DYNAMIC_TABLE_SIZE
    # 2^32 - 1 fits a 64-bit Int; a 32-bit Int holds it as typemax(Int).
    @test send_state.peer_max_header_list_size == (Sys.WORD_SIZE == 64 ? 4_294_967_295 : typemax(Int))
end

@testset "HTTP/2 server accepts duplicate peer settings in order" begin
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            payload = collect(codeunits("dup:" * request.target))
            return HT.Response(200, HT.BytesBody(payload); content_length = length(payload), proto_major = 2, proto_minor = 0)
        end
    address = HT.server_addr(server)
    conn, reader = _open_raw_h2_server_conn(address; settings = Pair{UInt16, UInt32}[
        UInt16(0x5) => UInt32(32_768),
        UInt16(0x5) => UInt32(16_384),
    ])
    encoder = HT.Encoder()
    decoder = HT.Decoder()
    try
        _write_h2_server_request_headers!(conn, encoder, UInt32(1), address, "/dup-settings")
        headers_frame = _read_h2_server_frame!(conn, reader)
        @test headers_frame isa HT.HeadersFrame
        decoded_headers = HT.decode_header_block(decoder, (headers_frame::HT.HeadersFrame).header_block_fragment)
        @test any(field -> field.name == ":status" && field.value == "200", decoded_headers)
        data_frame = _read_h2_server_frame!(conn, reader)
        @test data_frame isa HT.DataFrame
        @test String((data_frame::HT.DataFrame).data) == "dup:/dup-settings"
    finally
        HTTP.@try_ignore NC.close(conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server router request handlers work" begin
    router = HT.Router()
    HT.register!(router, "GET", "/router/{name}", req -> begin
            payload = collect(codeunits("router:" * HT.getparam(req, "name")))
            return HT.Response(200, HT.BytesBody(payload); content_length = length(payload), proto_major = 2, proto_minor = 0)
        end)
    seen_buffered = Channel{Bool}(1)
    HT.register!(router, "POST", "/echo", req -> begin
            put!(seen_buffered, req.body isa HT.BytesBody)
            payload = String(req.body)
            return HT.Response(200, HT.BytesBody(collect(codeunits(payload))); content_length = ncodeunits(payload), proto_major = 2, proto_minor = 0)
        end)
    server = HT.serve!(router, "127.0.0.1", 0; listenany = true)
    address = HT.server_addr(server)
    conn = HT.connect_h2!(address; secure = false)
    try
        ok_req = HT.Request("GET", "/router/alex?debug=1"; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
        ok_res = HT.h2_roundtrip!(conn, ok_req)
        @test ok_res.status == 200
        @test String(_read_all_h2_server(ok_res.body)) == "router:alex"

        wrong_method = HT.Request("POST", "/router/alex"; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
        wrong_method_res = HT.h2_roundtrip!(conn, wrong_method)
        @test wrong_method_res.status == 405

        echo_payload = collect(codeunits("echo"))
        echo_req = HT.Request("POST", "/echo"; host = address, body = HT.BytesBody(echo_payload), content_length = length(echo_payload), proto_major = 2, proto_minor = 0)
        echo_res = HT.h2_roundtrip!(conn, echo_req)
        @test echo_res.status == 200
        @test String(_read_all_h2_server(echo_res.body)) == "echo"
        @test take!(seen_buffered)

        missing_req = HT.Request("GET", "/missing"; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
        missing_res = HT.h2_roundtrip!(conn, missing_req)
        @test missing_res.status == 404
    finally
        close(conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server stream handlers work and suppress HEAD bodies" begin
    server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
        request = HT.startread(stream)
        body = String(read(stream))
        if request.target == "/no-content-trailers"
            HT.setstatus(stream, 204)
            HT.addtrailer(stream, "X-Trailer" => "done")
        else
            HT.setstatus(stream, 200)
        end
        HT.setheader(stream, "Content-Type", "text/plain")
        HT.startwrite(stream)
        write(stream, isempty(body) ? "ok" : body)
        return nothing
    end
    address = HT.server_addr(server)
    conn = HT.connect_h2!(address; secure = false)
    try
        get_req = HT.Request("GET", "/stream"; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
        get_res = HT.h2_roundtrip!(conn, get_req)
        @test get_res.status == 200
        @test String(_read_all_h2_server(get_res.body)) == "ok"

        post_payload = collect(codeunits("echo"))
        post_req = HT.Request("POST", "/echo"; host = address, body = HT.BytesBody(post_payload), content_length = length(post_payload), proto_major = 2, proto_minor = 0)
        post_res = HT.h2_roundtrip!(conn, post_req)
        @test post_res.status == 200
        @test String(_read_all_h2_server(post_res.body)) == "echo"

        head_req = HT.Request("HEAD", "/head"; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
        head_res = HT.h2_roundtrip!(conn, head_req)
        @test head_res.status == 200
        @test isempty(_read_all_h2_server(head_res.body))

        no_content_req = HT.Request("GET", "/no-content-trailers"; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
        no_content_res = HT.h2_roundtrip!(conn, no_content_req)
        @test no_content_res.status == 204
        @test isempty(_read_all_h2_server(no_content_res.body))
        @test HT.header(no_content_res.trailers, "X-Trailer") == "done"
    finally
        close(conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server stream handlers keep an explicit Content-Length for HEAD" begin
    server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
        request = HT.startread(stream)
        HT.setheader(stream, "Content-Length" => "5")
        HT.setstatus(stream, 200)
        if request.method == "HEAD"
            HT.startwrite(stream)
        else
            write(stream, "hello")
        end
        return nothing
    end
    address = HT.server_addr(server)
    conn = HT.connect_h2!(address; secure = false)
    try
        get_req = HT.Request("GET", "/sized"; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
        get_res = HT.h2_roundtrip!(conn, get_req)
        @test get_res.status == 200
        @test HT.header(get_res.headers, "Content-Length") == "5"
        @test String(_read_all_h2_server(get_res.body)) == "hello"

        head_req = HT.Request("HEAD", "/sized"; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
        head_res = HT.h2_roundtrip!(conn, head_req)
        @test head_res.status == 200
        @test HT.header(head_res.headers, "Content-Length") == "5"
        @test isempty(_read_all_h2_server(head_res.body))
    finally
        close(conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 streamhandler sends Content-Length for HEAD" begin
    # The suppressed body is not a body shorter than its Content-Length.
    logger = Test.TestLogger()
    server = Base.CoreLogging.with_logger(logger) do
        HT.listen!(HT.streamhandler(request -> HT.Response(200, "hello")), "127.0.0.1", 0; listenany = true)
    end
    address = HT.server_addr(server)
    conn = HT.connect_h2!(address; secure = false)
    try
        head_req = HT.Request("HEAD", "/"; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
        head_res = HT.h2_roundtrip!(conn, head_req)
        @test head_res.status == 200
        @test HT.header(head_res.headers, "Content-Length") == "5"
        @test isempty(_read_all_h2_server(head_res.body))
    finally
        close(conn)
        # Graceful close returns once the connection, and its logging, is done.
        close(server)
    end
    @test isempty(logger.logs)
end

@testset "HTTP/2 HEAD responses send only the GET body's Content-Length" for start in (HT.serve!, (h, args...; kw...) -> HT.listen!(HT.streamhandler(h), args...; kw...))
    # As over HTTP/1: an empty HEAD body says nothing about the GET body (#1581).
    server = start("127.0.0.1", 0; listenany = true) do request
        head = request.method == "HEAD"
        request.target == "/explicit" && return HT.Response(200, ["Content-Length" => "5"], head ? UInt8[] : Vector{UInt8}("hello"))
        return HT.Response(200, head ? "" : "hello")
    end
    address = HT.server_addr(server)
    conn = HT.connect_h2!(address; secure = false)
    try
        for (target, expected) in (("/explicit", "5"), ("/empty", nothing))
            head_req = HT.Request("HEAD", target; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
            head_res = HT.h2_roundtrip!(conn, head_req)
            @test head_res.status == 200
            @test (HT.hasheader(head_res.headers, "Content-Length") ? HT.header(head_res.headers, "Content-Length") : nothing) == expected
            @test isempty(_read_all_h2_server(head_res.body))
        end
    finally
        close(conn)
        close(server)
    end
end

@testset "HTTP/2 server stream handlers flush DATA before handler return" begin
    first_written = Channel{Nothing}(1)
    release = Channel{Nothing}(1)
    server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
        _ = HT.startread(stream)
        HT.setstatus(stream, 200)
        HT.setheader(stream, "Content-Type", "text/plain")
        HT.startwrite(stream)
        write(stream, "first")
        put!(first_written, nothing)
        take!(release)
        write(stream, "second")
        return nothing
    end
    address = HT.server_addr(server)
    conn = nothing
    try
        conn, reader = _open_raw_h2_server_conn(address)
        encoder = HT.Encoder()
        decoder = HT.Decoder()
        _write_h2_server_request_headers!(conn::NC.Conn, encoder, UInt32(1), address, "/streaming")
        take!(first_written)

        headers_frame, header_block, _ = _read_h2_server_header_block!(conn, reader)
        first_data = _read_h2_server_data_frame!(conn, reader)

        decoded_headers = HT.decode_header_block(decoder, header_block)
        first_payload = copy(first_data.data)
        @test any(field -> field.name == ":status" && field.value == "200", decoded_headers)
        @test String(copy(first_payload)) == "first"
        @test !first_data.end_stream

        put!(release, nothing)
        body = first_payload
        while true
            frame = _read_h2_server_data_frame!(conn, reader)
            append!(body, frame.data)
            frame.end_stream && break
        end
        @test String(body) == "firstsecond"
        @test headers_frame.stream_id == UInt32(1)
    finally
        isready(release) || put!(release, nothing)
        conn === nothing || HTTP.@try_ignore NC.close(conn::NC.Conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server router stream handlers work" begin
    router = HT.Router()
    HT.register!(router, "POST", "/stream/{name}", stream -> begin
            request = HT.startread(stream)
            body = String(read(stream))
            HT.setstatus(stream, 200)
            HT.setheader(stream, "Content-Type", "text/plain")
            write(stream, "router-stream:" * HT.getparam(request, "name") * ":" * body)
            return nothing
        end)
    server = HT.listen!(router, "127.0.0.1", 0; listenany = true)
    address = HT.server_addr(server)
    conn = HT.connect_h2!(address; secure = false)
    try
        payload = collect(codeunits("echo"))
        req = HT.Request("POST", "/stream/sam?debug=1"; host = address, body = HT.BytesBody(payload), content_length = length(payload), proto_major = 2, proto_minor = 0)
        res = HT.h2_roundtrip!(conn, req)
        @test res.status == 200
        @test String(_read_all_h2_server(res.body)) == "router-stream:sam:echo"

        wrong_method = HT.Request("GET", "/stream/sam"; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
        wrong_method_res = HT.h2_roundtrip!(conn, wrong_method)
        @test wrong_method_res.status == 405
    finally
        close(conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server request flow control for large uploads" begin
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            total = 0
            buf = Vector{UInt8}(undef, 16 * 1024)
            while true
                n = HT.body_read!(request.body, buf)
                n == 0 && break
                total += n
            end
            payload = collect(codeunits(string(total)))
            return HT.Response(200, HT.BytesBody(payload); content_length = length(payload), proto_major = 2, proto_minor = 0)
        end
    address = HT.server_addr(server)
    conn = HT.connect_h2!(address; secure = false)
    try
        payload = fill(UInt8('u'), 70_000)
        req = HT.Request("POST", "/upload"; host = address, body = HT.BytesBody(payload), content_length = length(payload), proto_major = 2, proto_minor = 0)
        res = HT.h2_roundtrip!(conn, req)
        @test res.status == 200
        @test String(_read_all_h2_server(res.body)) == "70000"
    finally
        close(conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

# Reads frames until `done(frame)`, decoding header blocks to keep `decoder` in
# sync, and returns the connection-level WINDOW_UPDATE credit seen on the way.
function _read_h2_server_conn_credit_until!(reader::IO, decoder::HT.Decoder, done)::Int
    credit = 0
    for _ in 1:64
        frame = HT.read_frame!(reader)
        frame isa HT.HeadersFrame && HT.decode_header_block(decoder, (frame::HT.HeadersFrame).header_block_fragment)
        if frame isa HT.WindowUpdateFrame && (frame::HT.WindowUpdateFrame).stream_id == UInt32(0)
            credit += Int((frame::HT.WindowUpdateFrame).window_size_increment)
        end
        done(frame) && return credit
    end
    error("expected HTTP/2 frame was not found")
end

@testset "HTTP/2 server returns flow-control credit for DATA padding" begin
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
        return HT.Response(200, "got $(length(request.body))")
    end
    address = HT.server_addr(server)
    conn = nothing
    try
        conn, reader = _open_raw_h2_server_conn(address)
        decoder = HT.Decoder()
        _write_h2_server_request_headers!(conn::NC.Conn, HT.Encoder(), UInt32(1), address, "/upload"; method = "POST", end_stream = false)
        # 10 body bytes after a Pad Length octet, then 99 bytes of padding.
        payload = vcat(UInt8[99], fill(UInt8('x'), 10), zeros(UInt8, 99))
        header = HT._encode_header_bytes(HT.FrameHeader(length(payload), HT.FRAME_DATA, HT.FLAG_PADDED | HT.FLAG_END_STREAM, UInt32(1)))
        _write_all_h2_server_raw!(conn::NC.Conn, vcat(header, payload))
        # The server reads this PING after the DATA, so the ACK follows the credit returned for it.
        _write_frame_h2_server_raw!(conn::NC.Conn, HT.PingFrame(false, ntuple(UInt8, 8)))
        credit = 0
        body = UInt8[]
        seen_ack = false
        seen_end = false
        while !(seen_ack && seen_end)
            credit += _read_h2_server_conn_credit_until!(reader, decoder, f -> begin
                f isa HT.PingFrame && (f::HT.PingFrame).ack && (seen_ack = true; return true)
                if f isa HT.DataFrame
                    append!(body, (f::HT.DataFrame).data)
                    (f::HT.DataFrame).end_stream && (seen_end = true; return true)
                end
                return false
            end)
        end
        @test String(body) == "got 10"
        @test credit == length(payload)
    finally
        conn === nothing || HTTP.@try_ignore NC.close(conn::NC.Conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server frees a stream whose handler answers before the body ends" begin
    go = Channel{Nothing}(1)
    answered = Channel{HT.Stream}(1)
    server = HT.listen!("127.0.0.1", 0; listenany = true, max_concurrent_streams = 1) do stream
        request = HT.startread(stream)
        if request.target == "/early"
            take!(go)
            put!(answered, stream)
        end
        write(stream, "ok")
    end
    address = HT.server_addr(server)
    conn = nothing
    try
        conn, reader = _open_raw_h2_server_conn(address)
        encoder = HT.Encoder()
        decoder = HT.Decoder()
        _write_h2_server_request_headers!(conn::NC.Conn, encoder, UInt32(1), address, "/early"; method = "POST", end_stream = false)
        _write_frame_h2_server_raw!(conn::NC.Conn, HT.DataFrame(UInt32(1), false, fill(UInt8('x'), 1000)))
        _write_frame_h2_server_raw!(conn::NC.Conn, HT.PingFrame(false, ntuple(UInt8, 8)))
        # The ACK shows the 1000 bytes are buffered before the handler answers.
        credit = _read_h2_server_conn_credit_until!(reader, decoder, f -> f isa HT.PingFrame && (f::HT.PingFrame).ack)
        put!(go, nothing)
        state = (take!(answered).request_body::HT._H2ServerBody).state
        # The handler leaves the body unread, so the server resets the stream.
        credit += _read_h2_server_conn_credit_until!(reader, decoder,
            f -> f isa HT.RSTStreamFrame && (f::HT.RSTStreamFrame).stream_id == UInt32(1))
        while !lock(() -> state.handler_finished, state.lock)
            yield()
        end
        # This ACK follows everything the finished handler wrote.
        _write_frame_h2_server_raw!(conn::NC.Conn, HT.PingFrame(false, ntuple(UInt8, 8)))
        credit += _read_h2_server_conn_credit_until!(reader, decoder, f -> f isa HT.PingFrame && (f::HT.PingFrame).ack)
        @test credit == 1000
        if credit == 1000
            # The reset stream no longer counts against max_concurrent_streams = 1.
            tracked = only(HT._server_conns(server))
            while HT._conn_state(tracked) != HT._ConnState.IDLE
                yield()
            end
            _write_h2_server_request_headers!(conn::NC.Conn, encoder, UInt32(3), address, "/next")
            @test _read_h2_server_text_response!(conn::NC.Conn, reader, decoder, UInt32(3)) == "ok"
        end
    finally
        conn === nothing || HTTP.@try_ignore NC.close(conn::NC.Conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server rejects DATA beyond the connection receive window" begin
    stashed = Channel{HT.Stream}(1)
    release = Channel{Nothing}(1)
    server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
        HT.startread(stream)
        put!(stashed, stream)
        # Never reads, so no credit goes back to the client.
        take!(release)
    end
    address = HT.server_addr(server)
    conn = nothing
    try
        conn, reader = _open_raw_h2_server_conn(address)
        _write_h2_server_request_headers!(conn::NC.Conn, HT.Encoder(), UInt32(1), address, "/upload"; method = "POST", end_stream = false)
        state = (take!(stashed).request_body::HT._H2ServerBody).state
        # Four full frames are one byte more than the 65535-byte connection window.
        for _ in 1:4
            _write_frame_h2_server_raw!(conn::NC.Conn, HT.DataFrame(UInt32(1), false, fill(UInt8('x'), 16_384)))
        end
        settled() = lock(state.lock) do
            state.cancel_kind != UInt8(HT._H2_SERVER_STREAM_OPEN) || state.received_body_bytes == 4 * 16_384
        end
        while !settled()
            yield()
        end
        closed = lock(() -> state.cancel_kind == UInt8(HT._H2_SERVER_STREAM_CONN_CLOSED), state.lock)
        @test closed
        if closed
            goaway = _read_h2_server_frame_until!(conn::NC.Conn, reader, f -> f isa HT.GoAwayFrame)
            @test (goaway::HT.GoAwayFrame).error_code == HT._H2_ERROR_FLOW_CONTROL
            @test lock(() -> state.received_body_bytes, state.lock) == 3 * 16_384
        end
    finally
        HTTP.@try_ignore put!(release, nothing)
        conn === nothing || HTTP.@try_ignore NC.close(conn::NC.Conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 stream body buffers compact without reallocating" begin
    chunk = rand(UInt8, 16 * 1024)
    dst = similar(chunk)
    # One frame stays buffered while the reader takes one frame per frame that arrives.
    function relay!(state, compact!, rounds)
        for _ in 1:rounds
            append!(state.body, chunk)
            copyto!(dst, 1, state.body, state.body_read_index, length(dst))
            state.body_read_index += length(dst)
            compact!(state)
        end
        return nothing
    end
    for (state, compact!) in (
        (HT._H2ServerStreamState(UInt32(1)), HT._compact_h2_server_body_buffer!),
        (HT.H2StreamState(UInt32(1)), HT._compact_stream_body_buffer!),
    )
        append!(state.body, chunk)
        relay!(state, compact!, 4)
        # Reallocating on every compaction costs two buffer-sized allocations per frame.
        @test (@allocated relay!(state, compact!, 64)) < 64 * 1024
        @test state.body == chunk && state.body_read_index == 1
    end
end

@testset "HTTP/2 server stream handlers start reading bodies before upload completion" begin
    first_chunk_seen = Channel{String}(1)
    final_chunk_requested = Channel{Nothing}(1)
    release_final_chunk = Channel{Nothing}(1)
    server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
            _ = HT.startread(stream)
            buf = Vector{UInt8}(undef, 5)
            n = readbytes!(stream, buf, 5)
            put!(first_chunk_seen, String(buf[1:n]))
            total = n
            while true
                n = readbytes!(stream, buf, length(buf))
                n == 0 && break
                total += n
            end
            write(stream, string(total))
            return nothing
        end
    address = HT.server_addr(server)
    conn = HT.connect_h2!(address; secure = false)
    try
        stage = Ref(1)
        request_body = HT.CallbackBody(
            dst -> begin
                if stage[] == 1
                    bytes = collect(codeunits("hello"))
                    copyto!(dst, 1, bytes, 1, length(bytes))
                    stage[] = 2
                    return length(bytes)
                end
                if stage[] == 2
                    bytes = collect(codeunits("!"))
                    copyto!(dst, 1, bytes, 1, length(bytes))
                    stage[] = 3
                    return length(bytes)
                end
                if stage[] == 3
                    put!(final_chunk_requested, nothing)
                    take!(release_final_chunk)
                    bytes = collect(codeunits("world"))
                    copyto!(dst, 1, bytes, 1, length(bytes))
                    stage[] = 4
                    return length(bytes)
                end
                return 0
            end,
            () -> nothing,
        )
        request = HT.Request("POST", "/stream-body"; host = address, body = request_body, content_length = 11, proto_major = 2, proto_minor = 0)
        response_task = errormonitor(Threads.@spawn HT.h2_roundtrip!(conn, request))
        take!(final_chunk_requested)
        first_chunk = take!(first_chunk_seen)
        @test first_chunk == "hello"
        put!(release_final_chunk, nothing)
        response = fetch(response_task)
        @test response.status == 200
        @test String(_read_all_h2_server(response.body)) == "11"
    finally
        HTTP.@try_ignore isready(release_final_chunk) || put!(release_final_chunk, nothing)
        close(conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server handles concurrent streams on one connection" begin
    entered = Channel{String}(2)
    release = Channel{Nothing}(2)
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            put!(entered, request.target)
            take!(release)
            payload = collect(codeunits(request.target))
            return HT.Response(200, HT.BytesBody(payload); content_length = length(payload), proto_major = 2, proto_minor = 0)
        end
    address = HT.server_addr(server)
    conn = HT.connect_h2!(address; secure = false)
    try
        req1 = HT.Request("GET", "/one"; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
        req2 = HT.Request("GET", "/two"; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
        task1 = errormonitor(Threads.@spawn begin
            response = HT.h2_roundtrip!(conn, req1)
            return (response.status, String(_read_all_h2_server(response.body)))
        end)
        task2 = errormonitor(Threads.@spawn begin
            response = HT.h2_roundtrip!(conn, req2)
            return (response.status, String(_read_all_h2_server(response.body)))
        end)
        entered_paths = Set((take!(entered), take!(entered)))
        @test entered_paths == Set(("/one", "/two"))
        put!(release, nothing)
        put!(release, nothing)
        res1 = fetch(task1)
        res2 = fetch(task2)
        @test res1[1] == 200
        @test res2[1] == 200
        @test Set((res1[2], res2[2])) == Set(("/one", "/two"))
    finally
        close(conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server shutdown closes listener" begin
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            _ = request
            return HT.Response(200, HT.BytesBody(UInt8[0x6f, 0x6b]); content_length = 2, proto_major = 2, proto_minor = 0)
        end
    address = HT.server_addr(server)
    conn = HT.connect_h2!(address; secure = false)
    try
        req = HT.Request("GET", "/ok"; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
        res = HT.h2_roundtrip!(conn, req)
        @test res.status == 200
    finally
        close(conn)
    end
    HT.forceclose(server)
    HTTP.@try_ignore wait(server.serve_task::Task)
    fail_fast_resolver = ND.HostResolver(timeout_ns = Int64(1_000_000_000))
    @test_throws Exception HT.connect_h2!(address; secure = false, host_resolver = fail_fast_resolver)
end

@testset "HTTP/2 shutdown deadline includes a busy writer" begin
    started, release = Base.Event(), Base.Event()
    server = HT.serve!("127.0.0.1", 0; listenany = true) do req
        notify(started)
        wait(release)
        return HT.Response(200, "late")
    end
    address = HT.server_addr(server)
    conn = nothing
    try
        conn, reader = _open_raw_h2_server_conn(address)
        _write_h2_server_request_headers!(conn, HT.Encoder(), UInt32(1), address, "/slow")
        wait(started)
        tracked = only(HT._server_conns(server))
        control = (@atomic tracked.h2_control)::HT._H2ServerConnControl
        lock(control.write_lock) do
            # Even a blocked GOAWAY must not postpone forced shutdown.
            closing = @async close(server; timeout = 0.01)
            wait(closing)
            @test HT._server_state(server) == HT._ServerState.CLOSED
            @test HT._conn_state(tracked) == HT._ConnState.CLOSED
            @test !(@atomic control.goaway_sent)
        end
    finally
        notify(release)
        conn === nothing || HTTP.@try_ignore NC.close(conn::NC.Conn)
        HT.forceclose(server)
    end
end

@testset "HTTP/2 server close sends GOAWAY and drains active streams" begin
    started = Channel{Nothing}(1)
    release = Channel{Nothing}(1)
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            put!(started, nothing)
            take!(release)
            payload = collect(codeunits("ok"))
            return HT.Response(200, HT.BytesBody(payload); content_length = length(payload), proto_major = 2, proto_minor = 0)
        end
    address = HT.server_addr(server)
    conn = nothing
    close_task = nothing
    try
        conn, reader = _open_raw_h2_server_conn(address)
        decoder = HT.Decoder()
        _write_h2_server_request_headers!(conn::NC.Conn, HT.Encoder(), UInt32(1), address, "/slow")
        take!(started)
        close_task = Threads.@spawn close(server)
        goaway = _read_h2_server_frame!(conn::NC.Conn, reader)
        @test goaway isa HT.GoAwayFrame
        @test (goaway::HT.GoAwayFrame).error_code == UInt32(0)
        @test (goaway::HT.GoAwayFrame).last_stream_id == UInt32(1)

        put!(release, nothing)
        saw_headers = false
        response_body = UInt8[]
        while true
            frame = _read_h2_server_frame!(conn::NC.Conn, reader)
            if frame isa HT.HeadersFrame
                headers_frame = frame::HT.HeadersFrame
                headers_frame.stream_id == UInt32(1) || continue
                decoded = HT.decode_header_block(decoder, headers_frame.header_block_fragment)
                @test any(field -> field.name == ":status" && field.value == "200", decoded)
                saw_headers = true
                continue
            end
            frame isa HT.DataFrame || continue
            data_frame = frame::HT.DataFrame
            data_frame.stream_id == UInt32(1) || continue
            append!(response_body, data_frame.data)
            data_frame.end_stream && break
        end
        @test saw_headers
        @test String(response_body) == "ok"
        close_task === nothing || fetch(close_task::Task)
        fail_fast_resolver = ND.HostResolver(timeout_ns = Int64(1_000_000_000))
        @test_throws Exception HT.connect_h2!(address; secure = false, host_resolver = fail_fast_resolver)
    finally
        conn === nothing || HTTP.@try_ignore NC.close(conn::NC.Conn)
        close_task === nothing || HTTP.@try_ignore fetch(close_task::Task)
        isopen(server) && HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server close finishes the streams its GOAWAY covered" begin
    # During a graceful close the client keeps sending: WINDOW_UPDATE for the
    # response it is reading, and a request the GOAWAY did not cover. The
    # covered stream finishes, the new one is refused, and close returns.
    payload = repeat("d", 100_000)
    server = HT.serve!(_ -> HT.Response(200, payload), "127.0.0.1", 0; listenany = true)
    address = HT.server_addr(server)
    conn = nothing
    close_task = nothing
    try
        conn, reader = _open_raw_h2_server_conn(address)
        encoder = HT.Encoder()
        _write_h2_server_request_headers!(conn::NC.Conn, encoder, UInt32(1), address, "/drain")
        received = 0
        while received < 65_535
            frame = _read_h2_server_frame_until!(conn::NC.Conn, reader, f -> f isa HT.DataFrame)
            received += length((frame::HT.DataFrame).data)
        end
        close_task = Threads.@spawn close(server)
        goaway = _read_h2_server_frame_until!(conn::NC.Conn, reader, f -> f isa HT.GoAwayFrame)::HT.GoAwayFrame
        @test goaway.last_stream_id == UInt32(1)
        @test goaway.error_code == UInt32(0)
        _write_h2_server_request_headers!(conn::NC.Conn, encoder, UInt32(3), address, "/late"; method = "POST", end_stream = false)
        _write_frame_h2_server_raw!(conn::NC.Conn, HT.DataFrame(UInt32(3), true, collect(codeunits("late"))))
        _write_frame_h2_server_raw!(conn::NC.Conn, HT.WindowUpdateFrame(UInt32(0), UInt32(1_000_000)))
        _write_frame_h2_server_raw!(conn::NC.Conn, HT.WindowUpdateFrame(UInt32(1), UInt32(1_000_000)))
        refused = nothing
        finished = false
        while refused === nothing || !finished
            frame = HT.read_frame!(reader)
            frame isa HT.RSTStreamFrame && (refused = frame::HT.RSTStreamFrame)
            if frame isa HT.DataFrame && (frame::HT.DataFrame).stream_id == UInt32(1)
                received += length((frame::HT.DataFrame).data)
                finished = (frame::HT.DataFrame).end_stream
            end
        end
        @test received == length(payload)
        @test refused.stream_id == UInt32(3)
        @test refused.error_code == UInt32(0x7)
        fetch(close_task::Task)
        @test !isopen(server)
    finally
        conn === nothing || HTTP.@try_ignore NC.close(conn::NC.Conn)
        close_task === nothing || HTTP.@try_ignore fetch(close_task::Task)
        isopen(server) && HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server splits large text response bodies into valid DATA frames" begin
    large_payload = repeat("z", 70_000)
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            _ = request
            return HT.Response(200, large_payload; proto_major = 2, proto_minor = 0)
        end
    address = HT.server_addr(server)
    conn = HT.connect_h2!(address; secure = false)
    try
        req = HT.Request("GET", "/large"; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
        res = HT.h2_roundtrip!(conn, req)
        @test res.status == 200
        body = _read_all_h2_server(res.body)
        @test length(body) == 70_000
        @test String(body) == large_payload
    finally
        close(conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server suppresses bodies for 204 and 304 responses" begin
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            payload = collect(codeunits("oops"))
            if request.target == "/nocontent"
                return HT.Response(204, HT.BytesBody(payload); content_length = length(payload), proto_major = 2, proto_minor = 0)
            end
            return HT.Response(304, HT.BytesBody(payload); content_length = length(payload), proto_major = 2, proto_minor = 0)
        end
    address = HT.server_addr(server)
    conn = HT.connect_h2!(address; secure = false)
    try
        no_content_req = HT.Request("GET", "/nocontent"; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
        no_content_res = HT.h2_roundtrip!(conn, no_content_req)
        @test no_content_res.status == 204
        @test isempty(_read_all_h2_server(no_content_res.body))

        not_modified_req = HT.Request("GET", "/not-modified"; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
        not_modified_res = HT.h2_roundtrip!(conn, not_modified_req)
        @test not_modified_res.status == 304
        @test isempty(_read_all_h2_server(not_modified_res.body))
    finally
        close(conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server rejects invalid continuation sequencing" begin
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            _ = request
            return HT.Response(200, HT.BytesBody(UInt8[0x6f, 0x6b]); content_length = 2, proto_major = 2, proto_minor = 0)
        end
    address = HT.server_addr(server)
    conn = ND.connect("tcp", address)
    reader = HT._ConnReader(conn)
    try
        _write_all_h2_server_raw!(conn, HT._H2_PREFACE)
        _write_frame_h2_server_raw!(conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
        _ = _read_h2_server_frame!(conn, reader)
        _ = _read_h2_server_frame!(conn, reader)
        encoder = HT.Encoder()
        header_block = HT.encode_header_block(
            encoder,
            HT.HeaderField[
                HT.HeaderField(":method", "GET", false),
                HT.HeaderField(":scheme", "http", false),
                HT.HeaderField(":authority", address, false),
                HT.HeaderField(":path", "/bad", false),
            ],
        )
        split_idx = max(1, length(header_block) ÷ 2)
        _write_frame_h2_server_raw!(conn, HT.HeadersFrame(UInt32(1), false, false, header_block[1:split_idx]))
        _write_frame_h2_server_raw!(conn, HT.DataFrame(UInt32(1), true, UInt8[]))
        frame_or_err = try
            HT.read_frame!(reader)
        catch err
            err
        end
        @test frame_or_err isa HT.GoAwayFrame || frame_or_err isa Exception
        if frame_or_err isa HT.GoAwayFrame
            @test (frame_or_err::HT.GoAwayFrame).error_code == UInt32(0x1)
        end
    finally
        HTTP.@try_ignore NC.close(conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server rejects invalid request headers" begin
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            _ = request
            return HT.Response(200, HT.BytesBody(UInt8[0x6f, 0x6b]); content_length = 2, proto_major = 2, proto_minor = 0)
        end
    address = HT.server_addr(server)
    invalid_cases = (
        HT.HeaderField[
            HT.HeaderField(":method", "GET", false),
            HT.HeaderField(":scheme", "http", false),
            HT.HeaderField("x-test", "1", false),
            HT.HeaderField(":authority", address, false),
            HT.HeaderField(":path", "/bad-order", false),
        ],
        HT.HeaderField[
            HT.HeaderField(":method", "GET", false),
            HT.HeaderField(":scheme", "http", false),
            HT.HeaderField(":authority", address, false),
            HT.HeaderField(":path", "/bad-connection", false),
            HT.HeaderField("connection", "close", false),
        ],
        HT.HeaderField[
            HT.HeaderField(":method", "GET", false),
            HT.HeaderField(":scheme", "http", false),
            HT.HeaderField(":authority", address, false),
            HT.HeaderField(":path", "/bad-value", false),
            HT.HeaderField("x-test", "ok\r\nInjected: yes", false),
        ],
        HT.HeaderField[
            HT.HeaderField(":method", "GET", false),
            HT.HeaderField(":scheme", "http", false),
            HT.HeaderField(":authority", address, false),
            HT.HeaderField(":path", "/bad-name", false),
            HT.HeaderField("bad name", "ok", false),
        ],
    )
    try
        for header_fields in invalid_cases
            conn = nothing
            try
                conn, reader = _open_raw_h2_server_conn(address)
                _write_frame_h2_server_raw!(conn::NC.Conn, HT.HeadersFrame(UInt32(1), true, true, HT.encode_header_block(HT.Encoder(), header_fields)))
                frame_or_err = try
                    HT.read_frame!(reader)
                catch err
                    err
                end
                @test frame_or_err isa HT.GoAwayFrame || frame_or_err isa Exception
                if frame_or_err isa HT.GoAwayFrame
                    @test (frame_or_err::HT.GoAwayFrame).error_code == UInt32(0x1)
                end
            finally
                conn === nothing || HTTP.@try_ignore NC.close(conn::NC.Conn)
            end
        end
    finally
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server combines cookie fields with semicolons" begin
    fields = HT.HeaderField[
        HT.HeaderField(":method", "GET", false),
        HT.HeaderField(":scheme", "http", false),
        HT.HeaderField(":authority", "example.test", false),
        HT.HeaderField(":path", "/", false),
        HT.HeaderField("cookie", "a=1", false),
        HT.HeaderField("cookie", "b=2", false),
    ]
    _, _, _, _, headers = HT._validate_h2_request_headers!(fields)
    @test HT.header(headers, "Cookie") == "a=1; b=2"
end

@testset "HTTP/2 server joins repeated request fields in one pass" begin
    request_fields(n) = vcat(HT.HeaderField[
            HT.HeaderField(":method", "GET", false),
            HT.HeaderField(":scheme", "http", false),
            HT.HeaderField(":authority", "example.test", false),
            HT.HeaderField(":path", "/", false),
        ], [HT.HeaderField(isodd(i) ? "cookie" : "x-a", "a", false) for i in 1:n])
    _, _, _, _, headers = HT._validate_h2_request_headers!(request_fields(4))
    @test collect(headers) == ["Cookie" => "a; a", "X-A" => "a,a"]
    small, large = request_fields(10_000), request_fields(20_000)
    HT._validate_h2_request_headers!(small); HT._validate_h2_request_headers!(large)
    # twice the repeated fields must cost about twice as much, not four times
    @test @allocated(HT._validate_h2_request_headers!(large)) < 3 * @allocated(HT._validate_h2_request_headers!(small))
end

@testset "HTTP/2 server stores request header names in canonical form" begin
    fields = HT.HeaderField[
        HT.HeaderField(":method", "GET", false),
        HT.HeaderField(":scheme", "http", false),
        HT.HeaderField(":authority", "example.test", false),
        HT.HeaderField(":path", "/", false),
        HT.HeaderField("x-request-id", "abc", false),
        HT.HeaderField("accept", "*/*", false),
    ]
    _, _, _, _, headers = HT._validate_h2_request_headers!(fields)
    @test collect(headers) == ["X-Request-Id" => "abc", "Accept" => "*/*"]
    # Lowercase names are checked and canonicalized without copies: each
    # `lowercase` call alone cost seven allocations.
    @test minimum(@allocated(HT._validate_h2_request_headers!(fields)) for _ in 1:3) < 1024
end

@testset "HTTP/2 server validates CONNECT request pseudo-headers" begin
    connect_fields = HT.HeaderField[
        HT.HeaderField(":method", "CONNECT", false),
        HT.HeaderField(":authority", "example.test:443", false),
    ]
    method, scheme, path, authority, headers = HT._validate_h2_request_headers!(connect_fields)
    @test method == "CONNECT"
    @test scheme === nothing
    @test path === nothing
    @test authority == "example.test:443"
    @test isempty(headers)

    request = HT._decode_h2_request(connect_fields, HT.EmptyBody(), true)
    @test request.method == "CONNECT"
    @test request.target == "example.test:443"
    @test request.host == "example.test:443"

    @test_throws HT.ProtocolError HT._validate_h2_request_headers!(HT.HeaderField[
        HT.HeaderField(":method", "CONNECT", false),
    ])
    @test_throws HT.ProtocolError HT._validate_h2_request_headers!(HT.HeaderField[
        HT.HeaderField(":method", "CONNECT", false),
        HT.HeaderField(":authority", "example.test:443", false),
        HT.HeaderField(":scheme", "https", false),
    ])
    @test_throws HT.ProtocolError HT._validate_h2_request_headers!(HT.HeaderField[
        HT.HeaderField(":method", "CONNECT", false),
        HT.HeaderField(":authority", "example.test:443", false),
        HT.HeaderField(":path", "/", false),
    ])
end

@testset "HTTP/2 server request header validation edge cases" begin
    @test_throws HT.ProtocolError HT._validate_h2_request_headers!(HT.HeaderField[
        HT.HeaderField(":method", "GET", false),
        HT.HeaderField(":scheme", "http", false),
        HT.HeaderField(":authority", "example.test", false),
        HT.HeaderField(":path", "/", false),
        HT.HeaderField(":protocol", "websocket", false),
    ])
    @test_throws HT.ProtocolError HT._validate_h2_request_headers!(HT.HeaderField[
        HT.HeaderField("x-regular", "ok", false),
        HT.HeaderField(":method", "GET", false),
    ])
    @test_throws HT.ProtocolError HT._validate_h2_request_headers!(HT.HeaderField[
        HT.HeaderField(":method", "GET", false),
        HT.HeaderField(":scheme", "http", false),
        HT.HeaderField(":authority", "example.test", false),
        HT.HeaderField(":path", "/", false),
        HT.HeaderField("te", "gzip", false),
    ])
end

@testset "HTTP/2 server peer settings and window update validation" begin
    @test_throws HT.ProtocolError HT._apply_h2_peer_settings!(
        HT._H2SendWindowState(),
        ReentrantLock(),
        Pair{UInt16, UInt32}[UInt16(0x2) => UInt32(2)],
    )
    @test_throws HT.ProtocolError HT._apply_h2_peer_settings!(
        HT._H2SendWindowState(),
        ReentrantLock(),
        Pair{UInt16, UInt32}[UInt16(0x5) => UInt32(16_383)],
    )
    @test_throws HT.ProtocolError HT._apply_h2_peer_settings!(
        HT._H2SendWindowState(),
        ReentrantLock(),
        Pair{UInt16, UInt32}[UInt16(0x5) => UInt32(16_777_216)],
    )

    settings_state = HT._H2SendWindowState()
    HT._register_h2_send_window!(settings_state, UInt32(1))
    lock(settings_state.state_lock)
    try
        settings_state.stream_send_window[UInt32(1)] = Int64(0x7fff_ffff)
    finally
        unlock(settings_state.state_lock)
    end
    @test_throws HT.ProtocolError HT._apply_h2_peer_settings!(
        settings_state,
        ReentrantLock(),
        Pair{UInt16, UInt32}[UInt16(0x4) => UInt32(65_536)],
    )

    conn_state = HT._H2SendWindowState()
    lock(conn_state.state_lock)
    try
        conn_state.conn_send_window = Int64(0x7fff_ffff)
    finally
        unlock(conn_state.state_lock)
    end
    conn_err = try
        HT._apply_h2_window_update!(conn_state, HT.WindowUpdateFrame(UInt32(0), UInt32(1)))
        nothing
    catch err
        err
    end
    @test conn_err isa HT.ProtocolError
    @test (conn_err::HT.ProtocolError).code == HT._PROTOCOL_ERROR_FLOW_CONTROL

    # A stream window over the maximum is that stream's error: the window is
    # left alone and the caller resets the stream.
    stream_state = HT._H2SendWindowState()
    HT._register_h2_send_window!(stream_state, UInt32(3))
    lock(stream_state.state_lock)
    try
        stream_state.stream_send_window[UInt32(3)] = Int64(0x7fff_ffff)
    finally
        unlock(stream_state.state_lock)
    end
    @test HT._apply_h2_window_update!(stream_state, HT.WindowUpdateFrame(UInt32(3), UInt32(1)))
    @test lock(() -> stream_state.stream_send_window[UInt32(3)], stream_state.state_lock) == Int64(0x7fff_ffff)
    @test !HT._apply_h2_window_update!(stream_state, HT.WindowUpdateFrame(UInt32(5), UInt32(1)))
end

@testset "HTTP/2 server rejects request Content-Length mismatches" begin
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            _ = String(_read_all_h2_server(request.body))
            return HT.Response(200, HT.BytesBody(UInt8[0x6f, 0x6b]); content_length = 2, proto_major = 2, proto_minor = 0)
        end
    address = HT.server_addr(server)
    try
        for (declared, payload) in ((2, "abc"), (5, "abc"))
            conn = nothing
            try
                conn, reader = _open_raw_h2_server_conn(address)
                encoder = HT.Encoder()
                decoder = HT.Decoder()
                _write_h2_server_request_headers!(
                    conn::NC.Conn,
                    encoder,
                    UInt32(1),
                    address,
                    "/bad-length";
                    method = "POST",
                    headers = HT.HeaderField[HT.HeaderField("content-length", string(declared), false)],
                    end_stream = false,
                )
                _write_frame_h2_server_raw!(conn::NC.Conn, HT.DataFrame(UInt32(1), true, collect(codeunits(payload))))
                reset_frame = _read_h2_server_frame_until!(conn::NC.Conn, reader, frame -> frame isa HT.RSTStreamFrame && (frame::HT.RSTStreamFrame).stream_id == UInt32(1))
                @test (reset_frame::HT.RSTStreamFrame).error_code == UInt32(0x1)

                _write_h2_server_request_headers!(conn::NC.Conn, encoder, UInt32(3), address, "/ok")
                @test _read_h2_server_text_response!(conn::NC.Conn, reader, decoder, UInt32(3)) == "ok"
            finally
                conn === nothing || HTTP.@try_ignore NC.close(conn::NC.Conn)
            end
        end
    finally
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server checks Content-Length when a split trailer block completes" begin
    # END_STREAM arrives on the trailer HEADERS frame and the block ends on a
    # CONTINUATION frame. The body is shorter than its Content-Length, so the
    # server resets the stream once the block is complete and keeps serving
    # the connection.
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            _ = String(_read_all_h2_server(request.body))
            return HT.Response(200, HT.BytesBody(UInt8[0x6f, 0x6b]); content_length = 2, proto_major = 2, proto_minor = 0)
        end
    address = HT.server_addr(server)
    conn = nothing
    try
        conn, reader = _open_raw_h2_server_conn(address)
        encoder = HT.Encoder()
        decoder = HT.Decoder()
        _write_h2_server_request_headers!(
            conn::NC.Conn,
            encoder,
            UInt32(1),
            address,
            "/short";
            method = "POST",
            headers = HT.HeaderField[HT.HeaderField("content-length", "5", false)],
            end_stream = false,
        )
        _write_frame_h2_server_raw!(conn::NC.Conn, HT.DataFrame(UInt32(1), false, collect(codeunits("ok"))))
        trailer_block = HT.encode_header_block(encoder, HT.HeaderField[
            HT.HeaderField("x-trailer", "done", false),
            HT.HeaderField("x-more", "split", false),
        ])
        mid = cld(length(trailer_block), 2)
        _write_frame_h2_server_raw!(conn::NC.Conn, HT.HeadersFrame(UInt32(1), true, false, trailer_block[1:mid]))
        _write_frame_h2_server_raw!(conn::NC.Conn, HT.ContinuationFrame(UInt32(1), true, trailer_block[(mid + 1):end]))
        reset_frame = _read_h2_server_frame_until!(conn::NC.Conn, reader, frame -> frame isa HT.RSTStreamFrame && (frame::HT.RSTStreamFrame).stream_id == UInt32(1))
        @test (reset_frame::HT.RSTStreamFrame).error_code == UInt32(0x1)

        _write_h2_server_request_headers!(conn::NC.Conn, encoder, UInt32(3), address, "/ok")
        @test _read_h2_server_text_response!(conn::NC.Conn, reader, decoder, UInt32(3)) == "ok"
    finally
        conn === nothing || HTTP.@try_ignore NC.close(conn::NC.Conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server rejects DATA after END_STREAM without closing connection" begin
    release = Channel{Nothing}(1)
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            if request.target == "/ended"
                take!(release)
            end
            return HT.Response(200, HT.BytesBody(UInt8[0x6f, 0x6b]); content_length = 2, proto_major = 2, proto_minor = 0)
        end
    address = HT.server_addr(server)
    conn = nothing
    try
        conn, reader = _open_raw_h2_server_conn(address)
        encoder = HT.Encoder()
        decoder = HT.Decoder()
        _write_h2_server_request_headers!(conn::NC.Conn, encoder, UInt32(1), address, "/ended"; end_stream = true)
        _write_frame_h2_server_raw!(conn::NC.Conn, HT.DataFrame(UInt32(1), true, collect(codeunits("late"))))
        reset_frame = _read_h2_server_frame_until!(conn::NC.Conn, reader, frame -> frame isa HT.RSTStreamFrame && (frame::HT.RSTStreamFrame).stream_id == UInt32(1))
        # STREAM_CLOSED: the client had already ended the stream (RFC 9113 §6.1).
        @test (reset_frame::HT.RSTStreamFrame).error_code == UInt32(0x5)

        _write_h2_server_request_headers!(conn::NC.Conn, encoder, UInt32(3), address, "/ok")
        @test _read_h2_server_text_response!(conn::NC.Conn, reader, decoder, UInt32(3)) == "ok"
    finally
        HTTP.@try_ignore put!(release, nothing)
        conn === nothing || HTTP.@try_ignore NC.close(conn::NC.Conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

# RFC 9113 §5.1 and §6.4 (frames for a stream the client never opened) and §8.4
# (a client cannot push): each is a connection error of type PROTOCOL_ERROR.
@testset "HTTP/2 server rejects frames for idle streams and client PUSH_PROMISE" begin
    server = HT.serve!(request -> HT.Response(200, "ok"), "127.0.0.1", 0; listenany = true)
    address = HT.server_addr(server)
    try
        frames = HT.AbstractFrame[
            HT.RSTStreamFrame(UInt32(1), UInt32(0x8)),
            HT.WindowUpdateFrame(UInt32(1), UInt32(1)),
            # The server never pushes, so even-numbered streams are idle too.
            HT.WindowUpdateFrame(UInt32(2), UInt32(1)),
            HT.PushPromiseFrame(UInt32(1), UInt32(2), true, UInt8[]),
        ]
        for bad in frames
            conn, reader = _open_raw_h2_server_conn(address)
            try
                _write_frame_h2_server_raw!(conn, bad)
                # Frames are handled in order: a PING ACK first means the bad frame was accepted.
                _write_frame_h2_server_raw!(conn, HT.PingFrame(false, ntuple(UInt8, 8)))
                frame = _read_h2_server_frame_until!(conn, reader, f -> f isa HT.GoAwayFrame || f isa HT.PingFrame)
                @test frame isa HT.GoAwayFrame
                frame isa HT.GoAwayFrame && @test (frame::HT.GoAwayFrame).error_code == UInt32(0x1)
            finally
                HTTP.@try_ignore NC.close(conn)
            end
        end

        # The same frames for a stream that was opened and has finished are ignored.
        conn, reader = _open_raw_h2_server_conn(address)
        try
            encoder = HT.Encoder()
            decoder = HT.Decoder()
            _write_h2_server_request_headers!(conn, encoder, UInt32(1), address, "/a")
            @test _read_h2_server_text_response!(conn, reader, decoder, UInt32(1)) == "ok"
            _write_frame_h2_server_raw!(conn, HT.RSTStreamFrame(UInt32(1), UInt32(0x8)))
            _write_frame_h2_server_raw!(conn, HT.WindowUpdateFrame(UInt32(1), UInt32(1)))
            _write_h2_server_request_headers!(conn, encoder, UInt32(3), address, "/b")
            @test _read_h2_server_text_response!(conn, reader, decoder, UInt32(3)) == "ok"
        finally
            HTTP.@try_ignore NC.close(conn)
        end
    finally
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

# RFC 9113 §6.9.1: a WINDOW_UPDATE that takes a window over 2^31 - 1 resets the
# stream, or for the connection window ends the connection, with FLOW_CONTROL_ERROR.
@testset "HTTP/2 server answers send-window overflow with FLOW_CONTROL_ERROR" begin
    release = Channel{Nothing}(1)
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            request.target == "/held" && take!(release)
            return HT.Response(200, "ok")
        end
    address = HT.server_addr(server)
    conn = nothing
    try
        conn, reader = _open_raw_h2_server_conn(address)
        encoder = HT.Encoder()
        decoder = HT.Decoder()
        _write_h2_server_request_headers!(conn::NC.Conn, encoder, UInt32(1), address, "/held")
        # 65_535 + (2^31 - 1) is over the maximum window.
        _write_frame_h2_server_raw!(conn::NC.Conn, HT.WindowUpdateFrame(UInt32(1), UInt32(0x7fff_ffff)))
        _write_frame_h2_server_raw!(conn::NC.Conn, HT.PingFrame(false, ntuple(UInt8, 8)))
        frame = _read_h2_server_frame_until!(conn::NC.Conn, reader, f -> f isa HT.RSTStreamFrame || f isa HT.GoAwayFrame || f isa HT.PingFrame)
        @test frame isa HT.RSTStreamFrame
        if frame isa HT.RSTStreamFrame
            @test (frame::HT.RSTStreamFrame).stream_id == UInt32(1)
            @test (frame::HT.RSTStreamFrame).error_code == UInt32(0x3)
        end
        # Other streams on the connection keep working.
        _write_h2_server_request_headers!(conn::NC.Conn, encoder, UInt32(3), address, "/ok")
        @test _read_h2_server_text_response!(conn::NC.Conn, reader, decoder, UInt32(3)) == "ok"

        _write_frame_h2_server_raw!(conn::NC.Conn, HT.WindowUpdateFrame(UInt32(0), UInt32(0x7fff_ffff)))
        goaway = _read_h2_server_frame_until!(conn::NC.Conn, reader, f -> f isa HT.GoAwayFrame)::HT.GoAwayFrame
        @test goaway.error_code == UInt32(0x3)
    finally
        HTTP.@try_ignore put!(release, nothing)
        conn === nothing || HTTP.@try_ignore NC.close(conn::NC.Conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server rejects oversized request header blocks" begin
    server = HT.serve!("127.0.0.1", 0; listenany = true, max_header_bytes = 64) do request
            _ = request
            return HT.Response(200, HT.BytesBody(UInt8[0x6f, 0x6b]); content_length = 2, proto_major = 2, proto_minor = 0)
        end
    address = HT.server_addr(server)
    conn = nothing
    try
        conn, reader = _open_raw_h2_server_conn(address)
        encoder = HT.Encoder()
        large_value = String(UInt8[UInt8(0x21 + ((i - 1) % 90)) for i in 1:512])
        header_fields = HT.HeaderField[
            HT.HeaderField(":method", "GET", false),
            HT.HeaderField(":scheme", "http", false),
            HT.HeaderField(":authority", address, false),
            HT.HeaderField(":path", "/oversized-block", false),
            HT.HeaderField("x-huge", large_value, false),
        ]
        header_block = HT.encode_header_block(encoder, header_fields)
        @test length(header_block) > 128
        split_idx = max(1, length(header_block) ÷ 2)
        _write_frame_h2_server_raw!(conn::NC.Conn, HT.HeadersFrame(UInt32(1), true, false, header_block[1:split_idx]))
        _write_frame_h2_server_raw!(conn::NC.Conn, HT.ContinuationFrame(UInt32(1), true, header_block[(split_idx + 1):end]))
        frame_or_err = try
            HT.read_frame!(reader)
        catch err
            err
        end
        @test frame_or_err isa HT.GoAwayFrame || frame_or_err isa Exception
        if frame_or_err isa HT.GoAwayFrame
            @test (frame_or_err::HT.GoAwayFrame).error_code == UInt32(0x1)
        end
    finally
        conn === nothing || HTTP.@try_ignore NC.close(conn::NC.Conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server counts frame headers against the header block limit" begin
    # max_header_bytes = 256 allows 512 bytes of header block. Empty CONTINUATION
    # frames add nothing to the block itself, but each one's 9-byte frame header
    # counts, so a block cannot run on without end.
    server = HT.serve!(request -> HT.Response(200, "ok"), "127.0.0.1", 0; listenany = true, max_header_bytes = 256)
    address = HT.server_addr(server)
    conn = nothing
    try
        conn, reader = _open_raw_h2_server_conn(address)
        fields = HT.HeaderField[
            HT.HeaderField(":method", "GET", false),
            HT.HeaderField(":scheme", "http", false),
            HT.HeaderField(":authority", address, false),
            HT.HeaderField(":path", "/", false),
        ]
        block = HT.encode_header_block(HT.Encoder(), fields)
        # The most empty CONTINUATION frames that still fit, then one more that
        # ends the block: on its own the request is valid.
        fits = (512 - 9 - length(block)) ÷ 9
        io = IOBuffer()
        HT.write_frame!(io, HT.HeadersFrame(UInt32(1), true, false, block))
        for _ in 1:fits
            HT.write_frame!(io, HT.ContinuationFrame(UInt32(1), false, UInt8[]))
        end
        HT.write_frame!(io, HT.ContinuationFrame(UInt32(1), true, UInt8[]))
        _write_all_h2_server_raw!(conn::NC.Conn, take!(io))
        frame = _read_h2_server_frame_until!(conn::NC.Conn, reader, f -> f isa HT.GoAwayFrame || f isa HT.HeadersFrame)
        @test frame isa HT.GoAwayFrame
        frame isa HT.GoAwayFrame && @test (frame::HT.GoAwayFrame).error_code == HT._H2_ERROR_PROTOCOL
    finally
        conn === nothing || HTTP.@try_ignore NC.close(conn::NC.Conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server rejects oversized decoded request header lists" begin
    server = HT.serve!("127.0.0.1", 0; listenany = true, max_header_bytes = 96) do request
            _ = request
            return HT.Response(200, HT.BytesBody(UInt8[0x6f, 0x6b]); content_length = 2, proto_major = 2, proto_minor = 0)
        end
    address = HT.server_addr(server)
    conn = nothing
    try
        conn, reader = _open_raw_h2_server_conn(address)
        encoder = HT.Encoder()
        header_fields = HT.HeaderField[
            HT.HeaderField(":method", "GET", false),
            HT.HeaderField(":scheme", "http", false),
            HT.HeaderField(":authority", address, false),
            HT.HeaderField(":path", "/oversized-list", false),
            HT.HeaderField("x-a", repeat("a", 20), false),
            HT.HeaderField("x-b", repeat("b", 20), false),
        ]
        header_block = HT.encode_header_block(encoder, header_fields)
        @test length(header_block) <= 192
        _write_frame_h2_server_raw!(conn::NC.Conn, HT.HeadersFrame(UInt32(1), true, true, header_block))
        frame_or_err = try
            HT.read_frame!(reader)
        catch err
            err
        end
        @test frame_or_err isa HT.GoAwayFrame || frame_or_err isa Exception
        if frame_or_err isa HT.GoAwayFrame
            @test (frame_or_err::HT.GoAwayFrame).error_code == UInt32(0x1)
        end
    finally
        conn === nothing || HTTP.@try_ignore NC.close(conn::NC.Conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server honors peer response-header filtering and stream flow control" begin
    payload = fill(UInt8('x'), 128)
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            _ = request
            headers = HT.Headers()
            HT.appendheader(headers, "Connection", "keep-alive")
            HT.appendheader(headers, "Keep-Alive", "timeout=5")
            HT.appendheader(headers, "Transfer-Encoding", "chunked")
            HT.appendheader(headers, "TE", "trailers")
            HT.appendheader(headers, "Trailer", "x-drop-me")
            HT.appendheader(headers, "X-Extra", "ok")
            return HT.Response(200, HT.BytesBody(payload); headers = headers, content_length = length(payload), proto_major = 2, proto_minor = 0)
        end
    address = HT.server_addr(server)
    conn = nothing
    try
        conn, reader = _open_raw_h2_server_conn(address; settings = Pair{UInt16, UInt32}[UInt16(0x4) => UInt32(32)])
        decoder = HT.Decoder()
        _write_h2_server_request_headers!(conn::NC.Conn, HT.Encoder(), UInt32(1), address, "/windowed")
        headers_frame = _read_h2_server_frame!(conn::NC.Conn, reader)
        @test headers_frame isa HT.HeadersFrame
        decoded_headers = HT.decode_header_block(decoder, (headers_frame::HT.HeadersFrame).header_block_fragment)
        @test any(field -> field.name == ":status" && field.value == "200", decoded_headers)
        @test any(field -> field.name == "x-extra" && field.value == "ok", decoded_headers)
        @test all(field -> !(field.name in ("connection", "keep-alive", "te", "trailer", "transfer-encoding", "upgrade")), decoded_headers)

        first_data = _read_h2_server_frame!(conn::NC.Conn, reader)
        @test first_data isa HT.DataFrame
        @test length((first_data::HT.DataFrame).data) == 32
        @test !((first_data::HT.DataFrame).end_stream)

        _write_frame_h2_server_raw!(conn::NC.Conn, HT.WindowUpdateFrame(UInt32(1), UInt32(96)))
        received = length((first_data::HT.DataFrame).data)
        while received < length(payload)
            frame = _read_h2_server_frame!(conn::NC.Conn, reader)
            frame isa HT.DataFrame || continue
            received += length((frame::HT.DataFrame).data)
            (frame::HT.DataFrame).end_stream && break
        end
        @test received == length(payload)
    finally
        conn === nothing || HTTP.@try_ignore NC.close(conn::NC.Conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server sends response headers before waiting for response flow-control credit" begin
    payload = Vector{UInt8}("blocked-body")
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            _ = request
            return HT.Response(200, HT.BytesBody(payload); content_length = length(payload), proto_major = 2, proto_minor = 0)
        end
    address = HT.server_addr(server)
    conn = nothing
    try
        conn, reader = _open_raw_h2_server_conn(address; settings = Pair{UInt16, UInt32}[UInt16(0x4) => UInt32(0)])
        decoder = HT.Decoder()
        _write_h2_server_request_headers!(conn::NC.Conn, HT.Encoder(), UInt32(1), address, "/blocked-response-window")

        headers_frame, fragments, _ = _read_h2_server_header_block!(conn::NC.Conn, reader)
        @test headers_frame.stream_id == UInt32(1)
        decoded_headers = HT.decode_header_block(decoder, fragments)
        @test any(field -> field.name == ":status" && field.value == "200", decoded_headers)
        @test !headers_frame.end_stream

        _write_frame_h2_server_raw!(conn::NC.Conn, HT.WindowUpdateFrame(UInt32(1), UInt32(length(payload))))
        data_frame = _read_h2_server_data_frame!(conn::NC.Conn, reader)
        @test data_frame.stream_id == UInt32(1)
        @test data_frame.data == payload
        @test data_frame.end_stream
    finally
        conn === nothing || HTTP.@try_ignore NC.close(conn::NC.Conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server validates outbound header fields before HPACK" begin
    bad_value_headers = HT.Headers()
    HT.setheader(bad_value_headers, "X-Bad", "ok\r\nInjected: yes")
    @test_throws HT.ProtocolError HT._h2_response_header_fields(200, bad_value_headers)

    bad_name_headers = HT.Headers()
    HT.setheader(bad_name_headers, "Bad Name", "ok")
    @test_throws HT.ProtocolError HT._h2_response_header_fields(200, bad_name_headers)

    bad_trailers = HT.Headers()
    HT.setheader(bad_trailers, "Content-Length", "2")
    @test_throws HT.ProtocolError HT._h2_trailer_header_fields(bad_trailers)
end

@testset "HTTP/2 server honors connection-level flow control on responses" begin
    payload = fill(UInt8('z'), 70_000)
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            _ = request
            return HT.Response(200, HT.BytesBody(payload); content_length = length(payload), proto_major = 2, proto_minor = 0)
        end
    address = HT.server_addr(server)
    conn = nothing
    try
        conn, reader = _open_raw_h2_server_conn(address)
        _write_h2_server_request_headers!(conn::NC.Conn, HT.Encoder(), UInt32(1), address, "/conn-window")
        headers_frame = _read_h2_server_frame_until!(
            conn::NC.Conn,
            reader,
            frame -> frame isa HT.HeadersFrame && (frame::HT.HeadersFrame).stream_id == UInt32(1),
        )
        @test headers_frame isa HT.HeadersFrame
        received = 0
        while received < 65_535
            frame = _read_h2_server_frame_until!(
                conn::NC.Conn,
                reader,
                frame -> frame isa HT.DataFrame && (frame::HT.DataFrame).stream_id == UInt32(1),
            )
            received += length((frame::HT.DataFrame).data)
        end
        @test received == 65_535
        remaining = length(payload) - received
        _write_frame_h2_server_raw!(conn::NC.Conn, HT.WindowUpdateFrame(UInt32(0), UInt32(remaining)))
        _write_frame_h2_server_raw!(conn::NC.Conn, HT.WindowUpdateFrame(UInt32(1), UInt32(remaining)))
        while received < length(payload)
            frame = _read_h2_server_frame_until!(
                conn::NC.Conn,
                reader,
                frame -> frame isa HT.DataFrame && (frame::HT.DataFrame).stream_id == UInt32(1),
            )
            received += length((frame::HT.DataFrame).data)
            (frame::HT.DataFrame).end_stream && break
        end
        @test received == length(payload)
    finally
        conn === nothing || HTTP.@try_ignore NC.close(conn::NC.Conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server send-window reservation honors write deadlines" begin
    send_state = HT._H2SendWindowState()
    HT._register_h2_send_window!(send_state, UInt32(1))
    lock(send_state.state_lock)
    try
        send_state.conn_send_window = Int64(0)
    finally
        unlock(send_state.state_lock)
    end
    @test_throws Reseau.IOPoll.DeadlineExceededError HT._reserve_h2_send_window!(send_state, UInt32(1), 1, Int64(1))

    # A clock still before the deadline makes the writer wait; the deadline watch
    # alone wakes it, since nothing else notifies the condition.
    lock(send_state.state_lock)
    try
        HT._wait_h2_send_window_locked!(send_state, Int64(10); clock_ns = () -> Int64(4))
        @test send_state.conn_send_window == 0
    finally
        unlock(send_state.state_lock)
    end
    @test isempty(send_state.deadline_watch.conds)

    # A writer with a deadline far away waits on the condition and wakes for credit.
    watch = send_state.deadline_watch
    task = errormonitor(Threads.@spawn HT._reserve_h2_send_window!(send_state, UInt32(1), 100, typemax(Int64)))
    while !istaskdone(task) && lock(() -> isempty(watch.conds), watch.lock)
        yield()
    end
    @test lock(() -> watch.deadlines == [typemax(Int64)], watch.lock)
    # The writer registers while it holds `state_lock` and releases it by parking.
    @test lock(() -> !isempty(send_state.window_condition.waitq), send_state.state_lock)
    lock(send_state.state_lock)
    try
        send_state.conn_send_window = Int64(30)
        notify(send_state.window_condition; all = true)
    finally
        unlock(send_state.state_lock)
    end
    @test fetch(task) == 30
    @test isempty(send_state.deadline_watch.conds)
    HT._fail_h2_send_window_state!(send_state)
    # Closing the connection's send state wakes the watcher, which ends once it finds no registration.
    while lock(() -> watch.timer !== nothing, watch.lock)
        yield()
    end
    @test lock(() -> isempty(watch.conds) && !watch.wake_all, watch.lock)
end

@testset "HTTP/2 server writes ignore a write deadline left on the connection" begin
    server = HT.serve!("127.0.0.1", 0; listenany = true, write_timeout_ns = 60_000_000_000) do request
        return HT.Response(200, "read $(length(request.body))")
    end
    address = HT.server_addr(server)
    conn = nothing
    try
        conn, reader = _open_raw_h2_server_conn(address)
        tracked = only(HT._server_conns(server))
        # IDLE comes after the server clears its setup deadlines.
        while HT._conn_state(tracked) != HT._ConnState.IDLE
            yield()
        end
        # An earlier response write's deadline that has since passed.
        HT._set_write_deadline!(tracked.conn, Int64(1))
        encoder = HT.Encoder()
        decoder = HT.Decoder()
        _write_h2_server_request_headers!(conn::NC.Conn, encoder, UInt32(1), address, "/upload"; method = "POST", end_stream = false)
        # Reading the body sends WINDOW_UPDATE, the first write since the deadline expired.
        _write_frame_h2_server_raw!(conn::NC.Conn, HT.DataFrame(UInt32(1), true, fill(UInt8('x'), 100)))
        headers_frame, fragments, _ = _read_h2_server_header_block!(conn::NC.Conn, reader)
        decoded = HT.decode_header_block(decoder, fragments)
        ok = any(field -> field.name == ":status" && field.value == "200", decoded)
        @test ok
        ok && @test String(_read_h2_server_data_frame!(conn::NC.Conn, reader).data) == "read 100"
    finally
        conn === nothing || HTTP.@try_ignore NC.close(conn::NC.Conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server starts the idle timeout when the last stream goes" begin
    listener = NC.listen("tcp", "127.0.0.1:0"; backlog = 1)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    client = ND.connect("tcp", ND.join_host_port("127.0.0.1", Int(laddr.port)))
    conn = NC.accept(listener)
    try
        # A byte is waiting, so only a deadline that has passed fails a read.
        write(client, UInt8[0x01])
        buf = Vector{UInt8}(undef, 1)
        # The read loop waits under an open stream's deadline (none) when the
        # stream's handler finishes; a 1 ns idle timeout has passed once it is set.
        send_state = HT._H2SendWindowState(0, 1)
        states_lock = ReentrantLock()
        states = Dict{UInt32, HT._H2ServerStreamState}()
        state = HT._H2ServerStreamState(UInt32(1))
        state.handler_finished = true
        state.stream_done = true
        states[UInt32(1)] = state
        tracked = HT._ServerConn(conn, HT._ConnState.ACTIVE)
        HT._maybe_cleanup_h2_server_state!(tracked, states_lock, states, state, send_state)
        @test isempty(states)
        @test_throws Reseau.IOPoll.DeadlineExceededError readbytes!(conn, buf, 1)

        # While the connection stays idle, frames such as PING do not move the
        # deadline: the read loop sets the one the idle period started with.
        server = HT.Server(handler = identity, idle_timeout_ns = 60_000_000_000)
        idle_state = HT._H2SendWindowState(0, server.idle_timeout_ns)
        @atomic idle_state.idle_deadline_ns = Int64(1)
        HT._set_h2_frame_read_deadline!(server, conn, states_lock, states, idle_state, Int64(0))
        @test_throws Reseau.IOPoll.DeadlineExceededError readbytes!(conn, buf, 1)
        # An open stream gets the read timeout (none here) instead.
        states[UInt32(3)] = HT._H2ServerStreamState(UInt32(3))
        HT._set_h2_frame_read_deadline!(server, conn, states_lock, states, idle_state, Int64(0))
        @test readbytes!(conn, buf, 1) == 1
    finally
        HTTP.@try_ignore NC.close(client)
        HTTP.@try_ignore NC.close(conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 server gives a header block one deadline for all its frames" begin
    listener = NC.listen("tcp", "127.0.0.1:0"; backlog = 1)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    client = ND.connect("tcp", ND.join_host_port("127.0.0.1", Int(laddr.port)))
    conn = NC.accept(listener)
    try
        # A byte is waiting, so only a deadline that has passed fails a read.
        write(client, UInt8[0x01])
        buf = Vector{UInt8}(undef, 1)
        server = HT.Server(handler = identity, read_header_timeout_ns = 60_000_000_000)
        send_state = HT._H2SendWindowState()
        states_lock = ReentrantLock()
        states = Dict{UInt32, HT._H2ServerStreamState}(UInt32(1) => HT._H2ServerStreamState(UInt32(1)))
        # While a block is open, each CONTINUATION read gets the block's deadline
        # (here already passed), not a fresh 60 s read_header_timeout.
        HT._set_h2_frame_read_deadline!(server, conn, states_lock, states, send_state, Int64(1))
        @test_throws Reseau.IOPoll.DeadlineExceededError readbytes!(conn, buf, 1)
        # Completing the last accepted stream must not clear an incomplete
        # refused block's deadline, even with no idle timeout.
        last = states[UInt32(1)]
        last.stream_done = last.handler_finished = true
        tracked = HT._ServerConn(conn, HT._ConnState.ACTIVE)
        HT._maybe_cleanup_h2_server_state!(tracked, states_lock, states, last, send_state)
        @test isempty(states)
        @test_throws Reseau.IOPoll.DeadlineExceededError readbytes!(conn, buf, 1)
        # A new stream outside the header block gets the usual read timeout.
        states[UInt32(3)] = HT._H2ServerStreamState(UInt32(3))
        HT._set_h2_frame_read_deadline!(server, conn, states_lock, states, send_state, Int64(0))
        @test readbytes!(conn, buf, 1) == 1
    finally
        HTTP.@try_ignore NC.close(client)
        HTTP.@try_ignore NC.close(conn)
        HTTP.@try_ignore NC.close(listener)
    end

    # A header block split across frames still arrives under the timeout.
    server = HT.serve!(request -> HT.Response(200, "ok"), "127.0.0.1", 0; listenany = true, read_header_timeout = 60)
    address = HT.server_addr(server)
    raw = nothing
    try
        raw, reader = _open_raw_h2_server_conn(address)
        encoder = HT.Encoder()
        block = HT.encode_header_block(encoder, HT.HeaderField[
            HT.HeaderField(":method", "GET", false),
            HT.HeaderField(":scheme", "http", false),
            HT.HeaderField(":authority", address, false),
            HT.HeaderField(":path", "/split", false),
        ])
        mid = cld(length(block), 2)
        _write_frame_h2_server_raw!(raw::NC.Conn, HT.HeadersFrame(UInt32(1), true, false, block[1:mid]))
        _write_frame_h2_server_raw!(raw::NC.Conn, HT.ContinuationFrame(UInt32(1), true, block[(mid + 1):end]))
        @test _read_h2_server_text_response!(raw::NC.Conn, reader, HT.Decoder(), UInt32(1)) == "ok"
    finally
        raw === nothing || HTTP.@try_ignore NC.close(raw::NC.Conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 buffered responses send headers before waiting for send credit" begin
    # HEADERS are not flow-controlled: with no stream credit yet, a String body
    # still sends its headers at once, as a streamed body does.
    listener = NC.listen("tcp", "127.0.0.1:0")
    client = NC.connect(NC.addr(listener))
    server_conn = NC.accept(listener)
    write_lock = ReentrantLock()
    send_state = HT._H2SendWindowState()
    lock(() -> send_state.initial_stream_send_window = Int64(0), send_state.state_lock)
    HT._register_h2_send_window!(send_state, UInt32(1))
    writer = errormonitor(Threads.@spawn HT._write_h2_response!(
        server_conn, write_lock, send_state, UInt32(1), HT.Request("GET", "/"), HT.Response(200, "abcdefgh"),
    ))
    try
        reader = HT._ConnReader(client)
        # Observe the writer parked on flow control, not elapsed time.
        while lock(() -> isempty(send_state.window_condition.waitq), send_state.state_lock)
            yield()
        end
        # This frame lands after whatever the writer sent before it parked.
        HT._write_frame_h2_server_threadsafe!(write_lock, server_conn, HT.PingFrame(true, ntuple(UInt8, 8)))
        @test HT.read_frame!(reader) isa HT.HeadersFrame
        HT._apply_h2_window_update!(send_state, HT.WindowUpdateFrame(UInt32(1), UInt32(8)))
        body = UInt8[]
        while true
            frame = HT.read_frame!(reader)
            frame isa HT.DataFrame || continue
            append!(body, (frame::HT.DataFrame).data)
            (frame::HT.DataFrame).end_stream && break
        end
        @test String(body) == "abcdefgh"
        wait(writer)
    finally
        close(client)
        close(server_conn)
        close(listener)
    end
end

@testset "HTTP/2 buffered responses wait for send credit without the write lock" begin
    # The read loop takes the write lock to answer PING and SETTINGS before it
    # reads the next frame, so a response that waits for WINDOW_UPDATE while
    # holding the lock stalls the connection for good.
    listener = NC.listen("tcp", "127.0.0.1:0")
    client = NC.connect(NC.addr(listener))
    server_conn = NC.accept(listener)
    write_lock = ReentrantLock()
    send_state = HT._H2SendWindowState()
    HT._register_h2_send_window!(send_state, UInt32(1))
    lock(() -> send_state.conn_send_window = Int64(4), send_state.state_lock)
    writer = errormonitor(Threads.@spawn HT._write_h2_response!(
        server_conn, write_lock, send_state, UInt32(1), HT.Request("GET", "/"), HT.Response(200, "abcdefgh"),
    ))
    try
        reader = HT._ConnReader(client)
        @test HT.read_frame!(reader) isa HT.HeadersFrame
        @test (HT.read_frame!(reader)::HT.DataFrame).data == codeunits("abcd")
        # Observe the writer parked on flow control, not elapsed time.
        while lock(() -> isempty(send_state.window_condition.waitq), send_state.state_lock)
            yield()
        end
        @test !islocked(write_lock)
        HT._apply_h2_window_update!(send_state, HT.WindowUpdateFrame(UInt32(0), UInt32(4)))
        rest = HT.read_frame!(reader)::HT.DataFrame
        @test rest.data == codeunits("efgh")
        @test rest.end_stream
        wait(writer)
    finally
        close(client)
        close(server_conn)
        close(listener)
    end
end

@testset "HTTP/2 buffered responses over the peer's header list limit take no send credit" begin
    # The head is checked before credit is taken for the first DATA frame;
    # credit taken for a frame never sent was lost to the connection (16 KiB
    # per refused response, until the connection's window was gone).
    listener = NC.listen("tcp", "127.0.0.1:0")
    client = NC.connect(NC.addr(listener))
    server_conn = NC.accept(listener)
    send_state = HT._H2SendWindowState()
    lock(() -> send_state.peer_max_header_list_size = 200, send_state.state_lock)
    HT._register_h2_send_window!(send_state, UInt32(1))
    windows() = lock(() -> (send_state.conn_send_window, send_state.stream_send_window[UInt32(1)]), send_state.state_lock)
    before = windows()
    response = HT.Response(200, repeat("u", 70_000); headers = ["X-Large" => repeat("v", 500)])
    err = try
        HT._write_h2_response!(server_conn, ReentrantLock(), send_state, UInt32(1), HT.Request("GET", "/"), response)
        nothing
    catch e
        e
    end
    try
        @test HT._is_h2_peer_header_list_error(err)
        @test windows() == before
    finally
        close(client)
        close(server_conn)
        close(listener)
    end
end

@testset "HTTP/2 server's error GOAWAY reaches a client that keeps sending" begin
    # A connection error ends with GOAWAY and a close. Closing a socket that still
    # holds unread input resets the connection (RST instead of FIN), which drops
    # any GOAWAY bytes not yet delivered, so the server half-closes and drains
    # the input first: the client reads the GOAWAY and then EOF, not a reset.
    server = HT.serve!(request -> HT.Response(200, "ok"), "127.0.0.1", 0; listenany = true)
    address = HT.server_addr(server)
    conn = nothing
    try
        conn, reader = _open_raw_h2_server_conn(address)
        # A PING with a 7-byte payload is a connection error; 256 KiB of PINGs follow it.
        bad_ping = UInt8[0x00, 0x00, 0x07, 0x06, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07]
        io = IOBuffer()
        HT.write_frame!(io, HT.PingFrame(false, ntuple(UInt8, 8)))
        pings = repeat(take!(io), 15_420)
        writer = errormonitor(Threads.@spawn HTTP.@try_ignore _write_all_h2_server_raw!(conn::NC.Conn, vcat(bad_ping, pings)))
        wait(writer)
        frame_or_err = nothing
        while true
            frame_or_err = try
                HT.read_frame!(reader)
            catch err
                err
            end
            (frame_or_err isa HT.GoAwayFrame || frame_or_err isa Exception) && break
        end
        @test frame_or_err isa HT.GoAwayFrame
        frame_or_err isa HT.GoAwayFrame && @test (frame_or_err::HT.GoAwayFrame).error_code == UInt32(0x1)
        after = try
            HT.read_frame!(reader)
        catch err
            err
        end
        @test after isa HT.ParseError && occursin("EOF", sprint(showerror, after))
    finally
        conn === nothing || HTTP.@try_ignore NC.close(conn::NC.Conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server resets a stream whose response cannot be sent" begin
    # The response headers exceed the client's SETTINGS_MAX_HEADER_LIST_SIZE.
    # The client must get RST_STREAM instead of waiting for a response forever.
    # The limit is the client's choice, so nothing is logged.
    logger = Test.TestLogger(; min_level = Base.CoreLogging.Warn)
    server = Base.CoreLogging.with_logger(logger) do
        HT.serve!("127.0.0.1", 0; listenany = true) do request
            headers = HT.Headers()
            HT.setheader(headers, "X-Large", repeat("v", 500))
            return HT.Response(200, "unsent"; headers = headers)
        end
    end
    address = HT.server_addr(server)
    conn = nothing
    try
        conn, reader = _open_raw_h2_server_conn(address; settings = Pair{UInt16, UInt32}[UInt16(0x6) => UInt32(200)])
        _write_h2_server_request_headers!(conn::NC.Conn, HT.Encoder(), UInt32(1), address, "/too-large")
        frame = _read_h2_server_frame_until!(conn::NC.Conn, reader, f -> f isa HT.RSTStreamFrame || f isa HT.HeadersFrame)
        @test frame isa HT.RSTStreamFrame && (frame::HT.RSTStreamFrame).error_code == UInt32(0x2)
        # The stream is reset after the error would have been logged.
        @test isempty(logger.logs)
    finally
        conn === nothing || HTTP.@try_ignore NC.close(conn::NC.Conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end

    # A stream handler's head over the limit resets the stream the same way.
    logger = Test.TestLogger(; min_level = Base.CoreLogging.Warn)
    server = Base.CoreLogging.with_logger(logger) do
        HT.listen!("127.0.0.1", 0; listenany = true) do stream
            HT.setheader(stream, "X-Large", repeat("v", 500))
            HT.startwrite(stream)
            write(stream, "unsent")
        end
    end
    address = HT.server_addr(server)
    conn = nothing
    try
        conn, reader = _open_raw_h2_server_conn(address; settings = Pair{UInt16, UInt32}[UInt16(0x6) => UInt32(200)])
        _write_h2_server_request_headers!(conn::NC.Conn, HT.Encoder(), UInt32(1), address, "/too-large")
        frame = _read_h2_server_frame_until!(conn::NC.Conn, reader, f -> f isa HT.RSTStreamFrame || f isa HT.HeadersFrame)
        @test frame isa HT.RSTStreamFrame && (frame::HT.RSTStreamFrame).error_code == UInt32(0x2)
        # The handler task finishes before its error would be logged.
        tracked = only(HT._server_conns(server))
        while HT._conn_state(tracked) != HT._ConnState.IDLE
            yield()
        end
        @test isempty(logger.logs)
    finally
        conn === nothing || HTTP.@try_ignore NC.close(conn::NC.Conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server keeps the connection usable after stream resets" begin
    cancel_started = Channel{Nothing}(1)
    release_cancel = Channel{Nothing}(1)
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            if request.target == "/cancel"
                put!(cancel_started, nothing)
                take!(release_cancel)
                return HT.Response(200, HT.BytesBody(collect(codeunits("cancel"))); content_length = 6, proto_major = 2, proto_minor = 0)
            end
            return HT.Response(200, HT.BytesBody(collect(codeunits("ok"))); content_length = 2, proto_major = 2, proto_minor = 0)
        end
    address = HT.server_addr(server)
    conn = nothing
    try
        conn, reader = _open_raw_h2_server_conn(address)
        encoder = HT.Encoder()
        decoder = HT.Decoder()
        _write_h2_server_request_headers!(conn::NC.Conn, encoder, UInt32(1), address, "/cancel")
        take!(cancel_started)
        _write_frame_h2_server_raw!(conn::NC.Conn, HT.RSTStreamFrame(UInt32(1), UInt32(0x8)))
        _write_h2_server_request_headers!(conn::NC.Conn, encoder, UInt32(3), address, "/ok")

        response_body = UInt8[]
        saw_headers = false
        while true
            frame = _read_h2_server_frame_until!(
                conn::NC.Conn,
                reader,
                frame -> begin
                    frame isa HT.HeadersFrame && (frame::HT.HeadersFrame).stream_id == UInt32(3) && return true
                    frame isa HT.DataFrame && (frame::HT.DataFrame).stream_id == UInt32(3) && return true
                    frame isa HT.RSTStreamFrame && (frame::HT.RSTStreamFrame).stream_id == UInt32(3) && return true
                    return false
                end,
            )
            if frame isa HT.HeadersFrame
                headers_frame = frame::HT.HeadersFrame
                decoded = HT.decode_header_block(decoder, headers_frame.header_block_fragment)
                @test any(field -> field.name == ":status" && field.value == "200", decoded)
                saw_headers = true
                continue
            end
            frame isa HT.DataFrame || continue
            data_frame = frame::HT.DataFrame
            append!(response_body, data_frame.data)
            data_frame.end_stream && break
        end
        @test saw_headers
        @test String(response_body) == "ok"
        put!(release_cancel, nothing)
    finally
        isready(release_cancel) || HTTP.@try_ignore put!(release_cancel, nothing)
        HTTP.@try_ignore NC.close(conn::NC.Conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

# Open a raw HTTP/2 connection and return the server's initial (non-ACK)
# SETTINGS frame so its advertised parameters can be inspected, along with the
# live connection/reader for further frame exchange.
function _open_raw_h2_server_conn_with_settings(address::String)
    conn = ND.connect("tcp", address)
    reader = HT._ConnReader(conn)
    _write_all_h2_server_raw!(conn, HT._H2_PREFACE)
    _write_frame_h2_server_raw!(conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
    server_settings = nothing
    saw_ack = false
    for _ in 1:4
        frame = _read_h2_server_frame!(conn, reader)
        if frame isa HT.SettingsFrame
            sf = frame::HT.SettingsFrame
            sf.ack ? (saw_ack = true) : (server_settings = sf)
        end
        server_settings !== nothing && saw_ack && break
    end
    server_settings === nothing && error("server did not send initial SETTINGS frame")
    return conn, reader, server_settings::HT.SettingsFrame
end

@testset "HTTP/2 server advertises configured flow-control windows" begin
    server = HT.serve!(
        "127.0.0.1", 0;
        listenany = true,
        max_concurrent_streams = 17,
        http2_settings = HT.HTTP2Settings(
            initial_window_size = 1_048_576,
            connection_window_size = 2_097_152,
        ),
    ) do request
        _ = request
        return HT.Response(200, HT.BytesBody(UInt8[]); content_length = 0, proto_major = 2, proto_minor = 0)
    end
    address = HT.server_addr(server)
    conn = nothing
    try
        conn, reader, server_settings = _open_raw_h2_server_conn_with_settings(address)
        @test (HT._H2_SETTINGS_MAX_CONCURRENT_STREAMS => UInt32(17)) in server_settings.settings
        @test (HT._H2_SETTINGS_INITIAL_WINDOW_SIZE => UInt32(1_048_576)) in server_settings.settings
        wu = _read_h2_server_frame_until!(conn, reader,
            f -> f isa HT.WindowUpdateFrame && (f::HT.WindowUpdateFrame).stream_id == UInt32(0))::HT.WindowUpdateFrame
        @test wu.stream_id == UInt32(0)
        @test wu.window_size_increment == UInt32(2_097_152 - 65_535)
    finally
        conn === nothing || HTTP.@try_ignore NC.close(conn::NC.Conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server keeps default flow-control windows byte-for-byte" begin
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
        _ = request
        return HT.Response(200, HT.BytesBody(UInt8[]); content_length = 0, proto_major = 2, proto_minor = 0)
    end
    address = HT.server_addr(server)
    conn = nothing
    try
        conn, reader, server_settings = _open_raw_h2_server_conn_with_settings(address)
        _ = reader
        @test (HT._H2_SETTINGS_MAX_CONCURRENT_STREAMS => UInt32(100)) in server_settings.settings
        @test !any(first(setting) == HT._H2_SETTINGS_INITIAL_WINDOW_SIZE for setting in server_settings.settings)
    finally
        conn === nothing || HTTP.@try_ignore NC.close(conn::NC.Conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server allow_h2c controls cleartext HTTP/2" begin
    handler = request -> HT.Response(200, "ok:" * request.target)
    @test HT.Server(handler = handler).allow_h2c

    server = HT.serve!(handler, "127.0.0.1", 0; listenany = true, allow_h2c = true)
    try
        conn, _ = _open_raw_h2_server_conn(HT.server_addr(server))
        NC.close(conn)
    finally
        HT.forceclose(server)
        wait(server)
    end

    preface = IOBuffer()
    write(preface, HT._H2_PREFACE)
    HT.write_frame!(preface, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
    preface_bytes = take!(preface)
    servers = HT.Server[
        HT.serve!(handler, "127.0.0.1", 0; listenany = true, allow_h2c = false),
        HT.serve!(handler, 0; listenany = true, allow_h2c = false),
        HT.serve!(handler, NC.listen("tcp", "127.0.0.1:0"); allow_h2c = false),
        HT.listen!(HT.streamhandler(handler), "127.0.0.1", 0; listenany = true, allow_h2c = false),
        HT.listen!(HT.streamhandler(handler), 0; listenany = true, allow_h2c = false),
        HT.listen!(HT.streamhandler(handler), NC.listen("tcp", "127.0.0.1:0"); allow_h2c = false),
    ]
    try
        for server in servers
            @test !server.allow_h2c
            address = HT.server_addr(server)
            # The HTTP/1 parser reads the preface as "PRI * HTTP/2.0" with no Host.
            # A fixed-size read keeps an h2c reply (SETTINGS frames on an open
            # connection) from hanging the test.
            conn = ND.connect("tcp", address)
            try
                _write_all_h2_server_raw!(conn, preface_bytes)
                @test String(read(conn, 12)) == "HTTP/1.1 400"
            finally
                HTTP.@try_ignore NC.close(conn)
            end
            response = HT.get("http://$(address)/h1"; retry = false)
            @test response.status == 200
            @test String(response.body) == "ok:/h1"
        end
    finally
        for server in servers
            HT.forceclose(server)
            wait(server)
        end
    end

    # TLS negotiates h2 through ALPN; allow_h2c does not apply.
    tls_listener = Reseau.TLS.listen(
        "tcp",
        "127.0.0.1:0",
        Reseau.TLS.Config(
            verify_peer = false,
            cert_file = joinpath(@__DIR__, "resources", "unittests.crt"),
            key_file = joinpath(@__DIR__, "resources", "unittests.key"),
            alpn_protocols = ["h2"],
        );
        backlog = 8,
    )
    server = HT.serve!(handler, tls_listener; allow_h2c = false)
    client = HT.Client(
        transport = HT.Transport(
            tls_config = Reseau.TLS.Config(verify_peer = false, server_name = "localhost", alpn_protocols = ["h2"]),
        ),
    )
    try
        response = HT.get!(client, HT.server_addr(server), "/tls"; secure = true, protocol = :h2)
        @test response.status == 200
        @test String(_read_all_h2_server(response.body)) == "ok:/tls"
    finally
        close(client)
        HT.forceclose(server)
        wait(server)
    end
end

# Regression coverage for the HTTP/2 Rapid-Reset / unbounded-stream hardening
# (JLSEC-2026-611). Drives the internal decision helper and the live server.
@testset "HTTP/2 server bounds concurrent streams (Rapid Reset)" begin
    # --- Pure decision helper: deterministic, offline ---
    dec = HT._h2_server_new_stream_decision
    # New id strictly above the max, under all limits, is accepted.
    @test dec(UInt32(3), UInt32(1), 0, 0, 100, 200) === HT._H2_NEW_STREAM_ACCEPT
    # Reusing the highest previously-seen id (== max) is rejected as a
    # connection error, not silently reopened (ANT-2026-7393V1MS).
    @test dec(UInt32(5), UInt32(5), 0, 0, 100, 200) === HT._H2_NEW_STREAM_NON_MONOTONIC
    @test dec(UInt32(3), UInt32(5), 0, 0, 100, 200) === HT._H2_NEW_STREAM_NON_MONOTONIC
    # At the concurrent-stream ceiling, a new stream is refused.
    @test dec(UInt32(7), UInt32(5), 2, 0, 2, 100) === HT._H2_NEW_STREAM_REFUSED
    @test dec(UInt32(7), UInt32(5), 1, 0, 2, 100) === HT._H2_NEW_STREAM_ACCEPT
    # Beyond the reset budget, the connection is told to calm down.
    @test dec(UInt32(7), UInt32(5), 0, 6, 2, 5) === HT._H2_NEW_STREAM_ENHANCE_CALM
    @test dec(UInt32(7), UInt32(5), 0, 5, 2, 5) === HT._H2_NEW_STREAM_ACCEPT
    # A non-positive cap disables refusal entirely (legacy behavior).
    @test dec(UInt32(7), UInt32(5), 10_000, 0, 0, 0) === HT._H2_NEW_STREAM_ACCEPT

    # --- Server advertises SETTINGS_MAX_CONCURRENT_STREAMS ---
    # The handler blocks on `release` until the test signals it, so the two
    # accepted streams stay "open" (filling the cap) deterministically rather
    # than relying on sleep-based timing.
    release = Base.Channel{Nothing}(Inf)
    server = HT.serve!("127.0.0.1", 0; listenany = true, max_concurrent_streams = 2) do request
        take!(release)
        return HT.Response(200, "ok"; proto_major = 2, proto_minor = 0)
    end
    address = HT.server_addr(server)
    try
        conn, reader, server_settings = _open_raw_h2_server_conn_with_settings(address)
        try
            advertised = nothing
            for (id, value) in server_settings.settings
                id == HT._H2_SETTINGS_MAX_CONCURRENT_STREAMS && (advertised = value)
            end
            @test advertised == UInt32(2)

            encoder = HT.Encoder()
            decoder = HT.Decoder()
            # Open two streams that block in the handler (filling the cap).
            _write_h2_server_request_headers!(conn, encoder, UInt32(1), address, "/a")
            _write_h2_server_request_headers!(conn, encoder, UInt32(3), address, "/b")
            # A third concurrent stream must be refused with RST_STREAM, and the
            # error code must be REFUSED_STREAM (0x7), not a normal response.
            fields = HT.HeaderField[
                HT.HeaderField(":method", "GET", false),
                HT.HeaderField(":scheme", "http", false),
                HT.HeaderField(":authority", address, false),
                HT.HeaderField(":path", "/c", false),
                HT.HeaderField("x-refused", "shared", false),
            ]
            block = HT.encode_header_block(encoder, fields)
            _write_frame_h2_server_raw!(conn, HT.HeadersFrame(UInt32(5), true, false, block[1:1]))
            _write_frame_h2_server_raw!(conn, HT.ContinuationFrame(UInt32(5), true, block[2:end]))
            rst = _read_h2_server_frame_until!(conn, reader,
                f -> f isa HT.RSTStreamFrame && (f::HT.RSTStreamFrame).stream_id == UInt32(5))
            @test (rst::HT.RSTStreamFrame).error_code == HT._H2_ERROR_REFUSED_STREAM
            # The refused stream's HPACK header block must still be decoded into
            # the shared decoder so a later legitimate stream stays in sync. Free
            # the two open (and any refused) streams, drain their responses so
            # both streams are cleaned up server-side and the client decoder is
            # kept in sync, then open stream 7: it must be accepted and decode
            # correctly. A desynced decoder (refused block not consumed) would
            # corrupt stream 7's response headers.
            put!(release, nothing)
            put!(release, nothing)
            put!(release, nothing)
            @test _drain_h2_server_responses!(conn, reader, decoder, Set([UInt32(1), UInt32(3)])) ==
                Dict(UInt32(1) => "ok", UInt32(3) => "ok")
            _write_h2_server_request_headers!(conn, encoder, UInt32(7), address, "/d"; headers=[fields[end]])
            @test _drain_h2_server_responses!(conn, reader, decoder, Set([UInt32(7)])) ==
                Dict(UInt32(7) => "ok")
        finally
            HTTP.@try_ignore NC.close(conn::NC.Conn)
        end
    finally
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

# MadeYouReset (CVE-2025-8671): a client that forces the server to reset streams
# itself — here by opening each with END_STREAM and a Content-Length it does not
# fulfil, so the server resets it at dispatch before a handler starts and frees
# the stream slot at once — is as abusive as the Rapid-Reset client that sends
# RST_STREAM itself. The server must count these forced resets toward the same
# budget and send GOAWAY(ENHANCE_YOUR_CALM).
@testset "HTTP/2 server bounds server-forced stream resets (MadeYouReset)" begin
    # `_note_h2_forced_reset!` trips the GOAWAY exactly past the budget, and only once.
    control = HT._H2ServerConnControl()
    listener = NC.listen("tcp", "127.0.0.1:0"; backlog = 1)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    client = ND.connect("tcp", ND.join_host_port("127.0.0.1", Int(laddr.port)))
    server_conn = NC.accept(listener)
    reader = HT._ConnReader(client)
    write_lock = ReentrantLock()
    try
        count = 0
        # Budget 3: the fourth forced reset sends the GOAWAY.
        for _ in 1:3
            count = HT._note_h2_forced_reset!(server_conn, write_lock, control, count, 3, UInt32(9), Int64(0))
        end
        @test count == 3
        @test !(@atomic control.goaway_sent)
        count = HT._note_h2_forced_reset!(server_conn, write_lock, control, count, 3, UInt32(9), Int64(0))
        @test count == 4
        @test (@atomic control.goaway_sent)
        @test (@atomic control.shutdown_requested)
        goaway = HT.read_frame!(reader)
        @test goaway isa HT.GoAwayFrame
        @test (goaway::HT.GoAwayFrame).error_code == HT._H2_ERROR_ENHANCE_YOUR_CALM
        # A second trip past the budget keeps `goaway_sent` set and writes nothing
        # more: closing the server side then reading to EOF yields no extra frame.
        count = HT._note_h2_forced_reset!(server_conn, write_lock, control, count, 3, UInt32(9), Int64(0))
        @test count == 5
        @test (@atomic control.goaway_sent)
        HTTP.@try_ignore NC.close(server_conn)
        @test isempty(read(client))
    finally
        HTTP.@try_ignore NC.close(client)
        HTTP.@try_ignore NC.close(server_conn)
        HTTP.@try_ignore NC.close(listener)
    end

    # Live server: a stream of Content-Length-mismatch requests (each reset at
    # dispatch, no handler, slot freed at once) trips GOAWAY(ENHANCE_YOUR_CALM).
    served = Threads.Atomic{Int}(0)
    server = HT.serve!("127.0.0.1", 0; listenany = true, max_concurrent_streams = 2) do request
        Threads.atomic_add!(served, 1)
        return HT.Response(200, "ok"; proto_major = 2, proto_minor = 0)
    end
    address = HT.server_addr(server)
    conn = nothing
    try
        conn, reader = _open_raw_h2_server_conn(address)
        encoder = HT.Encoder()
        # Budget = max_concurrent_streams (2) + 100 = 102; send more than that.
        goaway = nothing
        sid = UInt32(1)
        for _ in 1:400
            fields = HT.HeaderField[
                HT.HeaderField(":method", "POST", false),
                HT.HeaderField(":scheme", "http", false),
                HT.HeaderField(":authority", address, false),
                HT.HeaderField(":path", "/", false),
                HT.HeaderField("content-length", "5", false),  # promises a body it never sends
            ]
            ok = try
                _write_frame_h2_server_raw!(conn::NC.Conn, HT.HeadersFrame(sid, true, true, HT.encode_header_block(encoder, fields)))
                true
            catch
                false
            end
            ok || break
            sid += UInt32(2)
        end
        # The GOAWAY follows the per-stream RST_STREAMs (one per forced reset),
        # more than `_read_h2_server_frame_until!` will scan, so read in a loop.
        goaway = nothing
        while goaway === nothing
            frame = HT.read_frame!(reader)
            frame isa HT.GoAwayFrame && (goaway = frame::HT.GoAwayFrame)
        end
        @test (goaway::HT.GoAwayFrame).error_code == HT._H2_ERROR_ENHANCE_YOUR_CALM
        # No handler ever ran: the resets happened at dispatch.
        @test served[] == 0
    finally
        conn === nothing || HTTP.@try_ignore NC.close(conn::NC.Conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server rejects reuse of highest closed stream id" begin
    # ANT-2026-7393V1MS: once stream N completes and is cleaned up, a HEADERS
    # frame reusing id N must be a connection error, not a fresh stream.
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
        return HT.Response(200, "ok"; proto_major = 2, proto_minor = 0)
    end
    address = HT.server_addr(server)
    conn, reader = _open_raw_h2_server_conn(address)
    encoder = HT.Encoder()
    decoder = HT.Decoder()
    try
        # Drive stream 3 to completion so it is removed from `states`.
        _write_h2_server_request_headers!(conn, encoder, UInt32(3), address, "/first")
        _ = _read_h2_server_text_response!(conn, reader, decoder, UInt32(3))
        # Reusing id 3 (== max_stream_id) must trigger a connection error
        # (GOAWAY) rather than dispatching the handler again.
        _write_h2_server_request_headers!(conn, encoder, UInt32(3), address, "/replay")
        goaway = _read_h2_server_frame_until!(conn, reader,
            f -> f isa HT.GoAwayFrame)
        @test goaway isa HT.GoAwayFrame
        @test (goaway::HT.GoAwayFrame).error_code == HT._H2_ERROR_PROTOCOL
    finally
        HTTP.@try_ignore NC.close(conn::NC.Conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server validates request pseudo-headers (JLSEC-2026-623)" begin
    # Helper: build a minimal pseudo-header set, allowing overrides/extra fields.
    function _h2_fields(; method="GET", scheme="http", path="/", authority="example.com",
                          extra::Vector{HT.HeaderField}=HT.HeaderField[])
        fields = HT.HeaderField[]
        method === nothing || push!(fields, HT.HeaderField(":method", method, false))
        scheme === nothing || push!(fields, HT.HeaderField(":scheme", scheme, false))
        authority === nothing || push!(fields, HT.HeaderField(":authority", authority, false))
        path === nothing || push!(fields, HT.HeaderField(":path", path, false))
        append!(fields, extra)
        return fields
    end

    # Sanity: a well-formed request still validates and decodes.
    @test HT._validate_h2_request_headers!(_h2_fields())[1] == "GET"
    req = HT._decode_h2_request(_h2_fields(), UInt8[])
    @test req.method == "GET"
    @test req.host == "example.com"

    # ANT-2026-565042FN: :method must be an RFC 9110 token; embedded space (used
    # to smuggle a request target into an HTTP/1 request line) is rejected.
    @test_throws HT.ProtocolError HT._validate_h2_request_headers!(_h2_fields(method="GET /admin?x="))
    @test_throws HT.ProtocolError HT._validate_h2_request_headers!(_h2_fields(method="GET\tPOST"))

    # ANT-2026-565042FN: :path must not contain interior whitespace.
    @test_throws HT.ProtocolError HT._validate_h2_request_headers!(_h2_fields(path="/public /admin"))
    @test_throws HT.ProtocolError HT._validate_h2_request_headers!(_h2_fields(path="/a\tb"))

    # RFC 9113 §8.3.1: :path is an absolute path, or `*` for OPTIONS only. An
    # empty :path reached the Request constructor, and "abc" was served, which
    # HTTP/1 answers with 400.
    @test_throws HT.ProtocolError HT._validate_h2_request_headers!(_h2_fields(path=""))
    @test_throws HT.ProtocolError HT._validate_h2_request_headers!(_h2_fields(path="abc"))
    @test_throws HT.ProtocolError HT._validate_h2_request_headers!(_h2_fields(path="http://example.com/"))
    @test_throws HT.ProtocolError HT._validate_h2_request_headers!(_h2_fields(path="*"))
    @test HT._validate_h2_request_headers!(_h2_fields(method="OPTIONS", path="*"))[3] == "*"

    # ANT-2026-565042FN: :authority must pass host validation (no whitespace).
    @test_throws HT.ProtocolError HT._validate_h2_request_headers!(_h2_fields(authority="allowed.example.com evil"))

    # CWYA87HX: a Host header that disagrees with :authority is malformed.
    mismatched = _h2_fields(authority="allowed.example.com",
                            extra=HT.HeaderField[HT.HeaderField("host", "internal-admin", false)])
    @test_throws HT.ProtocolError HT._validate_h2_request_headers!(mismatched)

    # CWYA87HX: a Host header that matches :authority is accepted.
    matched = _h2_fields(authority="allowed.example.com",
                         extra=HT.HeaderField[HT.HeaderField("host", "allowed.example.com", false)])
    @test HT._validate_h2_request_headers!(matched)[4] == "allowed.example.com"

    # CWYA87HX: a second, non-adjacent Host header that disagrees with
    # :authority must still be rejected. A benign first Host (== :authority)
    # would otherwise pass a first-value-only check while the HTTP/1 serializer
    # forwards the hostile second Host verbatim.
    split_hosts = _h2_fields(authority="allowed.example.com",
                             extra=HT.HeaderField[
                                 HT.HeaderField("host", "allowed.example.com", false),
                                 HT.HeaderField("x-sep", "1", false),
                                 HT.HeaderField("host", "internal-admin", false)])
    @test_throws HT.ProtocolError HT._validate_h2_request_headers!(split_hosts)

    # CWYA87HX: two adjacent Host headers are merged into one comma-joined value
    # which cannot equal a single :authority, so they are also rejected.
    merged_hosts = _h2_fields(authority="allowed.example.com",
                              extra=HT.HeaderField[
                                  HT.HeaderField("host", "allowed.example.com", false),
                                  HT.HeaderField("host", "internal-admin", false)])
    @test_throws HT.ProtocolError HT._validate_h2_request_headers!(merged_hosts)
end

@testset "HTTP/2 server sends a baked String response repeatedly (#1333)" begin
    text = "Hello from a baked String body over h2!\n"^16
    baked = HT.Response(200, ["Content-Type" => "text/plain"]; body = text)
    server = HT.serve!("127.0.0.1", 0; listenany = true) do request
        _ = request
        return baked
    end
    address = HT.server_addr(server)
    conn = HT.connect_h2!(address; secure = false)
    try
        for i in 1:2
            request = HT.Request("GET", "/baked/$(i)"; host = address, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
            response = HT.h2_roundtrip!(conn, request)
            @test response.status == 200
            @test String(_read_all_h2_server(response.body)) == text
        end
    finally
        close(conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 refuses a spent body with a complete 500 response" begin
    baked = HT.Response(200, HT.BytesBody(Vector{UInt8}(codeunits("once"))))
    server = HT.serve!(_ -> baked, "127.0.0.1", 0; listenany = true)
    address = HT.server_addr(server)
    conn = HT.connect_h2!(address; secure = false)
    try
        for (method, status, text) in (("GET", 200, "once"), ("GET", 500, ""), ("HEAD", 200, ""))
            request = HT.Request(method, "/"; host = address, content_length = 0, proto_major = 2, proto_minor = 0)
            response = HT.h2_roundtrip!(conn, request)
            @test response.status == status
            @test String(_read_all_h2_server(response.body)) == text
        end
    finally
        close(conn)
        HT.forceclose(server)
        wait(server)
    end
end

@testset "HTTP/2 server answers Expect: 100-continue" begin
    # The client sends its body without waiting, so every exchange ends; the
    # statuses on the stream show whether the interim 100 came first.
    request_server = HT.serve!(request -> HT.Response(200, String(request.body)), "127.0.0.1", 0; listenany = true, max_body_bytes = 8)
    stream_server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
        HT.startread(stream)
        write(stream, read(stream))
    end
    function statuses(address, body; expect = true)
        conn, reader = _open_raw_h2_server_conn(address)
        try
            extra = HT.HeaderField[HT.HeaderField("content-length", string(length(body)), false)]
            expect && push!(extra, HT.HeaderField("expect", "100-continue", false))
            _write_h2_server_request_headers!(conn, HT.Encoder(), UInt32(1), address, "/"; method = "POST", end_stream = false, headers = extra)
            _write_frame_h2_server_raw!(conn, HT.DataFrame(UInt32(1), true, Vector{UInt8}(codeunits(body))))
            decoder = HT.Decoder()
            seen = String[]
            text = UInt8[]
            while true
                frame = _read_h2_server_frame_until!(conn, reader, f -> f isa HT.HeadersFrame || f isa HT.DataFrame)
                if frame isa HT.HeadersFrame
                    decoded = HT.decode_header_block(decoder, (frame::HT.HeadersFrame).header_block_fragment)
                    append!(seen, [field.value for field in decoded if field.name == ":status"])
                    (frame::HT.HeadersFrame).end_stream && break
                else
                    append!(text, (frame::HT.DataFrame).data)
                    (frame::HT.DataFrame).end_stream && break
                end
            end
            return seen, String(text)
        finally
            HTTP.@try_ignore NC.close(conn)
        end
    end
    try
        request_address = HT.server_addr(request_server)
        stream_address = HT.server_addr(stream_server)
        @test statuses(request_address, "hello") == (["100", "200"], "hello")
        @test statuses(stream_address, "hello") == (["100", "200"], "hello")
        # Without the expectation there is no interim response.
        @test statuses(request_address, "hello"; expect = false) == (["200"], "hello")
        # A body over max_body_bytes is refused without asking for it.
        @test statuses(request_address, "too long for the limit")[1] == ["413"]
    finally
        HT.forceclose(request_server)
        HT.forceclose(stream_server)
        wait(request_server)
        wait(stream_server)
    end
end

@testset "HTTP/2 server answers handler errors with 500 and logs them" begin
    # Only a failure reading the request keeps a 4xx status. A handler that
    # throws a request-style error, or returns or writes a response that cannot
    # be sent, gets 500 and one log record. A client that resets its stream is
    # not logged.
    logger = Test.TestLogger()
    go = Channel{Nothing}(1)
    function request_handler(request)
        request.target == "/timeout" && throw(Reseau.IOPoll.DeadlineExceededError())
        request.target == "/header" && return HT.Response(200; headers = ["X-A" => "a\0b"], body = "x")
        request.target == "/status" && return HT.Response(1000; body = "x")
        request.target == "/upload" && return HT.Response(200, "unreachable")
        throw(HT.ProtocolError("handler bug"))
    end
    function stream_handler(stream)
        request = HT.startread(stream)
        if request.target == "/framing"
            HT.setheader(stream, "Content-Length" => "abc")
            write(stream, "x")
        elseif request.target == "/reset"
            take!(go)
            write(stream, "too late")
        else
            throw(HT.ParseError("handler bug"))
        end
    end
    request_server, stream_server, reset_server = Base.CoreLogging.with_logger(logger) do
        return (
            HT.serve!(request_handler, "127.0.0.1", 0; listenany = true, max_body_bytes = 4),
            HT.listen!(stream_handler, "127.0.0.1", 0; listenany = true),
            HT.listen!(stream_handler, "127.0.0.1", 0; listenany = true),
        )
    end
    conns = HT.H2Connection[]
    raw = nothing
    try
        request_address = HT.server_addr(request_server)
        stream_address = HT.server_addr(stream_server)
        push!(conns, HT.connect_h2!(request_address; secure = false), HT.connect_h2!(stream_address; secure = false))
        for (conn, address, target) in ((conns[1], request_address, "/protocol"), (conns[1], request_address, "/timeout"),
                                         (conns[1], request_address, "/header"), (conns[1], request_address, "/status"),
                                         (conns[2], stream_address, "/parse"), (conns[2], stream_address, "/framing"))
            request = HT.Request("GET", target; host = address, content_length = 0, proto_major = 2, proto_minor = 0)
            response = HT.h2_roundtrip!(conn, request)
            @test response.status == 500
            _read_all_h2_server(response.body)
        end
        # A body over max_body_bytes is a request error: 413 and no log.
        upload = HT.Request("POST", "/upload"; host = request_address, body = HT.BytesBody(fill(UInt8('u'), 10)), content_length = 10, proto_major = 2, proto_minor = 0)
        response = HT.h2_roundtrip!(conns[1], upload)
        @test response.status == 413
        _read_all_h2_server(response.body)
        # The client resets the stream before the handler writes.
        reset_address = HT.server_addr(reset_server)
        raw, reader = _open_raw_h2_server_conn(reset_address)
        _write_h2_server_request_headers!(raw::NC.Conn, HT.Encoder(), UInt32(1), reset_address, "/reset")
        _write_frame_h2_server_raw!(raw::NC.Conn, HT.RSTStreamFrame(UInt32(1), UInt32(0x8)))
        _write_frame_h2_server_raw!(raw::NC.Conn, HT.PingFrame(false, ntuple(UInt8, 8)))
        # The ACK means the server has processed the reset.
        _read_h2_server_frame_until!(raw::NC.Conn, reader, f -> f isa HT.PingFrame && (f::HT.PingFrame).ack)
        put!(go, nothing)
        tracked = only(HT._server_conns(reset_server))
        while HT._conn_state(tracked) != HT._ConnState.IDLE
            yield()
        end
    finally
        foreach(close, conns)
        raw === nothing || HTTP.@try_ignore NC.close(raw::NC.Conn)
        # Graceful close returns once every connection, and its logging, is done.
        close(request_server)
        close(stream_server)
        close(reset_server)
    end
    records = filter(record -> record.message == "server handler error", logger.logs)
    @test map(record -> record.kwargs[:target], records) == ["/protocol", "/timeout", "/header", "/status", "/parse", "/framing"]
    @test all(record -> record.level == Base.CoreLogging.Error, records)
    @test records[1].kwargs[:exception][1] isa HT.ProtocolError
    @test records[1].kwargs[:peer] isa Reseau.TCP.SocketAddr
    @test length(records) == length(logger.logs)
end

@testset "HTTP/2 server leaves a shared response unchanged" begin
    shared = HT.Response(200; headers = ["X-Shared" => "1"], body = "0123456789")
    server = HT.serve!(_ -> shared, "127.0.0.1", 0; listenany = true)
    address = HT.server_addr(server)
    conn = HT.connect_h2!(address; secure = false)
    try
        for (method, text) in (("HEAD", ""), ("GET", "0123456789"))
            request = HT.Request(method, "/"; host = address, content_length = 0, proto_major = 2, proto_minor = 0)
            response = HT.h2_roundtrip!(conn, request)
            @test response.status == 200
            @test String(_read_all_h2_server(response.body)) == text
        end
        @test shared.request === nothing
        @test collect(shared.headers) == ["X-Shared" => "1"]
    finally
        close(conn)
        HT.forceclose(server)
        wait(server)
    end
end

@testset "HTTP/2 reset interrupts a server request-body read" begin
    reading = Channel{Nothing}(1)
    outcome = Channel{Any}(1)
    server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
        HT.startread(stream)
        put!(reading, nothing)
        result = try
            readbytes!(stream, Vector{UInt8}(undef, 1), 1)
        catch err
            err
        end
        put!(outcome, result)
    end
    conn = nothing
    try
        address = HT.server_addr(server)
        conn, _ = _open_raw_h2_server_conn(address)
        _write_h2_server_request_headers!(conn, HT.Encoder(), UInt32(1), address, "/reset"; method = "POST", end_stream = false)
        take!(reading)
        _write_frame_h2_server_raw!(conn, HT.RSTStreamFrame(UInt32(1), UInt32(0x8)))
        err = take!(outcome)
        @test err isa HT.ProtocolError
        @test err isa HT.ProtocolError && err.message == "HTTP/2 stream reset by peer"
    finally
        conn === nothing || HTTP.@try_ignore NC.close(conn)
        HT.forceclose(server)
        wait(server)
    end
end

@testset "HTTP/2 server rejects request header bytes that are not UTF-8" begin
    fields(authority, name, value) = HT.HeaderField[
        HT.HeaderField(":method", "GET", false),
        HT.HeaderField(":scheme", "http", false),
        HT.HeaderField(":authority", authority, false),
        HT.HeaderField(":path", "/", false),
        HT.HeaderField(name, value, false),
    ]
    @test_throws HT.ProtocolError HT._validate_h2_request_headers!(fields("example.test", "x-a\xffb", "v"))
    @test_throws HT.ProtocolError HT._validate_h2_request_headers!(fields("example.test", "te", "trailers\xff"))
    server = HT.serve!(_ -> HT.Response(200, "ok"), "127.0.0.1", 0; listenany = true)
    address = HT.server_addr(server)
    conn = nothing
    try
        # The connection ends with GOAWAY(PROTOCOL_ERROR), not a silent close.
        conn, reader = _open_raw_h2_server_conn(address)
        block = HT.encode_header_block(HT.Encoder(), fields(address, "x-a\xffb", "v"))
        _write_frame_h2_server_raw!(conn::NC.Conn, HT.HeadersFrame(UInt32(1), true, true, block))
        frame = HT.read_frame!(reader)
        @test frame isa HT.GoAwayFrame && (frame::HT.GoAwayFrame).error_code == UInt32(0x1)
    finally
        conn === nothing || HTTP.@try_ignore NC.close(conn::NC.Conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 server does not pass a reset request to a handler as complete" begin
    # The client sends part of a body without a Content-Length and resets the
    # stream, all in one write, so the server reads the reset before the
    # handler reads the body.
    logger = Test.TestLogger()
    request_bodies = Channel{String}(1)
    stream_reads = Channel{Any}(1)
    request_server, stream_server = Base.CoreLogging.with_logger(logger) do
        return (
            HT.serve!("127.0.0.1", 0; listenany = true) do request
                put!(request_bodies, String(copy(request.body)))
                return HT.Response(200, "ok")
            end,
            HT.listen!("127.0.0.1", 0; listenany = true) do stream
                HT.startread(stream)
                put!(stream_reads, try
                    String(read(stream))
                catch err
                    err
                end)
            end,
        )
    end
    try
        for server in (request_server, stream_server)
            address = HT.server_addr(server)
            conn, reader = _open_raw_h2_server_conn(address)
            try
                fields = HT.HeaderField[
                    HT.HeaderField(":method", "POST", false),
                    HT.HeaderField(":scheme", "http", false),
                    HT.HeaderField(":authority", address, false),
                    HT.HeaderField(":path", "/upload", false),
                ]
                io = IOBuffer()
                HT.write_frame!(io, HT.HeadersFrame(UInt32(1), false, true, HT.encode_header_block(HT.Encoder(), fields)))
                HT.write_frame!(io, HT.DataFrame(UInt32(1), false, collect(codeunits("partial")), 0))
                HT.write_frame!(io, HT.RSTStreamFrame(UInt32(1), UInt32(0x8)))
                HT.write_frame!(io, HT.PingFrame(false, ntuple(UInt8, 8)))
                _write_all_h2_server_raw!(conn, take!(io))
                # The ACK shows the server has read the reset; the stream is gone
                # once its handler, if any, has returned.
                _read_h2_server_frame_until!(conn, reader, f -> f isa HT.PingFrame && (f::HT.PingFrame).ack)
                tracked = only(HT._server_conns(server))
                while HT._conn_state(tracked) != HT._ConnState.IDLE
                    yield()
                end
            finally
                HTTP.@try_ignore NC.close(conn)
            end
        end
    finally
        close(request_server)
        close(stream_server)
    end
    @test !isready(request_bodies)
    @test isready(stream_reads) && take!(stream_reads) isa HT.ProtocolError
    @test isempty(filter(record -> record.level >= Base.CoreLogging.Warn, logger.logs))
end

@testset "HTTP/2 shutdown does not wait for a refused stream's CONTINUATION" begin
    entered, release = Base.Event(), Base.Event()
    server = HT.serve!(0; max_concurrent_streams=1, read_header_timeout=30) do request
        notify(entered)
        wait(release)
        HT.Response(200, "done")
    end
    address = HT.server_addr(server)
    conn, reader = _open_raw_h2_server_conn(address)
    try
        _write_h2_server_request_headers!(conn, HT.Encoder(), UInt32(1), address, "/")
        wait(entered)
        tracked = only(HT._server_conns(server))
        pd = NC._pfd(tracked.conn).pd
        # An active stream has no read timeout. A pending header block does.
        while (@atomic pd.rd_ns) != 0
            yield()
        end
        _write_frame_h2_server_raw!(conn, HT.HeadersFrame(UInt32(3), true, false, UInt8[0x82]))
        while (@atomic pd.rd_ns) == 0
            yield()
        end
        closing = Threads.@spawn close(server)
        goaway = _read_h2_server_frame_until!(conn, reader, f -> f isa HT.GoAwayFrame)
        @test goaway.error_code == 0
        notify(release)
        head, _, _ = _read_h2_server_header_block!(conn, reader)
        @test head.stream_id == UInt32(1)
        @test String(_read_h2_server_data_frame!(conn, reader).data) == "done"
        wait(closing)
        @test isempty(HT._server_conns(server))
    finally
        notify(release)
        close(conn)
        HT.forceclose(server)
    end
end

@testset "HTTP/2 drains buffered frames across turns without a new write" begin
    s = HT.serve!(_ -> HT.Response(200), 0)
    conn, reader = _open_raw_h2_server_conn(HT.server_addr(s))
    try
        io = IOBuffer()
        n = 2 * HT._H2_FRAMES_PER_TURN + 1
        for _ in 1:n
            HT.write_frame!(io, HT.PingFrame(false, ntuple(UInt8, 8)))
        end
        _write_all_h2_server_raw!(conn, take!(io))
        for _ in 1:n
            frame = HT.read_frame!(reader)
            @test frame isa HT.PingFrame && frame.ack
        end
    finally
        close(conn)
        HT.forceclose(s)
    end
end

@testset "HTTP/2 force close cancels a handler waiting for request data" begin
    entered = Channel{HT.RequestContext}(1)
    finished = Base.Event()
    s = HT.listen!(0) do stream
        put!(entered, HT.get_request_context(stream.message))
        try
            HT.startread(stream)
            read(stream)
        finally
            notify(finished)
        end
    end
    address = HT.server_addr(s)
    conn, reader = _open_raw_h2_server_conn(address)
    try
        _write_h2_server_request_headers!(conn, HT.Encoder(), UInt32(1), address, "/upload"; method="POST", end_stream=false)
        context = take!(entered)
        HT.forceclose(s)
        wait(finished)
        @test HT.canceled(context)
        @test isempty(HT._server_conns(s))
    finally
        close(conn)
        HT.forceclose(s)
    end
end
