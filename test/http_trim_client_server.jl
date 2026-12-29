include("trim_workload_common.jl")

# Exercise a deferred stream job in the trimmed server with a raw h2c client.
function trim_server_h2_exchange(port::Int)::Nothing
    conn = Reseau.TCP.connect(Reseau.TCP.loopback_addr(port))
    try
        fields = HT.HeaderField[
            HT.HeaderField(":method", "GET", false),
            HT.HeaderField(":path", "/string", false),
            HT.HeaderField(":scheme", "http", false),
            HT.HeaderField(":authority", "127.0.0.1:$(port)", false),
        ]
        io = IOBuffer()
        write(io, HT._H2_PREFACE)
        HT.write_frame!(io, HT.SettingsFrame(false, Pair{UInt16,UInt32}[]))
        HT.write_frame!(io, HT.HeadersFrame(UInt32(1), true, true, HT.encode_header_block(HT.Encoder(), fields)))
        write(conn, take!(io))
        reader = HT._ConnReader(conn)
        while true
            frame = HT.read_frame!(reader)
            frame isa Union{HT.SettingsFrame, HT.HeadersFrame, HT.WindowUpdateFrame} && continue
            frame isa HT.DataFrame && frame.end_stream && String(frame.data) == "hello" ||
                error("unexpected HTTP/2 response")
            return nothing
        end
    finally
        close(conn)
    end
end

function run_http_trim_client_server()::Nothing
    server = nothing
    try
        # Three response body types, as a framework's handler returns: with
        # the server's own 500 response, the HTTP/1 and HTTP/2 writes must
        # stay statically dispatched for each of them.
        server = HT.serve!("127.0.0.1", 0; listenany = true) do request
            request.method == "GET" || return trim_text_response("missing"; status = 404)
            request.target == "/string" && return HT.Response(200, "hello")
            request.target == "/bytes" && return HT.Response(200, collect(codeunits("hello")))
            request.target == "/hello" || return trim_text_response("missing"; status = 404)
            return trim_text_response("hello")
        end

        port = HT.port(server)
        trim_server_h2_exchange(port)
        response = trim_raw_http_exchange(port,
            "GET /hello HTTP/1.1\r\n" *
            "Host: 127.0.0.1:$(port)\r\n" *
            "Connection: close\r\n" *
            "\r\n",
        )
        startswith(response, "HTTP/1.1 200 OK\r\n") || error("expected 200 response, got $(repr(response))")
        occursin("\r\n\r\nhello", response) || error("unexpected response body: $(repr(response))")
        for target in ("/string", "/bytes")
            response = trim_raw_http_exchange(port,
                "GET $(target) HTTP/1.1\r\n" *
                "Host: 127.0.0.1:$(port)\r\n" *
                "Connection: close\r\n" *
                "\r\n",
            )
            endswith(response, "\r\n\r\nhello") || error("unexpected $(target) response: $(repr(response))")
        end
    finally
        # graceful close: also notifies open HTTP/2 connections to shut down
        server === nothing || close(server::HT.Server; timeout = 5.0)
    end
    return nothing
end

# A `listen!` stream handler reads the request body itself; each HTTP/1 body
# framing must stay statically dispatched.
function run_http_trim_stream_body_reads()::Nothing
    server = nothing
    try
        server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
            _ = HT.startread(stream)
            buf = Vector{UInt8}(undef, 64)
            n = readbytes!(stream, buf, 64)
            HT.setstatus(stream, 200)
            HT.startwrite(stream)
            write(stream, view(buf, 1:n))
            return nothing
        end
        port = HT.port(server)
        for (framing, body) in (
            ("Content-Length: 5\r\n", "hello"),
            ("Transfer-Encoding: chunked\r\n", "5\r\nhello\r\n0\r\n\r\n"),
        )
            response = trim_raw_http_exchange(port,
                "POST /echo HTTP/1.1\r\n" *
                "Host: 127.0.0.1:$(port)\r\n" *
                framing *
                "Connection: close\r\n" *
                "\r\n" *
                body,
            )
            startswith(response, "HTTP/1.1 200 OK\r\n") || error("expected 200 response, got $(repr(response))")
            occursin("hello", response) || error("request body not echoed: $(repr(response))")
        end
    finally
        server === nothing || close(server::HT.Server; timeout = 5.0)
    end
    return nothing
end

# `streamhandler` adapts a request handler for `listen!`, as frameworks that need
# the client's address do. Requests with and without a body, two response body
# types, and formatting the peer address must all stay statically dispatched.
function run_http_trim_streamhandler()::Nothing
    server = nothing
    try
        server = HT.listen!("127.0.0.1", 0; listenany = true) do stream
            peer = HT.peeraddr(stream)
            peerip = peer === nothing ? "" : string(peer)
            handler = HT.streamhandler() do request
                request.method == "POST" || return HT.Response(200, "hello")
                return HT.Response(200, collect(codeunits(peerip)))
            end
            return handler(stream)
        end
        port = HT.port(server)
        response = trim_raw_http_exchange(port,
            "GET /hello HTTP/1.1\r\n" *
            "Host: 127.0.0.1:$(port)\r\n" *
            "Connection: close\r\n" *
            "\r\n",
        )
        endswith(response, "\r\n\r\nhello") || error("unexpected GET response: $(repr(response))")
        response = trim_raw_http_exchange(port,
            "POST /peer HTTP/1.1\r\n" *
            "Host: 127.0.0.1:$(port)\r\n" *
            "Content-Length: 4\r\n" *
            "Connection: close\r\n" *
            "\r\n" *
            "ping",
        )
        occursin("\r\n\r\n127.0.0.1:", response) || error("peer address not echoed: $(repr(response))")
    finally
        server === nothing || close(server::HT.Server; timeout = 5.0)
    end
    return nothing
end

# The compression middleware with a body in memory and with a streamed one, for a
# client that accepts gzip and for one that does not.
function run_http_trim_compression()::Nothing
    text = repeat("hello ", 1000)
    path = tempname() * ".txt"
    io = open(path, "w")
    try
        write(io, text)
    finally
        close(io)
    end
    handler = HT.Handlers.compression_middleware() do request
        request.target == "/file" && return HT.servefile(request, path)
        return HT.Response(200, ["Content-Type" => "text/plain"], text)
    end
    server = nothing
    try
        server = HT.serve!(handler, "127.0.0.1", 0; listenany = true)
        port = HT.port(server)
        for target in ("/text", "/file"), encoding in ("gzip", "identity")
            response = trim_raw_http_exchange(port,
                "GET $(target) HTTP/1.1\r\n" *
                "Host: 127.0.0.1:$(port)\r\n" *
                "Accept-Encoding: $(encoding)\r\n" *
                "Connection: close\r\n" *
                "\r\n",
            )
            startswith(response, "HTTP/1.1 200 OK\r\n") || error("expected 200 response, got $(repr(first(response, 100)))")
            occursin("Vary: Accept-Encoding\r\n", response) || error("no Vary header for $(target)")
            compressed = occursin("Content-Encoding: gzip\r\n", response)
            compressed == (encoding == "gzip") || error("$(target) was sent in the wrong form for $(encoding)")
            compressed && ncodeunits(response) > 1000 && error("$(target) did not get smaller")
            compressed || endswith(response, text) || error("unexpected $(target) body")
        end
    finally
        server === nothing || close(server::HT.Server; timeout = 5.0)
        rm(path; force = true)
    end
    return nothing
end

function @main(args::Vector{String})::Cint
    _ = args
    try
        run_http_trim_stream_body_reads()
        run_http_trim_streamhandler()
        run_http_trim_compression()
        run_http_trim_client_server()
    finally
        yield()
        GC.gc()
        HTTP.@try_ignore Reseau.IOPoll.shutdown!()
    end
    return 0
end

Base.Experimental.entrypoint(main, (Vector{String},))
