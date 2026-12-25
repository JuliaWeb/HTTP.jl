# Gzip compression of responses (RFC 9110 §8.4 and §12.5.3): which responses to
# compress, which requests accept it, and the compressed bodies. The public part
# is `Handlers.compression_middleware`.

# zlib writes the gzip format when 16 is added to the size of its window.
const _GZIP_WINDOW_BITS = 15 + 16

# zlib counts the bytes of one call in 32 bits. A larger body that is already in
# memory is sent as it is.
const _GZIP_MAX_BUFFERED_BYTES = Int64(1) << 31

# Types that shrink, besides `text/*`, `*+json`, `*+xml` and `*+text`. Images,
# video, archives and WOFF fonts are compressed already.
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

# One entry of Accept-Encoding, such as `gzip;q=0.5`: the coding in lowercase and
# its weight. A weight that is not a number from 0 to 1 refuses the coding.
function _coding_and_weight(entry::AbstractString)::Tuple{String,Float64}
    coding = ""
    weight = 1.0
    for (i, part) in enumerate(eachsplit(entry, ';'))
        if i == 1
            coding = _ascii_lowercase_string(_strip_ows(part))
            continue
        end
        eq = findfirst('=', part)
        eq === nothing && continue
        _ascii_equal_fold(_strip_ows(SubString(part, 1, prevind(part, eq))), "q") || continue
        text = _strip_ows(SubString(part, nextind(part, eq)))
        # `tryparse` skips Unicode whitespace with `isspace`, which throws on overlong UTF-8.
        parsed = isascii(text) ? tryparse(Float64, text) : nothing
        weight = parsed !== nothing && 0.0 <= parsed <= 1.0 ? parsed : 0.0
    end
    return coding, weight
end

# Whether a client can read gzip and does not prefer the plain form. An entry for
# gzip wins over `*`. A request without Accept-Encoding gets the plain form,
# because clients that leave it out often cannot decompress.
function _accepts_gzip(headers::Headers)::Bool
    gzip = -1.0
    identity = -1.0
    other = -1.0
    for (name, value) in headers
        _ascii_equal_fold(name, "Accept-Encoding") || continue
        for entry in eachsplit(value, ',')
            coding, weight = _coding_and_weight(entry)
            if coding == "gzip" || coding == "x-gzip"
                gzip = max(gzip, weight)
            elseif coding == "identity"
                identity = weight
            elseif coding == "*"
                other = weight
            end
        end
    end
    gzip < 0 && (gzip = other)
    return gzip > 0 && gzip >= identity
end

# Whether a client that accepts gzip gets this response compressed.
function _compressible_response(response::Response, min_length::Int64)::Bool
    body = response.body
    body isa EmptyBody && return false
    # The length of a streamed body may be unknown.
    n = response.content_length
    0 <= n < min_length && return false
    body isa Union{String,AbstractVector{UInt8},BytesBody} && n > _GZIP_MAX_BUFFERED_BYTES && return false
    # Part of a representation (206) has to stay the part that was asked for.
    (_body_allowed_for_status(response.status) && response.status != 206) || return false
    headers = response.headers
    hasheader(headers, "Content-Encoding") && return false
    headercontains(headers, "Cache-Control", "no-transform") && return false
    return _compressible_media_type(header(headers, "Content-Type", ""))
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
# `z` holds about 256 KiB outside Julia's memory from the first read until the
# end of the source. Only `body_read!` touches it: a body can be closed by
# another task than the one reading it, and the finalizer frees what an unread
# rest leaves behind.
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
    started::Bool
    # The last call filled `output`, so zlib has more for the same input.
    more::Bool
    source_ended::Bool
    ended::Bool
    @atomic closed::Bool
end

function _GzipBody(source::B, declared_length::Int64, level::Int) where {B<:AbstractBody}
    body = _GzipBody{B}(source, declared_length, level, _ZStream(), UInt8[], UInt8[], 1, 0, false, false, false, false, false)
    finalizer(_free_gzip_stream!, body)
    return body
end

# Does nothing for a stream that was never set up or that was freed before.
function _free_gzip_stream!(body::_GzipBody)::Nothing
    _deflate_end!(body.z)
    return nothing
end

body_closed(body::_GzipBody)::Bool = @atomic :acquire body.closed

function body_close!(body::_GzipBody)::Nothing
    body_closed(body) && return nothing
    @atomic :release body.closed = true
    body_close!(body.source)
    return nothing
end

# Compress the next chunk of the source into `output`.
function _compress_chunk!(body::_GzipBody)::Nothing
    z = body.z
    if !body.started
        _deflate_init!(z, body.level, _GZIP_WINDOW_BITS) == _Z_OK || error("gzip: deflateInit2 failed")
        body.started = true
        resize!(body.input, _GZIP_CHUNK_BYTES)
        resize!(body.output, _GZIP_CHUNK_BYTES)
    end
    input = body.input
    output = body.output
    if !body.more && !body.source_ended
        n = body.remaining == 0 ? 0 : body_read!(body.source, input)
        if body.remaining >= 0
            n == 0 && body.remaining > 0 && throw(ProtocolError("body ended before expected Content-Length bytes were read"))
            n = Int(min(n, body.remaining))
            body.remaining -= n
        end
        body.source_ended = n == 0
        z.next_in = pointer(input)
        z.avail_in = n % Cuint
    end
    code = GC.@preserve input output begin
        z.next_out = pointer(output)
        z.avail_out = length(output) % Cuint
        _deflate!(z, body.source_ended ? _Z_FINISH : _Z_SYNC_FLUSH)
    end
    code == _Z_STREAM_ERROR && error("gzip: deflate failed")
    body.next = 1
    body.last = length(output) - Int(z.avail_out)
    body.more = z.avail_out == 0
    if code == _Z_STREAM_END
        body.ended = true
        _free_gzip_stream!(body)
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
    end
    n = min(length(dst), body.last - body.next + 1)
    copyto!(dst, 1, body.output, body.next, n)
    body.next += n
    return n
end

_gzip_body(body::Union{String,Vector{UInt8}}, ::Int64, level::Int) = _gzip(body, level)
_gzip_body(body::AbstractVector{UInt8}, ::Int64, level::Int) = _gzip(Vector{UInt8}(body), level)
function _gzip_body(body::BytesBody, declared_length::Int64, level::Int)
    bytes = copy(body)
    0 <= declared_length < length(bytes) && resize!(bytes, declared_length)
    body_close!(body)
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
function _response_with_body(response::Response{B}, headers::Headers, body, content_length::Int64) where {B}
    return Response{_maybe_gzip_type(B)}(
        response.status, response.reason, headers, response.trailers, body, content_length,
        response.proto_major, response.proto_minor, response.close, response.request,
        response.request_url, response.previous, response.redirect_count,
    )
end

function _compress_response(request::Request, response::Response, min_length::Int64, level::Int)
    _compressible_response(response, min_length) ||
        return _response_with_body(response, response.headers, response.body, response.content_length)
    # A body that was sent before, or that has another length than declared.
    _check_response_body_unsent(response, request)
    headers = copy(response.headers)
    # A cache must keep the compressed and the plain form apart.
    _add_vary!(headers, "Accept-Encoding")
    _accepts_gzip(request.headers) ||
        return _response_with_body(response, headers, response.body, response.content_length)
    setheader(headers, "Content-Encoding", "gzip")
    removeheader(headers, "Content-Length")
    # Byte ranges and a strong ETag describe the bytes of the plain form.
    removeheader(headers, "Accept-Ranges")
    etag = header(headers, "ETag", "")
    isempty(etag) || startswith(etag, "W/") || setheader(headers, "ETag", "W/" * etag)
    body = _gzip_body(response.body, response.content_length, level)
    return _response_with_body(response, headers, body, _compat_body_length(body))
end
