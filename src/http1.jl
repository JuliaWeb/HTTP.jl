# HTTP/1.1 parser and serializer primitives used by client and server stacks.

# Per-line limit for a request/status line or a single header line (counted
# including its CRLF terminator), shared by the client and server parsers.
# 64 KiB matches Python's `http.client`/`http.server` `_MAXLINE`; real-world
# responses carry single header lines well over 8 KiB (a 9,695-byte
# `Content-Security-Policy` was reported in #1362), and the header-block limit
# below still bounds the memory one message's headers can pin.
const _HTTP1_DEFAULT_MAX_LINE_BYTES = 64 * 1024
const _HTTP1_DEFAULT_MAX_HEADER_BYTES = 1 * 1024 * 1024

"""
    FixedLengthBody

HTTP/1 body reader for a known `Content-Length`.

Reads are bounded strictly by `remaining`; once the counter reaches zero the
body reports EOF even if more bytes are available on the underlying stream.
"""
mutable struct FixedLengthBody{I<:IO} <: AbstractBody
    io::I
    remaining::Int64
    @atomic closed::Bool
end

"""
    ChunkedBody

HTTP/1 body reader for `Transfer-Encoding: chunked`.

This reader owns the chunk parser state. It lazily advances from chunk-size
line to chunk payload to trailing CRLF, and after the terminal zero-sized chunk
it parses trailer headers into `trailers`.
"""
mutable struct ChunkedBody{I<:IO} <: AbstractBody
    io::I
    chunk_remaining::Int64
    done::Bool
    trailers::Headers
    max_line_bytes::Int
    max_header_bytes::Int
    @atomic closed::Bool
end

"""
    EOFBody

HTTP/1 body reader that consumes until EOF (typically response bodies without
length/chunk framing on non-keepalive connections).

Because EOF is the framing signal, these bodies generally imply that the
connection cannot be safely reused afterwards.
"""
mutable struct EOFBody{I<:IO} <: AbstractBody
    io::I
    @atomic closed::Bool
end

"""
    FixedLengthBody(io, remaining)

Create a fixed-length HTTP/1 body reader with `remaining` bytes available.
"""
function FixedLengthBody(io::I, remaining::Integer) where {I<:IO}
    remaining < 0 && throw(ArgumentError("remaining must be >= 0"))
    return FixedLengthBody(io, Int64(remaining), false)
end

"""
    ChunkedBody(io; max_line_bytes=..., max_header_bytes=...)

Create a chunked body reader with parser limits.

Throws `ArgumentError` when either limit is non-positive. The returned reader
converts malformed chunk syntax and trailer overflows into `ParseError` or
`ProtocolError`.
"""
function ChunkedBody(io::I; max_line_bytes::Integer=_HTTP1_DEFAULT_MAX_LINE_BYTES, max_header_bytes::Integer=_HTTP1_DEFAULT_MAX_HEADER_BYTES) where {I<:IO}
    max_line_bytes <= 0 && throw(ArgumentError("max_line_bytes must be > 0"))
    max_header_bytes <= 0 && throw(ArgumentError("max_header_bytes must be > 0"))
    return ChunkedBody(io, Int64(0), false, Headers(), Int(max_line_bytes), Int(max_header_bytes), false)
end

"""
    EOFBody(io)

Create an EOF-terminated body reader.
"""
function EOFBody(io::I) where {I<:IO}
    return EOFBody(io, false)
end

function body_closed(body::FixedLengthBody)::Bool
    return @atomic :acquire body.closed
end

function body_closed(body::ChunkedBody)::Bool
    return @atomic :acquire body.closed
end

function body_closed(body::EOFBody)::Bool
    return @atomic :acquire body.closed
end

function body_close!(body::FixedLengthBody)
    @atomic :release body.closed = true
    return nothing
end

function body_close!(body::ChunkedBody)
    @atomic :release body.closed = true
    return nothing
end

function body_close!(body::EOFBody)
    @atomic :release body.closed = true
    return nothing
end

"""
    trailers(body)

Return a copy of the trailers that ended a chunked `body`, or empty `Headers`
for other bodies. Read the body to the end first.
"""
function trailers(body::ChunkedBody)::Headers
    return copy(body.trailers)
end

function trailers(::AbstractBody)::Headers
    return Headers()
end

@inline function _read_u8(io::IO)::UInt8
    try
        return read(io, UInt8)
    catch err
        err isa EOFError && throw(ParseError("unexpected EOF while reading HTTP/1 data"))
        rethrow(err)
    end
end

function _readline_crlf(io::IO, max_line_bytes::Integer)::String
    max_line_bytes <= 0 && throw(ArgumentError("max_line_bytes must be > 0"))
    bytes = UInt8[]
    while true
        b = _read_u8(io)
        push!(bytes, b)
        length(bytes) > max_line_bytes && throw(ProtocolError("HTTP/1 line exceeds configured max_line_bytes", _PROTOCOL_ERROR_LINE_TOO_LONG))
        b == 0x0a || continue
        n = length(bytes)
        # Require CRLF, as `_readline_crlf(::_ConnReader, ...)` does: a bare LF
        # that another parser takes for a line end must not stay in the line.
        (n >= 2 && bytes[n-1] == 0x0d) || throw(ParseError("HTTP/1 line not terminated by CRLF (bare LF)"))
        resize!(bytes, n - 2)
        return String(bytes)
    end
end

"""
    _upcoming_header_keys(io) -> Int

Approximate number of header keys available in the current buffered chunk.
Specialized readers can override this to enable better preallocation.
"""
function _upcoming_header_keys(io::IO)::Int
    _ = io
    return 0
end

# Framing and Host lines stay separate so their checks see every line.
_h1_separate_field(key::String)::Bool = key == "Content-Length" || key == "Transfer-Encoding" || key == "Host"

function _read_headers(io::IO, max_line_bytes::Integer, max_header_bytes::Integer)::Headers
    max_header_bytes <= 0 && throw(ArgumentError("max_header_bytes must be > 0"))
    headers = Headers(_upcoming_header_keys(io))
    consumed = 0
    while true
        line = _readline_crlf(io, max_line_bytes)
        consumed += ncodeunits(line) + 2
        consumed > max_header_bytes && throw(ProtocolError("HTTP/1 headers exceed configured max_header_bytes", _PROTOCOL_ERROR_HEADERS_TOO_LARGE))
        isempty(line) && return _fold_received_fields!(headers, _h1_separate_field)
        sep = findfirst(':', line)
        sep === nothing && throw(ParseError("malformed HTTP/1 header line (missing ':'): $(repr(line))"))
        key = String(SubString(line, firstindex(line), prevind(line, sep)))
        key == _trim_http_ows(key) || throw(ParseError("malformed HTTP/1 header line (whitespace before ':'): $(repr(line))"))
        _valid_header_field_name(key) || throw(ParseError("invalid HTTP/1 header field name: $(repr(key))"))
        value = _trim_http_ows(SubString(line, nextind(line, sep), lastindex(line)))
        normalized = _normalize_header_field_value(value)
        normalized === nothing && throw(ParseError("invalid HTTP/1 header field value for $(repr(key))"))
        push!(headers, canonical_header_key(key) => normalized)
    end
end

# HTTP-version = "HTTP/" DIGIT "." DIGIT (RFC 9112 §2.3). `parse(Int, ...)`
# would also accept a sign, more digits, or whitespace around them.
function _parse_http_version(version::AbstractString)::Tuple{UInt8,UInt8}
    bytes = codeunits(version)
    (length(bytes) == 8 && startswith(version, "HTTP/") && bytes[7] == UInt8('.') &&
     UInt8('0') <= bytes[6] <= UInt8('9') && UInt8('0') <= bytes[8] <= UInt8('9')) ||
        throw(ParseError("invalid HTTP version token: $(repr(version))"))
    return bytes[6] - UInt8('0'), bytes[8] - UInt8('0')
end

function _parse_int64_decimal_header_value(value::AbstractString, kind::AbstractString)::Int64
    trimmed = _trim_http_ows(value)
    isempty(trimmed) && throw(ParseError("empty $kind header value"))
    limit = UInt64(typemax(Int64))
    total = UInt64(0)
    @inbounds for b in codeunits(trimmed)
        0x30 <= b <= 0x39 || throw(ParseError("invalid $kind header value: $(repr(value))"))
        digit = UInt64(b - 0x30)
        total > ((limit - digit) ÷ UInt64(10)) && throw(ParseError("invalid $kind header value: $(repr(value))"))
        total = total * UInt64(10) + digit
    end
    return Int64(total)
end

function _parse_content_length(hdrs::Headers)::Int64
    values = headers(hdrs, "Content-Length")
    isempty(values) && return Int64(-1)
    parsed = Int64(-1)
    canonical = ""
    for value in values
        trimmed = _trim_http_ows(value)
        n = _parse_int64_decimal_header_value(value, "Content-Length")
        if parsed == Int64(-1)
            parsed = n
            canonical = trimmed
            continue
        end
        parsed == n || throw(ProtocolError("mismatched Content-Length header values"))
    end
    length(values) == 1 && values[1] == canonical || begin
        removeheader(hdrs, "Content-Length")
        setheader(hdrs, "Content-Length", canonical)
    end
    return parsed
end

function _parse_transfer_encoding!(hdrs::Headers, proto_major::UInt8, proto_minor::UInt8)::Bool
    values = headers(hdrs, "Transfer-Encoding")
    isempty(values) && return false
    if proto_major < UInt8(1) || (proto_major == UInt8(1) && proto_minor < UInt8(1))
        # RFC 9112 §6.1: Transfer-Encoding in an HTTP/1.0 message means faulty
        # framing. Reject it so leftover chunked bytes on a kept-alive
        # connection cannot be read as a smuggled request.
        throw(ProtocolError("Transfer-Encoding is not allowed in HTTP/1.0 messages"))
    end
    length(values) == 1 || throw(ProtocolError("too many Transfer-Encoding header values"))
    raw = _trim_http_ows(values[1])
    _ascii_equal_fold(raw, "chunked") || throw(ProtocolError("unsupported transfer encoding"))
    setheader(hdrs, "Transfer-Encoding", "chunked")
    return true
end

function _validate_incoming_trailers!(trailers::Headers)::Nothing
    for (key, _) in trailers
        _valid_trailer_header_name(key) || throw(ParseError("invalid HTTP trailer field name: $(repr(key))"))
    end
    return nothing
end

function _validate_request_target!(method::String, target::String)::Nothing
    _string_contains_ctl_byte(target) && throw(ParseError("invalid HTTP target: $(repr(target))"))
    if method == "CONNECT" && !startswith(target, "/")
        _valid_host_header(target) || throw(ParseError("invalid HTTP CONNECT target: $(repr(target))"))
        return nothing
    end
    target == "*" && return nothing
    startswith(target, "/") && return nothing
    try
        _parse_http_url(target)
        return nothing
    catch
        throw(ParseError("invalid HTTP target: $(repr(target))"))
    end
end

# Client-side guard for the HTTP/1 request start line. The method and target
# flow from caller-constructed `Request` objects (often built by interpolating
# user-controlled URL components) straight onto the wire via `print`, so we must
# reject CR/LF and other control bytes here before serialization. Without this an
# attacker who influences the URL path/query/method could embed `\r\n` to inject
# headers or smuggle a pipelined request on a pooled keep-alive connection. The
# server read path already enforces this via `_validate_request_target!`; this is
# the symmetric check for the client write path (the HTTP/2 client validates
# `:path`/`:method` analogously). `host`, when present, is the authority used in
# absolute-form/proxy-forward start lines and must be control-byte-free as well.
function _validate_request_start_line!(method::String, target::String, host::Union{Nothing,AbstractString}=nothing)::Nothing
    # An HTTP method is an RFC 7230 token; `_valid_header_field_name` enforces
    # exactly that grammar (and so excludes spaces, CR, LF and other CTLs).
    _valid_header_field_name(method) || throw(ParseError("invalid HTTP method: $(repr(method))"))
    _validate_request_target!(method, target)
    if host !== nothing
        _string_contains_ctl_byte(host) && throw(ParseError("invalid HTTP request host: $(repr(host))"))
    end
    return nothing
end

function _validate_request_host!(hdrs::Headers, method::String, proto_major::UInt8, proto_minor::UInt8)::Union{Nothing,String}
    host_values = headers(hdrs, "Host")
    if (proto_major > UInt8(1) || (proto_major == UInt8(1) && proto_minor >= UInt8(1))) &&
       isempty(host_values) &&
       method != "CONNECT"
        throw(ProtocolError("missing required Host header"))
    end
    length(host_values) > 1 && throw(ProtocolError("too many Host headers"))
    isempty(host_values) && return nothing
    host = host_values[1]
    _valid_host_header(host) || throw(ProtocolError("malformed Host header"))
    return host
end

function _should_close_connection(headers::Headers, proto_major::UInt8, proto_minor::UInt8)::Bool
    if proto_major == UInt8(1) && proto_minor == UInt8(0)
        return !headercontains(headers, "Connection", "keep-alive")
    end
    return headercontains(headers, "Connection", "close")
end

function _body_allowed_for_status(status::Integer)::Bool
    status < 100 && return true
    (100 <= status < 200) && return false
    status == 204 && return false
    status == 304 && return false
    return true
end

# RFC 9110 §8.6 forbids Content-Length on 1xx and 204 responses, but other
# bodyless responses may still advertise one: a HEAD response carries the
# header fields a GET would have produced (§9.3.2), and a 304 may repeat the
# Content-Length of the representation it revalidates (§15.4.5).
function _content_length_allowed_for_status(status::Integer)::Bool
    status == 304 && return true
    return _body_allowed_for_status(status)
end

# A HEAD response may send Content-Length only when it equals the length of the
# body a GET would send (RFC 9110 §8.6). A known, non-empty body is that GET
# body, which the server drops, so its length is sent. An empty body says
# nothing about the GET body, since a handler may skip building it for HEAD:
# the handler's own Content-Length header is sent as is, and without one the
# response has no Content-Length.
function _set_head_response_content_length!(headers::Headers, response::Response)::Nothing
    response.content_length > 0 && setheader(headers, "Content-Length", string(response.content_length))
    return nothing
end

function _read_exact!(io::IO, dst::AbstractVector{UInt8}, nbytes::Integer)::Int
    nbytes < 0 && throw(ArgumentError("nbytes must be >= 0"))
    nbytes == 0 && return 0
    nbytes <= length(dst) || throw(ArgumentError("nbytes must be <= destination length"))
    try
        n = readbytes!(io, dst, Int(nbytes))
        return n
    catch err
        err isa EOFError && throw(ParseError("unexpected EOF while reading HTTP/1 body"))
        rethrow(err)
    end
end

function _consume_crlf(io::IO)
    b1 = _read_u8(io)
    b2 = _read_u8(io)
    (b1 == 0x0d && b2 == 0x0a) || throw(ParseError("expected CRLF terminator in chunked body"))
    return nothing
end

function _parse_chunk_size(line::AbstractString)::Int64
    # RFC 9112 §7.1: chunk-size = 1*HEXDIG, optionally followed by `;` and an
    # extension. Parse the digits by hand because `Base.parse` also accepts a
    # sign and surrounding whitespace (even a bare CR); any leniency a strict
    # front-end proxy lacks enables request smuggling.
    semi = findfirst(';', line)
    token = semi === nothing ? line : SubString(line, firstindex(line), prevind(line, semi))
    if semi !== nothing
        # Extensions are ignored, but a control byte in one, such as a bare CR,
        # could end the line for another parser.
        for b in codeunits(SubString(line, semi))
            ((b < 0x20 && b != 0x09) || b == 0x7f) && throw(ParseError("invalid chunk extension: $(repr(line))"))
        end
    end
    units = codeunits(token)
    isempty(units) && throw(ParseError("empty chunk size"))
    limit = UInt64(typemax(Int64))
    total = UInt64(0)
    @inbounds for b in units
        if 0x30 <= b <= 0x39          # '0'-'9'
            digit = UInt64(b - 0x30)
        elseif 0x41 <= b <= 0x46      # 'A'-'F'
            digit = UInt64(b - 0x41 + 0x0a)
        elseif 0x61 <= b <= 0x66      # 'a'-'f'
            digit = UInt64(b - 0x61 + 0x0a)
        else
            throw(ParseError("invalid chunk size: $(repr(line))"))
        end
        # Guard against overflow past Int64 range (also keeps the result >= 0).
        total > ((limit - digit) >> 4) && throw(ParseError("chunk size too large: $(repr(line))"))
        total = (total << 4) + digit
    end
    return Int64(total)
end

function _read_next_chunk!(body::ChunkedBody)
    body.done && return nothing
    # Chunked framing is a tiny state machine: parse the next size line, switch
    # into payload-reading mode, and after a zero-sized chunk parse trailers
    # instead of more body bytes.
    line = _readline_crlf(body.io, body.max_line_bytes)
    size = _parse_chunk_size(line)
    if size == 0
        # Terminal chunk: trailing header block is parsed as trailers.
        parsed_trailers = _read_headers(body.io, body.max_line_bytes, body.max_header_bytes)
        _validate_incoming_trailers!(parsed_trailers)
        empty!(body.trailers)
        for (key, value) in parsed_trailers
            appendheader(body.trailers, key, value)
        end
        body.done = true
        body.chunk_remaining = 0
        return nothing
    end
    body.chunk_remaining = size
    return nothing
end

function body_read!(body::FixedLengthBody, dst::Vector{UInt8})::Int
    body_closed(body) && return 0
    isempty(dst) && return 0
    body.remaining <= 0 && return 0
    to_read = min(Int64(length(dst)), body.remaining)
    n = _read_exact!(body.io, dst, to_read)
    n == to_read || throw(ParseError("truncated fixed-length HTTP/1 body"))
    body.remaining -= n
    return n
end

function body_read!(body::EOFBody, dst::Vector{UInt8})::Int
    body_closed(body) && return 0
    isempty(dst) && return 0
    try
        return readbytes!(body.io, dst, length(dst))
    catch err
        err isa EOFError && return 0
        rethrow(err)
    end
end

function body_read!(body::ChunkedBody, dst::Vector{UInt8})::Int
    body_closed(body) && return 0
    isempty(dst) && return 0
    body.done && return 0
    body.chunk_remaining == 0 && _read_next_chunk!(body)
    body.done && return 0
    to_read = min(Int64(length(dst)), body.chunk_remaining)
    n = _read_exact!(body.io, dst, to_read)
    n == to_read || throw(ParseError("truncated chunked HTTP/1 body"))
    body.chunk_remaining -= n
    if body.chunk_remaining == 0
        _consume_crlf(body.io)
    end
    return n
end

function _write_start_line!(io::IO, request::Request, wire_target::Union{Nothing,AbstractString}=nothing)
    target = wire_target === nothing ? request.target : String(wire_target)
    # Reject CR/LF/CTL in the method or target before they reach the socket.
    _validate_request_start_line!(request.method, target)
    _print_request_line!(io, request.method, target, request.proto_major, request.proto_minor)
    return nothing
end

# `print` with mixed string, Char, and integer arguments allocates for each
# integer and Char; these write the same bytes piece by piece instead.
@inline function _print_decimal!(io::IO, n::Integer)::Nothing
    if 0 <= n <= 9
        write(io, UInt8('0') + UInt8(n))
    elseif 100 <= n <= 999
        write(io, UInt8('0') + UInt8(n ÷ 100), UInt8('0') + UInt8((n ÷ 10) % 10), UInt8('0') + UInt8(n % 10))
    else
        print(io, n)
    end
    return nothing
end

@inline function _print_request_line!(io::IO, method::String, target::String, major::UInt8, minor::UInt8)::Nothing
    write(io, method)
    write(io, UInt8(' '))
    write(io, target)
    write(io, " HTTP/")
    _print_decimal!(io, major)
    write(io, UInt8('.'))
    _print_decimal!(io, minor)
    write(io, "\r\n")
    return nothing
end

@inline function _print_status_line!(io::IO, response::Response)::Nothing
    reason = _response_reason_phrase(response)
    write(io, _status_line_version(response))
    write(io, UInt8(' '))
    _print_decimal!(io, response.status)
    write(io, UInt8(' '))
    write(io, reason)
    write(io, "\r\n")
    return nothing
end

function _status_text(status::Integer)::String
    status == 100 && return "Continue"
    status == 101 && return "Switching Protocols"
    status == 102 && return "Processing"
    status == 103 && return "Early Hints"
    status == 200 && return "OK"
    status == 201 && return "Created"
    status == 202 && return "Accepted"
    status == 203 && return "Non-Authoritative Information"
    status == 204 && return "No Content"
    status == 205 && return "Reset Content"
    status == 206 && return "Partial Content"
    status == 207 && return "Multi-Status"
    status == 208 && return "Already Reported"
    status == 226 && return "IM Used"
    status == 300 && return "Multiple Choices"
    status == 301 && return "Moved Permanently"
    status == 302 && return "Found"
    status == 303 && return "See Other"
    status == 304 && return "Not Modified"
    status == 305 && return "Use Proxy"
    status == 307 && return "Temporary Redirect"
    status == 308 && return "Permanent Redirect"
    status == 400 && return "Bad Request"
    status == 401 && return "Unauthorized"
    status == 402 && return "Payment Required"
    status == 403 && return "Forbidden"
    status == 404 && return "Not Found"
    status == 405 && return "Method Not Allowed"
    status == 406 && return "Not Acceptable"
    status == 407 && return "Proxy Authentication Required"
    status == 408 && return "Request Timeout"
    status == 409 && return "Conflict"
    status == 410 && return "Gone"
    status == 411 && return "Length Required"
    status == 412 && return "Precondition Failed"
    status == 413 && return "Content Too Large"
    status == 414 && return "URI Too Long"
    status == 415 && return "Unsupported Media Type"
    status == 416 && return "Range Not Satisfiable"
    status == 417 && return "Expectation Failed"
    status == 418 && return "I'm a teapot"
    status == 421 && return "Misdirected Request"
    status == 422 && return "Unprocessable Entity"
    status == 423 && return "Locked"
    status == 424 && return "Failed Dependency"
    status == 425 && return "Too Early"
    status == 426 && return "Upgrade Required"
    status == 428 && return "Precondition Required"
    status == 429 && return "Too Many Requests"
    status == 431 && return "Request Header Fields Too Large"
    status == 451 && return "Unavailable For Legal Reasons"
    status == 500 && return "Internal Server Error"
    status == 501 && return "Not Implemented"
    status == 502 && return "Bad Gateway"
    status == 503 && return "Service Unavailable"
    status == 504 && return "Gateway Timeout"
    status == 505 && return "HTTP Version Not Supported"
    status == 506 && return "Variant Also Negotiates"
    status == 507 && return "Insufficient Storage"
    status == 508 && return "Loop Detected"
    status == 510 && return "Not Extended"
    status == 511 && return "Network Authentication Required"
    return ""
end

@inline function _response_reason_phrase(response::Response)::String
    # The status line carries a three-digit status code (RFC 9112 §4).
    100 <= response.status <= 999 || throw(ProtocolError("invalid HTTP response status code: $(response.status)"))
    reason = isempty(response.reason) ? _status_text(response.status) : response.reason
    _string_contains_ctl_byte(reason) && throw(ProtocolError("invalid HTTP response reason phrase: $(repr(reason))"))
    return reason
end

# HTTP.jl speaks HTTP/1.0 and HTTP/1.1, so a status line names one of those even
# when the response copied another version from the request, such as
# `HTTP/1.2` (RFC 9110 §2.5).
@inline function _status_line_version(response::Response)::String
    return response.proto_major == UInt8(1) && response.proto_minor == UInt8(0) ? "HTTP/1.0" : "HTTP/1.1"
end

@inline _write_status_line!(io::IO, response::Response)::Nothing = _print_status_line!(io, response)

@inline _append_status_line!(buf::IOBuffer, response::Response)::Nothing = _print_status_line!(buf, response)

function _append_headers!(io::IO, hdrs::Headers)
    for (key, value) in hdrs
        print(io, key, ": ", value, "\r\n")
    end
    return nothing
end

function _write_headers!(io::IO, hdrs::Headers)
    _normalize_outgoing_headers!(hdrs)
    _append_headers!(io, hdrs)
    return nothing
end

function _validate_declared_trailer_headers!(hdrs::Headers)::Nothing
    for value in headers(hdrs, "Trailer")
        for item in split(value, ',')
            trailer_name = _trim_http_ows(item)
            isempty(trailer_name) && throw(ProtocolError("invalid HTTP Trailer header value"))
            _valid_trailer_header_name(trailer_name) || throw(ProtocolError("invalid HTTP trailer field name: $(repr(trailer_name))"))
        end
    end
    return nothing
end

function _normalize_outgoing_headers!(headers::Headers)::Nothing
    entries = headers.entries
    @inbounds for i in eachindex(entries)
        key, value = entries[i]
        _valid_header_field_name(key) || throw(ProtocolError("invalid HTTP header field name: $(repr(key))"))
        normalized = _normalize_header_field_value(value)
        normalized === nothing && throw(ProtocolError("invalid HTTP header field value for $(repr(key))"))
        normalized == value || (entries[i] = key => normalized)
    end
    _validate_declared_trailer_headers!(headers)
    return nothing
end

function _normalize_outgoing_trailers!(trailers::Headers)::Nothing
    entries = trailers.entries
    @inbounds for i in eachindex(entries)
        key, value = entries[i]
        _valid_trailer_header_name(key) || throw(ProtocolError("invalid HTTP trailer field name: $(repr(key))"))
        normalized = _normalize_header_field_value(value)
        normalized === nothing && throw(ProtocolError("invalid HTTP trailer field value for $(repr(key))"))
        normalized == value || (entries[i] = key => normalized)
    end
    return nothing
end

function _prepare_trailer_header!(headers::Headers, trailer_values::Headers)::Headers
    isempty(trailer_values) && return Headers()
    prepared_trailers = copy(trailer_values)
    _normalize_outgoing_trailers!(prepared_trailers)
    hasheader(headers, "Trailer") && return prepared_trailers
    names = header_keys(prepared_trailers)
    isempty(names) && return prepared_trailers
    setheader(headers, "Trailer", join(names, ", "))
    return prepared_trailers
end

function _write_exact_body!(io::IO, body::AbstractBody, expected_len::Int64)
    expected_len < 0 && throw(ArgumentError("expected_len must be >= 0"))
    expected_len == 0 && return nothing
    buf = Vector{UInt8}(undef, Int(min(Int64(16 * 1024), expected_len)))
    remaining = expected_len
    while remaining > 0
        remaining < length(buf) && resize!(buf, Int(remaining))
        n = body_read!(body, buf)
        n > 0 || throw(ProtocolError("body ended before expected Content-Length bytes were written"))
        write(io, n == length(buf) ? buf : @view(buf[1:n]))
        remaining -= n
    end
    return nothing
end

function _write_exact_body!(io::IO, body::AbstractString, expected_len::Int64)
    expected_len < 0 && throw(ArgumentError("expected_len must be >= 0"))
    actual_len = Int64(ncodeunits(body))
    actual_len == expected_len || throw(ProtocolError("body bytes did not match expected Content-Length"))
    actual_len == 0 && return nothing
    n = write(io, body)
    n == expected_len || throw(ProtocolError("transport short write"))
    return nothing
end

function _write_exact_body!(io::IO, body::AbstractVector{UInt8}, expected_len::Int64)
    expected_len < 0 && throw(ArgumentError("expected_len must be >= 0"))
    actual_len = Int64(length(body))
    actual_len == expected_len || throw(ProtocolError("body bytes did not match expected Content-Length"))
    actual_len == 0 && return nothing
    n = write(io, body)
    n == expected_len || throw(ProtocolError("transport short write"))
    return nothing
end

function _write_exact_body!(::IO, body, expected_len::Int64)
    expected_len < 0 && throw(ArgumentError("expected_len must be >= 0"))
    expected_len == 0 && return nothing
    throw(ProtocolError("unsupported HTTP/1 response body type $(typeof(body))"))
end

function _write_exact_bytes_body!(stream, body::BytesBody, expected_len::Int64)
    expected_len < 0 && throw(ArgumentError("expected_len must be >= 0"))
    expected_len == 0 && return nothing
    # `body` is usually abstract here and `stream` is deliberately untyped;
    # the Int asserts keep the arithmetic/comparisons concretely inferred so
    # this method carries no invalidation-prone `>=(::Any, ::Int)` edges
    len = length(body.data)::Int
    available = (len - body.next_index) + 1
    available >= expected_len || throw(ProtocolError("body ended before expected Content-Length bytes were written"))
    stop_index = body.next_index + Int(expected_len) - 1
    chunk = if body.next_index == 1 && stop_index == len
        body.data
    else
        view(body.data, body.next_index:stop_index)
    end
    n = Int(write(stream, chunk))
    n == expected_len || throw(ProtocolError("transport short write"))
    body.next_index = stop_index + 1
    return nothing
end

function _write_chunked_body!(io::IO, body::AbstractBody, trailer_values::Headers)
    buf = Vector{UInt8}(undef, 16 * 1024)
    while true
        n = body_read!(body, buf)
        n == 0 && break
        print(io, string(n, base=16), "\r\n")
        write(io, @view(buf[1:n]))
        write(io, "\r\n")
    end
    write(io, "0\r\n")
    _write_headers!(io, trailer_values)
    write(io, "\r\n")
    return nothing
end

function _write_chunked_body!(io::IO, body::AbstractString, trailer_values::Headers)
    if !isempty(body)
        n = ncodeunits(body)
        print(io, string(n, base=16), "\r\n")
        write(io, body)
        write(io, "\r\n")
    end
    write(io, "0\r\n")
    _write_headers!(io, trailer_values)
    write(io, "\r\n")
    return nothing
end

function _write_chunked_body!(io::IO, body::AbstractVector{UInt8}, trailer_values::Headers)
    if !isempty(body)
        print(io, string(length(body), base=16), "\r\n")
        write(io, body)
        write(io, "\r\n")
    end
    write(io, "0\r\n")
    _write_headers!(io, trailer_values)
    write(io, "\r\n")
    return nothing
end

function _write_chunked_body!(::IO, body, ::Headers)
    throw(ProtocolError("unsupported HTTP/1 response body type $(typeof(body))"))
end

function _write_eof_body!(io::IO, body::AbstractBody)::Nothing
    buf = Vector{UInt8}(undef, 16 * 1024)
    while true
        n = body_read!(body, buf)
        n == 0 && return nothing
        write(io, n == length(buf) ? buf : @view(buf[1:n]))
    end
end

_write_eof_body!(io::IO, body::Union{AbstractString,AbstractVector{UInt8}})::Nothing = (write(io, body); nothing)
_write_eof_body!(::IO, body)::Nothing = throw(ProtocolError("unsupported HTTP/1 response body type $(typeof(body))"))

function _request_has_body(request::Request)::Bool
    request.body isa EmptyBody && return false
    request.content_length == 0 && return false
    return true
end

# RFC 9110 §7.2: "A user agent that sends Host SHOULD send it as the first
# field in the header section of a request." curl, Go's net/http and Python's
# http.client all do, and some CDN/WAF front ends reject an otherwise identical
# request whose Host arrives after other fields (#1361).
#
# The value is the caller's `Host` header when one is stored with a non-empty
# value, otherwise `request.host` (the URL authority as written); an
# empty-valued caller `Host` is kept as-is when there is no `request.host`
# (RFC 9112 §3.2 requires an empty Host for authority-less targets). At most
# one `Host` line is written: a caller-supplied `Host` is moved to the front
# rather than duplicated, and any further stored `Host` entries are dropped.
function _hoist_host_header!(headers::Headers, request_host::Union{Nothing,String})::Nothing
    host_value = header(headers, "Host")::String
    if isempty(host_value)
        if request_host !== nothing
            host_value = request_host::String
        elseif !haskey(headers, "Host")
            return nothing
        end
    end
    removeheader(headers, "Host")
    pushfirst!(headers.entries, "Host" => host_value)
    return nothing
end

function _prepare_request_headers_for_write(
    request::Request,
    proxy_authorization::Union{Nothing,AbstractString}=nothing,
)::Tuple{Headers,Bool}
    headers = copy(request.headers)
    if proxy_authorization !== nothing && !hasheader(headers, "Proxy-Authorization")
        setheader(headers, "Proxy-Authorization", String(proxy_authorization))
    end
    _hoist_host_header!(headers, request.host)
    request_close = request.close || _should_close_connection(headers, request.proto_major, request.proto_minor)
    request_close && setheader(headers, "Connection", "close")
    use_chunked = _parse_transfer_encoding!(headers, request.proto_major, request.proto_minor)
    if !use_chunked
        if request.content_length >= 0
            setheader(headers, "Content-Length", string(request.content_length))
        elseif _request_has_body(request)
            use_chunked = true
            setheader(headers, "Transfer-Encoding", "chunked")
            removeheader(headers, "Content-Length")
        else
            setheader(headers, "Content-Length", "0")
        end
    else
        removeheader(headers, "Content-Length")
    end
    return headers, use_chunked
end

function _append_start_line!(buf::IOBuffer, request::Request, wire_target::Union{Nothing,AbstractString}=nothing)
    target = wire_target === nothing ? request.target : String(wire_target)
    # Reject CR/LF/CTL in the method or target before they reach the socket.
    _validate_request_start_line!(request.method, target)
    _print_request_line!(buf, request.method, target, request.proto_major, request.proto_minor)
    return nothing
end

function _write_request_head!(
    io::IO,
    request::Request,
    wire_target::Union{Nothing,AbstractString}=nothing,
    proxy_authorization::Union{Nothing,AbstractString}=nothing,
)::Tuple{Bool,Headers}
    headers, use_chunked = _prepare_request_headers_for_write(request, proxy_authorization)
    trailer_values = use_chunked ? _prepare_trailer_header!(headers, request.trailers) : Headers()
    _normalize_outgoing_headers!(headers)
    head_buf = IOBuffer()
    _append_start_line!(head_buf, request, wire_target)
    _append_headers!(head_buf, headers)
    print(head_buf, "\r\n")
    write(io, take!(head_buf))
    return use_chunked, trailer_values
end

function _response_has_body(response::Response)::Bool
    _body_allowed_for_status(response.status) || return false
    response.body === nothing && return false
    response.body isa EmptyBody && return false
    if response.body isa AbstractString
        isempty(response.body::AbstractString) && return false
    elseif response.body isa AbstractVector{UInt8}
        isempty(response.body::AbstractVector{UInt8}) && return false
    end
    response.content_length == 0 && return false
    return true
end

"""
    write_request!(io, request)

Write `request` to `io` in HTTP/1.1 format, with its body.

The `Host` header comes first (RFC 9110 §7.2), taken from the request's `Host`
header or else from `request.host`. A body of known length is sent with
`Content-Length`, and any other body with chunked encoding, the only framing
that carries trailers.
"""
function write_request!(
    io::IO,
    request::Request{B};
    wire_target::Union{Nothing,AbstractString}=nothing,
    proxy_authorization::Union{Nothing,AbstractString}=nothing,
) where {B<:AbstractBody}
    use_chunked, trailer_values = _write_request_head!(io, request, wire_target, proxy_authorization)
    if use_chunked
        _write_chunked_body!(io, request.body, trailer_values)
        return nothing
    end
    request.content_length < 0 && return nothing
    body = request.body
    if body isa BytesBody
        _write_exact_bytes_body!(io, body::BytesBody, request.content_length)
    else
        _write_exact_body!(io, body, request.content_length)
    end
    return nothing
end

@inline _is_head_request(request::Union{Nothing,Request})::Bool = request !== nothing && request.method == "HEAD"

"""
    write_response!(io, response, request=response.request)

Write `response` to `io` in HTTP/1.1 format, with its body. No body is written
for `1xx`, `204`, and `304` responses, or when `request` is a `HEAD` request.
"""
write_response!(io::IO, response::Response) = _write_response!(io, response, _is_head_request(response.request))
write_response!(io::IO, response::Response, request::Union{Nothing,Request}) =
    _write_response!(io, response, _is_head_request(request))

# Takes a `Bool`, not the request: `Request` is abstract, and passing an
# abstractly typed request into a non-inlined call dispatches at runtime,
# which `juliac --trim` rejects.
function _write_response!(io::IO, response::Response, response_to_head::Bool)
    head, use_chunked, trailer_values, allows_body = _response_head(response, response_to_head)
    _write_response_parts!(io, head, response, use_chunked, trailer_values, allows_body)
    return nothing
end

# Bound the extra copy when combining an HTTP/1 head with a buffered body.
# Streaming handlers flush once buffered writes pass `_FIXED_BODY_COALESCE_BYTES`;
# pre-buffered `Response` values already hold the full body in memory, so they
# coalesce up to `_BUFFERED_BODY_COALESCE_BYTES` into one socket write.
const _FIXED_BODY_COALESCE_BYTES = 4096
const _BUFFERED_BODY_COALESCE_BYTES = 16384
const _RESPONSE_WRITE_BUFFER_BYTES = 2 * _BUFFERED_BODY_COALESCE_BYTES

@inline function _put_string!(buf::Vector{UInt8}, pos::Int, s::String)
    n = ncodeunits(s)
    (pos >= 1 && pos + n - 1 <= length(buf)) || throw(BoundsError(buf, pos:pos+n-1))
    GC.@preserve s buf unsafe_copyto!(pointer(buf, pos), pointer(s), n)
    return pos + n
end

@inline function _put_decimal!(buf::Vector{UInt8}, pos::Int, value::Int64, n::Int)
    for i in n:-1:1
        value, digit = divrem(value, 10)
        buf[pos + i - 1] = UInt8('0') + UInt8(digit)
    end
    return pos + n
end

# Whether a response header needs the general writer: framing and connection
# headers, and those that must be rewritten or rejected.
@inline function _needs_general_writer(key::String, value::String)::Bool
    n = ncodeunits(key)
    (n == 10 && _ascii_equal_fold(key, "Connection")) && return true
    (n == 14 && _ascii_equal_fold(key, "Content-Length")) && return true
    (n == 17 && _ascii_equal_fold(key, "Transfer-Encoding")) && return true
    (n == 7 && _ascii_equal_fold(key, "Trailer")) && return true
    return !_valid_header_field_name(key) || !_is_normal_header_field_value(value)
end

# Returns `(head_bytes, reason, length_digits)` for a fixed-head response, or
# `(-1, "", 0)` when any header needs the general writer.
function _fixed_head_layout(response::Response)::Tuple{Int,String,Int}
    header_bytes = 0
    for (key, value) in response.headers.entries
        _needs_general_writer(key, value) && return -1, "", 0
        header_bytes += ncodeunits(key) + ncodeunits(value) + 4
    end
    _check_response_body_unsent(response, nothing)
    reason = _response_reason_phrase(response)
    digits = ndigits(response.content_length)
    # The status is exactly three digits after _response_reason_phrase.
    n = sizeof("HTTP/1.1 000 \r\nContent-Length: \r\n\r\n") + ncodeunits(reason) + header_bytes + digits
    return n, reason, digits
end

function _fill_fixed_head!(out::Vector{UInt8}, pos::Int, response::Response, reason::String, digits::Int)::Nothing
    if response.status == 200 && isempty(response.reason)
        pos = _put_string!(out, pos, "HTTP/1.1 200 OK\r\n")
    else
        pos = _put_string!(out, pos, "HTTP/1.1 ")
        pos = _put_decimal!(out, pos, Int64(response.status), 3)
        pos = _put_string!(out, pos, " ")
        pos = _put_string!(out, pos, reason)
        pos = _put_string!(out, pos, "\r\n")
    end
    for (key, value) in response.headers.entries
        pos = _put_string!(out, pos, key)
        pos = _put_string!(out, pos, ": ")
        pos = _put_string!(out, pos, value)
        pos = _put_string!(out, pos, "\r\n")
    end
    pos = _put_string!(out, pos, "Content-Length: ")
    pos = _put_decimal!(out, pos, response.content_length, digits)
    pos = _put_string!(out, pos, "\r\n\r\n")
    return nothing
end

# Appends a response head to `out` and returns true, or returns false and leaves
# `out` alone when the general writer is needed. A body of known size needs only
# a generated Content-Length.
function _append_fixed_head!(out::Vector{UInt8}, response::Response)::Bool
    n, reason, digits = _fixed_head_layout(response)
    n < 0 && return false
    pos = length(out) + 1
    resize!(out, length(out) + n)
    _fill_fixed_head!(out, pos, response, reason, digits)
    return true
end

@inline function _has_fixed_head(response::Response)::Bool
    return !response.close && response.content_length >= 0 &&
        response.proto_major == 1 && response.proto_minor == 1 && _body_allowed_for_status(response.status) &&
        isempty(response.trailers) && response.body isa Union{String,Vector{UInt8},EmptyBody}
end

@inline function _append_bytes!(out::Vector{UInt8}, bytes::Union{String,Vector{UInt8}})::Nothing
    n = sizeof(bytes)
    at = length(out)
    resize!(out, at + n)
    GC.@preserve out bytes unsafe_copyto!(pointer(out, at + 1), pointer(bytes), n)
    return nothing
end

# Append one complete response, leaving the buffer untouched if the general writer is needed.
function _append_small_reply!(out::Vector{UInt8}, response::Response)::Bool
    _has_fixed_head(response) && response.content_length <= _BUFFERED_BODY_COALESCE_BYTES || return false
    _append_fixed_head!(out, response) || return false
    body = response.body
    body isa Union{String,Vector{UInt8}} && _append_bytes!(out, body)
    return true
end

function _write_response_parts!(io::IO, head::Vector{UInt8}, response::Response, use_chunked::Bool, trailer_values::Headers, allows_body::Bool, buffer::Vector{UInt8}=head)::Nothing
    body = response.body
    if allows_body && !use_chunked && 0 < response.content_length <= _BUFFERED_BODY_COALESCE_BYTES &&
       body isa Union{AbstractString,AbstractVector{UInt8}}
        # Large response heads must not enlarge a connection's retained buffer.
        if buffer !== head && length(head) + response.content_length <= _RESPONSE_WRITE_BUFFER_BYTES
            empty!(buffer)
            append!(buffer, head)
            head = buffer
        end
        if body isa Union{String,Vector{UInt8}}
            _append_bytes!(head, body)
        else
            append!(head, body isa AbstractString ? codeunits(body) : body)
        end
        write(io, head) == length(head) || throw(ProtocolError("transport short write"))
        return nothing
    end
    write(io, head)
    allows_body && _write_response_body!(io, response, use_chunked, trailer_values)
    return nothing
end

# The response head as bytes, whether the body is chunked, the trailers to send
# after it, and whether a body follows the head. Throws, before anything is
# written, for a response that cannot be sent. For an HTTP/1.0 peer
# (`peer_http10`), a body that would be chunked is instead ended by closing the
# connection (RFC 9112 §6.1).
function _response_head(
    response::Response,
    response_to_head::Bool,
    peer_http10::Bool=false,
    buffer::Union{Nothing,Vector{UInt8}}=nothing,
)::Tuple{Vector{UInt8},Bool,Headers,Bool}
    if !response_to_head && !peer_http10 && _has_fixed_head(response)
        n, reason, digits = _fixed_head_layout(response)
        if n >= 0
            coalesced_body = response.content_length <= _BUFFERED_BODY_COALESCE_BYTES ? Int(response.content_length) : 0
            head = if buffer !== nothing && n + coalesced_body <= _RESPONSE_WRITE_BUFFER_BYTES
                resize!(buffer, n)
            else
                Vector{UInt8}(undef, n)
            end
            _fill_fixed_head!(head, 1, response, reason, digits)
            # Only chunked writes consume trailers. No copy is needed here.
            return head, false, response.trailers, true
        end
    end
    headers = copy(response.headers)
    response_close = response.close || _should_close_connection(headers, response.proto_major, response.proto_minor)
    response_close && setheader(headers, "Connection", "close")
    status_allows_body = _body_allowed_for_status(response.status)
    allows_body = status_allows_body && !response_to_head
    use_chunked = allows_body && _parse_transfer_encoding!(headers, response.proto_major, response.proto_minor)
    if !status_allows_body
        # 1xx/204 must not advertise framing; a 304 keeps an explicitly
        # provided Content-Length.
        _content_length_allowed_for_status(response.status) || removeheader(headers, "Content-Length")
        removeheader(headers, "Transfer-Encoding")
    elseif response_to_head
        removeheader(headers, "Transfer-Encoding")
        _set_head_response_content_length!(headers, response)
    elseif !use_chunked
        if response.content_length >= 0
            setheader(headers, "Content-Length", string(response.content_length))
        elseif _response_has_body(response)
            use_chunked = true
            setheader(headers, "Transfer-Encoding", "chunked")
            removeheader(headers, "Content-Length")
        else
            setheader(headers, "Content-Length", "0")
        end
    else
        removeheader(headers, "Content-Length")
    end
    if use_chunked && peer_http10
        use_chunked = false
        removeheader(headers, "Transfer-Encoding")
        setheader(headers, "Connection", "close")
    end
    trailer_values = use_chunked ? _prepare_trailer_header!(headers, response.trailers) : Headers()
    _normalize_outgoing_headers!(headers)
    # `allows_body` already rules out HEAD.
    allows_body && _check_response_body_unsent(response, nothing)
    # Build the entire head (status line, header lines, blank CRLF) in one
    # buffer so that it reaches the transport in one write. The transport's
    # `write` does not buffer internally, so printing the head field by field
    # costs a write syscall per argument (~20 per typical response).
    head_buf = IOBuffer()
    _append_status_line!(head_buf, response)
    _append_headers!(head_buf, headers)
    print(head_buf, "\r\n")
    return take!(head_buf), use_chunked, trailer_values, allows_body
end

function _write_response_body!(io::IO, response::Response, use_chunked::Bool, trailer_values::Headers)::Nothing
    if use_chunked
        _write_chunked_body!(io, response.body, trailer_values)
        return nothing
    end
    if response.content_length < 0
        # Neither a length nor chunked: the body ends when the connection closes.
        _response_has_body(response) && _write_eof_body!(io, response.body)
        return nothing
    end
    body = response.body
    if body isa BytesBody
        _write_exact_bytes_body!(io, body::BytesBody, response.content_length)
    else
        _write_exact_body!(io, body, response.content_length)
    end
    return nothing
end

function _parse_request_line(line::AbstractString)::Tuple{String,String,UInt8,UInt8}
    first_space = findfirst(isequal(' '), line)
    first_space === nothing && throw(ParseError("malformed HTTP/1 request line: $(repr(line))"))
    second_space = findnext(isequal(' '), line, nextind(line, first_space))
    second_space === nothing && throw(ParseError("malformed HTTP/1 request line: $(repr(line))"))
    method = String(SubString(line, firstindex(line), prevind(line, first_space)))
    target = String(SubString(line, nextind(line, first_space), prevind(line, second_space)))
    version = String(SubString(line, nextind(line, second_space), lastindex(line)))
    isempty(method) && throw(ParseError("empty HTTP method in request line"))
    isempty(target) && throw(ParseError("empty HTTP target in request line"))
    _valid_header_field_name(method) || throw(ParseError("invalid HTTP method in request line: $(repr(method))"))
    _validate_request_target!(method, target)
    major, minor = _parse_http_version(version)
    return method, target, major, minor
end

# status-code = 3DIGIT (RFC 9110 §15, RFC 9112 §4). `parse(Int, ...)` would also
# take a sign, surrounding whitespace, and more digits, such as 40000, which
# `StatusError`'s `Int16` field cannot hold.
function _parse_status_code(token::AbstractString)::Union{Nothing,Int}
    bytes = codeunits(token)
    length(bytes) == 3 || return nothing
    status = 0
    for b in bytes
        0x30 <= b <= 0x39 || return nothing
        status = 10 * status + Int(b - 0x30)
    end
    return status
end

function _parse_status_line(line::AbstractString)::Tuple{UInt8,UInt8,Int,String}
    first_space = findfirst(isequal(' '), line)
    first_space === nothing && throw(ParseError("malformed HTTP/1 status line: $(repr(line))"))
    version = String(SubString(line, firstindex(line), prevind(line, first_space)))
    major, minor = _parse_http_version(version)
    rest_start = nextind(line, first_space)
    rest_start > lastindex(line) && throw(ParseError("malformed HTTP/1 status line: missing status code"))
    second_space = findnext(isequal(' '), line, rest_start)
    code_token = if second_space === nothing
        SubString(line, rest_start, lastindex(line))
    else
        SubString(line, rest_start, prevind(line, second_space))
    end
    status = _parse_status_code(code_token)
    status === nothing && throw(ParseError("invalid HTTP status code in status line: $(repr(line))"))
    if second_space === nothing || second_space == lastindex(line)
        reason = ""
    else
        reason = String(SubString(line, nextind(line, second_space), lastindex(line)))
    end
    return major, minor, status, reason
end

# --------------------------------------------- ordinary requests in one pass
#
# `_scan_head` reads a request head that is complete in the connection buffer and
# that needs no special treatment. For anything else, including every invalid
# head, it returns `nothing` and consumes nothing, and the line-by-line parser
# below decides. So it must accept only what that parser accepts, with the same
# result.

struct _ScannedHead
    method::String
    target::String
    headers::Headers
    host::String
    content_length::Int64
    close::Bool
    next::Int       # index of the first byte after the head
end

@inline _scanned_request(head::_ScannedHead, body::B) where {B<:AbstractBody} = _request_nocopy(
    head.method, head.target, head.headers, Headers(), body, head.host, head.content_length,
    UInt8(1), UInt8(1), head.close, RequestContext())

# Common field names in a table without collisions, found by length and first and
# last letter.
@inline _name_slot(n::Int, first::UInt8, last::UInt8, k::UInt32)::Int =
    Int((((n % UInt32) + (UInt32(first | 0x20) << 5) + (UInt32(last | 0x20) << 11)) * k) >> 25) + 1
const _COMMON_NAME_FACTOR = let names = collect(keys(_COMMON_CANONICAL_HEADER_KEYS))
    slot(name, k) = _name_slot(ncodeunits(name), codeunit(name, 1), codeunit(name, ncodeunits(name)), k)
    first(k for k in UInt32(0x01000193):UInt32(2):typemax(UInt32) if allunique(slot(name, k) for name in names))
end
const _COMMON_NAME_TABLE = let table = fill("", 128)
    for name in keys(_COMMON_CANONICAL_HEADER_KEYS)
        all(b -> 0x41 <= b <= 0x5a || 0x61 <= b <= 0x7a || b == 0x2d, codeunits(name)) ||
            error("_COMMON_NAME_TABLE entries must contain only ASCII letters and '-'")
        table[_name_slot(ncodeunits(name), codeunit(name, 1), codeunit(name, ncodeunits(name)), _COMMON_NAME_FACTOR)] = name
    end
    table
end

# The canonical name for the `n` token bytes at `p`, without a new string when
# it is a common one. Table names contain only ASCII letters and `-`, so among
# token bytes setting bit 0x20 matches only case.
@inline function _scanned_name(p::Ptr{UInt8}, n::Int)::String
    name = @inbounds _COMMON_NAME_TABLE[_name_slot(n, unsafe_load(p), unsafe_load(p, n), _COMMON_NAME_FACTOR)]
    if ncodeunits(name) == n
        same = true
        for i in 1:n
            same &= (unsafe_load(p, i) | 0x20) == (codeunit(name, i) | 0x20)
        end
        same && return name
    end
    return canonical_header_key(unsafe_string(p, n))
end

const _EACH_BYTE = 0x0101010101010101

# The first index from `i` whose byte is below `low` or is 0x7f, or `stop + 1`.
@inline function _find_control(p::Ptr{UInt8}, i::Int, stop::Int, low::UInt8)::Int
    while i + 7 <= stop
        x = ltoh(unsafe_load(Ptr{UInt64}(p + i - 1)))
        y = x ⊻ (0x7f * _EACH_BYTE)
        found = (((x - low * _EACH_BYTE) & ~x) | ((y - _EACH_BYTE) & ~y)) & (0x80 * _EACH_BYTE)
        # Only the lowest flag is exact, and it is the one that matters.
        found == 0 || return i + trailing_zeros(found) >> 3
        i += 8
    end
    while i <= stop
        b = unsafe_load(p, i)
        (b < low || b == 0x7f) && return i
        i += 1
    end
    return i
end

@inline function _scan_method(p::Ptr{UInt8}, i::Int)::Tuple{String,Int}
    w = ltoh(unsafe_load(Ptr{UInt32}(p + i - 1)))
    w == 0x20544547 && return "GET", 4                                      # "GET "
    w == 0x20545550 && return "PUT", 4                                      # "PUT "
    v = ltoh(unsafe_load(Ptr{UInt32}(p + i + 3)))
    w == 0x54534f50 && v & 0xff == 0x20 && return "POST", 5                 # "POST "
    w == 0x44414548 && v & 0xff == 0x20 && return "HEAD", 5                 # "HEAD "
    w == 0x43544150 && v & 0xffff == 0x2048 && return "PATCH", 6            # "PATCH "
    w == 0x454c4544 && v & 0xffffff == 0x204554 && return "DELETE", 7       # "DELETE "
    w == 0x4954504f && v == 0x20534e4f && return "OPTIONS", 8               # "OPTIONS "
    return "", 0
end

const _MAX_SCANNED_HEADERS = 64

function _scan_head(reader::_ConnReader, max_line_bytes::Int, max_header_bytes::Int)::Union{Nothing,_ScannedHead}
    return _scan_head(reader.buf, reader.next, reader.stop, max_line_bytes, max_header_bytes)
end

function _scan_head(buf::Vector{UInt8}, start::Int, stop::Int, max_line_bytes::Int, max_header_bytes::Int)::Union{Nothing,_ScannedHead}
    # The shortest request with a Host header, "GET / HTTP/1.1\r\nHost:\r\n\r\n".
    stop - start + 1 >= 25 || return nothing
    # Limits are per line and for all header lines. A head within both passes.
    limit = min(max_line_bytes, max_header_bytes)
    GC.@preserve buf begin
        p = pointer(buf)
        method, skip = _scan_method(p, start)
        skip == 0 && return nothing
        i = start + skip
        unsafe_load(p, i) == 0x2f || return nothing
        j = _find_control(p, i, stop, 0x21)
        # " HTTP/1.1\r\n" and at least the blank line.
        j + 12 <= stop && unsafe_load(p, j) == 0x20 || return nothing
        ltoh(unsafe_load(Ptr{UInt64}(p + j))) == 0x312e312f50545448 || return nothing
        ltoh(unsafe_load(Ptr{UInt16}(p + j + 8))) == 0x0a0d || return nothing
        target = unsafe_string(p + i - 1, j - i)
        i = j + 11
        entries = Vector{Pair{String,String}}(undef, 8)
        n = 0
        host = ""
        content_length = Int64(-1)
        has_host = has_connection = has_cookie = false
        last_name = ""
        while true
            i + 1 <= stop || return nothing
            if unsafe_load(p, i) == 0x0d
                unsafe_load(p, i + 1) == 0x0a || return nothing
                i += 2
                break
            end
            j = i
            while j <= stop && _is_token_byte(unsafe_load(p, j))
                j += 1
            end
            j > i && j <= stop && unsafe_load(p, j) == 0x3a || return nothing
            name = _scanned_name(p + i - 1, j - i)
            j += 1
            while j <= stop && (unsafe_load(p, j) == 0x20 || unsafe_load(p, j) == 0x09)
                j += 1
            end
            k = _find_control(p, j, stop, 0x20)
            while k <= stop && unsafe_load(p, k) == 0x09
                k = _find_control(p, k + 1, stop, 0x20)
            end
            k + 1 <= stop && unsafe_load(p, k) == 0x0d && unsafe_load(p, k + 1) == 0x0a || return nothing
            next = k + 2
            while k > j && (unsafe_load(p, k - 1) == 0x20 || unsafe_load(p, k - 1) == 0x09)
                k -= 1
            end
            # Neighbors with the same name are joined. Both names are canonical.
            name == last_name && return nothing
            last_name = name
            size = ncodeunits(name)
            if size == 4 && name == "Host"
                has_host && return nothing
                has_host = true
            elseif size == 14 && name == "Content-Length"
                content_length == -1 || return nothing
                1 <= k - j <= 18 || return nothing
                content_length = Int64(0)
                for q in j:(k - 1)
                    digit = unsafe_load(p, q) - 0x30
                    digit <= 0x09 || return nothing
                    content_length = 10 * content_length + Int64(digit)
                end
            elseif size == 17 && name == "Transfer-Encoding"
                return nothing
            elseif size == 10 && name == "Connection"
                has_connection = true
            elseif size == 6 && name == "Cookie"
                # Cookie lines are joined, neighbors or not.
                has_cookie && return nothing
                has_cookie = true
            end
            value = unsafe_string(p + j - 1, k - j)
            if size == 4 && name == "Host"
                _valid_host_header(value) || return nothing
                host = value
            end
            n += 1
            if n > length(entries)
                n > _MAX_SCANNED_HEADERS && return nothing
                resize!(entries, 2 * length(entries))
            end
            @inbounds entries[n] = name => value
            i = next
        end
        i - start <= limit || return nothing
        has_host || return nothing
        resize!(entries, n)
        headers = _adopt_headers(entries)
        close = has_connection && _should_close_connection(headers, UInt8(1), UInt8(1))
        return _ScannedHead(method, target, headers, host, max(content_length, Int64(0)), close, i)
    end
end

# Only consume a single complete request. A split message, a pipeline or a
# protocol switch needs the connection reader with the entire prefix intact.
function _scan_request(buf::Vector{UInt8}, stop::Int, max_header_bytes::Int, max_body_bytes::Int64)
    head = _scan_head(buf, 1, stop, _HTTP1_DEFAULT_MAX_LINE_BYTES, max_header_bytes)
    head === nothing && return nothing
    size = head.content_length
    size == stop - head.next + 1 || return nothing
    max_body_bytes > 0 && size > max_body_bytes && return nothing
    (hasheader(head.headers, "Expect") || hasheader(head.headers, "Upgrade") ||
        headercontains(head.headers, "Connection", "upgrade")) && return nothing
    size == 0 && return _scanned_request(head, EmptyBody())
    return _scanned_request(head, BytesBody(buf[head.next:stop]))
end

"""
    read_request(io; max_line_bytes=64*1024, max_header_bytes=1024*1024) -> Request

Read one HTTP/1 request head from `io` and return it as a `Request` whose body
reads the rest of the request from `io`. `max_line_bytes` limits each line and
`max_header_bytes` the whole head. Throws [`ParseError`](@ref) or
[`ProtocolError`](@ref) for an invalid request.
"""
function read_request(io::IO; max_line_bytes::Integer=_HTTP1_DEFAULT_MAX_LINE_BYTES, max_header_bytes::Integer=_HTTP1_DEFAULT_MAX_HEADER_BYTES)
    if io isa _ConnReader
        head = _scan_head(io, Int(max_line_bytes), Int(max_header_bytes))
        if head !== nothing
            io.next = head.next
            return head.content_length == 0 ? _scanned_request(head, EmptyBody()) :
                _scanned_request(head, FixedLengthBody(io, head.content_length))
        end
    end
    line = _readline_crlf(io, max_line_bytes)
    method, target, proto_major, proto_minor = _parse_request_line(line)
    headers = _read_headers(io, max_line_bytes, max_header_bytes)
    chunked = _parse_transfer_encoding!(headers, proto_major, proto_minor)
    # RFC 9112 §6.1: Transfer-Encoding plus Content-Length is ambiguous framing
    # that a front-end proxy may read differently (request smuggling), so the
    # request is rejected (400, connection closed).
    if chunked && hasheader(headers, "Content-Length")
        throw(ProtocolError("request must not include both Transfer-Encoding and Content-Length"))
    end
    content_length = _parse_content_length(headers)
    chunked && removeheader(headers, "Content-Length")
    content_length = chunked ? Int64(-1) : content_length
    host = _validate_request_host!(headers, method, proto_major, proto_minor)
    close = _should_close_connection(headers, proto_major, proto_minor)
    if chunked
        body = ChunkedBody(io; max_line_bytes=Int(max_line_bytes), max_header_bytes=Int(max_header_bytes))
        return _request_nocopy(
            method,
            target,
            headers,
            body.trailers,
            body,
            host,
            Int64(-1),
            proto_major,
            proto_minor,
            close,
            RequestContext(),
        )
    end
    if content_length > 0
        body = FixedLengthBody(io, content_length)
        return _request_nocopy(
            method,
            target,
            headers,
            Headers(),
            body,
            host,
            content_length,
            proto_major,
            proto_minor,
            close,
            RequestContext(),
        )
    end
    return _request_nocopy(
        method,
        target,
        headers,
        Headers(),
        EmptyBody(),
        host,
        Int64(0),
        proto_major,
        proto_minor,
        close,
        RequestContext(),
    )
end

@inline function _incoming_response_from_parts(
    status::Int,
    reason::String,
    headers::Headers,
    trailers::Headers,
    body::B,
    content_length::Int64,
    proto_major::UInt8,
    proto_minor::UInt8,
    close::Bool,
    request::Union{Nothing,Request},
)::_IncomingResponse{B} where {B<:AbstractBody}
    return _IncomingResponse(
        _IncomingResponseHead(
            status,
            reason,
            headers,
            trailers,
            content_length,
            proto_major,
            proto_minor,
            close,
            request,
            nothing,
            nothing,
            0,
        ),
        body,
    )
end

@inline function _public_response_from_parts(
    status::Int,
    reason::String,
    headers::Headers,
    trailers::Headers,
    body::B,
    content_length::Int64,
    proto_major::UInt8,
    proto_minor::UInt8,
    close::Bool,
    request::Union{Nothing,Request},
)::Response{B} where {B<:AbstractBody}
    return _response_nocopy_exact(
        status,
        reason,
        headers,
        trailers,
        body,
        content_length,
        proto_major,
        proto_minor,
        close,
        request,
        nothing,
        nothing,
        0,
    )
end

function _read_response_common(
    build::F,
    io::IO,
    request::Union{Nothing,Request}=nothing,
    max_line_bytes::Integer=_HTTP1_DEFAULT_MAX_LINE_BYTES,
    max_header_bytes::Integer=_HTTP1_DEFAULT_MAX_HEADER_BYTES,
) where {F}
    line = _readline_crlf(io, max_line_bytes)
    proto_major, proto_minor, status, reason = _parse_status_line(line)
    headers = _read_headers(io, max_line_bytes, max_header_bytes)
    chunked = _parse_transfer_encoding!(headers, proto_major, proto_minor)
    content_length = _parse_content_length(headers)
    chunked && removeheader(headers, "Content-Length")
    content_length = chunked ? Int64(-1) : content_length
    close = _should_close_connection(headers, proto_major, proto_minor)
    request_is_head = request !== nothing && request.method == "HEAD"
    request_is_connect_tunnel = request !== nothing && request.method == "CONNECT" && status >= 200 && status < 300
    if !_body_allowed_for_status(status) || request_is_head || request_is_connect_tunnel
        return build(
            status,
            reason,
            headers,
            Headers(),
            EmptyBody(),
            Int64(0),
            proto_major,
            proto_minor,
            close,
            request,
        )
    end
    if chunked
        body = ChunkedBody(io; max_line_bytes=Int(max_line_bytes), max_header_bytes=Int(max_header_bytes))
        return build(
            status,
            reason,
            headers,
            body.trailers,
            body,
            Int64(-1),
            proto_major,
            proto_minor,
            close,
            request,
        )
    end
    if content_length > 0
        body = FixedLengthBody(io, content_length)
        return build(
            status,
            reason,
            headers,
            Headers(),
            body,
            content_length,
            proto_major,
            proto_minor,
            close,
            request,
        )
    end
    if content_length == 0
        return build(
            status,
            reason,
            headers,
            Headers(),
            EmptyBody(),
            Int64(0),
            proto_major,
            proto_minor,
            close,
            request,
        )
    end
    body = EOFBody(io)
    return build(
        status,
        reason,
        headers,
        Headers(),
        body,
        Int64(-1),
        proto_major,
        proto_minor,
        close,
        request,
    )
end

"""
    _read_incoming_response(io, request=nothing, max_line_bytes=..., max_header_bytes=...)

Parse one HTTP/1 response from `io` into the internal incoming-response form.

`request` is optional but allows HEAD/no-body response handling parity.
Returns an `_IncomingResponse` whose `rawbody` is one of `EmptyBody`,
`FixedLengthBody`, `ChunkedBody`, or `EOFBody` depending on the status code and
framing headers. Exception behavior mirrors `read_request`.
"""
function _read_incoming_response(
    io::IO,
    request::Union{Nothing,Request}=nothing,
    max_line_bytes::Integer=_HTTP1_DEFAULT_MAX_LINE_BYTES,
    max_header_bytes::Integer=_HTTP1_DEFAULT_MAX_HEADER_BYTES,
)
    return _read_response_common(_incoming_response_from_parts, io, request, max_line_bytes, max_header_bytes)
end

"""
    _read_response(io, request=nothing, max_line_bytes=..., max_header_bytes=...)

Parse one HTTP/1 response from `io`.
`request` is optional but allows HEAD/no-body response handling parity.

Returns a `Response` whose body is one of `EmptyBody`, `FixedLengthBody`,
`ChunkedBody`, or `EOFBody` depending on the status code and framing headers.
Exception behavior mirrors `read_request`.
"""
function _read_response(
    io::IO,
    request::Union{Nothing,Request}=nothing,
    max_line_bytes::Integer=_HTTP1_DEFAULT_MAX_LINE_BYTES,
    max_header_bytes::Integer=_HTTP1_DEFAULT_MAX_HEADER_BYTES,
)
    return _read_response_common(_public_response_from_parts, io, request, max_line_bytes, max_header_bytes)
end
