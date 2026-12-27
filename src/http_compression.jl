# Gzip compression of responses (RFC 9110 §8.4 and §12.5.3): which responses to
# compress, which requests accept it, and the compressed bodies. The public part
# is `Handlers.compression_middleware`.

# zlib writes the gzip format when 16 is added to the size of its window.
const _GZIP_WINDOW_BITS = 15 + 16

# Leave room for zlib's output bound in both a Cuint and a Julia array.
const _GZIP_MAX_BUFFERED_BYTES = min(Int64(1) << 31, typemax(Int) ÷ 2)

# Types that shrink, besides `text/*`, `*+json`, `*+xml` and `*+text`.
const _COMPRESSIBLE_MEDIA_TYPES = (
    "application/javascript",
    "application/json",
    "application/ndjson",
    "application/toml",
    "application/wasm",
    "application/x-javascript",
    "application/x-ndjson",
    "application/xml",
    "application/yaml",
    "font/otf",
    "font/ttf",
    "image/bmp",
    "image/x-icon",
)

function _compressible_media_type(content_type::AbstractString)::Bool
    media = _ascii_lowercase_string(_strip_ows(first(eachsplit(content_type, ';'; limit=2))))
    # An event stream is read as it arrives, and its events are small.
    startswith(media, "text/") && return media != "text/event-stream"
    (endswith(media, "+json") || endswith(media, "+xml") || endswith(media, "+text")) && return true
    return media in _COMPRESSIBLE_MEDIA_TYPES
end

# RFC 9110 §12.4.2 gives weights in thousandths. A malformed weight refuses
# the coding, including when a wildcard would otherwise accept it.
function _encoding_weight(parameter::AbstractString)::Int
    eq = findfirst('=', parameter)
    eq === nothing && return 0
    _ascii_equal_fold(_strip_ows(SubString(parameter, 1, prevind(parameter, eq))), "q") || return 0
    bytes = codeunits(_strip_ows(SubString(parameter, nextind(parameter, eq))))
    1 <= length(bytes) <= 5 || return 0
    bytes[1] in (0x30, 0x31) || return 0
    length(bytes) == 1 || bytes[2] == 0x2e || return 0
    weight = bytes[1] == 0x31 ? 1000 : 0
    for i in 3:length(bytes)
        0x30 <= bytes[i] <= 0x39 || return 0
        weight += (Int(bytes[i]) - 0x30) * (100, 10, 1)[i - 2]
    end
    return weight <= 1000 ? weight : 0
end

# Whether a client can read gzip and does not prefer the plain form. An entry for
# gzip wins over `*`. A request without Accept-Encoding gets the plain form,
# because clients that leave it out often cannot decompress.
function _accepts_gzip(headers::Headers)::Bool
    gzip = identity = other = -1
    for (name, value) in headers
        _ascii_equal_fold(name, "Accept-Encoding") || continue
        for entry in eachsplit(value, ',')
            delim = findfirst(';', entry)
            coding = _strip_ows(delim === nothing ? entry : SubString(entry, 1, prevind(entry, delim)))
            weight = delim === nothing ? 1000 : _encoding_weight(SubString(entry, delim + 1))
            if _ascii_equal_fold(coding, "gzip") || _ascii_equal_fold(coding, "x-gzip")
                gzip = max(gzip, weight)
            elseif _ascii_equal_fold(coding, "identity")
                identity = max(identity, weight)
            elseif coding == "*"
                other = max(other, weight)
            end
        end
    end
    gzip < 0 && (gzip = other)
    return gzip > 0 && gzip >= identity
end

# Keep the original bytes when the handler has supplied an integrity check.
function _has_integrity_fields(fields::Headers)::Bool
    return haskey(fields, "Content-Digest") || haskey(fields, "Repr-Digest") ||
           haskey(fields, "Digest") || haskey(fields, "Content-MD5") ||
           haskey(fields, "Signature") || haskey(fields, "Signature-Input")
end

# A cache needs the same Vary on a partial response or a revalidation as on
# the full response, even when the handler omitted its type or size.
function _varies_by_encoding(request::Request, response::Response, min_length::Int64, metadata_only::Bool)::Bool
    status = response.status
    status == 205 && return false
    request.method == "CONNECT" && 200 <= status < 300 && return false
    status == 304 || _body_allowed_for_status(status) || return false
    headers = response.headers
    if !metadata_only && status != 206
        _response_has_body(response) || return false
        0 < response.content_length < min_length && return false
        _compat_body_length(response.body) > _GZIP_MAX_BUFFERED_BYTES && return false
        haskey(headers, "Content-Range") && return false
    end
    media = header(headers, "Content-Type", "")
    ((metadata_only || status == 206) && isempty(media)) || _compressible_media_type(media) || return false
    haskey(headers, "Content-Encoding") && return false
    headercontains(headers, "Cache-Control", "no-transform") && return false
    _has_integrity_fields(headers) && return false
    return !_has_integrity_fields(response.trailers) && !haskey(response.trailers, "ETag")
end

# `bytes` as one gzip stream. zlib's bound on the compressed size makes one call
# enough.
function _gzip(bytes::Union{String,Vector{UInt8}}, level::Int)::Vector{UInt8}
    z = _ZStream()
    _deflate_init!(z, level, _GZIP_WINDOW_BITS) == _Z_OK || error("gzip: deflateInit2 failed")
    try
        out = Vector{UInt8}(undef, Int(_deflate_bound(z, sizeof(bytes))))
        GC.@preserve bytes out begin
            z.next_in = pointer(bytes)
            z.avail_in = Cuint(sizeof(bytes))
            z.next_out = pointer(out)
            z.avail_out = Cuint(length(out))
            _deflate!(z, _Z_FINISH) == _Z_STREAM_END || error("gzip: deflate failed")
        end
        return resize!(out, length(out) - Int(z.avail_out))
    finally
        _deflate_end!(z)
    end
end

const _GZIP_CHUNK_BYTES = 64 * 1024

# A streamed body, compressed while it is read. Every chunk that the source gives
# is flushed, so a client can read what a slow source has produced so far.
#
# Only the reader uses zlib. Another task can close the source to interrupt a
# read, so a finalizer on the zlib stream frees it if the reader stops early.
mutable struct _GzipBody{B<:AbstractBody} <: AbstractBody
    source::B
    # How much of a declared length the source still has to give, or -1.
    remaining::Int64
    level::Int
    z::_ZStream
    input::Vector{UInt8}
    output::Vector{UInt8}
    # The compressed bytes that were not read yet: output[next:last].
    next::Int
    last::Int
    ended::Bool
    @atomic closed::Bool
end

function _GzipBody(source::B, declared_length::Int64, level::Int) where {B<:AbstractBody}
    return _GzipBody{B}(source, declared_length, level, _ZStream(), UInt8[], UInt8[], 1, 0, false, false)
end

body_closed(body::_GzipBody)::Bool = @atomic :acquire body.closed

function body_close!(body::_GzipBody)::Nothing
    (@atomicswap :acquire_release body.closed = true) && return nothing
    body_close!(body.source)
    return nothing
end

# Compress the next chunk of the source into `output`.
function _compress_chunk!(body::_GzipBody)::Nothing
    z = body.z
    if z.state == C_NULL
        _deflate_init!(z, body.level, _GZIP_WINDOW_BITS) == _Z_OK || error("gzip: deflateInit2 failed")
        finalizer(_deflate_end!, z)
        resize!(body.input, _GZIP_CHUNK_BYTES)
        resize!(body.output, _GZIP_CHUNK_BYTES)
    end
    input = body.input
    output = body.output
    # A full output buffer requires another call with the same input and flush.
    if body.last < length(output) && body.remaining != 0
        # Never consume bytes past the declared end, even on the last read.
        0 < body.remaining < length(input) && resize!(input, Int(body.remaining))
        n = body_read!(body.source, input)
        body_closed(body) && return nothing
        0 <= n <= length(input) || throw(ProtocolError("invalid response body byte count"))
        if n == 0
            body.remaining > 0 && throw(ProtocolError("body ended before expected Content-Length bytes were read"))
            body.remaining = 0
        elseif body.remaining > 0
            body.remaining -= n
        end
        z.next_in = pointer(input)
        z.avail_in = n % Cuint
    end
    code = GC.@preserve input output begin
        z.next_out = pointer(output)
        z.avail_out = length(output) % Cuint
        _deflate!(z, body.remaining == 0 ? _Z_FINISH : _Z_SYNC_FLUSH)
    end
    (code == _Z_OK || code == _Z_STREAM_END || (code == _Z_BUF_ERROR && body.remaining != 0)) ||
        error("gzip: deflate failed ($code)")
    body.next = 1
    body.last = length(output) - Int(z.avail_out)
    if code == _Z_STREAM_END
        body.ended = true
        _deflate_end!(z)
    end
    return nothing
end

function body_read!(body::_GzipBody, dst::Vector{UInt8})::Int
    (body_closed(body) || isempty(dst)) && return 0
    while body.next > body.last
        if body.ended
            body_close!(body)
            return 0
        end
        _compress_chunk!(body)
        body_closed(body) && return 0
    end
    n = min(length(dst), body.last - body.next + 1)
    copyto!(dst, 1, body.output, body.next, n)
    body.next += n
    return n
end

_gzip_body(body::Union{String,Vector{UInt8}}, ::Int64, level::Int) = _gzip(body, level)
_gzip_body(body::AbstractVector{UInt8}, ::Int64, level::Int) = _gzip(Vector{UInt8}(body), level)
function _gzip_body(body::BytesBody, declared_length::Int64, level::Int)
    n = declared_length < 0 ? length(body) : Int(min(length(body), declared_length))
    if body.next_index == 1 && n == length(body.data)
        return _gzip_body(body.data, declared_length, level)
    end
    bytes = Vector{UInt8}(undef, n)
    copyto!(bytes, 1, body.data, body.next_index, n)
    return _gzip(bytes, level)
end
_gzip_body(body::AbstractBody, declared_length::Int64, level::Int) = _GzipBody(body, declared_length, level)

function _add_vary!(headers::Headers, name::String)::Nothing
    (headercontains(headers, "Vary", name) || headercontains(headers, "Vary", "*")) && return nothing
    appendheader(headers, "Vary" => name)
    return nothing
end

# The body type of a response that had a body of type `B`, whether or not it was
# compressed. With one type for both, the middleware returns no more response
# types than its handler: `juliac --trim` can write only a few different ones.
_maybe_gzip_type(::Type{EmptyBody}) = EmptyBody
_maybe_gzip_type(::Type{B}) where {B<:AbstractBody} = Union{B,_GzipBody{B}}
_maybe_gzip_type(::Type{B}) where {B} = Union{B,Vector{UInt8}}
_maybe_gzip_type(::Type{B}) where {B<:BytesBody} = Union{B,Vector{UInt8}}

# A copy of `response` with other headers and another body. The handler may
# return the same `Response` for many requests, so it is never changed.
function _response_with_body(response::Response{B}, headers::Headers,
                             body=response.body, content_length::Int64=response.content_length) where {B}
    return Response{_maybe_gzip_type(B)}(
        response.status, response.reason, headers, response.trailers, body, content_length,
        response.proto_major, response.proto_minor, response.close, response.request,
        response.request_url, response.previous, response.redirect_count,
    )
end

function _compress_response(request::Request, response::Response, min_length::Int64, level::Int)
    metadata_only = response.status == 304 || (request.method == "HEAD" && !_response_has_body(response))
    _varies_by_encoding(request, response, min_length, metadata_only) || return _response_with_body(response, response.headers)
    headers = copy(response.headers)
    n = response.content_length
    if n < 0 && !metadata_only && haskey(headers, "Content-Length") && !haskey(headers, "Transfer-Encoding")
        n = try
            _parse_content_length(headers)
        catch
            _close_response_body!(response)
            rethrow()
        end
        (n == 0 || n < min_length) && return _response_with_body(response, response.headers)
    end
    _add_vary!(headers, "Accept-Encoding")
    (response.status == 206 || !_accepts_gzip(request.headers)) && return _response_with_body(response, headers)
    # Byte ranges, length and a strong ETag describe the bytes of the plain form.
    removeheader(headers, "Content-Length")
    removeheader(headers, "Accept-Ranges")
    etag = _header_etag(headers)
    isempty(etag) || startswith(etag, "W/") || setheader(headers, "ETag", "W/" * etag)
    # A 304 or a HEAD without the GET body cannot tell us its encoded size.
    # Make the empty case explicit so trimming never constructs a gzip
    # stream for a Response{EmptyBody}.
    if metadata_only || response.body isa EmptyBody
        return _response_with_body(response, headers, response.body, Int64(-1))
    end
    _check_response_body_unsent(response, request)
    setheader(headers, "Content-Encoding", "gzip")
    body = _gzip_body(response.body, n, level)
    return _response_with_body(response, headers, body, _compat_body_length(body))
end
