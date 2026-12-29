using Test
using HTTP
using Reseau
using Random

const HT = HTTP
const ND = Reseau.HostResolvers
const NC = Reseau.TCP
const TL = Reseau.TLS

const _TLS_CERT_PATH = joinpath(@__DIR__, "resources", "unittests.crt")
const _TLS_KEY_PATH = joinpath(@__DIR__, "resources", "unittests.key")

function _write_all_h2_tcp!(conn, bytes::Vector{UInt8})::Nothing
    total = 0
    while total < length(bytes)
        n = write(conn, bytes[(total + 1):end])
        n > 0 || error("expected write progress")
        total += n
    end
    return nothing
end

function _read_exact_h2_tcp!(conn, n::Int)::Vector{UInt8}
    out = Vector{UInt8}(undef, n)
    offset = 0
    while offset < n
        chunk = Vector{UInt8}(undef, n - offset)
        nr = readbytes!(conn, chunk)
        nr > 0 || error("unexpected EOF")
        copyto!(out, offset + 1, chunk, 1, nr)
        offset += nr
    end
    return out
end

function _write_frame_to_conn!(conn, frame::HT.AbstractFrame)
    io = IOBuffer()
    framer = io
    HT.write_frame!(framer, frame)
    _write_all_h2_tcp!(conn, take!(io))
    return nothing
end

function _write_padded_data_frame_to_conn!(conn::NC.Conn, stream_id::UInt32, data::Vector{UInt8}; end_stream::Bool = false, padding::Int = 1)
    padding >= 0 || throw(ArgumentError("padding must be >= 0"))
    payload = UInt8[UInt8(padding)]
    append!(payload, data)
    append!(payload, zeros(UInt8, padding))
    length_bytes = UInt8[
        UInt8((length(payload) >> 16) & 0xff),
        UInt8((length(payload) >> 8) & 0xff),
        UInt8(length(payload) & 0xff),
    ]
    flags = HT.FLAG_PADDED
    end_stream && (flags |= HT.FLAG_END_STREAM)
    header = UInt8[
        length_bytes...,
        HT.FRAME_DATA,
        flags,
        UInt8((stream_id >> 24) & 0x7f),
        UInt8((stream_id >> 16) & 0xff),
        UInt8((stream_id >> 8) & 0xff),
        UInt8(stream_id & 0xff),
    ]
    _write_all_h2_tcp!(conn, vcat(header, payload))
    return nothing
end

function _wait_task_h2!(task::Task)
    fetch(task)
    return nothing
end

function _read_next_headers_frame!(reader::IO)::HT.HeadersFrame
    while true
        frame = HT.read_frame!(reader)
        frame isa HT.HeadersFrame && return frame::HT.HeadersFrame
        frame isa HT.WindowUpdateFrame && continue
        frame isa HT.SettingsFrame && continue
        frame isa HT.PingFrame && continue
        error("expected headers frame, got $(typeof(frame))")
    end
end

function _read_h2_header_block_frames!(reader::IO)
    first = HT.read_frame!(reader)
    first isa HT.HeadersFrame || error("expected headers frame, got $(typeof(first))")
    headers_frame = first::HT.HeadersFrame
    fragments = copy(headers_frame.header_block_fragment)
    frames = HT.AbstractFrame[headers_frame]
    end_headers = headers_frame.end_headers
    while !end_headers
        frame = HT.read_frame!(reader)
        frame isa HT.ContinuationFrame || error("expected continuation frame, got $(typeof(frame))")
        cont = frame::HT.ContinuationFrame
        cont.stream_id == headers_frame.stream_id || error("unexpected continuation stream")
        append!(fragments, cont.header_block_fragment)
        push!(frames, cont)
        end_headers = cont.end_headers
    end
    return headers_frame, fragments, frames
end

function _read_all_h2_body(body::HT.AbstractBody)::Vector{UInt8}
    out = UInt8[]
    buf = Vector{UInt8}(undef, 64)
    while true
        n = HT.body_read!(body, buf)
        n == 0 && break
        append!(out, @view(buf[1:n]))
    end
    return out
end

@testset "HTTP/2 client types TLS dial failures as handshake errors (#1353)" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    address = ND.join_host_port("127.0.0.1", Int((NC.addr(listener)::NC.SocketAddrV4).port))
    server_task = errormonitor(Threads.@spawn begin
        conn = NC.accept(listener)
        try
            # Not a TLS server: answer the ClientHello with plaintext so the
            # client's record parsing fails during the handshake.
            _write_all_h2_tcp!(conn, collect(codeunits("HTTP/1.1 400 Bad Request\r\ncontent-length: 0\r\n\r\n")))
        finally
            HTTP.@try_ignore NC.close(conn)
        end
        return nothing
    end)
    err = try
        HT.connect_h2!(address; secure = true, tls_config = TL.Config(verify_peer = false, verify_hostname = true))
        nothing
    catch e
        e
    end
    @test err isa HT.TLSHandshakeError
    @test (err::HT.TLSHandshakeError).cause isa TL.TLSError
    _wait_task_h2!(server_task)
    HTTP.@try_ignore NC.close(listener)
end

@testset "HTTP/2 client request header filtering and authority selection" begin
    headers = HT.Headers()
    HT.setheader(headers, "Connection", "close")
    HT.setheader(headers, "Transfer-Encoding", "chunked")
    HT.setheader(headers, "Upgrade", "websocket")
    HT.setheader(headers, "Keep-Alive", "timeout=5")
    HT.setheader(headers, "Proxy-Connection", "keep-alive")
    HT.setheader(headers, "X-Test", "ok")
    HT.setheader(headers, "TE", "trailers")
    request = HT.Request("GET", "/filtered"; host = "example.com:8443", headers = headers, body = HT.EmptyBody(), content_length = 0)
    fields = HT._request_headers_for_h2("127.0.0.1:8443", request, true)
    @test any(field -> field.name == ":authority" && field.value == "example.com:8443", fields)
    @test any(field -> field.name == ":scheme" && field.value == "https", fields)
    @test any(field -> field.name == ":path" && field.value == "/filtered", fields)
    @test any(field -> field.name == "x-test" && field.value == "ok", fields)
    @test any(field -> field.name == "te" && field.value == "trailers", fields)
    @test !any(field -> field.name == "connection", fields)
    @test !any(field -> field.name == "transfer-encoding", fields)
    @test !any(field -> field.name == "upgrade", fields)
    @test !any(field -> field.name == "keep-alive", fields)
    @test !any(field -> field.name == "proxy-connection", fields)

    no_override = HT.Request("GET", "/port"; body = HT.EmptyBody(), content_length = 0)
    port_fields = HT._request_headers_for_h2("example.com:8443", no_override, false)
    @test any(field -> field.name == ":authority" && field.value == "example.com:8443", port_fields)

    invalid_te_headers = HT.Headers()
    HT.setheader(invalid_te_headers, "TE", "gzip")
    invalid_te_request = HT.Request("GET", "/te"; headers = invalid_te_headers, body = HT.EmptyBody(), content_length = 0)
    invalid_te_fields = HT._request_headers_for_h2("example.com:443", invalid_te_request, true)
    @test !any(field -> field.name == "te", invalid_te_fields)

    cookie_headers = HT.Headers()
    HT.setheader(cookie_headers, "Cookie", "a=1; b=2")
    cookie_request = HT.Request("GET", "/cookie"; headers = cookie_headers, body = HT.EmptyBody(), content_length = 0)
    cookie_fields = HT._request_headers_for_h2("example.com:443", cookie_request, true)
    @test [field.value for field in cookie_fields if field.name == "cookie"] == ["a=1", "b=2"]

    bad_value_headers = HT.Headers()
    HT.setheader(bad_value_headers, "X-Bad", "ok\r\nInjected: yes")
    bad_value_request = HT.Request("GET", "/bad-value"; headers = bad_value_headers, body = HT.EmptyBody(), content_length = 0)
    @test_throws HT.ProtocolError HT._request_headers_for_h2("example.com:443", bad_value_request, true)

    bad_name_headers = HT.Headers()
    HT.setheader(bad_name_headers, "Bad Name", "ok")
    bad_name_request = HT.Request("GET", "/bad-name"; headers = bad_name_headers, body = HT.EmptyBody(), content_length = 0)
    @test_throws HT.ProtocolError HT._request_headers_for_h2("example.com:443", bad_name_request, true)

    bad_path_request = HT.Request("GET", "/bad\r\npath"; body = HT.EmptyBody(), content_length = 0)
    @test_throws HT.ProtocolError HT._request_headers_for_h2("example.com:443", bad_path_request, true)

    # Names that differ only in case are one header: each value is sent once,
    # under the lowercase name HTTP/2 requires.
    mixed = HT.Headers()
    push!(mixed, "x-dup" => "1")
    push!(mixed, "providerId" => "abc-123")
    push!(mixed, "X-DUP" => "2")
    push!(mixed, "host" => "ignored.example")
    mixed_request = HT.Request("GET", "/mixed"; headers = mixed, body = HT.EmptyBody(), content_length = 0)
    mixed_fields = HT._request_headers_for_h2("example.com:443", mixed_request, true)
    @test [(field.name, field.value) for field in mixed_fields if !startswith(field.name, ":")] ==
        [("x-dup", "1"), ("x-dup", "2"), ("providerid", "abc-123")]
end

@testset "HTTP/2 client stores received header names in canonical form" begin
    status, headers = HT._decode_response_headers(HT.HeaderField[
        HT.HeaderField(":status", "200", false),
        HT.HeaderField("content-type", "text/plain", false),
        HT.HeaderField("x-request-id", "abc", false),
    ])
    @test status == 200
    @test collect(headers) == ["Content-Type" => "text/plain", "X-Request-Id" => "abc"]
    trailers = HT._decode_h2_trailer_headers(HT.HeaderField[HT.HeaderField("grpc-status", "0", false)])
    @test collect(trailers) == ["Grpc-Status" => "0"]
end

@testset "HTTP/2 client joins repeated response fields in one pass" begin
    response_fields(n) = vcat(HT.HeaderField[HT.HeaderField(":status", "200", false)],
                              [HT.HeaderField("x-a", "a", false) for _ in 1:n])
    _, headers = HT._decode_response_headers(response_fields(3))
    @test collect(headers) == ["X-A" => "a,a,a"]
    trailer_fields = [HT.HeaderField("x-a", "a", false) for _ in 1:3]
    @test collect(HT._decode_h2_trailer_headers(trailer_fields)) == ["X-A" => "a,a,a"]
    small, large = response_fields(10_000), response_fields(20_000)
    HT._decode_response_headers(small); HT._decode_response_headers(large)
    # twice the repeated fields must cost about twice as much, not four times
    @test @allocated(HT._decode_response_headers(large)) < 3 * @allocated(HT._decode_response_headers(small))
    small, large = small[2:end], large[2:end]
    HT._decode_h2_trailer_headers(small); HT._decode_h2_trailer_headers(large)
    @test @allocated(HT._decode_h2_trailer_headers(large)) < 3 * @allocated(HT._decode_h2_trailer_headers(small))
end

@testset "HTTP/2 client validates response pseudo-headers" begin
    @test_throws HT.ProtocolError HT._decode_response_headers(HT.HeaderField[])
    @test_throws HT.ProtocolError HT._decode_response_headers(HT.HeaderField[
        HT.HeaderField(":status", "200", false),
        HT.HeaderField(":status", "204", false),
    ])
    @test_throws HT.ProtocolError HT._decode_response_headers(HT.HeaderField[
        HT.HeaderField(":status", "200", false),
        HT.HeaderField("connection", "close", false),
    ])
    @test_throws HT.ProtocolError HT._decode_response_headers(HT.HeaderField[
        HT.HeaderField("x-test", "ok", false),
        HT.HeaderField(":status", "200", false),
    ])
    @test_throws HT.ProtocolError HT._decode_response_headers(HT.HeaderField[
        HT.HeaderField(":status", "200", false),
        HT.HeaderField("x-test", "ok\r\nInjected: yes", false),
    ])
end

@testset "HTTP/2 client requires a three-digit :status" begin
    for value in ("40000", "+200", "-1", "20", "2O0")
        @test HT._h2_header_block_status([HT.HeaderField(":status", value, false)]) === nothing
        @test_throws HT.ProtocolError HT._decode_response_headers([HT.HeaderField(":status", value, false)])
    end
    @test HT._h2_header_block_status([HT.HeaderField(":status", "103", false)]) == 103
end

@testset "HTTP/2 client rejects response without status pseudo-header" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_encoder = HT.Encoder()
        server_decoder = HT.Decoder()
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
            _ = HT.read_frame!(reader)
            headers_frame = _read_next_headers_frame!(reader)
            hf = headers_frame::HT.HeadersFrame
            _ = HT.decode_header_block(server_decoder, hf.header_block_fragment)
            encoded = HT.encode_header_block(server_encoder, HT.HeaderField[HT.HeaderField("x-test", "ok", false)])
            _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(hf.stream_id, true, true, encoded))
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false)
    try
        request = HT.Request("GET", "/missing-status"; host = address, body = HT.EmptyBody(), content_length = 0)
        @test_throws HT.ProtocolError HT.h2_roundtrip!(h2_conn, request)
        _wait_task_h2!(server_task)
    finally
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 client preserves and enforces response Content-Length" begin
    for (declared, payload, should_error) in ((2, "ok", false), (2, "oops", true), (5, "abc", true))
        listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
        laddr = NC.addr(listener)::NC.SocketAddrV4
        address = ND.join_host_port("127.0.0.1", Int(laddr.port))
        server_task = errormonitor(Threads.@spawn begin
            accepted_conn = NC.accept(listener)
            reader = HT._ConnReader(accepted_conn)
            server_encoder = HT.Encoder()
            server_decoder = HT.Decoder()
            try
                _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
                _ = HT.read_frame!(reader)
                _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
                _ = HT.read_frame!(reader)
                headers_frame = _read_next_headers_frame!(reader)
                hf = headers_frame::HT.HeadersFrame
                _ = HT.decode_header_block(server_decoder, hf.header_block_fragment)
                encoded = HT.encode_header_block(server_encoder, HT.HeaderField[
                    HT.HeaderField(":status", "200", false),
                    HT.HeaderField("content-length", string(declared), false),
                ])
                _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(hf.stream_id, false, true, encoded))
                _write_frame_to_conn!(accepted_conn, HT.DataFrame(hf.stream_id, true, collect(codeunits(payload))))
            finally
                HTTP.@try_ignore NC.close(accepted_conn)
            end
            return nothing
        end)
        h2_conn = HT.connect_h2!(address; secure = false)
        try
            request = HT.Request("GET", "/content-length"; host = address, body = HT.EmptyBody(), content_length = 0)
            response = HT.h2_roundtrip!(h2_conn, request)
            @test response.content_length == declared
            if should_error
                @test_throws HT.ProtocolError _read_all_h2_body(response.body)
            else
                @test String(_read_all_h2_body(response.body)) == payload
            end
            _wait_task_h2!(server_task)
        finally
            close(h2_conn)
            HTTP.@try_ignore NC.close(listener)
        end
    end
end

@testset "HTTP/2 client surfaces a reset after buffered response DATA" begin
    for payload in ("x", "partial", repeat("z", 4097))
        listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
        laddr = NC.addr(listener)::NC.SocketAddrV4
        address = ND.join_host_port("127.0.0.1", Int(laddr.port))
        allow_reset = Channel{Nothing}(1)
        finish = Channel{Nothing}(1)
        server_task = errormonitor(Threads.@spawn begin
            accepted_conn = NC.accept(listener)
            reader = HT._ConnReader(accepted_conn)
            server_encoder = HT.Encoder()
            server_decoder = HT.Decoder()
            try
                _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
                _ = HT.read_frame!(reader)
                _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
                _ = HT.read_frame!(reader)
                headers_frame = _read_next_headers_frame!(reader)
                hf = headers_frame::HT.HeadersFrame
                _ = HT.decode_header_block(server_decoder, hf.header_block_fragment)
                encoded = HT.encode_header_block(server_encoder, HT.HeaderField[HT.HeaderField(":status", "200", false)])
                _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(hf.stream_id, false, true, encoded))
                _write_frame_to_conn!(accepted_conn, HT.DataFrame(hf.stream_id, false, collect(codeunits(payload))))
                take!(allow_reset)
                _write_frame_to_conn!(accepted_conn, HT.RSTStreamFrame(hf.stream_id, UInt32(0x8)))
                take!(finish)
            finally
                HTTP.@try_ignore NC.close(accepted_conn)
            end
            return nothing
        end)
        h2_conn = HT.connect_h2!(address; secure = false)
        try
            request = HT.Request("GET", "/partial-reset"; host = address, body = HT.EmptyBody(), content_length = 0)
            response = HT.h2_roundtrip!(h2_conn, request)
            put!(allow_reset, nothing)
            buf = Vector{UInt8}(undef, length(payload))
            @test HT.body_read!(response.body, buf) == length(payload)
            @test String(copy(buf)) == payload
            err = try
                HT.body_read!(response.body, buf)
                nothing
            catch e
                e
            end
            @test err isa HT.H2StreamResetError
            @test (err::HT.H2StreamResetError).error_code == UInt32(0x8)
            @test HT.body_closed(response.body)
            @test HT._stream_state(h2_conn, (response.body::HT.H2Body).stream_id) === nothing
            @test isempty(HT._cancel_callbacks!(HT.get_request_context(request)).list)
            @test HT._h2_conn_reusable(h2_conn)
        finally
            isready(allow_reset) || put!(allow_reset, nothing)
            put!(finish, nothing)
            _wait_task_h2!(server_task)
            close(h2_conn)
            HTTP.@try_ignore NC.close(listener)
        end
    end
end

@testset "HTTP/2 client keeps a complete response after a late reset" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    reset_processed = Channel{Nothing}(1)
    finish = Channel{Nothing}(1)
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_encoder = HT.Encoder()
        server_decoder = HT.Decoder()
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
            _ = HT.read_frame!(reader)
            headers_frame = _read_next_headers_frame!(reader)
            hf = headers_frame::HT.HeadersFrame
            _ = HT.decode_header_block(server_decoder, hf.header_block_fragment)
            encoded = HT.encode_header_block(server_encoder, HT.HeaderField[HT.HeaderField(":status", "200", false)])
            _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(hf.stream_id, false, true, encoded))
            _write_frame_to_conn!(accepted_conn, HT.DataFrame(hf.stream_id, true, collect(codeunits("complete"))))
            _write_frame_to_conn!(accepted_conn, HT.RSTStreamFrame(hf.stream_id, UInt32(0x8)))
            ping_data = ntuple(UInt8, 8)
            _write_frame_to_conn!(accepted_conn, HT.PingFrame(false, ping_data))
            while true
                frame = HT.read_frame!(reader)
                frame isa HT.PingFrame && (frame::HT.PingFrame).ack && break
            end
            put!(reset_processed, nothing)
            take!(finish)
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false)
    try
        request = HT.Request("GET", "/complete-late-reset"; host = address, body = HT.EmptyBody(), content_length = 0)
        response = HT.h2_roundtrip!(h2_conn, request)
        take!(reset_processed)
        @test String(_read_all_h2_body(response.body)) == "complete"
        @test HT.body_closed(response.body)
        @test HT._stream_state(h2_conn, (response.body::HT.H2Body).stream_id) === nothing
        @test isempty(HT._cancel_callbacks!(HT.get_request_context(request)).list)
        @test HT._h2_conn_reusable(h2_conn)
    finally
        put!(finish, nothing)
        _wait_task_h2!(server_task)
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 client keeps a complete response when another stream fails with the connection" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    allow_close = Channel{Nothing}(1)
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_encoder = HT.Encoder()
        server_decoder = HT.Decoder()
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
            _ = HT.read_frame!(reader)
            first_headers_frame = _read_next_headers_frame!(reader)
            first_hf = first_headers_frame::HT.HeadersFrame
            _ = HT.decode_header_block(server_decoder, first_hf.header_block_fragment)
            encoded = HT.encode_header_block(server_encoder, HT.HeaderField[HT.HeaderField(":status", "200", false)])
            _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(first_hf.stream_id, false, true, encoded))
            _write_frame_to_conn!(accepted_conn, HT.DataFrame(first_hf.stream_id, true, collect(codeunits("complete"))))
            second_headers_frame = _read_next_headers_frame!(reader)
            second_hf = second_headers_frame::HT.HeadersFrame
            _ = HT.decode_header_block(server_decoder, second_hf.header_block_fragment)
            _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(second_hf.stream_id, false, true, encoded))
            take!(allow_close)
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false)
    try
        complete_request = HT.Request("GET", "/complete"; host = address, body = HT.EmptyBody(), content_length = 0)
        complete_response = HT.h2_roundtrip!(h2_conn, complete_request)
        incomplete_request = HT.Request("GET", "/incomplete"; host = address, body = HT.EmptyBody(), content_length = 0)
        incomplete_response = HT.h2_roundtrip!(h2_conn, incomplete_request)
        put!(allow_close, nothing)
        _wait_task_h2!(server_task)
        @test String(_read_all_h2_body(complete_response.body)) == "complete"
        @test_throws HT.ProtocolError HT.body_read!(incomplete_response.body, Vector{UInt8}(undef, 1))
        HT.body_close!(incomplete_response.body)
        @test HT.body_closed(complete_response.body)
        @test HT._stream_state(h2_conn, (complete_response.body::HT.H2Body).stream_id) === nothing
        @test isempty(HT._cancel_callbacks!(HT.get_request_context(complete_request)).list)
        @test !HT._h2_conn_reusable(h2_conn)
    finally
        isready(allow_close) || put!(allow_close, nothing)
        _wait_task_h2!(server_task)
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 high-level client retries a read-loop connection failure" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    address = ND.join_host_port("127.0.0.1", Int((NC.addr(listener)::NC.SocketAddrV4).port))
    accept_count = Ref(0)
    server_task = Threads.@spawn begin
        for attempt in 1:2
            conn = NC.accept(listener)
            accept_count[] += 1
            reader = HT._ConnReader(conn)
            try
                _ = _read_exact_h2_tcp!(conn, length(HT._H2_PREFACE))
                _ = HT.read_frame!(reader)
                _write_frame_to_conn!(conn, HT.SettingsFrame(false, Pair{UInt16,UInt32}[]))
                request_headers = _read_next_headers_frame!(reader)
                if attempt == 1
                    # The read loop wraps this established-connection EOF in a
                    # ProtocolError. The high-level retry policy must inspect
                    # that cause and create a second H2 connection.
                    continue
                end
                encoder = HT.Encoder()
                encoded = HT.encode_header_block(
                    encoder,
                    HT.HeaderField[
                        HT.HeaderField(":status", "200", false),
                        HT.HeaderField("content-length", "2", false),
                    ],
                )
                _write_frame_to_conn!(conn, HT.HeadersFrame(request_headers.stream_id, false, true, encoded))
                _write_frame_to_conn!(conn, HT.DataFrame(request_headers.stream_id, true, collect(codeunits("ok"))))
            finally
                HTTP.@try_ignore NC.close(conn)
            end
        end
        return nothing
    end
    client = HT.Client(cookiejar = nothing)
    try
        response = HT.get(
            client,
            "http://$(address)/retry-read-loop";
            protocol = :h2,
            retries = 1,
            retry_bucket = false,
        )
        @test response.status == 200
        @test String(response.body) == "ok"
        _wait_task_h2!(server_task)
        @test accept_count[] == 2
    finally
        close(client)
        HTTP.@try_ignore NC.close(listener)
        HTTP.@try_ignore wait(server_task)
    end
end

@testset "HTTP/2 public roundtrip wraps established TLS record truncation" begin
    listener = TL.listen(
        "tcp",
        "127.0.0.1:0",
        TL.Config(
            verify_peer = false,
            cert_file = _TLS_CERT_PATH,
            key_file = _TLS_KEY_PATH,
            alpn_protocols = ["h2"],
        );
        backlog = 8,
    )
    port = Int((TL.addr(listener)::NC.SocketAddrV4).port)
    address = ND.join_host_port("localhost", port)
    server_task = Threads.@spawn begin
        tls_conn = nothing
        try
            tls_conn = TL.accept(listener)
            TL.handshake!(tls_conn::TL.Conn)
            reader = HT._ConnReader(tls_conn::TL.Conn)
            _ = _read_exact_h2_tcp!(tls_conn::TL.Conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(tls_conn::TL.Conn, HT.SettingsFrame(false, Pair{UInt16,UInt32}[]))
            flush(tls_conn::TL.Conn)
            _ = _read_next_headers_frame!(reader)
            tcp = TL.net_conn(tls_conn::TL.Conn)::NC.Conn
            _write_all_h2_tcp!(tcp, UInt8[0x17, 0x03, 0x03, 0x00, 0x10, 0x00])
            HTTP.@try_ignore NC.close(tcp)
        finally
            tls_conn === nothing || HTTP.@try_ignore TL.close(tls_conn::TL.Conn)
        end
        return nothing
    end
    h2_conn = nothing
    try
        h2_conn = HT.connect_h2!(
            address;
            secure = true,
            tls_config = TL.Config(
                verify_peer = false,
                verify_hostname = false,
                server_name = "localhost",
                alpn_protocols = ["h2"],
            ),
        )
        request = HT.Request("GET", "/truncated"; host = address, body = HT.EmptyBody(), content_length = 0)
        err = try
            HT.h2_roundtrip!(h2_conn::HT.H2Connection, request)
            nothing
        catch caught
            caught
        end
        @test err isa HT.TLSTransportError
        @test (err::HT.TLSTransportError).cause isa TL.TLSError
        _wait_task_h2!(server_task)
    finally
        h2_conn === nothing || close(h2_conn::HT.H2Connection)
        HTTP.@try_ignore TL.close(listener)
        HTTP.@try_ignore wait(server_task)
    end
end

@testset "HTTP/2 client requires initial SETTINGS before other frames" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.PingFrame(false, ntuple(_ -> UInt8(0), 8)))
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    try
        @test_throws HT.ProtocolError HT.connect_h2!(address; secure = false)
        _wait_task_h2!(server_task)
    finally
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 connect_h2! respects connect deadline" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    try
        @test_throws Reseau.IOPoll.DeadlineExceededError HT.connect_h2!(address; secure=false, connect_deadline_ns=Int64(1))
    finally
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 client rejects server ENABLE_PUSH settings" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[UInt16(0x2) => UInt32(1)]))
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    try
        @test_throws HT.ProtocolError HT.connect_h2!(address; secure = false)
        _wait_task_h2!(server_task)
    finally
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 client response_header_timeout bounds header wait" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    release_server = Channel{Nothing}(1)
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_encoder = HT.Encoder()
        server_decoder = HT.Decoder()
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
            _ = HT.read_frame!(reader)
            headers_frame = _read_next_headers_frame!(reader)
            hf = headers_frame::HT.HeadersFrame
            _ = HT.decode_header_block(server_decoder, hf.header_block_fragment)
            take!(release_server)
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false)
    try
        request = HT.Request("GET", "/slow-headers"; host = address, body = HT.EmptyBody(), content_length = 0)
        request_timeout_ns, timeout_config = HT._resolve_request_timeout_settings(0, 0, 1.0e-9)
        HT._apply_request_timeout_settings!(HT.get_request_context(request), request_timeout_ns, timeout_config)
        @test_throws Reseau.IOPoll.DeadlineExceededError HT.h2_roundtrip!(h2_conn, request)
        put!(release_server, nothing)
        _wait_task_h2!(server_task)
    finally
        isready(release_server) || HTTP.@try_ignore put!(release_server, nothing)
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
        HTTP.@try_ignore fetch(server_task)
    end
end

@testset "HTTP/2 client read_idle_timeout bounds body waits" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    partial_body_sent = Channel{Nothing}(1)
    release_server = Channel{Nothing}(1)
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_encoder = HT.Encoder()
        server_decoder = HT.Decoder()
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
            _ = HT.read_frame!(reader)
            headers_frame = _read_next_headers_frame!(reader)
            hf = headers_frame::HT.HeadersFrame
            _ = HT.decode_header_block(server_decoder, hf.header_block_fragment)
            encoded = HT.encode_header_block(server_encoder, HT.HeaderField[HT.HeaderField(":status", "200", false)])
            _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(hf.stream_id, false, true, encoded))
            _write_frame_to_conn!(accepted_conn, HT.DataFrame(hf.stream_id, false, UInt8[UInt8('a')]))
            put!(partial_body_sent, nothing)
            take!(release_server)
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false)
    response = nothing
    try
        request = HT.Request("GET", "/slow-body"; host = address, body = HT.EmptyBody(), content_length = 0)
        ctx = HT.get_request_context(request)
        request_timeout_ns, timeout_config = HT._resolve_request_timeout_settings(0, 0, 0, 60)
        HT._apply_request_timeout_settings!(ctx, request_timeout_ns, timeout_config)
        response = HT.h2_roundtrip!(h2_conn, request)
        buf = Vector{UInt8}(undef, 8)
        @test HT.body_read!(response.body, buf) == 1
        @test buf[1] == UInt8('a')
        take!(partial_body_sent)
        HT.set_deadline!(ctx, 1)
        @test_throws Reseau.IOPoll.DeadlineExceededError HT.body_read!(response.body, buf)
        put!(release_server, nothing)
        _wait_task_h2!(server_task)
    finally
        isready(release_server) || HTTP.@try_ignore put!(release_server, nothing)
        response === nothing || HTTP.@try_ignore HT.body_close!(response.body)
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
        HTTP.@try_ignore fetch(server_task)
    end
end

@testset "HTTP/2 client read_idle_timeout allows delayed first body frame" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    release_body = Channel{Nothing}(1)
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_encoder = HT.Encoder()
        server_decoder = HT.Decoder()
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
            _ = HT.read_frame!(reader)
            headers_frame = _read_next_headers_frame!(reader)
            hf = headers_frame::HT.HeadersFrame
            _ = HT.decode_header_block(server_decoder, hf.header_block_fragment)
            encoded = HT.encode_header_block(server_encoder, HT.HeaderField[HT.HeaderField(":status", "200", false)])
            _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(hf.stream_id, false, true, encoded))
            take!(release_body)
            _write_frame_to_conn!(accepted_conn, HT.DataFrame(hf.stream_id, true, UInt8[UInt8('o'), UInt8('k')]))
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false)
    response = nothing
    try
        request = HT.Request("GET", "/delayed-body"; host = address, body = HT.EmptyBody(), content_length = 0)
        request_timeout_ns, timeout_config = HT._resolve_request_timeout_settings(0, 0, 0, 60)
        HT._apply_request_timeout_settings!(HT.get_request_context(request), request_timeout_ns, timeout_config)
        response = HT.h2_roundtrip!(h2_conn, request)
        # The reader waits on the stream's condition, with its read deadline
        # registered, and the DATA frame wakes it.
        body = response.body::HT.H2Body
        watch = h2_conn.deadline_watch
        reader = errormonitor(Threads.@spawn String(_read_all_h2_body(body)))
        while !istaskdone(reader) && lock(() -> isempty(watch.conds), watch.lock)
            yield()
        end
        # The reader registers while it holds the stream lock and releases it by parking.
        @test lock(() -> !isempty(body.state.condition.waitq), body.state.lock)
        put!(release_body, nothing)
        @test fetch(reader) == "ok"
        @test isempty(h2_conn.deadline_watch.conds)
        _wait_task_h2!(server_task)
    finally
        isready(release_body) || HTTP.@try_ignore put!(release_body, nothing)
        response === nothing || HTTP.@try_ignore HT.body_close!(response.body)
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end
    # Closing the connection wakes the watcher, which ends once it finds no registration.
    watch = h2_conn.deadline_watch
    while lock(() -> watch.timer !== nothing, watch.lock)
        yield()
    end
    @test lock(() -> isempty(watch.conds) && !watch.wake_all, watch.lock)
end

@testset "HTTP/2 client write_idle_timeout bounds flow-control stalls" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    data_received = Channel{Nothing}(1)
    release_server = Channel{Nothing}(1)
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_decoder = HT.Decoder()
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[UInt16(0x4) => UInt32(1)]))
            _ = HT.read_frame!(reader)
            headers_frame = _read_next_headers_frame!(reader)
            hf = headers_frame::HT.HeadersFrame
            _ = HT.decode_header_block(server_decoder, hf.header_block_fragment)
            data = HT.read_frame!(reader)
            @test data isa HT.DataFrame
            put!(data_received, nothing)
            take!(release_server)
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false)
    try
        ctx = HT.RequestContext()
        read_count = Ref(0)
        body = HT.CallbackBody(dst -> begin
            read_count[] += 1
            if read_count[] == 1
                dst[1] = UInt8('a')
                return 1
            elseif read_count[] == 2
                copyto!(dst, 1, collect(codeunits("bcd")), 1, 3)
                return 3
            end
            HT.set_deadline!(ctx, 1)
            return 0
        end, () -> nothing)
        request = HT.Request("POST", "/slow-upload"; host = address, body = body, content_length = 4)
        request.context = ctx
        request_timeout_ns, timeout_config = HT._resolve_request_timeout_settings(0, 0, 0, 0, 60)
        HT._apply_request_timeout_settings!(ctx, request_timeout_ns, timeout_config)
        @test_throws Reseau.IOPoll.DeadlineExceededError HT.h2_roundtrip!(h2_conn, request)
        take!(data_received)
        put!(release_server, nothing)
        _wait_task_h2!(server_task)
    finally
        isready(release_server) || HTTP.@try_ignore put!(release_server, nothing)
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
        HTTP.@try_ignore fetch(server_task)
    end
end

@testset "HTTP/2 client honors peer header table size settings" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_encoder = HT.Encoder()
        server_decoder = HT.Decoder()
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[UInt16(0x1) => UInt32(0)]))
            _ = HT.read_frame!(reader)
            for _ in 1:2
                headers_frame = _read_next_headers_frame!(reader)
                decoded = HT.decode_header_block(server_decoder, (headers_frame::HT.HeadersFrame).header_block_fragment)
                @test any(field -> field.name == "x-dyn" && field.value == "same", decoded)
                @test isempty(server_decoder.table.entries)
                encoded = HT.encode_header_block(server_encoder, HT.HeaderField[HT.HeaderField(":status", "200", false)])
                _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(headers_frame.stream_id, true, true, encoded))
            end
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false)
    try
        headers = HT.Headers()
        HT.setheader(headers, "X-Dyn", "same")
        req1 = HT.Request("GET", "/one"; host = address, headers = headers, body = HT.EmptyBody(), content_length = 0)
        req2 = HT.Request("GET", "/two"; host = address, headers = headers, body = HT.EmptyBody(), content_length = 0)
        @test HT.h2_roundtrip!(h2_conn, req1).status == 200
        @test HT.h2_roundtrip!(h2_conn, req2).status == 200
        _wait_task_h2!(server_task)
    finally
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 client rejects request headers above peer max header list size" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[UInt16(0x6) => UInt32(96)]))
            _ = HT.read_frame!(reader)
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false)
    try
        headers = HT.Headers()
        HT.setheader(headers, "X-A", repeat("a", 20))
        HT.setheader(headers, "X-B", repeat("b", 20))
        request = HT.Request("GET", "/too-many-request-headers"; host = address, headers = headers, body = HT.EmptyBody(), content_length = 0)
        @test_throws HT.ProtocolError HT.h2_roundtrip!(h2_conn, request)
        _wait_task_h2!(server_task)
    finally
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 client fragments large request headers" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    large_value = repeat("x", 20_000)
    continuation_count = Ref(0)
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_encoder = HT.Encoder()
        server_decoder = HT.Decoder()
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
            _ = HT.read_frame!(reader)
            headers_frame, fragments, frames = _read_h2_header_block_frames!(reader)
            continuation_count[] = count(frame -> frame isa HT.ContinuationFrame, frames)
            @test continuation_count[] > 0
            decoded = HT.decode_header_block(server_decoder, fragments)
            @test any(field -> field.name == "x-big" && field.value == large_value, decoded)
            encoded = HT.encode_header_block(server_encoder, HT.HeaderField[HT.HeaderField(":status", "200", false)])
            _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(headers_frame.stream_id, false, true, encoded))
            _write_frame_to_conn!(accepted_conn, HT.DataFrame(headers_frame.stream_id, true, collect(codeunits("ok"))))
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false)
    try
        headers = HT.Headers()
        HT.setheader(headers, "X-Big", large_value)
        request = HT.Request("GET", "/fragmented"; host = address, headers = headers, body = HT.EmptyBody(), content_length = 0)
        response = HT.h2_roundtrip!(h2_conn, request)
        @test response.status == 200
        @test String(_read_all_h2_body(response.body)) == "ok"
        _wait_task_h2!(server_task)
        @test continuation_count[] > 0
    finally
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 client sends header frames up to the peer's SETTINGS_MAX_FRAME_SIZE" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    large_value = repeat("x", 20_000)
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[UInt16(0x5) => UInt32(1 << 20)]))
            _ = HT.read_frame!(reader)
            # `read_frame!` rejects frames over the default 16 KiB; read this one by hand.
            header = _read_exact_h2_tcp!(reader, 9)
            @test header[4] == HT.FRAME_HEADERS
            @test header[5] & HT.FLAG_END_HEADERS == HT.FLAG_END_HEADERS
            block = _read_exact_h2_tcp!(reader, (Int(header[1]) << 16) | (Int(header[2]) << 8) | Int(header[3]))
            @test length(block) > 16_384
            decoded = HT.decode_header_block(HT.Decoder(), block)
            @test any(field -> field.name == "x-big" && field.value == large_value, decoded)
            encoded = HT.encode_header_block(HT.Encoder(), HT.HeaderField[HT.HeaderField(":status", "204", false)])
            _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(UInt32(1), true, true, encoded))
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false)
    try
        request = HT.Request("GET", "/one-frame"; host = address, headers = ["X-Big" => large_value])
        @test HT.h2_roundtrip!(h2_conn, request).status == 204
        _wait_task_h2!(server_task)
    finally
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 client rejects oversized accumulated response header blocks" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    large_value = String(UInt8[UInt8(0x21 + ((i - 1) % 90)) for i in 1:512])
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_encoder = HT.Encoder()
        server_decoder = HT.Decoder()
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
            _ = HT.read_frame!(reader)
            headers_frame = _read_next_headers_frame!(reader)
            _ = HT.decode_header_block(server_decoder, (headers_frame::HT.HeadersFrame).header_block_fragment)
            response_headers = HT.HeaderField[
                HT.HeaderField(":status", "200", false),
                HT.HeaderField("x-huge", large_value, false),
            ]
            encoded = HT.encode_header_block(server_encoder, response_headers)
            @test length(encoded) > 64
            split_idx = max(1, length(encoded) ÷ 2)
            _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(headers_frame.stream_id, false, false, encoded[1:split_idx]))
            _write_frame_to_conn!(accepted_conn, HT.ContinuationFrame(headers_frame.stream_id, true, encoded[(split_idx + 1):end]))
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false)
    try
        h2_conn.max_header_block_bytes = 64
        request = HT.Request("GET", "/too-large-headers"; host = address, body = HT.EmptyBody(), content_length = 0)
        @test_throws HT.ProtocolError HT.h2_roundtrip!(h2_conn, request)
        _wait_task_h2!(server_task)
    finally
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 client rejects oversized decoded response header lists" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_encoder = HT.Encoder()
        server_decoder = HT.Decoder()
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
            _ = HT.read_frame!(reader)
            headers_frame = _read_next_headers_frame!(reader)
            _ = HT.decode_header_block(server_decoder, (headers_frame::HT.HeadersFrame).header_block_fragment)
            response_headers = HT.HeaderField[
                HT.HeaderField(":status", "200", false),
                HT.HeaderField("x-a", repeat("a", 20), false),
                HT.HeaderField("x-b", repeat("b", 20), false),
            ]
            encoded = HT.encode_header_block(server_encoder, response_headers)
            _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(headers_frame.stream_id, true, true, encoded))
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false)
    try
        HT.set_max_header_list_size!(h2_conn.decoder, 96)
        HT.set_max_string_length!(h2_conn.decoder, 96)
        request = HT.Request("GET", "/too-many-headers"; host = address, body = HT.EmptyBody(), content_length = 0)
        err = try
            HT.h2_roundtrip!(h2_conn, request)
            nothing
        catch caught
            caught
        end
        @test err isa HT.ProtocolError
        @test (err::HT.ProtocolError).err isa HT.ParseError
        _wait_task_h2!(server_task)
    finally
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 client roundtrip" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    seen_paths = String[]
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_encoder = HT.Encoder()
        server_decoder = HT.Decoder()
        try
            preface = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            preface == HT._H2_PREFACE || error("invalid h2 preface")
            client_settings = HT.read_frame!(reader)
            client_settings isa HT.SettingsFrame || error("expected client settings frame")
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
            client_ack = HT.read_frame!(reader)
            client_ack isa HT.SettingsFrame || error("expected client settings ack")
            (client_ack::HT.SettingsFrame).ack || error("expected settings ack flag")
            headers_frame = _read_next_headers_frame!(reader)
            headers_frame isa HT.HeadersFrame || error("expected headers frame")
            hf = headers_frame::HT.HeadersFrame
            decoded_headers = HT.decode_header_block(server_decoder, hf.header_block_fragment)
            for header in decoded_headers
                header.name == ":path" && push!(seen_paths, header.value)
            end
            response_headers = HT.HeaderField[HT.HeaderField(":status", "200", false)]
            encoded = HT.encode_header_block(server_encoder, response_headers)
            _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(hf.stream_id, false, true, encoded))
            _write_frame_to_conn!(accepted_conn, HT.DataFrame(hf.stream_id, true, collect(codeunits("ok"))))
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false)
    try
        request = HT.Request("GET", "/h2"; host = address, body = HT.EmptyBody(), content_length = 0)
        response = HT.h2_roundtrip!(h2_conn, request)
        @test response.status == 200
        @test String(_read_all_h2_body(response.body)) == "ok"
        _wait_task_h2!(server_task)
        @test seen_paths == ["/h2"]
    finally
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 downloads do not allocate per DATA frame" begin
    payload = rand(UInt8, 4 << 20)
    listener = TL.listen("tcp", "127.0.0.1:0", TL.Config(
        verify_peer = false, cert_file = _TLS_CERT_PATH, key_file = _TLS_KEY_PATH, alpn_protocols = ["h2"]); backlog = 8)
    server = HT.serve!(request -> HT.Response(200, payload), listener)
    client = HT.Client(transport = HT.Transport(tls_config = TL.Config(verify_peer = false, server_name = "localhost")))
    sink = Vector{UInt8}(undef, length(payload))
    url = "https://$(HT.server_addr(server))/"
    try
        download() = HT.get(url; client, response_stream = sink)
        for _ in 1:3
            @test download().proto_major == 2
        end
        # Server writes and client reads reuse their buffers, so the bytes allocated
        # by both ends are a small fraction of the 256 DATA frames' payload.
        @test @allocated(download()) < length(payload) ÷ 4
        @test sink == payload
    finally
        close(client)
        HT.forceclose(server)
        wait(server)
    end
end

@testset "HTTP/2 client exposes response trailers after body EOF" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_encoder = HT.Encoder()
        server_decoder = HT.Decoder()
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
            _ = HT.read_frame!(reader)
            headers_frame = _read_next_headers_frame!(reader)
            hf = headers_frame::HT.HeadersFrame
            _ = HT.decode_header_block(server_decoder, hf.header_block_fragment)
            encoded = HT.encode_header_block(server_encoder, HT.HeaderField[HT.HeaderField(":status", "200", false)])
            _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(hf.stream_id, false, true, encoded))
            _write_frame_to_conn!(accepted_conn, HT.DataFrame(hf.stream_id, false, collect(codeunits("ok"))))
            trailer_fields = HT.HeaderField[HT.HeaderField("x-trailer", "done", false)]
            trailer_block = HT.encode_header_block(server_encoder, trailer_fields)
            _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(hf.stream_id, true, true, trailer_block))
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false)
    try
        request = HT.Request("GET", "/trailers"; host = address, body = HT.EmptyBody(), content_length = 0)
        response = HT.h2_roundtrip!(h2_conn, request)
        @test response.status == 200
        @test String(_read_all_h2_body(response.body)) == "ok"
        @test HT.header(response.trailers, "X-Trailer") == "done"
        _wait_task_h2!(server_task)
    finally
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 client rejects invalid response trailer pseudo-headers" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_encoder = HT.Encoder()
        server_decoder = HT.Decoder()
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
            _ = HT.read_frame!(reader)
            headers_frame = _read_next_headers_frame!(reader)
            hf = headers_frame::HT.HeadersFrame
            _ = HT.decode_header_block(server_decoder, hf.header_block_fragment)
            encoded = HT.encode_header_block(server_encoder, HT.HeaderField[HT.HeaderField(":status", "200", false)])
            _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(hf.stream_id, false, true, encoded))
            _write_frame_to_conn!(accepted_conn, HT.DataFrame(hf.stream_id, false, collect(codeunits("ok"))))
            bad_trailers = HT.encode_header_block(server_encoder, HT.HeaderField[HT.HeaderField(":status", "204", false)])
            _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(hf.stream_id, true, true, bad_trailers))
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false)
    try
        request = HT.Request("GET", "/bad-trailer"; host = address, body = HT.EmptyBody(), content_length = 0)
        result = try
            HT.h2_roundtrip!(h2_conn, request)
        catch err
            err
        end
        if result isa Exception
            @test result isa HT.ProtocolError
        else
            response = result::HT.Response
            @test response.status == 200
            buf = Vector{UInt8}(undef, 8)
            first_result = try
                HT.body_read!(response.body, buf)
            catch err
                err
            end
            if first_result isa Exception
                @test first_result isa HT.ProtocolError
            else
                nread = first_result::Int
                @test nread == 2
                @test String(buf[1:nread]) == "ok"
                @test_throws HT.ProtocolError HT.body_read!(response.body, buf)
            end
        end
        _wait_task_h2!(server_task)
    finally
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

# Scripted HTTP/2 origin for the informational-response tests (#1360): performs
# the connection preface, reads one request head, then hands `respond!` the
# accepted connection, the request's stream id and the server HPACK encoder.
function _h2_serve_scripted_response(respond!)
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_encoder = HT.Encoder()
        server_decoder = HT.Decoder()
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
            _ = HT.read_frame!(reader)
            hf = _read_next_headers_frame!(reader)
            _ = HT.decode_header_block(server_decoder, hf.header_block_fragment)
            respond!(accepted_conn, hf.stream_id, server_encoder)
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    return listener, address, server_task
end

# Runs one request against a scripted origin and returns the error the
# roundtrip (or the body read) raised, or the body bytes when it succeeded.
function _h2_scripted_roundtrip_result(address::String, target::String; http2_settings::HT.HTTP2Settings = HT.HTTP2Settings())
    h2_conn = HT.connect_h2!(address; secure = false, http2_settings)
    try
        request = HT.Request("GET", target; host = address, body = HT.EmptyBody(), content_length = 0)
        return try
            response = HT.h2_roundtrip!(h2_conn, request)
            _read_all_h2_body(response.body)
        catch err
            err
        end
    finally
        close(h2_conn)
    end
end

# Like `_h2_scripted_roundtrip_result`, but `nothing` when the request succeeded.
function _h2_scripted_roundtrip_error(address::String, target::String; http2_settings::HT.HTTP2Settings = HT.HTTP2Settings())
    result = _h2_scripted_roundtrip_result(address, target; http2_settings)
    return result isa Exception ? result : nothing
end

@testset "HTTP/2 client skips informational responses before the final head (#1360)" begin
    listener, address, server_task = _h2_serve_scripted_response() do conn, stream_id, enc
        # 100 Continue: a bare informational block.
        continue_block = HT.encode_header_block(enc, HT.HeaderField[HT.HeaderField(":status", "100", false)])
        _write_frame_to_conn!(conn, HT.HeadersFrame(stream_id, false, true, continue_block))
        # 103 Early Hints, split across HEADERS + CONTINUATION.
        hints_block = HT.encode_header_block(enc, HT.HeaderField[
            HT.HeaderField(":status", "103", false),
            HT.HeaderField("link", "</style.css>; rel=preload; as=style", false),
        ])
        mid = cld(length(hints_block), 2)
        _write_frame_to_conn!(conn, HT.HeadersFrame(stream_id, false, false, hints_block[1:mid]))
        _write_frame_to_conn!(conn, HT.ContinuationFrame(stream_id, true, hints_block[(mid + 1):end]))
        # The final head, the body and trailers.
        final_block = HT.encode_header_block(enc, HT.HeaderField[
            HT.HeaderField(":status", "200", false),
            HT.HeaderField("content-length", "2", false),
            HT.HeaderField("x-final", "yes", false),
        ])
        _write_frame_to_conn!(conn, HT.HeadersFrame(stream_id, false, true, final_block))
        _write_frame_to_conn!(conn, HT.DataFrame(stream_id, false, collect(codeunits("ok"))))
        trailer_block = HT.encode_header_block(enc, HT.HeaderField[HT.HeaderField("x-trailer", "done", false)])
        _write_frame_to_conn!(conn, HT.HeadersFrame(stream_id, true, true, trailer_block))
        return nothing
    end
    h2_conn = HT.connect_h2!(address; secure = false)
    try
        request = HT.Request("GET", "/hints"; host = address, body = HT.EmptyBody(), content_length = 0)
        response = HT.h2_roundtrip!(h2_conn, request)
        @test response.status == 200
        @test HT.header(response.headers, "x-final") == "yes"
        # Headers of the informational blocks do not leak into the response.
        @test !HT.hasheader(response.headers, "link")
        @test String(_read_all_h2_body(response.body)) == "ok"
        @test HT.header(response.trailers, "x-trailer") == "done"
        _wait_task_h2!(server_task)
    finally
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 high-level client returns the final response after 103 Early Hints (#1360)" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    address = ND.join_host_port("127.0.0.1", Int((NC.addr(listener)::NC.SocketAddrV4).port))
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_encoder = HT.Encoder()
        server_decoder = HT.Decoder()
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
            # Two requests on the pooled connection: `/hints` answers with a
            # 103 before its 200, `/plain` answers with the 200 alone.
            for _ in 1:2
                hf = _read_next_headers_frame!(reader)
                fields = HT.decode_header_block(server_decoder, hf.header_block_fragment)
                path_index = findfirst(f -> f.name == ":path", fields)
                path = fields[path_index::Int].value
                if path == "/hints"
                    hints_block = HT.encode_header_block(server_encoder, HT.HeaderField[
                        HT.HeaderField(":status", "103", false),
                        HT.HeaderField("link", "</style.css>; rel=preload; as=style", false),
                    ])
                    _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(hf.stream_id, false, true, hints_block))
                end
                body = path == "/hints" ? "hinted" : "plain"
                final_block = HT.encode_header_block(server_encoder, HT.HeaderField[
                    HT.HeaderField(":status", "200", false),
                    HT.HeaderField("content-length", string(sizeof(body)), false),
                ])
                _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(hf.stream_id, false, true, final_block))
                _write_frame_to_conn!(accepted_conn, HT.DataFrame(hf.stream_id, true, collect(codeunits(body))))
            end
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    client = HT.Client(cookiejar = nothing)
    try
        hinted = HT.get(client, "http://$(address)/hints"; protocol = :h2)
        @test hinted.status == 200
        @test String(hinted.body) == "hinted"
        @test !HT.hasheader(hinted.headers, "link")
        plain = HT.get(client, "http://$(address)/plain"; protocol = :h2)
        @test plain.status == 200
        @test String(plain.body) == "plain"
        _wait_task_h2!(server_task)
    finally
        close(client)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 client rejects an informational response that ends the stream (#1360)" begin
    listener, address, server_task = _h2_serve_scripted_response() do conn, stream_id, enc
        block = HT.encode_header_block(enc, HT.HeaderField[HT.HeaderField(":status", "103", false)])
        _write_frame_to_conn!(conn, HT.HeadersFrame(stream_id, true, true, block))
        return nothing
    end
    try
        err = _h2_scripted_roundtrip_error(address, "/early-hints-end-stream")
        @test err isa HT.ProtocolError
        @test err isa HT.ProtocolError && occursin("informational response 103 must not end the stream", sprint(showerror, err))
        _wait_task_h2!(server_task)
    finally
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 client rejects 101 Switching Protocols (#1360)" begin
    listener, address, server_task = _h2_serve_scripted_response() do conn, stream_id, enc
        block = HT.encode_header_block(enc, HT.HeaderField[HT.HeaderField(":status", "101", false)])
        _write_frame_to_conn!(conn, HT.HeadersFrame(stream_id, false, true, block))
        return nothing
    end
    try
        err = _h2_scripted_roundtrip_error(address, "/switching-protocols")
        @test err isa HT.ProtocolError
        @test err isa HT.ProtocolError && occursin("101 Switching Protocols", sprint(showerror, err))
        _wait_task_h2!(server_task)
    finally
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 client rejects DATA between an informational response and the final head (#1360)" begin
    listener, address, server_task = _h2_serve_scripted_response() do conn, stream_id, enc
        block = HT.encode_header_block(enc, HT.HeaderField[HT.HeaderField(":status", "103", false)])
        _write_frame_to_conn!(conn, HT.HeadersFrame(stream_id, false, true, block))
        _write_frame_to_conn!(conn, HT.DataFrame(stream_id, true, collect(codeunits("ok"))))
        return nothing
    end
    try
        err = _h2_scripted_roundtrip_error(address, "/data-before-head")
        @test err isa HT.ProtocolError
        @test err isa HT.ProtocolError && occursin("DATA frame received before the response headers", sprint(showerror, err))
        _wait_task_h2!(server_task)
    finally
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 client applies END_STREAM once a multi-frame header block completes" begin
    # Trailers whose block starts on a HEADERS frame carrying END_STREAM and
    # ends on a CONTINUATION frame.
    # Keep the peer open until the client consumes all frames. Closing with
    # unread control frames can reset the socket on Windows.
    consumed = Base.Event()
    listener, address, server_task = _h2_serve_scripted_response() do conn, stream_id, enc
        final_block = HT.encode_header_block(enc, HT.HeaderField[
            HT.HeaderField(":status", "200", false),
            HT.HeaderField("content-length", "2", false),
        ])
        _write_frame_to_conn!(conn, HT.HeadersFrame(stream_id, false, true, final_block))
        _write_frame_to_conn!(conn, HT.DataFrame(stream_id, false, collect(codeunits("ok"))))
        trailer_block = HT.encode_header_block(enc, HT.HeaderField[
            HT.HeaderField("x-trailer", "done", false),
            HT.HeaderField("x-more", "split", false),
        ])
        mid = cld(length(trailer_block), 2)
        _write_frame_to_conn!(conn, HT.HeadersFrame(stream_id, true, false, trailer_block[1:mid]))
        _write_frame_to_conn!(conn, HT.ContinuationFrame(stream_id, true, trailer_block[(mid + 1):end]))
        wait(consumed)
        return nothing
    end
    h2_conn = HT.connect_h2!(address; secure = false)
    try
        request = HT.Request("GET", "/split-trailers"; host = address, body = HT.EmptyBody(), content_length = 0)
        response = HT.h2_roundtrip!(h2_conn, request)
        @test response.status == 200
        @test String(_read_all_h2_body(response.body)) == "ok"
        @test HT.header(response.trailers, "x-trailer") == "done"
        @test HT.header(response.trailers, "x-more") == "split"
        notify(consumed)
        _wait_task_h2!(server_task)
    finally
        notify(consumed)
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end

    # A bodiless head whose block starts on a HEADERS frame carrying END_STREAM
    # and ends on a CONTINUATION frame.
    consumed2 = Base.Event()
    listener2, address2, server_task2 = _h2_serve_scripted_response() do conn, stream_id, enc
        head_block = HT.encode_header_block(enc, HT.HeaderField[
            HT.HeaderField(":status", "204", false),
            HT.HeaderField("x-split", "head", false),
        ])
        mid = cld(length(head_block), 2)
        _write_frame_to_conn!(conn, HT.HeadersFrame(stream_id, true, false, head_block[1:mid]))
        _write_frame_to_conn!(conn, HT.ContinuationFrame(stream_id, true, head_block[(mid + 1):end]))
        wait(consumed2)
        return nothing
    end
    h2_conn2 = HT.connect_h2!(address2; secure = false)
    try
        request = HT.Request("GET", "/split-head"; host = address2, body = HT.EmptyBody(), content_length = 0)
        response = HT.h2_roundtrip!(h2_conn2, request)
        @test response.status == 204
        @test HT.header(response.headers, "x-split") == "head"
        @test isempty(_read_all_h2_body(response.body))
        notify(consumed2)
        _wait_task_h2!(server_task2)
    finally
        notify(consumed2)
        close(h2_conn2)
        HTTP.@try_ignore NC.close(listener2)
    end
end

@testset "HTTP/2 client keeps many response trailers in wire order" begin
    # A server picks how many trailer fields it sends, up to the client's
    # 10 MiB header list limit, so the client copies them in one pass. A
    # per-name copy would rescan the block for every name (quadratic) and
    # would join the repeated name below; one pass keeps wire order and keeps
    # the repeat as its own entry, as over HTTP/1.
    n = 60_000
    fields = [HT.HeaderField("x-t$(i)", string(i), false) for i in 1:n]
    push!(fields, HT.HeaderField("x-t1", "again", false))
    consumed = Base.Event()
    listener, address, server_task = _h2_serve_scripted_response() do conn, stream_id, enc
        head = HT.encode_header_block(enc, HT.HeaderField[HT.HeaderField(":status", "200", false)])
        _write_frame_to_conn!(conn, HT.HeadersFrame(stream_id, false, true, head))
        chunks = [collect(chunk) for chunk in Iterators.partition(HT.encode_header_block(enc, fields), 16_384)]
        _write_frame_to_conn!(conn, HT.HeadersFrame(stream_id, true, length(chunks) == 1, chunks[1]))
        for i in 2:length(chunks)
            _write_frame_to_conn!(conn, HT.ContinuationFrame(stream_id, i == length(chunks), chunks[i]))
        end
        wait(consumed)
        return nothing
    end
    h2_conn = HT.connect_h2!(address; secure = false)
    try
        request = HT.Request("GET", "/many-trailers"; host = address, body = HT.EmptyBody(), content_length = 0)
        response = HT.h2_roundtrip!(h2_conn, request)
        @test isempty(_read_all_h2_body(response.body))
        @test response.status == 200
        @test length(response.trailers) == n + 1
        @test response.trailers[1] == ("X-T1" => "1")
        @test response.trailers[n] == ("X-T$(n)" => string(n))
        @test response.trailers[end] == ("X-T1" => "again")
        @test HT.headers(response.trailers, "x-t1") == ["1", "again"]
        notify(consumed)
        _wait_task_h2!(server_task)
    finally
        notify(consumed)
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 client strips padded DATA payload bytes" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    window_updates = HT.WindowUpdateFrame[]
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_encoder = HT.Encoder()
        server_decoder = HT.Decoder()
        try
            preface = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            preface == HT._H2_PREFACE || error("invalid h2 preface")
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
            _ = HT.read_frame!(reader)
            headers_frame = _read_next_headers_frame!(reader)
            hf = headers_frame::HT.HeadersFrame
            _ = HT.decode_header_block(server_decoder, hf.header_block_fragment)
            response_headers = HT.HeaderField[HT.HeaderField(":status", "200", false)]
            encoded = HT.encode_header_block(server_encoder, response_headers)
            _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(hf.stream_id, false, true, encoded))
            _write_padded_data_frame_to_conn!(accepted_conn, hf.stream_id, collect(codeunits("ok")); end_stream = true, padding = 3)
            # Collect the client's WINDOW_UPDATE frames until it closes the connection.
            HTTP.@try_ignore while true
                frame = HT.read_frame!(reader)
                frame isa HT.WindowUpdateFrame && push!(window_updates, frame::HT.WindowUpdateFrame)
            end
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false)
    try
        request = HT.Request("GET", "/padded"; host = address, body = HT.EmptyBody(), content_length = 0)
        response = HT.h2_roundtrip!(h2_conn, request)
        @test response.status == 200
        @test String(_read_all_h2_body(response.body)) == "ok"
    finally
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end
    _wait_task_h2!(server_task)
    # The whole 6-byte payload (pad length octet + "ok" + 3 padding octets) is
    # flow-controlled, so all of it must be credited back at the connection level:
    # the 2 body bytes when they are read, the 4 padding bytes right away.
    @test sum(Int(f.window_size_increment) for f in window_updates if f.stream_id == UInt32(0); init = 0) == 6
    # Only the body bytes are credited on the stream itself; the padding refund
    # skips the stream-level update because the peer already ended the stream.
    @test [Int(f.window_size_increment) for f in window_updates if f.stream_id != UInt32(0)] == [2]
end

@testset "HTTP/2 client sequential streams" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    seen_streams = UInt32[]
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_encoder = HT.Encoder()
        server_decoder = HT.Decoder()
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
            _ = HT.read_frame!(reader)
            for _ in 1:2
                headers_frame = _read_next_headers_frame!(reader)
                hf = headers_frame::HT.HeadersFrame
                push!(seen_streams, hf.stream_id)
                _ = HT.decode_header_block(server_decoder, hf.header_block_fragment)
                encoded = HT.encode_header_block(server_encoder, HT.HeaderField[HT.HeaderField(":status", "200", false)])
                _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(hf.stream_id, false, true, encoded))
                _write_frame_to_conn!(accepted_conn, HT.DataFrame(hf.stream_id, true, collect(codeunits("s" * string(hf.stream_id)))))
            end
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false)
    try
        req1 = HT.Request("GET", "/a"; host = address, body = HT.EmptyBody(), content_length = 0)
        req2 = HT.Request("GET", "/b"; host = address, body = HT.EmptyBody(), content_length = 0)
        res1 = HT.h2_roundtrip!(h2_conn, req1)
        res2 = HT.h2_roundtrip!(h2_conn, req2)
        @test res1.status == 200
        @test res2.status == 200
        @test String(_read_all_h2_body(res1.body)) == "s1"
        @test String(_read_all_h2_body(res2.body)) == "s3"
        _wait_task_h2!(server_task)
        @test seen_streams == UInt32[1, 3]
    finally
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 client splits large DATA request body" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    frame_sizes = Int[]
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_encoder = HT.Encoder()
        server_decoder = HT.Decoder()
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
            _ = HT.read_frame!(reader)
            headers_frame = _read_next_headers_frame!(reader)
            hf = headers_frame::HT.HeadersFrame
            _ = HT.decode_header_block(server_decoder, hf.header_block_fragment)
            @test !hf.end_stream
            done = false
            while !done
                frame = HT.read_frame!(reader)
                if frame isa HT.DataFrame
                    df = frame::HT.DataFrame
                    df.stream_id == hf.stream_id || continue
                    push!(frame_sizes, length(df.data))
                    _write_frame_to_conn!(accepted_conn, HT.WindowUpdateFrame(UInt32(0), UInt32(length(df.data))))
                    _write_frame_to_conn!(accepted_conn, HT.WindowUpdateFrame(hf.stream_id, UInt32(length(df.data))))
                    done = df.end_stream
                end
            end
            encoded = HT.encode_header_block(server_encoder, HT.HeaderField[HT.HeaderField(":status", "200", false)])
            _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(hf.stream_id, false, true, encoded))
            _write_frame_to_conn!(accepted_conn, HT.DataFrame(hf.stream_id, true, collect(codeunits("ok"))))
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false)
    try
        payload = fill(UInt8('x'), 70_000)
        request = HT.Request("POST", "/upload"; host = address, body = HT.BytesBody(payload), content_length = length(payload))
        response = HT.h2_roundtrip!(h2_conn, request)
        @test response.status == 200
        @test String(_read_all_h2_body(response.body)) == "ok"
        _wait_task_h2!(server_task)
        @test length(frame_sizes) > 1
        @test all(n -> n <= 16_384, frame_sizes)
        @test sum(frame_sizes) == 70_000
    finally
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 high-level request supports iterable bodies" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    received = IOBuffer()
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_encoder = HT.Encoder()
        server_decoder = HT.Decoder()
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
            _ = HT.read_frame!(reader)
            headers_frame = _read_next_headers_frame!(reader)
            hf = headers_frame::HT.HeadersFrame
            decoded = HT.decode_header_block(server_decoder, hf.header_block_fragment)
            @test any(field -> field.name == ":path" && field.value == "/iter", decoded)
            done = hf.end_stream
            while !done
                frame = HT.read_frame!(reader)
                frame isa HT.DataFrame || continue
                df = frame::HT.DataFrame
                df.stream_id == hf.stream_id || continue
                write(received, df.data)
                done = df.end_stream
            end
            encoded = HT.encode_header_block(server_encoder, HT.HeaderField[HT.HeaderField(":status", "200", false)])
            _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(hf.stream_id, false, true, encoded))
            _write_frame_to_conn!(accepted_conn, HT.DataFrame(hf.stream_id, true, collect(codeunits("ok"))))
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    try
        response = HT.post("http://$(address)/iter"; body = ["hey", " there ", "sailor"], protocol = :h2)
        @test response.status == 200
        @test String(response.body) == "ok"
        _wait_task_h2!(server_task)
        @test String(take!(received)) == "hey there sailor"
    finally
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 request context cancellation resets in-flight stream" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    stream_ids = Channel{UInt32}(1)
    reset_codes = Channel{UInt32}(1)
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
            headers_frame = _read_next_headers_frame!(reader)
            stream_id = (headers_frame::HT.HeadersFrame).stream_id
            put!(stream_ids, stream_id)
            while true
                frame = HT.read_frame!(reader)
                if frame isa HT.RSTStreamFrame && (frame::HT.RSTStreamFrame).stream_id == stream_id
                    put!(reset_codes, (frame::HT.RSTStreamFrame).error_code)
                    break
                end
            end
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    client = HT.Client()
    ctx = HT.RequestContext()
    url = "http://$(address)/cancel"
    request_task = @async HT.get(url; protocol=:h2, context=ctx, client=client, retry=false)
    try
        take!(stream_ids)
        HT.cancel!(ctx; message = "user canceled h2")
        result = try
            fetch(request_task)
            (:ok, nothing)
        catch e
            inner = e isa Base.TaskFailedException ? e.task.exception : e
            (:err, inner)
        end
        @test result[1] == :err
        @test result[2] isa HT.CanceledError
        @test (result[2]::HT.CanceledError).message == "user canceled h2"
        @test isempty(HT._cancel_callbacks!(ctx).list)
        @test take!(reset_codes) == UInt32(0x8)
        _wait_task_h2!(server_task)
    finally
        close(client)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 client returns connection-level window credit for a body closed unread (#1371)" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    body_bytes = 4000
    late_bytes = 1000
    frames_after_close = HT.AbstractFrame[]
    late_refund_seen = Channel{Bool}(1)
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_encoder = HT.Encoder()
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
            headers_frame = _read_next_headers_frame!(reader)
            hf = headers_frame::HT.HeadersFrame
            encoded = HT.encode_header_block(server_encoder, HT.HeaderField[HT.HeaderField(":status", "200", false)])
            _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(hf.stream_id, false, true, encoded))
            # Start the body but leave the stream open; the client abandons it.
            _write_frame_to_conn!(accepted_conn, HT.DataFrame(hf.stream_id, false, fill(UInt8('a'), body_bytes)))
            # Wait for the client's RST_STREAM ...
            while true
                frame = HT.read_frame!(reader)
                (frame isa HT.SettingsFrame || frame isa HT.PingFrame) && continue
                push!(frames_after_close, frame)
                frame isa HT.RSTStreamFrame && (frame::HT.RSTStreamFrame).stream_id == hf.stream_id && break
            end
            # ... then deliver DATA that was already in flight when the reset arrived.
            _write_frame_to_conn!(accepted_conn, HT.DataFrame(hf.stream_id, true, fill(UInt8('b'), late_bytes)))
            HTTP.@try_ignore while true
                frame = HT.read_frame!(reader)
                (frame isa HT.SettingsFrame || frame isa HT.PingFrame) && continue
                push!(frames_after_close, frame)
                if frame isa HT.WindowUpdateFrame && (frame::HT.WindowUpdateFrame).stream_id == UInt32(0) &&
                   Int((frame::HT.WindowUpdateFrame).window_size_increment) == late_bytes
                    put!(late_refund_seen, true)
                end
            end
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false)
    try
        request = HT.Request("GET", "/unread"; host = address, body = HT.EmptyBody(), content_length = 0)
        response = HT.h2_roundtrip!(h2_conn, request)
        @test response.status == 200
        body = response.body::HT.H2Body
        # Let the DATA frame land in the client's buffer before abandoning the
        # body; the read loop notifies the stream condition after each append.
        lock(body.state.lock)
        try
            while HT._stream_available_bytes(body.state) < body_bytes
                wait(body.state.condition)
            end
        finally
            unlock(body.state.lock)
        end
        HT.body_close!(body)
        @test take!(late_refund_seen)
    finally
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end
    _wait_task_h2!(server_task)
    resets = [f for f in frames_after_close if f isa HT.RSTStreamFrame]
    @test length(resets) == 1
    @test (resets[1]::HT.RSTStreamFrame).error_code == UInt32(0x8)
    conn_updates = [Int(f.window_size_increment) for f in frames_after_close if f isa HT.WindowUpdateFrame && f.stream_id == UInt32(0)]
    stream_updates = [f for f in frames_after_close if f isa HT.WindowUpdateFrame && f.stream_id != UInt32(0)]
    # The bytes buffered at close time are returned right after the reset, and
    # the DATA that arrives for the already-reset stream is returned as well.
    @test sort(conn_updates) == sort([body_bytes, late_bytes])
    # A stream-level update for a stream we reset would be meaningless.
    @test isempty(stream_updates)
end

@testset "HTTP/2 connection stays usable after response bodies are discarded (#1371)" begin
    # A body of exactly 65535 bytes fills the default connection-level receive
    # window. If the client does not hand that window back when it drops a body
    # unread, the very next response on the connection can never be delivered.
    body = repeat("x", 65535)
    status = Ref(200)
    server = HTTP.serve!("127.0.0.1", 0; listenany = true) do req
        return HTTP.Response(status[]; body = body)
    end
    url = "http://127.0.0.1:$(HTTP.port(server))/"
    client = HT.Client()
    try
        # Explicitly abandoned body: only the response head is read.
        HTTP.open("GET", url; client, protocol = :h2, retry = false, request_timeout = 10) do stream
            HTTP.startread(stream)
        end
        response = HTTP.get(url; client, protocol = :h2, retry = false, request_timeout = 10)
        @test response.status == 200
        @test length(response.body) == 65535
        # Implicitly abandoned bodies: the retry loop closes the body of every
        # attempt it gives up on, so a retried 503 discards four full windows.
        status[] = 503
        response = HTTP.get(url; client, protocol = :h2, status_exception = false, retry_bucket = false,
                            respect_retry_after = false, request_timeout = 30)
        @test response.status == 503
        @test length(response.body) == 65535
    finally
        close(client)
        HTTP.forceclose(server)
    end
end

@testset "HTTP/2 client returns connection-level window credit for a stream reset before its body is handed out (#1371)" begin
    # The peer resets the stream while the request body is still uploading, so
    # no H2Body ever exists for the buffered response bytes.
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    body_bytes = 65535
    frames_after_reset = HT.AbstractFrame[]
    refund_seen = Channel{Bool}(1)
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_encoder = HT.Encoder()
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
            headers_frame = _read_next_headers_frame!(reader)
            hf = headers_frame::HT.HeadersFrame
            encoded = HT.encode_header_block(server_encoder, HT.HeaderField[HT.HeaderField(":status", "200", false)])
            _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(hf.stream_id, false, true, encoded))
            for offset in 0:16384:(body_bytes - 1)
                chunk = fill(UInt8('a'), min(16384, body_bytes - offset))
                _write_frame_to_conn!(accepted_conn, HT.DataFrame(hf.stream_id, false, chunk))
            end
            _write_frame_to_conn!(accepted_conn, HT.RSTStreamFrame(hf.stream_id, UInt32(0x8)))
            HTTP.@try_ignore while true
                frame = HT.read_frame!(reader)
                (frame isa HT.SettingsFrame || frame isa HT.PingFrame || frame isa HT.DataFrame) && continue
                push!(frames_after_reset, frame)
                if frame isa HT.WindowUpdateFrame && (frame::HT.WindowUpdateFrame).stream_id == UInt32(0) &&
                   Int((frame::HT.WindowUpdateFrame).window_size_increment) == body_bytes
                    put!(refund_seen, true)
                end
            end
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false)
    try
        payload = fill(UInt8('x'), 4 * 65535)
        request = HT.Request("POST", "/reset-during-upload"; host = address, body = HT.BytesBody(payload), content_length = length(payload))
        err = try
            HT.h2_roundtrip!(h2_conn, request)
            nothing
        catch e
            e
        end
        @test err isa HT.H2StreamResetError
        @test take!(refund_seen)
        @test HT._h2_conn_reusable(h2_conn)
    finally
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end
    _wait_task_h2!(server_task)
    conn_updates = [Int(f.window_size_increment) for f in frames_after_reset if f isa HT.WindowUpdateFrame && f.stream_id == UInt32(0)]
    stream_updates = [f for f in frames_after_reset if f isa HT.WindowUpdateFrame && f.stream_id != UInt32(0)]
    @test conn_updates == [body_bytes]
    @test isempty(stream_updates)
    @test !any(f -> f isa HT.RSTStreamFrame, frames_after_reset)
end

@testset "HTTP/2 client honors stream-level flow control" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    chunk_sizes = Int[]
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_encoder = HT.Encoder()
        server_decoder = HT.Decoder()
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[UInt16(0x4) => UInt32(32)]))
            _ = HT.read_frame!(reader)
            headers_frame = _read_next_headers_frame!(reader)
            hf = headers_frame::HT.HeadersFrame
            _ = HT.decode_header_block(server_decoder, hf.header_block_fragment)
            done = false
            while !done
                frame = HT.read_frame!(reader)
                frame isa HT.DataFrame || continue
                df = frame::HT.DataFrame
                df.stream_id == hf.stream_id || continue
                push!(chunk_sizes, length(df.data))
                if length(chunk_sizes) == 1
                    _write_frame_to_conn!(accepted_conn, HT.WindowUpdateFrame(hf.stream_id, UInt32(96)))
                end
                done = df.end_stream
            end
            encoded = HT.encode_header_block(server_encoder, HT.HeaderField[HT.HeaderField(":status", "200", false)])
            _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(hf.stream_id, false, true, encoded))
            _write_frame_to_conn!(accepted_conn, HT.DataFrame(hf.stream_id, true, collect(codeunits("ok"))))
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false)
    try
        payload = fill(UInt8('x'), 128)
        request = HT.Request("POST", "/fc-stream"; host = address, body = HT.BytesBody(payload), content_length = length(payload))
        response = HT.h2_roundtrip!(h2_conn, request)
        @test response.status == 200
        @test String(_read_all_h2_body(response.body)) == "ok"
        _wait_task_h2!(server_task)
        @test !isempty(chunk_sizes)
        @test chunk_sizes[1] == 32
        @test sum(chunk_sizes) == 128
    finally
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 client honors connection-level flow control" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    chunk_sizes = Int[]
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_encoder = HT.Encoder()
        server_decoder = HT.Decoder()
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
            _ = HT.read_frame!(reader)
            headers_frame = _read_next_headers_frame!(reader)
            hf = headers_frame::HT.HeadersFrame
            _ = HT.decode_header_block(server_decoder, hf.header_block_fragment)
            done = false
            while !done
                frame = HT.read_frame!(reader)
                frame isa HT.DataFrame || continue
                df = frame::HT.DataFrame
                df.stream_id == hf.stream_id || continue
                push!(chunk_sizes, length(df.data))
                if length(chunk_sizes) == 1
                    _write_frame_to_conn!(accepted_conn, HT.WindowUpdateFrame(UInt32(0), UInt32(112)))
                end
                done = df.end_stream
            end
            encoded = HT.encode_header_block(server_encoder, HT.HeaderField[HT.HeaderField(":status", "200", false)])
            _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(hf.stream_id, false, true, encoded))
            _write_frame_to_conn!(accepted_conn, HT.DataFrame(hf.stream_id, true, collect(codeunits("ok"))))
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false)
    try
        lock(h2_conn.state_lock)
        try
            h2_conn.conn_send_window = 16
        finally
            unlock(h2_conn.state_lock)
        end
        payload = fill(UInt8('x'), 128)
        request = HT.Request("POST", "/fc-conn"; host = address, body = HT.BytesBody(payload), content_length = length(payload))
        response = HT.h2_roundtrip!(h2_conn, request)
        @test response.status == 200
        @test String(_read_all_h2_body(response.body)) == "ok"
        _wait_task_h2!(server_task)
        @test !isempty(chunk_sizes)
        @test chunk_sizes[1] == 16
        @test sum(chunk_sizes) == 128
    finally
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 client advertises content-length for known-size request bodies" begin
    # RFC 9113 §8.1.1 permits `content-length` on HTTP/2 requests, and
    # intermediaries translating to HTTP/1.1 origins need it: without one they
    # forward the body with no declared length, and origins commonly treat
    # that as an empty body (e.g. Django rejects such uploads outright).
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    seen_headers = Ref{Vector{HT.HeaderField}}(HT.HeaderField[])
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_encoder = HT.Encoder()
        server_decoder = HT.Decoder()
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
            _ = HT.read_frame!(reader)
            headers_frame = _read_next_headers_frame!(reader)
            hf = headers_frame::HT.HeadersFrame
            seen_headers[] = HT.decode_header_block(server_decoder, hf.header_block_fragment)
            done = false
            while !done
                frame = HT.read_frame!(reader)
                frame isa HT.DataFrame || continue
                done = (frame::HT.DataFrame).end_stream
            end
            encoded = HT.encode_header_block(server_encoder, HT.HeaderField[HT.HeaderField(":status", "200", false)])
            _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(hf.stream_id, true, true, encoded))
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false)
    try
        payload = fill(UInt8('x'), 96)
        request = HT.Request("POST", "/sized-upload"; host = address, body = HT.BytesBody(payload), content_length = length(payload))
        response = HT.h2_roundtrip!(h2_conn, request)
        @test response.status == 200
        _wait_task_h2!(server_task)
        lengths = [field.value for field in seen_headers[] if field.name == "content-length"]
        @test lengths == ["96"]
    finally
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 client aborts request body on early complete response" begin
    # RFC 9113 §8.1: a server can send a complete response before the client
    # finishes the request body (e.g. rejecting an upload at auth time) and
    # then stops granting flow-control window. A body writer parked in
    # `_reserve_send_window!` must wake up, abandon the upload, cancel its half
    # of the stream with RST_STREAM(NO_ERROR), and surface the response.
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    data_bytes = Threads.Atomic{Int}(0)
    client_rst_code = Threads.Atomic{Int}(-1)
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_encoder = HT.Encoder()
        server_decoder = HT.Decoder()
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[UInt16(0x4) => UInt32(32)]))
            _ = HT.read_frame!(reader)
            headers_frame = _read_next_headers_frame!(reader)
            hf = headers_frame::HT.HeadersFrame
            _ = HT.decode_header_block(server_decoder, hf.header_block_fragment)
            # Complete 401 response immediately; never send WINDOW_UPDATE.
            encoded = HT.encode_header_block(server_encoder, HT.HeaderField[HT.HeaderField(":status", "401", false)])
            _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(hf.stream_id, true, true, encoded))
            while true
                frame = HT.read_frame!(reader)
                if frame isa HT.DataFrame
                    Threads.atomic_add!(data_bytes, length((frame::HT.DataFrame).data))
                elseif frame isa HT.RSTStreamFrame
                    client_rst_code[] = Int((frame::HT.RSTStreamFrame).error_code)
                    break
                end
            end
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false)
    try
        payload = fill(UInt8('x'), 128)
        request = HT.Request("POST", "/early-response"; host = address, body = HT.BytesBody(payload), content_length = length(payload))
        response = HT.h2_roundtrip!(h2_conn, request)
        @test response.status == 401
        _wait_task_h2!(server_task)
        # Only the first 32-byte window's worth of the body was sent.
        # (Connection reusability after a stream-level event is asserted in the
        # mid-upload reset testset below, whose server outlives the check; here
        # the server closes its socket as soon as it sees the client RST, so
        # the read loop may legitimately have shut the connection down.)
        @test data_bytes[] < length(payload)
        @test client_rst_code[] == 0
    finally
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 client keeps response when peer resets after complete response" begin
    # RFC 9113 §8.1: RST_STREAM with NO_ERROR after a complete response asks
    # the client to abort the request body, and "clients MUST NOT discard
    # responses as a result".
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_encoder = HT.Encoder()
        server_decoder = HT.Decoder()
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[UInt16(0x4) => UInt32(32)]))
            _ = HT.read_frame!(reader)
            headers_frame = _read_next_headers_frame!(reader)
            hf = headers_frame::HT.HeadersFrame
            _ = HT.decode_header_block(server_decoder, hf.header_block_fragment)
            encoded = HT.encode_header_block(server_encoder, HT.HeaderField[HT.HeaderField(":status", "401", false)])
            _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(hf.stream_id, true, true, encoded))
            _write_frame_to_conn!(accepted_conn, HT.RSTStreamFrame(hf.stream_id, UInt32(0x0)))
            while true
                frame = HT.read_frame!(reader)
                frame isa HT.RSTStreamFrame && break
            end
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false)
    try
        payload = fill(UInt8('x'), 128)
        request = HT.Request("POST", "/early-response-rst"; host = address, body = HT.BytesBody(payload), content_length = length(payload))
        response = HT.h2_roundtrip!(h2_conn, request)
        @test response.status == 401
        _wait_task_h2!(server_task)
    finally
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 client surfaces mid-upload stream reset" begin
    # A reset arriving while the body writer is parked on flow control must
    # wake it and raise the stream error instead of stalling until a timeout.
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    finish = Channel{Nothing}(1)
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_decoder = HT.Decoder()
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[UInt16(0x4) => UInt32(32)]))
            _ = HT.read_frame!(reader)
            headers_frame = _read_next_headers_frame!(reader)
            hf = headers_frame::HT.HeadersFrame
            _ = HT.decode_header_block(server_decoder, hf.header_block_fragment)
            # Wait for the first DATA frame, then cancel the stream without a
            # response and without ever granting more window.
            while true
                frame = HT.read_frame!(reader)
                frame isa HT.DataFrame && break
            end
            _write_frame_to_conn!(accepted_conn, HT.RSTStreamFrame(hf.stream_id, UInt32(0x8)))
            take!(finish)
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false)
    try
        payload = fill(UInt8('x'), 128)
        request = HT.Request("POST", "/mid-upload-rst"; host = address, body = HT.BytesBody(payload), content_length = length(payload))
        err = try
            HT.h2_roundtrip!(h2_conn, request)
            nothing
        catch e
            e
        end
        @test err isa HT.H2StreamResetError
        @test (err::HT.H2StreamResetError).error_code == UInt32(0x8)
        # A stream-level reset must not poison the shared connection.
        @test HT._h2_conn_reusable(h2_conn)
        put!(finish, nothing)
        _wait_task_h2!(server_task)
    finally
        isready(finish) || HTTP.@try_ignore put!(finish, nothing)
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 stream-slot waits end at the request deadline or cancel!" begin
    # A server at SETTINGS_MAX_CONCURRENT_STREAMS (here 0) makes a new request
    # wait for a slot; the wait must still end when the request expires or is
    # canceled.
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    address = ND.join_host_port("127.0.0.1", Int((NC.addr(listener)::NC.SocketAddrV4).port))
    server_task = errormonitor(Threads.@spawn begin
        c = NC.accept(listener)
        reader = HT._ConnReader(c)
        try
            _ = _read_exact_h2_tcp!(c, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(c, HT.SettingsFrame(false, Pair{UInt16, UInt32}[UInt16(0x3) => UInt32(0)]))
            HTTP.@try_ignore while true
                HT.read_frame!(reader)
            end
        finally
            HTTP.@try_ignore NC.close(c)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false)
    parked() = !lock(() -> isempty(h2_conn.stream_condition.waitq), h2_conn.state_lock)
    # Start a request and return once it has ended or is parked waiting for a slot.
    function start(request)
        task = Threads.@spawn try
            HT.h2_roundtrip!(h2_conn, request)
        catch err
            err
        end
        while !istaskdone(task) && !parked()
            yield()
        end
        return task
    end
    try
        expired = HT.Request("GET", "/expired"; host = address)
        HT.set_deadline!(HT.get_request_context(expired), 1)
        expired_task = start(expired)
        @test istaskdone(expired_task)
        canceled = HT.Request("GET", "/canceled"; host = address)
        canceled_task = start(canceled)
        HT.cancel!(HT.get_request_context(canceled))
        @test !parked()
        close(h2_conn)
        @test fetch(expired_task) isa Reseau.IOPoll.DeadlineExceededError
        @test fetch(canceled_task) isa HT.CanceledError
    finally
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end
    _wait_task_h2!(server_task)
end

@testset "HTTP/2 client connection window stays non-negative under a raised stream window" begin
    # A raised SETTINGS_INITIAL_WINDOW_SIZE only enlarges the per-stream send
    # window; the connection-level window is separate and stays at the protocol
    # default until a stream-0 WINDOW_UPDATE arrives. With a 1 MiB stream window
    # but a default connection window, the client must still cap connection-level
    # output at 65535 bytes and stall, never letting the connection window go
    # negative, even though the stream window alone would permit the whole body.
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    bytes_before_grant = Ref(0)
    total_received = Ref(0)
    payload_len = 200 * 1024
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_encoder = HT.Encoder()
        server_decoder = HT.Decoder()
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            # Advertise a 1 MiB per-stream window but leave the connection window at
            # the default (no stream-0 WINDOW_UPDATE), so the connection is the bind.
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[UInt16(0x4) => UInt32(1 << 20)]))
            _ = HT.read_frame!(reader)
            hf = (_read_next_headers_frame!(reader))::HT.HeadersFrame
            _ = HT.decode_header_block(server_decoder, hf.header_block_fragment)
            # Drain exactly the default connection window before granting more
            # credit. The final frame must end at 65535 bytes. An oversized frame
            # proves that the client used the larger stream window by mistake.
            got_end = false
            while bytes_before_grant[] < HT._H2_DEFAULT_WINDOW_SIZE
                frame = HT.read_frame!(reader)
                frame isa HT.DataFrame || continue
                df = frame::HT.DataFrame
                df.stream_id == hf.stream_id || continue
                bytes_before_grant[] += length(df.data)
                got_end = df.end_stream
            end
            total_received[] = bytes_before_grant[]
            @test bytes_before_grant[] == HT._H2_DEFAULT_WINDOW_SIZE
            @test !got_end
            _write_frame_to_conn!(accepted_conn, HT.WindowUpdateFrame(UInt32(0), UInt32(payload_len - HT._H2_DEFAULT_WINDOW_SIZE)))
            while !got_end
                frame = HT.read_frame!(reader)
                frame isa HT.DataFrame || continue
                df = frame::HT.DataFrame
                df.stream_id == hf.stream_id || continue
                total_received[] += length(df.data)
                got_end = df.end_stream
            end
            encoded = HT.encode_header_block(server_encoder, HT.HeaderField[HT.HeaderField(":status", "200", false)])
            _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(hf.stream_id, false, true, encoded))
            _write_frame_to_conn!(accepted_conn, HT.DataFrame(hf.stream_id, true, collect(codeunits("ok"))))
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false, http2_settings = HT.HTTP2Settings(initial_window_size = 1 << 20))
    try
        payload = fill(UInt8('x'), payload_len)
        request = HT.Request("POST", "/fc-conn-window"; host = address, body = HT.BytesBody(payload), content_length = payload_len)
        response = HT.h2_roundtrip!(h2_conn, request)
        @test response.status == 200
        @test String(_read_all_h2_body(response.body)) == "ok"
        _wait_task_h2!(server_task)
        # Exactly the default connection window reached the server before any
        # stream-0 WINDOW_UPDATE: the connection window never went negative.
        @test bytes_before_grant[] == HT._H2_DEFAULT_WINDOW_SIZE
        @test total_received[] == payload_len
    finally
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 client shared connection concurrent calls are safe" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    seen_streams = UInt32[]
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_encoder = HT.Encoder()
        server_decoder = HT.Decoder()
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
            _ = HT.read_frame!(reader)
            for _ in 1:4
                headers_frame = _read_next_headers_frame!(reader)
                hf = headers_frame::HT.HeadersFrame
                push!(seen_streams, hf.stream_id)
                _ = HT.decode_header_block(server_decoder, hf.header_block_fragment)
                encoded = HT.encode_header_block(server_encoder, HT.HeaderField[HT.HeaderField(":status", "200", false)])
                _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(hf.stream_id, false, true, encoded))
                _write_frame_to_conn!(accepted_conn, HT.DataFrame(hf.stream_id, true, collect(codeunits("ok"))))
            end
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false)
    try
        tasks = Task[]
        for i in 1:4
            push!(tasks, errormonitor(Threads.@spawn begin
                req = HT.Request("GET", "/$(i)"; host = address, body = HT.EmptyBody(), content_length = 0)
                return HT.h2_roundtrip!(h2_conn, req)
            end))
        end
        results = [fetch(task) for task in tasks]
        @test all(res -> res.status == 200, results)
        @test all(res -> String(_read_all_h2_body(res.body)) == "ok", results)
        _wait_task_h2!(server_task)
        @test sort(seen_streams) == UInt32[1, 3, 5, 7]
    finally
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 client multiplexes concurrent streams" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_encoder = HT.Encoder()
        server_decoder = HT.Decoder()
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
            _ = HT.read_frame!(reader)
            requests = Pair{UInt32, String}[]
            for _ in 1:2
                headers_frame = _read_next_headers_frame!(reader)
                headers_frame isa HT.HeadersFrame || error("expected headers frame")
                hf = headers_frame::HT.HeadersFrame
                decoded = HT.decode_header_block(server_decoder, hf.header_block_fragment)
                path = ""
                for h in decoded
                    h.name == ":path" && (path = h.value)
                end
                push!(requests, hf.stream_id => path)
            end
            encoded = HT.encode_header_block(server_encoder, HT.HeaderField[HT.HeaderField(":status", "200", false)])
            second = requests[2]
            first = requests[1]
            _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(second.first, false, true, encoded))
            _write_frame_to_conn!(accepted_conn, HT.DataFrame(second.first, true, collect(codeunits("resp:" * second.second))))
            _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(first.first, false, true, encoded))
            _write_frame_to_conn!(accepted_conn, HT.DataFrame(first.first, true, collect(codeunits("resp:" * first.second))))
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false)
    try
        t1 = errormonitor(Threads.@spawn begin
            req = HT.Request("GET", "/one"; host = address, body = HT.EmptyBody(), content_length = 0)
            return HT.h2_roundtrip!(h2_conn, req)
        end)
        t2 = errormonitor(Threads.@spawn begin
            req = HT.Request("GET", "/two"; host = address, body = HT.EmptyBody(), content_length = 0)
            return HT.h2_roundtrip!(h2_conn, req)
        end)
        r1 = fetch(t1)
        r2 = fetch(t2)
        @test r1.status == 200
        @test r2.status == 200
        @test String(_read_all_h2_body(r1.body)) == "resp:/one"
        @test String(_read_all_h2_body(r2.body)) == "resp:/two"
        _wait_task_h2!(server_task)
    finally
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 client rejects PUSH_PROMISE frames" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_encoder = HT.Encoder()
        server_decoder = HT.Decoder()
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[UInt16(0x2) => UInt32(0)]))
            _ = HT.read_frame!(reader)
            headers_frame = _read_next_headers_frame!(reader)
            hf = headers_frame::HT.HeadersFrame
            _ = HT.decode_header_block(server_decoder, hf.header_block_fragment)
            promised = HT.HeaderField[
                HT.HeaderField(":method", "GET", false),
                HT.HeaderField(":scheme", "http", false),
                HT.HeaderField(":authority", address, false),
                HT.HeaderField(":path", "/pushed", false),
            ]
            push_block = HT.encode_header_block(server_encoder, promised)
            _write_frame_to_conn!(accepted_conn, HT.PushPromiseFrame(hf.stream_id, UInt32(2), true, push_block))
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false)
    try
        request = HT.Request("GET", "/reject-push"; host = address, body = HT.EmptyBody(), content_length = 0)
        @test_throws HT.ProtocolError HT.h2_roundtrip!(h2_conn, request)
        _wait_task_h2!(server_task)
    finally
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 client marks streams above GOAWAY last_stream_id explicitly" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        server_encoder = HT.Encoder()
        server_decoder = HT.Decoder()
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
            _ = HT.read_frame!(reader)
            first = _read_next_headers_frame!(reader)
            second = _read_next_headers_frame!(reader)
            _ = HT.decode_header_block(server_decoder, (first::HT.HeadersFrame).header_block_fragment)
            _ = HT.decode_header_block(server_decoder, (second::HT.HeadersFrame).header_block_fragment)
            _write_frame_to_conn!(accepted_conn, HT.GoAwayFrame(UInt32(1), UInt32(0), UInt8[]))
            encoded = HT.encode_header_block(server_encoder, HT.HeaderField[HT.HeaderField(":status", "200", false)])
            _write_frame_to_conn!(accepted_conn, HT.HeadersFrame(UInt32(1), false, true, encoded))
            _write_frame_to_conn!(accepted_conn, HT.DataFrame(UInt32(1), true, collect(codeunits("ok"))))
        finally
            HTTP.@try_ignore NC.close(accepted_conn)
        end
        return nothing
    end)
    h2_conn = HT.connect_h2!(address; secure = false)
    try
        # One task is expected to fail with H2GoAwayError, so these tasks are
        # intentionally not wrapped in errormonitor.
        t1 = Threads.@spawn begin
            req = HT.Request("GET", "/one"; host = address, body = HT.EmptyBody(), content_length = 0)
            return HT.h2_roundtrip!(h2_conn, req)
        end
        t2 = Threads.@spawn begin
            req = HT.Request("GET", "/two"; host = address, body = HT.EmptyBody(), content_length = 0)
            return HT.h2_roundtrip!(h2_conn, req)
        end
        outcomes = Any[]
        for task in (t1, t2)
            push!(outcomes, try
                fetch(task)
            catch err
                err
            end)
        end
        responses = [outcome for outcome in outcomes if outcome isa HT.Response]
        failures = [outcome for outcome in outcomes if outcome isa TaskFailedException]
        @test length(responses) == 1
        @test length(failures) == 1
        response = only(responses)::HT.Response
        @test response.status == 200
        @test String(_read_all_h2_body(response.body)) == "ok"
        failure = only(failures)::TaskFailedException
        @test failure.task.exception isa HT.H2GoAwayError
        goaway_error = failure.task.exception::HT.H2GoAwayError
        @test goaway_error.last_stream_id == UInt32(1)
        @test sprint(showerror, goaway_error) == "HTTP/2 stream rejected by GOAWAY"
        _wait_task_h2!(server_task)
    finally
        close(h2_conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 secure connect rejects non-h2 ALPN" begin
    listener = TL.listen(
        "tcp",
        "127.0.0.1:0",
        TL.Config(
            verify_peer = false,
            cert_file = _TLS_CERT_PATH,
            key_file = _TLS_KEY_PATH,
            alpn_protocols = ["http/1.1"],
        );
        backlog = 8,
    )
    laddr = TL.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    server_task = errormonitor(Threads.@spawn begin
        conn = nothing
        try
            conn = TL.accept(listener)
            try
                TL.handshake!(conn)
            catch err
                # The client intentionally aborts once ALPN negotiation fails.
                # Server-side TLS failures are expected in this test path.
                ex = err::Exception
                if !(ex isa TL.TLSError || ex isa EOFError || ex isa SystemError)
                    rethrow(ex)
                end
            end
        finally
            conn === nothing || HTTP.@try_ignore TL.close(conn::TL.Conn)
        end
        return nothing
    end)
    @test_throws HT.H2NegotiationError HT.connect_h2!(
        address;
        secure = true,
        tls_config = TL.Config(
            verify_peer = false,
            server_name = "localhost",
            alpn_protocols = ["h2", "http/1.1"],
        ),
    )
    _wait_task_h2!(server_task)
    TL.close(listener)
end

# Regression: concurrent h2_roundtrip! must allocate stream ids in increasing
# wire order. Without write-locked id allocation, two tasks could pick A < B
# and then race to ship HEADERS, sending B before A and triggering peer GOAWAY.
@testset "HTTP/2 client multiplexes concurrent roundtrips on one connection" begin
    server = HTTP.serve!("127.0.0.1", 0; listenany = true) do req
        return HTTP.Response(200; body = "hello")
    end
    addr = "127.0.0.1:$(HTTP.port(server))"
    conn = HT.connect_h2!(addr; secure = false)
    try
        N = 32
        tasks = [
            Threads.@spawn HT.h2_roundtrip!(
                conn,
                HT.Request("GET", "/r$i"; host = addr, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0),
            )
            for i in 1:N
        ]
        results = [fetch(t) for t in tasks]
        @test all(r.status == 200 for r in results)
    finally
        close(conn)
        HTTP.forceclose(server)
    end
end

# Regression: trailers reach the response even when the user inspects them
# before draining the body. Required for gRPC-style consumers that only check
# `response.trailers["grpc-status"]`.
@testset "HTTP/2 client surfaces trailers without forcing body drain" begin
    server = HTTP.listen!("127.0.0.1", 0; listenany = true) do stream
        _ = HTTP.startread(stream)
        HTTP.setstatus(stream, 200)
        HTTP.setheader(stream, "Trailer", "grpc-status")
        HTTP.startwrite(stream)
        write(stream, "hello")
        HTTP.addtrailer(stream, "grpc-status" => "0")
        HTTP.closeread(stream)
        HTTP.closewrite(stream)
    end
    addr = "127.0.0.1:$(HTTP.port(server))"
    conn = HT.connect_h2!(addr; secure = false)
    try
        request = HT.Request("GET", "/"; host = addr, body = HT.EmptyBody(), content_length = 0, proto_major = 2, proto_minor = 0)
        response = HT.h2_roundtrip!(conn, request)
        state = (response.body::HT.H2Body).state
        lock(state.lock)
        try
            while !state.stream_done
                wait(state.condition)
            end
        finally
            unlock(state.lock)
        end
        @test response.status == 200
        @test HT.header(response.trailers, "grpc-status") == "0"
    finally
        close(conn)
        HTTP.forceclose(server)
    end
end

# Regression: a transport with `alpn_protocols=["http/1.1"]` must not
# negotiate h2 even when `prefer_http2=true`. Skipping the h2 attempt here
# avoids a wasted TLS handshake and matches user expectations of an h1-pin.
@testset "HTTP/2 client honors restricted ALPN list on auto protocol" begin
    listener = TL.listen(
        "tcp",
        "127.0.0.1:0",
        TL.Config(
            verify_peer = false,
            cert_file = _TLS_CERT_PATH,
            key_file = _TLS_KEY_PATH,
            alpn_protocols = ["h2", "http/1.1"],
        );
        backlog = 8,
    )
    laddr = TL.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    server = HTTP.serve!(listener) do req
        return HTTP.Response(200; body = "proto=$(req.proto_major).$(req.proto_minor)")
    end
    tls = TL.Config(verify_peer = false, server_name = "localhost", alpn_protocols = ["http/1.1"])
    transport = HT.Transport(tls_config = tls)
    client = HT.Client(transport = transport, prefer_http2 = true)
    try
        # `_use_h2` should refuse h2 because the ALPN list excludes it.
        plan = HT._proxy_plan(HT.ProxyConfig(), true, address)
        @test !HT._use_h2(client, plan, true, :auto)
        # Verify end-to-end that protocol=:auto picks h1.
        response = HT.get!(client, address, "/"; secure = true, protocol = :auto)
        @test response.status == 200
        @test response.proto_major == UInt8(1)
    finally
        close(client)
        HTTP.forceclose(server)
    end
end

@testset "HTTP/2 automatic acquire observes cached HTTP/1.1 origin" begin
    client = HT.Client()
    address = "cached-h1.example:443"
    plan = HT._proxy_plan(HT.ProxyConfig(), true, address)
    push!(client.h1_origins, HT._h2_key(plan))
    try
        @test_throws HT.H2NegotiationError HT._acquire_h2_conn!(
            client,
            plan,
            address,
            true;
            allow_h1_alpn = true,
            auto_protocol = true,
        )
    finally
        close(client)
    end
end

@testset "HTTP/2 automatic acquire rechecks HTTP/1.1 origin after waiting" begin
    # Reserve a loopback port, then close the listener. A stale HTTP/2 attempt
    # will fail with a connection error instead of the expected cached-origin
    # negotiation error.
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 1)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    NC.close(listener)
    client = HT.Client()
    plan = HT._proxy_plan(HT.ProxyConfig(), true, address)
    key = HT._h2_key(plan)
    started = Channel{Nothing}(4)
    results = Channel{Any}(4)
    tasks = Task[]
    lock(client.h2_lock)
    try
        for _ in 1:4
            task = Threads.@spawn begin
                put!(started, nothing)
                result = try
                    HT._acquire_h2_conn!(
                        client,
                        plan,
                        address,
                        true;
                        allow_h1_alpn = true,
                        auto_protocol = true,
                    )
                catch ex
                    ex
                end
                put!(results, result)
            end
            push!(tasks, errormonitor(task))
        end
        for _ in tasks
            take!(started)
        end
        HT._cache_h1_origin!(client, key)
    finally
        unlock(client.h2_lock)
    end
    try
        foreach(wait, tasks)
        @test all(_ -> take!(results) isa HT.H2NegotiationError, tasks)
    finally
        close(client)
    end
end

@testset "HTTP/2 transient connect failure does not cache HTTP/1.1 origin" begin
    # Reserve a loopback port, then close the listener so connects are refused.
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 1)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    NC.close(listener)
    client = HT.Client()
    plan = HT._proxy_plan(HT.ProxyConfig(), true, address)
    try
        err = try
            HT._acquire_h2_conn!(
                client,
                plan,
                address,
                true;
                allow_h1_alpn = true,
                auto_protocol = true,
            )
            nothing
        catch ex
            ex
        end
        # Only a genuine ALPN h1 negotiation may populate the cache; a refused
        # connect must leave the origin eligible for future HTTP/2 attempts.
        @test err !== nothing
        @test !(err isa HT.H2NegotiationError)
        @test isempty(client.h1_origins)
        @test HT._use_h2(client, plan, true, :auto)
    finally
        close(client)
    end
end

@testset "HTTP/2 close_idle_connections! clears cached HTTP/1.1 origins" begin
    client = HT.Client()
    plan = HT._proxy_plan(HT.ProxyConfig(), true, "cached-h1.example:443")
    push!(client.h1_origins, HT._h2_key(plan))
    try
        @test !HT._use_h2(client, plan, true, :auto)
        HT.close_idle_connections!(client)
        @test isempty(client.h1_origins)
        @test HT._use_h2(client, plan, true, :auto)
    finally
        close(client)
    end
end

@testset "HTTP/2 client advertises configured flow-control windows" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    captured = Channel{Vector{HT.AbstractFrame}}(1)
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            client_settings = HT.read_frame!(reader)
            window_update = HT.read_frame!(reader)
            put!(captured, HT.AbstractFrame[client_settings, window_update])
            # Send our SETTINGS so the client's connect handshake completes.
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
        catch
            isready(captured) || put!(captured, HT.AbstractFrame[])
        end
        return accepted_conn
    end)
    conn = nothing
    try
        conn = HT.connect_h2!(
            address;
            secure = false,
            http2_settings = HT.HTTP2Settings(
                initial_window_size = 1_048_576,
                connection_window_size = 2_097_152,
            ),
        )
        frames = take!(captured)
        @test length(frames) == 2
        settings = frames[1]
        @test settings isa HT.SettingsFrame
        @test !(settings::HT.SettingsFrame).ack
        @test (settings::HT.SettingsFrame).settings ==
            Pair{UInt16, UInt32}[UInt16(0x2) => UInt32(0), UInt16(0x4) => UInt32(1_048_576)]
        wu = frames[2]
        @test wu isa HT.WindowUpdateFrame
        @test (wu::HT.WindowUpdateFrame).stream_id == UInt32(0)
        @test (wu::HT.WindowUpdateFrame).window_size_increment == UInt32(2_097_152 - 65_535)
        # Every stream gets the advertised window as its receive window.
        @test conn.recv_window_size == 1_048_576
    finally
        conn === nothing || HTTP.@try_ignore close(conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 client keeps default flow-control windows byte-for-byte" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    captured = Channel{Vector{HT.AbstractFrame}}(1)
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            client_settings = HT.read_frame!(reader)
            # Send our SETTINGS so the client completes its handshake and sends its
            # SETTINGS ACK. With raised windows a WINDOW_UPDATE would have been written
            # right after the client SETTINGS, ahead of the ACK; TCP preserves that
            # order, so reading one more frame here surfaces a stray WINDOW_UPDATE.
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
            second = HT.read_frame!(reader)
            put!(captured, HT.AbstractFrame[client_settings, second])
        catch
            isready(captured) || put!(captured, HT.AbstractFrame[])
        end
        return accepted_conn
    end)
    conn = nothing
    try
        conn = HT.connect_h2!(address; secure = false)
        frames = take!(captured)
        @test length(frames) == 2
        settings = frames[1]
        @test settings isa HT.SettingsFrame
        # With default windows the client's SETTINGS only turns push off
        # (SETTINGS_ENABLE_PUSH = 0, which defaults to on), and it sends no
        # connection-level WINDOW_UPDATE: the frame after SETTINGS is the
        # client's SETTINGS ACK, never a WindowUpdateFrame.
        @test (settings::HT.SettingsFrame).settings == Pair{UInt16, UInt32}[UInt16(0x2) => UInt32(0)]
        @test !(frames[2] isa HT.WindowUpdateFrame)
        @test conn.recv_window_size == HT._H2_DEFAULT_WINDOW_SIZE
    finally
        conn === nothing || HTTP.@try_ignore close(conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 client advertises a sub-default stream window" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    captured = Channel{Union{HT.AbstractFrame, Nothing}}(1)
    server_task = errormonitor(Threads.@spawn begin
        accepted_conn = NC.accept(listener)
        reader = HT._ConnReader(accepted_conn)
        try
            _ = _read_exact_h2_tcp!(accepted_conn, length(HT._H2_PREFACE))
            put!(captured, HT.read_frame!(reader))
            # Reply with our SETTINGS so the client's handshake completes and
            # connect_h2! returns.
            _write_frame_to_conn!(accepted_conn, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
        catch
            isready(captured) || put!(captured, nothing)
        end
        return accepted_conn
    end)
    conn = nothing
    try
        conn = HT.connect_h2!(
            address;
            secure = false,
            http2_settings = HT.HTTP2Settings(initial_window_size = 16_384),
        )
        settings = take!(captured)
        @test settings isa HT.SettingsFrame
        # A sub-default stream window is still advertised: the SETTINGS_INITIAL_WINDOW_SIZE
        # entry is emitted whenever it differs from the protocol default, not only when
        # it exceeds it.
        @test (settings::HT.SettingsFrame).settings ==
            Pair{UInt16, UInt32}[UInt16(0x2) => UInt32(0), UInt16(0x4) => UInt32(16_384)]
        # A window below the default is the streams' receive window too.
        @test conn.recv_window_size == 16_384
    finally
        conn === nothing || HTTP.@try_ignore close(conn)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 large body round-trips intact across a real client and server" begin
    # End-to-end integrity check: a real client and server move a multi-MiB body in
    # each direction and the echoed bytes must match exactly. The body is several
    # times the per-stream window, so the single stream crosses the window boundary
    # repeatedly and exercises ongoing WINDOW_UPDATE replenishment and reassembly in
    # both directions. Raised windows are used so that replenishment happens in MiB
    # steps; they are not what this test verifies (it would also pass at the default
    # windows). That the configured windows reach the wire and are honored on the
    # send side is covered by the "advertises configured flow-control windows" and
    # "connection window stays non-negative under a raised stream window" tests.
    settings = HT.HTTP2Settings(initial_window_size = 1 << 20, connection_window_size = 1 << 21)
    server = HT.serve!("127.0.0.1", 0; listenany = true, http2_settings = settings) do request
            buf = Vector{UInt8}(undef, 64 * 1024)
            body = UInt8[]
            while true
                n = HT.body_read!(request.body, buf)
                n == 0 && break
                append!(body, @view(buf[1:n]))
            end
            return HT.Response(200, HT.BytesBody(body); content_length = length(body), proto_major = 2, proto_minor = 0)
        end
    address = HT.server_addr(server)
    conn = nothing
    try
        conn = HT.connect_h2!(address; secure = false, http2_settings = settings)
        payload = rand(MersenneTwister(0x1264), UInt8, 3 << 20)
        req = HT.Request("POST", "/echo"; host = address, body = HT.BytesBody(copy(payload)), content_length = length(payload), proto_major = 2, proto_minor = 0)
        res = HT.h2_roundtrip!(conn, req)
        @test res.status == 200
        @test _read_all_h2_body(res.body) == payload
    finally
        conn === nothing || close(conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

# Build a bare H2Connection over a loopback TCP pair so internal frame handlers
# can be driven directly (offline, no read loop). Only the decoder/streams state
# is exercised here; the sockets exist solely to satisfy the struct.
function _build_bare_h2_connection()
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 1)
    laddr = NC.addr(listener)::NC.SocketAddrV4
    address = ND.join_host_port("127.0.0.1", Int(laddr.port))
    accept_task = errormonitor(Threads.@spawn NC.accept(listener))
    client_tcp = NC.connect("tcp", address)
    server_tcp = fetch(accept_task)
    state_lock = ReentrantLock()
    conn = HT.H2Connection(
        address,
        false,
        client_tcp,
        nothing,
        HT._ConnReader(client_tcp),
        16_384,
        HT.Encoder(),
        HT.Decoder(
            max_string_length = HT._H2_DEFAULT_MAX_HEADER_LIST_SIZE,
            max_header_list_size = HT._H2_DEFAULT_MAX_HEADER_LIST_SIZE,
        ),
        UInt32(1),
        state_lock,
        ReentrantLock(),
        Dict{UInt32,HT.H2StreamState}(),
        Threads.Condition(state_lock),
        nothing,
        Threads.Condition(state_lock),
        nothing,
        Threads.Condition(state_lock),
        Int64(65_535),
        Int64(65_535),
        Dict{UInt32,Int64}(),
        Set{UInt32}(),
        typemax(Int),
        0,
        typemax(UInt32),
        true,
        HT._H2_DEFAULT_MAX_HEADER_BLOCK_BYTES,
        HT._H2_DEFAULT_WINDOW_SIZE,
        UInt32(0),
        nothing,
        UInt8[],
        0,
        0,
        Int64(0),
        Int64(0),
        UInt32(0),
        false,
        UInt8[],
        Vector{UInt8}(undef, 26),
        HT._DeadlineWatch(),
    )
    cleanup = () -> begin
        close(client_tcp)
        close(server_tcp)
        close(listener)
    end
    return conn, cleanup
end

# A request whose write deadline passed while it waited (here: set in the past)
# fails on its own. Writing would fail before a byte went out, and failing the
# shared connection for that would end every other response on it.
@testset "HTTP/2 request past its write deadline leaves the connection to the others" begin
    gate = Channel{Nothing}(1)
    server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
        req = HT.startread(stream)
        HT.setstatus(stream, 200)
        HT.startwrite(stream)
        if req.target == "/slow"
            write(stream, "first;")
            take!(gate)
            write(stream, "second;")
        else
            write(stream, "ok")
        end
        return nothing
    end
    address = HT.server_addr(server)
    conn = HT.connect_h2!(address; secure = false)
    request(target; method = "GET", body = HT.EmptyBody(), content_length = 0) =
        HT.Request(method, target; host = address, body, content_length)
    try
        slow = HT.h2_roundtrip!(conn, request("/slow"))
        # The deadline has passed before the request writes its HEADERS.
        late = request("/late")
        HT.set_deadline!(HT.get_request_context(late), 1)
        @test_throws Reseau.IOPoll.DeadlineExceededError HT.h2_roundtrip!(conn, late)
        # It passes after the HEADERS, before the first DATA frame; the send
        # window it reserved goes back.
        window = lock(() -> conn.conn_send_window, conn.state_lock)
        produced = Ref(false)
        upload_ref = Ref{HT.Request}()
        body = HT.CallbackBody(dst -> begin
            produced[] && return 0
            produced[] = true
            HT.set_deadline!(HT.get_request_context(upload_ref[]), 1)
            copyto!(dst, 1, codeunits("data"), 1, 4)
            return 4
        end, () -> nothing)
        upload = request("/upload"; method = "POST", body, content_length = -1)
        upload_ref[] = upload
        @test_throws Reseau.IOPoll.DeadlineExceededError HT.h2_roundtrip!(conn, upload)
        @test lock(() -> conn.conn_send_window, conn.state_lock) == window
        put!(gate, nothing)
        @test String(_read_all_h2_body(slow.body)) == "first;second;"
        @test !(@atomic conn.closed)
        @test String(_read_all_h2_body(HT.h2_roundtrip!(conn, request("/ok")).body)) == "ok"
    finally
        isready(gate) || HTTP.@try_ignore put!(gate, nothing)
        close(conn)
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end
end

@testset "HTTP/2 client send-window waits end on credit, send close, or the deadline" begin
    conn, cleanup = _build_bare_h2_connection()
    try
        stream_id = (HT._try_register_stream_locked!(conn)::HT.H2StreamState).stream_id
        lock(conn.state_lock)
        try
            conn.stream_send_window[stream_id] = 0
            conn.conn_send_window = 0
        finally
            unlock(conn.state_lock)
        end
        # A deadline that has passed fails the reservation without waiting.
        @test_throws Reseau.IOPoll.DeadlineExceededError HT._reserve_send_window!(conn, stream_id, 1, Int64(10))
        # A clock still before that deadline makes the writer wait; the deadline
        # watch alone wakes it, since nothing else notifies the condition.
        lock(conn.state_lock)
        try
            HT._wait_h2_send_window_locked!(conn, Int64(10); clock_ns = () -> Int64(0))
            @test conn.stream_send_window[stream_id] == 0
        finally
            unlock(conn.state_lock)
        end
        @test isempty(conn.deadline_watch.conds)

        # A writer with a deadline far away waits on the condition, registered
        # with the watch, and wakes for credit and for a closed send side.
        registered() = lock(() -> !isempty(conn.deadline_watch.conds), conn.deadline_watch.lock)
        function reserve_in_task()
            task = errormonitor(Threads.@spawn HT._reserve_send_window!(conn, stream_id, 100, typemax(Int64)))
            while !istaskdone(task) && !registered()
                yield()
            end
            return task
        end
        task = reserve_in_task()
        @test lock(() -> conn.deadline_watch.deadlines == [typemax(Int64)], conn.deadline_watch.lock)
        # The writer registers while it holds `state_lock` and releases it by parking.
        @test lock(() -> !isempty(conn.window_condition.waitq), conn.state_lock)
        lock(conn.state_lock)
        try
            conn.stream_send_window[stream_id] = 40
            conn.conn_send_window = 70
            notify(conn.window_condition; all = true)
        finally
            unlock(conn.state_lock)
        end
        @test fetch(task) == 40
        @test isempty(conn.deadline_watch.conds)

        task = reserve_in_task()
        HT._mark_h2_send_closed!(conn, stream_id)
        @test fetch(task) == 0
        @test isempty(conn.deadline_watch.conds)
    finally
        HT._close_deadline_watch!(conn.deadline_watch)
        cleanup()
    end
end

@testset "HTTP/2 client header waits with a deadline wake on the response or the deadline" begin
    conn, cleanup = _build_bare_h2_connection()
    try
        state = HT._try_register_stream_locked!(conn)::HT.H2StreamState
        # The clock reads before the deadline first, so the wait starts, and only
        # the deadline watch can end it; then it reads after the deadline.
        clock_reads = Ref(0)
        clock_ns = () -> (clock_reads[] += 1) == 1 ? Int64(0) : Int64(20)
        @test_throws Reseau.IOPoll.DeadlineExceededError HT._wait_stream_headers!(conn, state, Int64(10); clock_ns = clock_ns)
        @test clock_reads[] == 2
        @test isempty(conn.deadline_watch.conds)

        # With a deadline far away the wait parks on the stream's condition, as
        # one without a deadline does, and the response headers wake it.
        task = errormonitor(Threads.@spawn HT._wait_stream_headers!(conn, state, typemax(Int64)))
        while !istaskdone(task) && lock(() -> isempty(conn.deadline_watch.conds), conn.deadline_watch.lock)
            yield()
        end
        @test lock(() -> conn.deadline_watch.deadlines == [typemax(Int64)], conn.deadline_watch.lock)
        # The waiter registers while it holds the stream lock and releases it by parking.
        @test lock(() -> !isempty(state.condition.waitq), state.lock)
        lock(state.lock)
        try
            state.headers_complete = true
            notify(state.condition)
        finally
            unlock(state.lock)
        end
        fetch(task)
        @test isempty(conn.deadline_watch.conds)
    finally
        HT._close_deadline_watch!(conn.deadline_watch)
        cleanup()
    end
end

@testset "HTTP/2 read loop exit refuses or fails a stream that registers while it closes" begin
    # The read loop can read no more frames and every stream is done, so it
    # closes the connection. A stream must not register between that check and
    # the close: no one would fail it, and its request would wait forever.
    conn, cleanup = _build_bare_h2_connection()
    try
        in_window = Channel{Nothing}(1)
        release = Channel{Nothing}(1)
        closer = errormonitor(Threads.@spawn HT._close_h2_if_streams_done!(
            conn;
            on_streams_done = () -> (put!(in_window, nothing); take!(release)),
        ))
        take!(in_window)
        # The closer is between its check and the close. Registration needs
        # `state_lock`, which the closer holds until the connection is closed.
        late = nothing
        if trylock(conn.state_lock)
            try
                late = HT._try_register_stream_locked!(conn)
            finally
                unlock(conn.state_lock)
            end
        end
        @test late === nothing
        request = errormonitor(Threads.@spawn try
            HT._try_register_stream_locked!(conn)
        catch err
            err
        end)
        put!(release, nothing)
        @test fetch(closer)
        @test @atomic conn.closed
        err = fetch(request)
        @test err isa HT.ProtocolError
        @test occursin("connection is closed", sprint(showerror, err))
        # No stream is left that nobody will fail.
        @test lock(() -> all(state -> state.stream_done, values(conn.streams)), conn.state_lock)
    finally
        cleanup()
    end
end

@testset "HTTP/2 read loop exit keeps unfinished streams for the caller and wakes slot waiters" begin
    # A stream that is not done keeps the connection open for the caller to fail,
    # and a slot waiter wakes when the connection closes with its streams done.
    conn, cleanup = _build_bare_h2_connection()
    try
        state = HT._try_register_stream_locked!(conn)::HT.H2StreamState
        @test !HT._close_h2_if_streams_done!(conn)
        @test !(@atomic conn.closed)
        lock(() -> (state.stream_done = true), state.lock)
        lock(() -> (conn.peer_max_concurrent_streams = 1), conn.state_lock)
        slot_request = HT.Request("GET", "/"; host = "example.com", body = HT.EmptyBody(), content_length = 0)
        waiter = errormonitor(Threads.@spawn try
            HT._wait_for_stream_slot!(conn, slot_request)
        catch err
            err
        end)
        while !istaskdone(waiter) && lock(() -> isempty(conn.stream_condition.waitq), conn.state_lock)
            yield()
        end
        @test HT._close_h2_if_streams_done!(conn)
        @test fetch(waiter) isa HT.ProtocolError
        @test HT._close_h2_if_streams_done!(conn)
    finally
        cleanup()
    end
end

# Regression for the HPACK desync when a HEADERS/CONTINUATION block arrives for
# an unknown/closed stream (ANT-2026-SCEWC4G3 / RFC 7541 §4). The client must
# still pass every header block through `conn.decoder` so the connection-scoped
# dynamic table stays in lockstep with the peer's encoder; otherwise indexed
# references on *later* streams resolve to wrong values.
@testset "HTTP/2 client decodes header blocks for unknown streams (HPACK sync)" begin
    conn, cleanup = _build_bare_h2_connection()
    try
        # A single peer encoder produces three blocks; blocks 2 and 3 rely on the
        # dynamic-table entries added by earlier blocks. The encoder mutates its
        # dynamic table as a connection-scoped side effect, exactly like a real
        # server, so the client decoder must mirror every block to stay in sync.
        server_encoder = HT.Encoder()

        # Block 1 -> live stream 1. Adds "x-custom: alpha" to the dynamic table.
        live_state = HT._try_register_stream_locked!(conn)::HT.H2StreamState
        @test live_state.stream_id == UInt32(1)
        block1 = HT.encode_header_block(server_encoder, HT.HeaderField[
            HT.HeaderField(":status", "200", false),
            HT.HeaderField("x-custom", "alpha", false),
        ])
        HT._process_incoming_frame!(conn, HT.HeadersFrame(UInt32(1), true, true, block1))
        @test live_state.headers_complete
        @test any(f -> f.name == "x-custom" && f.value == "alpha", live_state.decoded_headers)

        # Close stream 1 (mirrors trailers racing `_unregister_stream!`), then
        # deliver block 2 to it. The stream is now unknown, but the block adds
        # "x-trailer: omega" to the dynamic table. The pre-fix code dropped this
        # block undecoded, desynchronizing the dynamic table for the connection.
        HT._unregister_stream!(conn, UInt32(1))
        @test HT._stream_state(conn, UInt32(1)) === nothing
        block2 = HT.encode_header_block(server_encoder, HT.HeaderField[
            HT.HeaderField(":status", "204", false),
            HT.HeaderField("x-trailer", "omega", false),
        ])
        HT._process_incoming_frame!(conn, HT.HeadersFrame(UInt32(1), true, true, block2))

        # Block 3 -> a freshly registered live stream (next client id is 3),
        # referencing the entries added by blocks 1 and 2 via indexed HPACK
        # references. If block 2 was decoded (post-fix), these resolve correctly;
        # otherwise they resolve to stale/wrong table entries (or throw).
        live_state2 = HT._try_register_stream_locked!(conn)::HT.H2StreamState
        @test live_state2.stream_id == UInt32(3)
        block3 = HT.encode_header_block(server_encoder, HT.HeaderField[
            HT.HeaderField(":status", "200", false),
            HT.HeaderField("x-custom", "alpha", false),
            HT.HeaderField("x-trailer", "omega", false),
        ])
        HT._process_incoming_frame!(conn, HT.HeadersFrame(UInt32(3), true, true, block3))
        @test live_state2.headers_complete
        decoded = live_state2.decoded_headers::Vector{HT.HeaderField}
        @test any(f -> f.name == "x-custom" && f.value == "alpha", decoded)
        @test any(f -> f.name == "x-trailer" && f.value == "omega", decoded)
        @test any(f -> f.name == ":status" && f.value == "200", decoded)
    finally
        cleanup()
    end
end

# CONTINUATION sequencing must be enforced on the client just as on the server
# (RFC 7540 §6.10): a HEADERS without END_HEADERS may only be followed by a
# CONTINUATION on the same stream; anything else is a connection error.
@testset "HTTP/2 client enforces CONTINUATION sequencing" begin
    conn, cleanup = _build_bare_h2_connection()
    try
        server_encoder = HT.Encoder()
        block = HT.encode_header_block(server_encoder, HT.HeaderField[
            HT.HeaderField(":status", "200", false),
        ])
        # Open a header block on stream 1 (END_HEADERS unset) ...
        live_state = HT._try_register_stream_locked!(conn)::HT.H2StreamState
        HT._process_incoming_frame!(conn, HT.HeadersFrame(UInt32(1), false, false, block))
        @test conn.continuation_stream == UInt32(1)
        # ... then send a DATA frame instead of the required CONTINUATION.
        @test_throws HT.ProtocolError HT._process_incoming_frame!(conn, HT.DataFrame(UInt32(1), false, UInt8[0x00]))
    finally
        cleanup()
    end

    conn2, cleanup2 = _build_bare_h2_connection()
    try
        server_encoder = HT.Encoder()
        block = HT.encode_header_block(server_encoder, HT.HeaderField[
            HT.HeaderField(":status", "200", false),
        ])
        # A CONTINUATION with no open header block is a connection error.
        @test_throws HT.ProtocolError HT._process_incoming_frame!(conn2, HT.ContinuationFrame(UInt32(1), true, block))
    finally
        cleanup2()
    end

    # A multi-frame block for an UNKNOWN stream must still decode across frames
    # and keep the dynamic table in sync, while honoring CONTINUATION sequencing.
    conn3, cleanup3 = _build_bare_h2_connection()
    try
        server_encoder = HT.Encoder()
        # Adds "x-multi: split" to the encoder dynamic table, then split the
        # encoded block across HEADERS + CONTINUATION on unknown stream 3.
        full = HT.encode_header_block(server_encoder, HT.HeaderField[
            HT.HeaderField(":status", "200", false),
            HT.HeaderField("x-multi", "split", false),
        ])
        @test length(full) >= 2
        mid = cld(length(full), 2)
        part1 = full[1:mid]
        part2 = full[(mid + 1):end]
        # Use a stream id the client never allocated, so the lookup misses.
        @test HT._stream_state(conn3, UInt32(7)) === nothing
        HT._process_incoming_frame!(conn3, HT.HeadersFrame(UInt32(7), false, false, part1))
        @test conn3.continuation_stream == UInt32(7)
        HT._process_incoming_frame!(conn3, HT.ContinuationFrame(UInt32(7), true, part2))
        @test conn3.continuation_stream == UInt32(0)
        @test isempty(conn3.orphan_header_block)

        # The decoder is now in sync: a follow-up indexed reference to "x-multi"
        # on a live stream resolves correctly.
        live = HT._try_register_stream_locked!(conn3)::HT.H2StreamState
        block = HT.encode_header_block(server_encoder, HT.HeaderField[
            HT.HeaderField(":status", "200", false),
            HT.HeaderField("x-multi", "split", false),
        ])
        HT._process_incoming_frame!(conn3, HT.HeadersFrame(live.stream_id, true, true, block))
        @test any(f -> f.name == "x-multi" && f.value == "split", live.decoded_headers)
    finally
        cleanup3()
    end
end

@testset "HTTP/2 client ignores WINDOW_UPDATE for unknown streams" begin
    conn, cleanup = _build_bare_h2_connection()
    try
        @test isempty(conn.stream_send_window)
        HT._process_incoming_frame!(conn, HT.WindowUpdateFrame(UInt32(99), UInt32(1024)))
        @test isempty(conn.stream_send_window)

        live = HT._try_register_stream_locked!(conn)::HT.H2StreamState
        initial = conn.stream_send_window[live.stream_id]
        HT._process_incoming_frame!(conn, HT.WindowUpdateFrame(live.stream_id, UInt32(1024)))
        @test conn.stream_send_window[live.stream_id] == initial + 1024

        HT._unregister_stream!(conn, live.stream_id)
        @test !haskey(conn.stream_send_window, live.stream_id)
        HT._process_incoming_frame!(conn, HT.WindowUpdateFrame(live.stream_id, UInt32(2048)))
        @test !haskey(conn.stream_send_window, live.stream_id)
    finally
        cleanup()
    end
end

@testset "HTTP/2 client clamps peer header table size settings" begin
    conn, cleanup = _build_bare_h2_connection()
    try
        HT._apply_peer_settings!(conn, Pair{UInt16,UInt32}[UInt16(0x1) => typemax(UInt32)])
        @test conn.encoder.max_table_size_limit == HT._MAX_ENCODER_DYNAMIC_TABLE_SIZE
        @test conn.encoder.table.max_size == HT._MAX_ENCODER_DYNAMIC_TABLE_SIZE
        # 2^32 - 1 stream and header list limits fit a 64-bit Int; a 32-bit Int
        # holds them as typemax(Int).
        HT._apply_peer_settings!(conn, Pair{UInt16,UInt32}[UInt16(0x3) => typemax(UInt32), UInt16(0x6) => typemax(UInt32)])
        unlimited = Sys.WORD_SIZE == 64 ? 4_294_967_295 : typemax(Int)
        @test conn.peer_max_concurrent_streams == unlimited
        @test conn.peer_max_header_list_size == unlimited
    finally
        cleanup()
    end
end

# ── #1331: pooled h2 connections must not outlive the idle timeout ──────────

function _h2_serve_one_get!(c::NC.Conn, reader, enc, dec)
    sid = UInt32(0)
    while true
        f = HT.read_frame!(reader)
        if f isa HT.HeadersFrame
            hf = f::HT.HeadersFrame
            _ = HT.decode_header_block(dec, hf.header_block_fragment)
            sid = hf.stream_id
            hf.end_stream && break
        elseif f isa HT.DataFrame && (f::HT.DataFrame).end_stream
            break
        end
    end
    blk = HT.encode_header_block(enc, HT.HeaderField[HT.HeaderField(":status", "200", false)])
    _write_frame_to_conn!(c, HT.HeadersFrame(sid, true, true, blk))
    return nothing
end

function _h2_handshake_server!(c::NC.Conn)
    reader = HT._ConnReader(c)
    _ = _read_exact_h2_tcp!(c, length(HT._H2_PREFACE))
    _ = HT.read_frame!(reader)
    _write_frame_to_conn!(c, HT.SettingsFrame(false, Pair{UInt16, UInt32}[]))
    return reader
end

@testset "HTTP/2 pool evicts connections idle past the transport idle timeout (#1331)" begin
    # NATs/load balancers silently drop idle flows; a pooled connection older
    # than the idle timeout must be discarded at checkout, not handed out (the
    # first read on a silently-dead connection stalls until the kernel
    # retransmission limit, ~15 min on Linux).
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    address = ND.join_host_port("127.0.0.1", Int((NC.addr(listener)::NC.SocketAddrV4).port))
    accepts = Threads.Atomic{Int}(0)
    server_task = errormonitor(Threads.@spawn begin
        # conn 1: answer one request, then go mute (stand-in for a dead path)
        c1 = NC.accept(listener)
        Threads.atomic_add!(accepts, 1)
        reader1 = _h2_handshake_server!(c1)
        enc1 = HT.Encoder(); dec1 = HT.Decoder()
        _h2_serve_one_get!(c1, reader1, enc1, dec1)
        # conn 2: the client must arrive here on a fresh connection
        c2 = NC.accept(listener)
        Threads.atomic_add!(accepts, 1)
        reader2 = _h2_handshake_server!(c2)
        enc2 = HT.Encoder(); dec2 = HT.Decoder()
        _h2_serve_one_get!(c2, reader2, enc2, dec2)
        HTTP.@try_ignore NC.close(c1)
        HTTP.@try_ignore NC.close(c2)
        return nothing
    end)
    client = HT.Client(transport=HT.Transport(idle_timeout_ns=1))
    try
        r1 = HT.get("http://$(address)/one"; client = client, protocol = :h2)
        @test r1.status == 200
        pooled = lock(client.h2_lock) do
            only(only(values(client.h2_conns)))
        end
        lock(pooled.state_lock) do
            pooled.idle_since_ns = 1
        end
        r2 = HT.get("http://$(address)/two"; client = client, protocol = :h2, retry = false)
        @test r2.status == 200
        @test accepts[] == 2           # request 2 ran on a fresh connection
        # the evicted connection was closed, and the pool holds only the new one
        @test @atomic :acquire pooled.closed
        n = lock(client.h2_lock) do
            sum(length(v) for v in values(client.h2_conns); init = 0)
        end
        @test n == 1
        _wait_task_h2!(server_task)
    finally
        close(client)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 pool counts time suspended as idle time" begin
    # A suspended machine's monotonic clock stops while its wall clock keeps
    # counting; over one Fly.io suspend they advanced 25 s and 551 s. A pooled
    # connection idle that long is past the default 90 s limit.
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    address = ND.join_host_port("127.0.0.1", Int((NC.addr(listener)::NC.SocketAddrV4).port))
    accepts = Threads.Atomic{Int}(0)
    server_task = errormonitor(Threads.@spawn begin
        conns = NC.Conn[]
        for _ in 1:2
            c = NC.accept(listener)
            push!(conns, c)
            Threads.atomic_add!(accepts, 1)
            reader = _h2_handshake_server!(c)
            _h2_serve_one_get!(c, reader, HT.Encoder(), HT.Decoder())
        end
        foreach(c -> HTTP.@try_ignore(NC.close(c)), conns)
        return nothing
    end)
    client = HT.Client(transport = HT.Transport())
    try
        r1 = HT.get("http://$(address)/one"; client = client, protocol = :h2)
        @test r1.status == 200
        pooled = lock(client.h2_lock) do
            only(only(values(client.h2_conns)))
        end
        lock(pooled.state_lock) do
            pooled.idle_since_ns -= 25_000_000_000
            pooled.idle_since_wall_ns -= 551_000_000_000
        end
        # Sent on the old connection, the request would wait for an answer
        # that never comes.
        r2 = HT.get("http://$(address)/two"; client = client, protocol = :h2, retry = false, read_idle_timeout = 10)
        @test r2.status == 200
        @test accepts[] == 2
        @test @atomic :acquire pooled.closed
        _wait_task_h2!(server_task)
    finally
        close(client)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "HTTP/2 pool reuses fresh connections and honors idle_timeout_ns=0 (#1331)" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    address = ND.join_host_port("127.0.0.1", Int((NC.addr(listener)::NC.SocketAddrV4).port))
    accepts = Threads.Atomic{Int}(0)
    server_task = errormonitor(Threads.@spawn begin
        c = NC.accept(listener)
        Threads.atomic_add!(accepts, 1)
        reader = _h2_handshake_server!(c)
        enc = HT.Encoder(); dec = HT.Decoder()
        for _ in 1:3
            _h2_serve_one_get!(c, reader, enc, dec)
        end
        HTTP.@try_ignore NC.close(c)
        return nothing
    end)
    # idle_timeout_ns = 0 disables eviction entirely (matching the h1 pool),
    # and a fresh connection inside the window must be reused, not evicted.
    client = HT.Client(transport = HT.Transport(idle_timeout_ns = Int64(0)))
    try
        for i in 1:3
            r = HT.get("http://$(address)/r$(i)"; client = client, protocol = :h2)
            @test r.status == 200
        end
        @test accepts[] == 1   # every request reused the single pooled conn
        _wait_task_h2!(server_task)
    finally
        close(client)
        HTTP.@try_ignore NC.close(listener)
    end
end

@testset "close_idle_connections! closes idle pooled HTTP/2 connections (#1331)" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    address = ND.join_host_port("127.0.0.1", Int((NC.addr(listener)::NC.SocketAddrV4).port))
    server_task = errormonitor(Threads.@spawn begin
        c = NC.accept(listener)
        reader = _h2_handshake_server!(c)
        enc = HT.Encoder(); dec = HT.Decoder()
        _h2_serve_one_get!(c, reader, enc, dec)
        # linger so closing is client-initiated
        HTTP.@try_ignore begin
            while true
                _ = HT.read_frame!(reader)
            end
        end
        HTTP.@try_ignore NC.close(c)
        return nothing
    end)
    client = HT.Client()
    try
        r = HT.get("http://$(address)/warm"; client = client, protocol = :h2)
        @test r.status == 200
        conn = lock(client.h2_lock) do
            only(only(values(client.h2_conns)))
        end
        # a connection with a pending reservation is active: it must be kept
        @test HT._try_claim_h2_pending_slot!(conn)
        HT.close_idle_connections!(client)
        kept = lock(client.h2_lock) do
            sum(length(v) for v in values(client.h2_conns); init = 0)
        end
        @test kept == 1
        @test !(@atomic :acquire conn.closed)
        # once fully idle again, it is closed and removed
        HT._release_h2_pending_slot!(conn)
        HT.close_idle_connections!(client)
        remaining = lock(client.h2_lock) do
            sum(length(v) for v in values(client.h2_conns); init = 0)
        end
        @test remaining == 0
        @test @atomic :acquire conn.closed
    finally
        close(client)
        HTTP.@try_ignore NC.close(listener)
    end
end

# ── a failed request must not take down a shared pooled connection ─────────

function _read_h2_frame_until!(reader, predicate)
    while true
        frame = HT.read_frame!(reader)
        predicate(frame) && return frame
    end
end

@testset "HTTP/2 pooled connection outlives a failed request" begin
    # A request the server resets, or one whose body source fails, resets only
    # its own stream; a request already in flight on the connection finishes.
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    address = ND.join_host_port("127.0.0.1", Int((NC.addr(listener)::NC.SocketAddrV4).port))
    b_sent = Channel{Nothing}(1)
    release_b = Channel{Nothing}(1)
    server_task = errormonitor(Threads.@spawn begin
        c = NC.accept(listener)
        NC.close(listener)  # a request that dials again fails at once
        reader = _h2_handshake_server!(c)
        try
            _read_h2_frame_until!(reader, f -> f isa HT.HeadersFrame && f.stream_id == UInt32(1))
            put!(b_sent, nothing)
            _read_h2_frame_until!(reader, f -> f isa HT.HeadersFrame && f.stream_id == UInt32(3))
            _write_frame_to_conn!(c, HT.RSTStreamFrame(UInt32(3), UInt32(0x2)))
            _read_h2_frame_until!(reader, f -> f isa HT.RSTStreamFrame && f.stream_id == UInt32(5))
            take!(release_b)
            blk = HT.encode_header_block(HT.Encoder(), HT.HeaderField[HT.HeaderField(":status", "200", false)])
            _write_frame_to_conn!(c, HT.HeadersFrame(UInt32(1), true, true, blk))
            HTTP.@try_ignore while true
                HT.read_frame!(reader)
            end
        finally
            HTTP.@try_ignore NC.close(c)
        end
        return nothing
    end)
    client = HT.Client()
    try
        b = errormonitor(Threads.@spawn HT.get("http://$(address)/b"; client = client, protocol = :h2, retry = false))
        take!(b_sent)
        @test_throws HT.H2StreamResetError HT.get("http://$(address)/a"; client = client, protocol = :h2, retry = false)
        reads = Ref(0)
        failing_body = HT.CallbackBody(dst -> begin
            reads[] += 1
            reads[] == 1 || error("body source failed")
            dst[1] = UInt8('x')
            return 1
        end, () -> nothing)
        @test_throws ErrorException HT.request("POST", "http://$(address)/c"; client = client, protocol = :h2, retry = false, body = failing_body)
        put!(release_b, nothing)
        @test fetch(b).status == 200
    finally
        isready(release_b) || HTTP.@try_ignore put!(release_b, nothing)
        close(client)
        HTTP.@try_ignore NC.close(listener)
    end
    _wait_task_h2!(server_task)
end

@testset "HTTP/2 pool holds only the stream slots a server grants" begin
    # With SETTINGS_MAX_CONCURRENT_STREAMS = 0 the request on a new connection
    # holds no slot, so a failure before its stream opens returns none.
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    address = ND.join_host_port("127.0.0.1", Int((NC.addr(listener)::NC.SocketAddrV4).port))
    server_task = errormonitor(Threads.@spawn begin
        c = NC.accept(listener)
        reader = HT._ConnReader(c)
        try
            _ = _read_exact_h2_tcp!(c, length(HT._H2_PREFACE))
            _ = HT.read_frame!(reader)
            settings = Pair{UInt16, UInt32}[UInt16(0x3) => UInt32(0), UInt16(0x6) => UInt32(16)]
            _write_frame_to_conn!(c, HT.SettingsFrame(false, settings))
            HTTP.@try_ignore while true
                HT.read_frame!(reader)
            end
        finally
            HTTP.@try_ignore NC.close(c)
        end
        return nothing
    end)
    client = HT.Client()
    try
        # The request headers exceed the 16-byte SETTINGS_MAX_HEADER_LIST_SIZE.
        @test_throws HT.ProtocolError HT.get("http://$(address)/"; client = client, protocol = :h2, retry = false)
        conn = lock(() -> only(only(values(client.h2_conns))), client.h2_lock)
        @test conn.pending_stream_count == 0
    finally
        close(client)
        HTTP.@try_ignore NC.close(listener)
    end
    _wait_task_h2!(server_task)
end

@testset "HTTP/2 pool lets a connection finish its streams after GOAWAY" begin
    # Streams up to a graceful GOAWAY's last stream id still complete. New
    # requests go to a new connection, and the old one closes once drained.
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    address = ND.join_host_port("127.0.0.1", Int((NC.addr(listener)::NC.SocketAddrV4).port))
    a_sent = Channel{Nothing}(1)
    release_a = Channel{Nothing}(1)
    server_task = errormonitor(Threads.@spawn begin
        c1 = NC.accept(listener)
        reader1 = _h2_handshake_server!(c1)
        try
            _read_h2_frame_until!(reader1, f -> f isa HT.HeadersFrame && f.stream_id == UInt32(1))
            put!(a_sent, nothing)
            _write_frame_to_conn!(c1, HT.GoAwayFrame(UInt32(1), UInt32(0), UInt8[]))
            c2 = NC.accept(listener)
            try
                _h2_serve_one_get!(c2, _h2_handshake_server!(c2), HT.Encoder(), HT.Decoder())
                take!(release_a)
                blk = HT.encode_header_block(HT.Encoder(), HT.HeaderField[HT.HeaderField(":status", "200", false)])
                _write_frame_to_conn!(c1, HT.HeadersFrame(UInt32(1), true, true, blk))
                # Ends when the client closes the drained connection.
                HTTP.@try_ignore while true
                    HT.read_frame!(reader1)
                end
            finally
                HTTP.@try_ignore NC.close(c2)
            end
        finally
            HTTP.@try_ignore NC.close(c1)
        end
        return nothing
    end)
    client = HT.Client()
    try
        a = errormonitor(Threads.@spawn HT.get("http://$(address)/a"; client = client, protocol = :h2, retry = false))
        take!(a_sent)
        conn = lock(() -> only(only(values(client.h2_conns))), client.h2_lock)
        # Observe the GOAWAY applied, not elapsed time.
        while !(@atomic :acquire conn.closed) && lock(() -> conn.accepting_new_streams, conn.state_lock)
            yield()
        end
        @test HT.get("http://$(address)/c"; client = client, protocol = :h2, retry = false).status == 200
        put!(release_a, nothing)
        @test fetch(a).status == 200
        @test @atomic :acquire conn.closed
    finally
        isready(release_a) || HTTP.@try_ignore put!(release_a, nothing)
        close(client)
        HTTP.@try_ignore NC.close(listener)
    end
    _wait_task_h2!(server_task)
end

@testset "HTTP/2 pool stops using a connection that answers nothing before a timeout" begin
    # No frame arrived after the timed-out request was sent, so the connection
    # may be dead: a pooled one takes no new requests and closes once its
    # streams are done. A connection the caller opened stays theirs to use.
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    address = ND.join_host_port("127.0.0.1", Int((NC.addr(listener)::NC.SocketAddrV4).port))
    server_task = errormonitor(Threads.@spawn begin
        @sync for _ in 1:2
            c = NC.accept(listener)
            errormonitor(Threads.@spawn begin
                reader = _h2_handshake_server!(c)
                try
                    _read_h2_frame_until!(reader, f -> f isa HT.HeadersFrame)
                    HTTP.@try_ignore while true
                        HT.read_frame!(reader)
                    end
                finally
                    HTTP.@try_ignore NC.close(c)
                end
            end)
        end
        return nothing
    end)
    client = HT.Client()
    direct = nothing
    try
        @test_throws HT.TimeoutError HT.get("http://$(address)/silent"; client = client, protocol = :h2, retry = false, response_header_timeout = 1.0e-9)
        silent = lock(() -> only(only(values(client.h2_conns))), client.h2_lock)
        @test @atomic :acquire silent.closed
        direct = HT.connect_h2!(address; secure = false)
        request = HT.Request("GET", "/silent"; host = address)
        _, config = HT._resolve_request_timeout_settings(0, 0, 1.0e-9)
        HT._apply_request_timeout_settings!(HT.get_request_context(request), Int64(0), config)
        @test_throws Reseau.IOPoll.DeadlineExceededError HT.h2_roundtrip!(direct, request)
        @test HT._h2_conn_reusable(direct)
    finally
        close(client)
        direct === nothing || close(direct)
        HTTP.@try_ignore NC.close(listener)
    end
    _wait_task_h2!(server_task)
end

@testset "HTTP/2 client handles GOAWAY with an error code like NO_ERROR" begin
    # The peer covers this stream in its GOAWAY, then still answers it.
    listener, address, server_task = _h2_serve_scripted_response() do conn, stream_id, enc
        _write_frame_to_conn!(conn, HT.GoAwayFrame(stream_id, UInt32(0xb), UInt8[]))   # ENHANCE_YOUR_CALM
        block = HT.encode_header_block(enc, HT.HeaderField[HT.HeaderField(":status", "200", false)])
        _write_frame_to_conn!(conn, HT.HeadersFrame(stream_id, false, true, block))
        _write_frame_to_conn!(conn, HT.DataFrame(stream_id, true, collect(codeunits("still answered"))))
    end
    try
        h2_conn = HT.connect_h2!(address; secure = false)
        try
            request = HT.Request("GET", "/"; host = address, body = HT.EmptyBody(), content_length = 0)
            response = HT.h2_roundtrip!(h2_conn, request)
            @test response.status == 200
            @test String(_read_all_h2_body(response.body)) == "still answered"
        finally
            close(h2_conn)
        end
        _wait_task_h2!(server_task)
    finally
        HTTP.@try_ignore NC.close(listener)
    end

    # A stream above `last_stream_id` was not processed: it fails with the
    # retryable H2GoAwayError, whatever the error code.
    listener, address, server_task = _h2_serve_scripted_response() do conn, stream_id, enc
        _write_frame_to_conn!(conn, HT.GoAwayFrame(UInt32(0), UInt32(0xb), UInt8[]))
    end
    try
        err = _h2_scripted_roundtrip_error(address, "/")
        @test err isa HT.H2GoAwayError
        @test occursin("ENHANCE_YOUR_CALM", sprint(showerror, err))
        @test HT.isrecoverable(err)
        _wait_task_h2!(server_task)
    finally
        HTTP.@try_ignore NC.close(listener)
    end
end

# Read and discard until the peer closes. A server that closes with the
# client's frames still unread resets the connection, and the client may then
# lose response bytes it had not read yet.
function _drain_h2_conn_until_eof!(conn)
    buf = Vector{UInt8}(undef, 4096)
    try
        while readbytes!(conn, buf) > 0
        end
    catch
    end
    return nothing
end

@testset "HTTP/2 client treats flow-control violations by the server as errors" begin
    status_block(enc) = HT.encode_header_block(enc, HT.HeaderField[HT.HeaderField(":status", "200", false)])
    # DATA past the stream's receive window: the stream fails (and is reset)
    # instead of the read loop buffering what the client never allowed. The
    # client advertises a 1000-byte stream window, and the first DATA frame
    # already overruns it, so no credit can have gone back before it arrives.
    # The whole payload counts, padding and its length octet included (RFC 9113
    # §6.9.1): 995 + 5 + 1 is one byte too many, and 994 + 5 + 1 fits.
    window = HT.HTTP2Settings(initial_window_size = 1_000)
    for (nbytes, padding) in ((1_001, 0), (995, 5))
        listener, address, server_task = _h2_serve_scripted_response() do conn, stream_id, enc
            _write_frame_to_conn!(conn, HT.HeadersFrame(stream_id, false, true, status_block(enc)))
            # The client may close as soon as it sees the overrun, so these writes can fail.
            HTTP.@try_ignore begin
                if padding == 0
                    _write_frame_to_conn!(conn, HT.DataFrame(stream_id, false, fill(UInt8('z'), nbytes)))
                else
                    _write_padded_data_frame_to_conn!(conn, stream_id, fill(UInt8('z'), nbytes); padding)
                end
                _write_frame_to_conn!(conn, HT.DataFrame(stream_id, true, UInt8[]))
            end
            _drain_h2_conn_until_eof!(conn)
        end
        try
            err = _h2_scripted_roundtrip_error(address, "/"; http2_settings = window)
            @test err isa HT.ProtocolError
            @test occursin("flow-control window", sprint(showerror, err))
            _wait_task_h2!(server_task)
        finally
            HTTP.@try_ignore NC.close(listener)
        end
    end
    listener, address, server_task = _h2_serve_scripted_response() do conn, stream_id, enc
        _write_frame_to_conn!(conn, HT.HeadersFrame(stream_id, false, true, status_block(enc)))
        _write_padded_data_frame_to_conn!(conn, stream_id, fill(UInt8('z'), 994); padding = 5)
        _write_frame_to_conn!(conn, HT.DataFrame(stream_id, true, UInt8[]))
        _drain_h2_conn_until_eof!(conn)
    end
    try
        @test _h2_scripted_roundtrip_result(address, "/"; http2_settings = window) == fill(UInt8('z'), 994)
        _wait_task_h2!(server_task)
    finally
        HTTP.@try_ignore NC.close(listener)
    end
    # A server that waits for credit fits the same small window, however the
    # reads and its DATA frames interleave.
    payload = rand(MersenneTwister(0x1000), UInt8, 100_000)
    server = HT.serve!(request -> HT.Response(200, payload), "127.0.0.1", 0; listenany = true)
    try
        @test _h2_scripted_roundtrip_result(HT.server_addr(server), "/"; http2_settings = window) == payload
    finally
        HT.forceclose(server)
        HTTP.@try_ignore wait(server.serve_task::Task)
    end

    # A WINDOW_UPDATE that takes a window above 2^31-1, for the connection or
    # for the stream.
    for stream_level in (false, true)
        listener, address, server_task = _h2_serve_scripted_response() do conn, stream_id, enc
            io = IOBuffer()
            HT.write_frame!(io, HT.WindowUpdateFrame(stream_level ? stream_id : UInt32(0), UInt32(0x7fff_ffff)))
            HT.write_frame!(io, HT.HeadersFrame(stream_id, false, true, status_block(enc)))
            HT.write_frame!(io, HT.DataFrame(stream_id, true, collect(codeunits("ok"))))
            # One write, before the client can react; the client closes as soon as it
            # sees the overflow, so a later write could fail.
            HTTP.@try_ignore _write_all_h2_tcp!(conn, take!(io))
            _drain_h2_conn_until_eof!(conn)
        end
        try
            err = _h2_scripted_roundtrip_error(address, "/")
            @test err isa HT.ProtocolError
            @test occursin("WINDOW_UPDATE overflowed", sprint(showerror, err))
            _wait_task_h2!(server_task)
        finally
            HTTP.@try_ignore NC.close(listener)
        end
    end
end

@testset "HTTP/2 client counts frame headers against the header block limit" begin
    # Empty CONTINUATION frames never grow the block's bytes, but each one costs
    # its 9-byte frame header, so a peer cannot keep a block open forever.
    conn, cleanup = _build_bare_h2_connection()
    try
        conn.max_header_block_bytes = 85
        empty_block!() = begin
            HT._process_incoming_frame!(conn, HT.HeadersFrame(UInt32(1), false, false, UInt8[]))
            for _ in 1:7
                HT._process_incoming_frame!(conn, HT.ContinuationFrame(UInt32(1), false, UInt8[]))
            end
        end
        # Nine frames (81 bytes) fit, and the next HEADERS frame starts a new count.
        for _ in 1:2
            empty_block!()
            HT._process_incoming_frame!(conn, HT.ContinuationFrame(UInt32(1), true, UInt8[]))
        end
        empty_block!()
        HT._process_incoming_frame!(conn, HT.ContinuationFrame(UInt32(1), false, UInt8[]))
        err = try
            HT._process_incoming_frame!(conn, HT.ContinuationFrame(UInt32(1), false, UInt8[]))
            nothing
        catch caught
            caught
        end
        @test err isa HT.ProtocolError
        @test occursin("header block exceeded maximum size", sprint(showerror, err))
    finally
        cleanup()
    end
end

@testset "HTTP/2 client rejects response header names that are not tokens" begin
    for name in ("x-a\xffb", "bad name")
        fields = HT.HeaderField[HT.HeaderField(":status", "200", false), HT.HeaderField(name, "v", false)]
        @test_throws HT.ProtocolError HT._decode_response_headers(fields)
    end
    @test_throws HT.ProtocolError HT._decode_h2_trailer_headers(HT.HeaderField[HT.HeaderField("x-a\xffb", "v", false)])
end

@testset "HTTP/2 verifies the server name set on the transport's TLS config" begin
    cert_file = joinpath(@__DIR__, "resources", "localhost-only.crt")
    listener = Reseau.TLS.listen(
        "tcp",
        "127.0.0.1:0",
        Reseau.TLS.Config(
            verify_peer = false,
            cert_file = cert_file,
            key_file = joinpath(@__DIR__, "resources", "localhost-only.key"),
            alpn_protocols = ["h2", "http/1.1"],
        );
        backlog = 8,
    )
    server = HT.serve!(req -> HT.Response(204), listener; allow_h2c = false)
    address = ND.join_host_port("localhost", Int((TL.addr(listener)::NC.SocketAddrV4).port))
    # The self-signed certificate is valid for localhost only.
    function fetch(server_name, protocol)
        client = HT.Client(transport = HT.Transport(tls_config = TL.Config(server_name = server_name, ca_file = cert_file)))
        try
            response = HT.get!(client, address, "/"; secure = true, protocol = protocol)
            HT.body_close!(response.body)
            return "status $(response.status)"
        catch err
            return sprint(showerror, err)
        finally
            close(client)
        end
    end
    try
        for protocol in (:h1, :h2, :auto)
            @test fetch("localhost", protocol) == "status 204"
            # The certificate covers the dialed host, but the configured name is
            # what must be verified.
            @test occursin("not valid for host other.example", fetch("other.example", protocol))
        end
    finally
        HT.forceclose(server)
        wait(server)
    end
end

@testset "do! returns HTTP/2 responses whose stream ended with the head" begin
    listener = Reseau.TLS.listen(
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
    server = HT.serve!(req -> HT.Response(204), listener; allow_h2c = false)
    client = HT.Client(
        transport = HT.Transport(
            tls_config = Reseau.TLS.Config(verify_peer = false, server_name = "localhost", alpn_protocols = ["h2"]),
        ),
    )
    try
        for protocol in (:h2, :auto)
            response = HT.get!(client, HT.server_addr(server), "/"; secure = true, protocol = protocol)
            @test response.status == 204
            @test response.proto_major == 2
            @test HT.body_read!(response.body, Vector{UInt8}(undef, 8)) == 0
            HT.body_close!(response.body)
        end
    finally
        close(client)
        HT.forceclose(server)
        wait(server)
    end
end

@testset "HTTP/2 resend preserves the POST body when the next connection negotiates HTTP/1.1" begin
    listener = ND.listen("tcp", "127.0.0.1:0"; backlog = 8)
    port = Int((NC.addr(listener)::NC.SocketAddrV4).port)
    url = "https://127.0.0.1:$port/"
    config(protocol) = TL.Config(verify_peer = false, cert_file = _TLS_CERT_PATH,
                                 key_file = _TLS_KEY_PATH, alpn_protocols = [protocol])
    # Only the first connection speaks HTTP/2. Read the POST to its end before
    # rejecting it so its body cursor is exhausted when the client resends it.
    h2 = Threads.@spawn begin
        conn = TL.server(NC.accept(listener), config("h2"))
        try
            _read_exact_h2_tcp!(conn, length(HT._H2_PREFACE))
            reader = HT._ConnReader(conn)
            _write_frame_to_conn!(conn, HT.SettingsFrame(false, Pair{UInt16,UInt32}[]))
            first = _read_next_headers_frame!(reader)
            encoded = HT.encode_header_block(HT.Encoder(), HT.HeaderField[HT.HeaderField(":status", "200", false)])
            _write_frame_to_conn!(conn, HT.HeadersFrame(first.stream_id, true, true, encoded))
            flush(conn)
            post = _read_next_headers_frame!(reader)
            data = UInt8[]
            while true
                frame = HT.read_frame!(reader)
                frame isa HT.DataFrame && frame.stream_id == post.stream_id || continue
                append!(data, frame.data)
                frame.end_stream && break
            end
            _write_frame_to_conn!(conn, HT.GoAwayFrame(first.stream_id, UInt32(0), UInt8[]))
            flush(conn)
            String(data)
        finally
            HTTP.@try_ignore TL.close(conn)
        end
    end
    client = HT.Client(transport = HT.Transport(tls_config = TL.Config(verify_peer = false, server_name = "localhost")),
                       prefer_http2 = true)
    server = nothing
    try
        opts = (; client, protocol = :auto, retry = false, request_timeout = 30)
        @test HT.request("GET", url; opts...).proto_major == 2
        server = HT.serve!(TL.Listener(listener, config("http/1.1"))) do request
            HT.Response(200, String(request.body))
        end
        response = HT.request("POST", url, Pair{String,String}[], "ping"; opts...)
        @test fetch(h2) == "ping"
        @test response.proto_major == 1
        @test String(response.body) == "ping"
    finally
        close(client)
        if server === nothing
            HTTP.@try_ignore NC.close(listener)
        else
            HT.forceclose(server)
            wait(server)
        end
        HTTP.@try_ignore wait(h2)
    end
end

@testset "Canceling before HTTP/2 stream registration returns the reserved slot" begin
    conn, cleanup = _build_bare_h2_connection()
    try
        conn.peer_max_concurrent_streams = 1
        request = HT.Request("GET", "/"; host = conn.address)
        @test HT._try_claim_h2_pending_slot!(conn)
        HT.cancel!(HT.get_request_context(request))
        @test_throws HT.CanceledError HT._h2_roundtrip_incoming!(
            conn, request; pending_slot_claimed = true, pooled = true,
        )
        @test conn.pending_stream_count == 0
        @test HT._try_claim_h2_pending_slot!(conn)
        HT._release_h2_pending_slot!(conn)
    finally
        cleanup()
    end
end

@testset "HTTP/2 client reads a complete body when it can no longer write" begin
    cert, key = joinpath(@__DIR__, "resources", "unittests.crt"), joinpath(@__DIR__, "resources", "unittests.key")
    for secure in (false, true)
        listener = secure ? TL.listen("tcp", "127.0.0.1:0", TL.Config(cert_file = cert, key_file = key, alpn_protocols = ["h2"])) :
                            NC.listen(NC.loopback_addr(0))
        server = HT.serve!(_ -> HT.Response(200, "done"), listener)
        try
            conn = HT.connect_h2!("127.0.0.1:$(HT.port(server))"; secure, tls_config = TL.Config(verify_peer = false, alpn_protocols = ["h2"]))
            response = HT.h2_roundtrip!(conn, HT.Request("GET", "/"; host = "localhost"))
            body = response.body::HT.H2Body
            # Once all of the body is here, returning its flow-control credit may fail.
            lock(body.state.lock) do
                while !body.state.stream_done
                    wait(body.state.condition)
                end
            end
            closewrite(secure ? conn.tls : conn.tcp)
            buf = Vector{UInt8}(undef, 16)
            @test HT.body_read!(body, buf) == 4
            @test String(buf[1:4]) == "done"
            @test HT.body_read!(body, buf) == 0
            close(conn)
        finally
            HT.forceclose(server)
        end
    end
end
