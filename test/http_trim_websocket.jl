include("trim_workload_common.jl")

const W = HT.WebSockets

function trim_websocket_echo(encoded::AbstractVector{UInt8})::Nothing
    server = HT.listen!(0) do stream
        W.upgrade(stream; onmessage = (ws, message) -> W.send(ws, message))
    end
    conn = nothing
    try
        conn = Reseau.TCP.connect(Reseau.TCP.loopback_addr(HT.port(server)))
        write(conn, "GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" *
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n")
        HT._read_response(HT._ConnReader(conn)).status == 101 || error("expected WebSocket upgrade")
        write(conn, encoded)
        reply = read!(conn, Vector{UInt8}(undef, 6))
        reply == UInt8[0x81, 0x04, 0x70, 0x69, 0x6e, 0x67] || error("expected unmasked ping echo")
    finally
        conn === nothing || close(conn)
        HT.forceclose(server)
    end
    return nothing
end

function run_http_trim_websocket()::Nothing
    try
        payload = collect(codeunits("ping"))
        frame = HT.WebSockets.WsFrame(
            opcode = UInt8(HT.WebSockets.WsOpcode.TEXT),
            payload = payload,
            fin = true,
            masked = true,
            masking_key = (0x01, 0x02, 0x03, 0x04),
        )
        encoded = HT.WebSockets.ws_encode_frame(frame)
        isempty(encoded) && error("expected websocket frame bytes")
        trim_websocket_echo(encoded)

        decoder = HT.WebSockets.ws_decoder_new()
        decoded = HT.WebSockets.ws_decoder_process!(decoder, encoded)
        length(decoded) == 1 || error("expected one decoded websocket frame")
        rf = decoded[1]
        rf.fin || error("expected final websocket frame")
        rf.opcode == UInt8(HT.WebSockets.WsOpcode.TEXT) || error("unexpected websocket opcode")
        String(rf.payload) == "ping" || error("unexpected websocket payload")

        # The client handshake: nothing listens on port 1, so the connection fails,
        # but the build still verifies every path `open` can take.
        try
            W.open("ws://127.0.0.1:1/")
            error("expected the websocket connection to fail")
        catch err
            err isa HT.ConnectError || rethrow()
        end
    finally
        trim_shutdown_runtime()
    end
    return nothing
end

function @main(args::Vector{String})::Cint
    _ = args
    run_http_trim_websocket()
    return 0
end

Base.Experimental.entrypoint(main, (Vector{String},))
