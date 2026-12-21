mutable struct _SeekableResponseBody{I<:IO} <: AbstractBody
    io::I
    remaining::Int64
    owns_io::Bool
    @atomic closed::Bool
end

function body_closed(body::_SeekableResponseBody)::Bool
    return @atomic :acquire body.closed
end

function body_read!(body::_SeekableResponseBody, dst::Vector{UInt8})::Int
    body_closed(body) && return 0
    isempty(dst) && return 0
    if body.remaining <= 0
        body_close!(body)
        return 0
    end
    to_read = Int(min(Int64(length(dst)), body.remaining))
    n = readbytes!(body.io, dst, to_read)
    body.remaining -= n
    if n == 0 || body.remaining <= 0
        body_close!(body)
    end
    return n
end

function body_close!(body::_SeekableResponseBody)::Nothing
    body_closed(body) && return nothing
    @atomic :release body.closed = true
    if body.owns_io
        @try_ignore begin
            close(body.io)
        end
    end
    return nothing
end

struct _ServeContentRange
    start::Int64
    length::Int64
end

@inline function _servecontent_range_end(range::_ServeContentRange)::Int64
    return range.start + range.length - Int64(1)
end

@inline function _servecontent_content_range(range::_ServeContentRange, size::Int64)::String
    return "bytes $(range.start)-$(_servecontent_range_end(range))/$(size)"
end

const _SERVECONTENT_EXTENSION_MIME_TYPES = Dict{String,String}(
    ".css" => "text/css; charset=utf-8",
    ".csv" => "text/csv; charset=utf-8",
    ".gif" => "image/gif",
    ".htm" => "text/html; charset=utf-8",
    ".html" => "text/html; charset=utf-8",
    ".ico" => "image/x-icon",
    ".jpeg" => "image/jpeg",
    ".jpg" => "image/jpeg",
    ".js" => "text/javascript; charset=utf-8",
    ".json" => "application/json; charset=utf-8",
    ".md" => "text/markdown; charset=utf-8",
    ".mjs" => "text/javascript; charset=utf-8",
    ".pdf" => "application/pdf",
    ".png" => "image/png",
    ".svg" => "image/svg+xml",
    ".txt" => "text/plain; charset=utf-8",
    ".wasm" => "application/wasm",
    ".webp" => "image/webp",
    ".woff" => "font/woff",
    ".woff2" => "font/woff2",
    ".xml" => "application/xml; charset=utf-8",
)

@inline function _servecontent_modtime(modtime::DateTime)::DateTime
    return Dates.floor(modtime, Dates.Second)
end

@inline function _format_http_date(modtime::DateTime)::String
    return Dates.format(_servecontent_modtime(modtime), Cookies.RFC1123GMTFormat)
end

function _parse_http_date(value::AbstractString)::Union{Nothing,DateTime}
    stripped = _strip_ows(value)
    isempty(stripped) && return nothing
    return Cookies._parse_http_gmt_datetime(stripped)
end

# Split the entity-tag at the start of `value` (RFC 9110 §8.8.3), after any
# whitespace, from the rest of `value`. Both are views into `value`, so scanning
# a list of tags stays linear in its length. An invalid tag gives an empty tag.
function _scan_http_etag(value::Union{String,SubString{String}})::Tuple{SubString{String},SubString{String}}
    s = _strip_ows(value)
    bytes = codeunits(s)
    n = length(bytes)
    start = n >= 2 && bytes[1] == UInt8('W') && bytes[2] == UInt8('/') ? 3 : 1
    if start <= n && bytes[start] == UInt8('"')
        for i in (start+1):n
            b = bytes[i]
            # `i` is the byte index of an ASCII quote, so both views start on a character.
            b == UInt8('"') && return SubString(s, 1, i), SubString(s, i + 1, lastindex(s))
            # etagc = %x21 / %x23-7E / obs-text
            (b == 0x21 || 0x23 <= b <= 0x7e || b >= 0x80) || break
        end
    end
    return SubString(s, 1, 0), SubString(s, 1, 0)
end

@inline function _etag_strong_match(a::AbstractString, b::AbstractString)::Bool
    return !isempty(a) && a == b && !startswith(a, "W/")
end

@inline _etag_opaque(tag::AbstractString) = startswith(tag, "W/") ? SubString(tag, 3) : SubString(tag)

@inline function _etag_weak_match(a::AbstractString, b::AbstractString)::Bool
    return !isempty(a) && !isempty(b) && _etag_opaque(a) == _etag_opaque(b)
end

function _header_etag(headers::Headers)::String
    raw = header(headers, "ETag", "")
    isempty(raw) && return ""
    etag, remain = _scan_http_etag(raw)
    isempty(etag) && return ""
    isempty(_strip_ows(remain)) || return ""
    return String(etag)
end

function _if_match_satisfied(request::Request, headers::Headers)::Union{Nothing,Bool}
    raw = header(request.headers, "If-Match", "")
    isempty(raw) && return nothing
    etag = _header_etag(headers)
    buf = SubString(raw)
    while true
        buf = _strip_ows(buf)
        isempty(buf) && break
        if first(buf) == ','
            buf = SubString(buf, 2)
            continue
        end
        if first(buf) == '*'
            return true
        end
        candidate, remain = _scan_http_etag(buf)
        isempty(candidate) && break
        _etag_strong_match(candidate, etag) && return true
        buf = remain
    end
    return false
end

function _if_unmodified_since_satisfied(request::Request, modtime::Union{Nothing,DateTime})::Union{Nothing,Bool}
    raw = header(request.headers, "If-Unmodified-Since", "")
    (isempty(raw) || modtime === nothing) && return nothing
    parsed = _parse_http_date(raw)
    parsed === nothing && return nothing
    return _servecontent_modtime(modtime::DateTime) <= parsed::DateTime
end

function _if_none_match_satisfied(request::Request, headers::Headers)::Union{Nothing,Bool}
    raw = header(request.headers, "If-None-Match", "")
    isempty(raw) && return nothing
    etag = _header_etag(headers)
    buf = SubString(raw)
    while true
        buf = _strip_ows(buf)
        isempty(buf) && break
        if first(buf) == ','
            buf = SubString(buf, 2)
            continue
        end
        if first(buf) == '*'
            return false
        end
        candidate, remain = _scan_http_etag(buf)
        isempty(candidate) && break
        _etag_weak_match(candidate, etag) && return false
        buf = remain
    end
    return true
end

function _if_modified_since_satisfied(request::Request, modtime::Union{Nothing,DateTime})::Union{Nothing,Bool}
    (request.method == "GET" || request.method == "HEAD") || return nothing
    raw = header(request.headers, "If-Modified-Since", "")
    (isempty(raw) || modtime === nothing) && return nothing
    parsed = _parse_http_date(raw)
    parsed === nothing && return nothing
    return _servecontent_modtime(modtime::DateTime) > parsed::DateTime
end

function _if_range_satisfied(request::Request, headers::Headers, modtime::Union{Nothing,DateTime})::Union{Nothing,Bool}
    (request.method == "GET" || request.method == "HEAD") || return nothing
    raw = header(request.headers, "If-Range", "")
    isempty(raw) && return nothing
    etag, remain = _scan_http_etag(raw)
    if !isempty(etag) && isempty(_strip_ows(remain))
        return _etag_strong_match(etag, _header_etag(headers))
    end
    modtime === nothing && return false
    parsed = _parse_http_date(raw)
    parsed === nothing && return false
    return _servecontent_modtime(modtime::DateTime) == parsed::DateTime
end

function _servecontent_preconditions(
    request::Request,
    response_headers::Headers,
    modtime::Union{Nothing,DateTime},
)::Tuple{Symbol,String}
    if_match = _if_match_satisfied(request, response_headers)
    if if_match === nothing
        if_unmodified = _if_unmodified_since_satisfied(request, modtime)
        if if_unmodified === false
            return :precondition_failed, ""
        end
    elseif if_match === false
        return :precondition_failed, ""
    end

    if_none = _if_none_match_satisfied(request, response_headers)
    if if_none === false
        if request.method == "GET" || request.method == "HEAD"
            return :not_modified, ""
        end
        return :precondition_failed, ""
    elseif if_none === nothing
        if_modified = _if_modified_since_satisfied(request, modtime)
        if if_modified === false
            return :not_modified, ""
        end
    end

    # RFC 9110 §14.2: only GET has range semantics (HEAD mirrors GET); other
    # methods ignore `Range`.
    range_header = request.method == "GET" || request.method == "HEAD" ? header(request.headers, "Range", "") : ""
    if !isempty(range_header)
        if_range = _if_range_satisfied(request, response_headers, modtime)
        if if_range === false
            range_header = ""
        end
    end
    return :ok, range_header
end

function _parse_single_range(range_header::AbstractString, size::Int64)::Union{Nothing,_ServeContentRange,Symbol}
    isempty(range_header) && return nothing
    # Ignore an unknown range unit (RFC 9110 §14.2) and a request for several
    # ranges, which would need a multipart response: send the whole content.
    startswith(range_header, "bytes=") || return nothing
    specs = filter(!isempty, map(_strip_ows, split(String(SubString(String(range_header), 7)), ',')))
    length(specs) > 1 && return nothing
    length(specs) == 1 || return :invalid
    spec = specs[1]
    dash = findfirst(isequal('-'), spec)
    dash === nothing && return :invalid
    start_raw = dash == firstindex(spec) ? "" : String(SubString(spec, firstindex(spec), prevind(spec, dash)))
    end_raw = dash == lastindex(spec) ? "" : String(SubString(spec, nextind(spec, dash), lastindex(spec)))
    if isempty(start_raw)
        isempty(end_raw) && return :invalid
        suffix = try
            parse(Int64, end_raw)
        catch
            return :invalid
        end
        suffix < 0 && return :invalid
        suffix == 0 && return _ServeContentRange(size, 0)
        suffix > size && (suffix = size)
        start = size - suffix
        return _ServeContentRange(start, size - start)
    end
    start = try
        parse(Int64, start_raw)
    catch
        return :invalid
    end
    start < 0 && return :invalid
    start >= size && return :no_overlap
    if isempty(end_raw)
        return _ServeContentRange(start, size - start)
    end
    finish = try
        parse(Int64, end_raw)
    catch
        return :invalid
    end
    finish < start && return :invalid
    finish >= size && (finish = size - 1)
    return _ServeContentRange(start, (finish - start) + 1)
end

function _servecontent_extension_type(name::AbstractString)::Union{Nothing,String}
    slash = _find_last_ascii_delim(name, 0x2f)
    dot = _find_last_ascii_delim(name, 0x2e)
    (dot == 0 || dot <= slash) && return nothing
    ext = _ascii_lowercase_string(SubString(name, dot, lastindex(name)))
    return get(() -> nothing, _SERVECONTENT_EXTENSION_MIME_TYPES, ext)
end

@inline function _servefile_content_type(name::AbstractString)::String
    ext_type = _servecontent_extension_type(name)
    return ext_type === nothing ? "application/octet-stream" : (ext_type::String)
end

function _sniff_content_type_source(source::AbstractVector{UInt8})::String
    isempty(source) && return "application/octet-stream"
    limit = min(length(source), 512)
    return sniff(@view(source[1:limit]))
end

function _sniff_content_type_source(source::IO)::String
    seekstart(source)
    bytes = read(source, 512)
    return isempty(bytes) ? "application/octet-stream" : sniff(bytes)
end

function _servecontent_content_type(source, name::AbstractString, provided::Union{Nothing,AbstractString})::String
    provided === nothing || return String(provided)
    ext_type = _servecontent_extension_type(name)
    ext_type === nothing || return ext_type::String
    return _sniff_content_type_source(source)
end

function _source_size(source::AbstractVector{UInt8}, size::Union{Nothing,Integer})::Int64
    if size !== nothing
        Int64(size) == length(source) || throw(ArgumentError("size did not match source length"))
        return Int64(size)
    end
    return Int64(length(source))
end

function _source_size(source::IO, size::Union{Nothing,Integer})::Int64
    size !== nothing && return Int64(size)
    try
        seekend(source)
        total = position(source)
        seekstart(source)
        return Int64(total)
    catch
        throw(ArgumentError("servecontent requires a seekable source or explicit size"))
    end
end

function _not_modified_headers(headers::Headers)::Headers
    result = copy(headers)
    removeheader(result, "Content-Type")
    removeheader(result, "Content-Length")
    removeheader(result, "Content-Encoding")
    if hasheader(result, "ETag")
        removeheader(result, "Last-Modified")
    end
    return result
end

function _servecontent_body(source::AbstractVector{UInt8}, total_size::Int64, range::Union{Nothing,_ServeContentRange})
    range === nothing && return BytesBody(source), total_size
    (range:: _ServeContentRange).length <= 0 && return EmptyBody(), Int64(0)
    first_idx = Int(range.start + 1)
    last_idx = Int(range.start + range.length)
    return BytesBody(@view(source[first_idx:last_idx])), range.length
end

function _servecontent_body(source::IO, total_size::Int64, range::Union{Nothing,_ServeContentRange})
    if range === nothing
        seekstart(source)
        return _SeekableResponseBody(source, total_size, false, false), total_size
    end
    selected = range::_ServeContentRange
    seek(source, selected.start)
    return _SeekableResponseBody(source, selected.length, false, false), selected.length
end

"""
    servecontent(request, source; name="", size=nothing, modtime=nothing,
                 content_type=nothing, etag=nothing, headers=Headers(),
                 allow_ranges=true) -> Response

Build the response to `request` for `source`, an `AbstractVector{UInt8}` or a
seekable `IO`; pass `codeunits(str)` for a string. Conditional requests
(`If-None-Match`, `If-Modified-Since`, `If-Match`, `If-Unmodified-Since`) get
`304` or `412` when they apply. A `GET` or `HEAD` request for one byte range
gets `206 Partial Content`, and an unsatisfiable range gets `416`. Any other
`Range`, such as several ranges or another unit, is ignored and the whole
content is sent.

- `name`: a file name whose extension sets the `Content-Type` when
  `content_type` is not given. Without either, the type is detected from the
  content.
- `size`: the length of `source`, needed when it cannot be found by seeking.
- `modtime`: a `DateTime` sent as `Last-Modified`.
- `etag`: the `ETag` value.
- `headers`: more response headers.
- `allow_ranges`: answer `Range` requests.
"""
function servecontent(
    request::Request,
    source;
    name::AbstractString="",
    size::Union{Nothing,Integer}=nothing,
    modtime::Union{Nothing,DateTime}=nothing,
    content_type::Union{Nothing,AbstractString}=nothing,
    etag::Union{Nothing,AbstractString}=nothing,
    headers=Headers(),
    allow_ranges::Bool=true,
)
    # No `::Response` return annotation: it widens every caller to the abstract
    # type, which juliac --trim cannot dispatch on when writing the response.
    response_headers = copy(mkheaders(headers))
    modtime_value = modtime === nothing ? nothing : _servecontent_modtime(modtime::DateTime)
    etag === nothing || setheader(response_headers, "ETag", String(etag))
    modtime_value === nothing || setheader(response_headers, "Last-Modified", _format_http_date(modtime_value::DateTime))

    precondition_result, range_header = _servecontent_preconditions(request, response_headers, modtime_value)
    if precondition_result == :precondition_failed
        return Response(
            412,
            EmptyBody();
            headers=response_headers,
            content_length=0,
            proto_major=Int(request.proto_major),
            proto_minor=Int(request.proto_minor),
            request=request,
        )
    elseif precondition_result == :not_modified
        return Response(
            304,
            EmptyBody();
            headers=_not_modified_headers(response_headers),
            content_length=0,
            proto_major=Int(request.proto_major),
            proto_minor=Int(request.proto_minor),
            request=request,
        )
    end

    total_size = _source_size(source, size)
    total_size >= 0 || throw(ArgumentError("servecontent size must be >= 0"))
    resolved_type = _servecontent_content_type(source, name, content_type)
    setheader(response_headers, "Content-Type", resolved_type)

    status = 200
    selected_range = nothing
    if allow_ranges
        setheader(response_headers, "Accept-Ranges", "bytes")
        if !isempty(range_header)
            parsed_range = _parse_single_range(range_header, total_size)
            if parsed_range === :invalid || (parsed_range === :no_overlap && total_size > 0)
                setheader(response_headers, "Content-Range", "bytes */$(total_size)")
                return Response(
                    416,
                    EmptyBody();
                    headers=response_headers,
                    content_length=0,
                    proto_major=Int(request.proto_major),
                    proto_minor=Int(request.proto_minor),
                    request=request,
                )
            elseif parsed_range isa _ServeContentRange
                range = parsed_range::_ServeContentRange
                if range.length > 0
                    status = 206
                    selected_range = range
                    setheader(response_headers, "Content-Range", _servecontent_content_range(range, total_size))
                end
            end
        end
    end

    body, selected_length = _servecontent_body(source, total_size, selected_range)
    setheader(response_headers, "Content-Length", string(selected_length))
    return Response(
        status,
        body;
        headers=response_headers,
        content_length=selected_length,
        proto_major=Int(request.proto_major),
        proto_minor=Int(request.proto_minor),
        request=request,
    )
end

function _request_path_and_query(target::AbstractString)::Tuple{String,String}
    raw = String(target)
    isempty(raw) && return "/", ""
    if raw == "*"
        return "/", ""
    end
    path_and_query = if startswith(raw, "/")
        raw
    else
        scheme_idx = findfirst("://", raw)
        if scheme_idx === nothing
            raw
        else
            authority_start = last(scheme_idx) + 1
            authority_start > lastindex(raw) ? "/" : begin
                slash_idx = findnext(isequal('/'), raw, authority_start)
                slash_idx === nothing ? "/" : String(SubString(raw, slash_idx, lastindex(raw)))
            end
        end
    end
    qidx = findfirst(isequal('?'), path_and_query)
    if qidx === nothing
        return path_and_query, ""
    end
    path = qidx == firstindex(path_and_query) ? "" : String(SubString(path_and_query, firstindex(path_and_query), prevind(path_and_query, qidx)))
    query = String(SubString(path_and_query, qidx, lastindex(path_and_query)))
    return isempty(path) ? "/" : path, query
end

# Reject a decoded path segment that could escape the document root once handed
# to `joinpath`. We split request paths on '/' only, but `joinpath` and the
# filesystem treat additional forms as separators or as absolute paths --
# notably on Windows, where '\' is a separator and a leading drive ("C:\") or
# UNC ("\\host\share") segment is absolute and discards the accumulated root.
# Because each segment is URL-decoded after the '/' split, an encoded slash
# (%2f) or backslash (%5c) survives inside a single segment and would otherwise
# pass the plain '.'/'..' check. These checks are deliberately platform-independent (we treat
# '\' as a separator and reject Windows-absolute forms even on POSIX hosts) so
# the same hardening applies regardless of where the server runs and so it is
# testable everywhere.
@inline function _is_unsafe_request_path_segment(segment::AbstractString)::Bool
    # Empty segments are filtered out by the caller via keepempty=false.
    (segment == "." || segment == "..") && return true
    # Any embedded path separator: '/' can only appear via decoding, '\' is a
    # Windows separator. A segment that contains a separator is never a single
    # legitimate path component.
    ('/' in segment || '\\' in segment) && return true
    # A colon introduces a Windows drive specifier ("C:...") or an alternate
    # data stream ("file:...:$DATA"); neither is a valid component name here.
    (':' in segment) && return true
    # No file system allows NUL in a name; `stat` would throw on it.
    ('\0' in segment) && return true
    # Windows drops a trailing dot or space from a name, so `admin.` would open
    # `admin` although a route for `/admin/**` does not match it.
    (endswith(segment, '.') || endswith(segment, ' ')) && return true
    # Absolute paths (POSIX or, when running on Windows, drive/UNC forms) cause
    # joinpath to discard the root. Guard against the host's own notion of an
    # absolute path as well as the cross-platform forms covered above.
    isabspath(segment) && return true
    return false
end

# Split before decoding, as `Router` does, so an encoded slash (`%2F`) is part
# of a segment and gets it rejected rather than acting as a separator.
function _decoded_request_path_segments(path::AbstractString)::Vector{String}
    segments = String[]
    for raw in split(String(path), '/'; keepempty=false)
        segment = try
            URIs.unescapeuri(raw)
        catch
            throw(ArgumentError("invalid request path"))
        end
        _is_unsafe_request_path_segment(segment) && throw(ArgumentError("invalid request path"))
        push!(segments, String(segment))
    end
    return segments
end

# Append the (already validated) request-path segments onto the document root
# and confirm the normalized result stays inside the root. The per-segment
# checks in `_is_unsafe_request_path_segment` block the known traversal
# vectors, but we also perform a normalized prefix-containment check as a
# defense-in-depth backstop so the served path can never escape the root.
function _join_request_path(root::String, segments::Vector{String})::String
    path = root
    @inbounds for segment in segments
        path = joinpath(path, segment)
    end
    resolved = normpath(path)
    root_prefix = normpath(root)
    # Suffix the root with a separator so that a sibling directory sharing a
    # name prefix (e.g. "<root>_evil") cannot be mistaken for being inside the
    # root. A root such as "dir/" or "/" already ends with one. The root itself
    # is allowed (resolved == root_prefix).
    sep = Base.Filesystem.path_separator
    inside = endswith(root_prefix, sep) ? root_prefix : root_prefix * sep
    if resolved != root_prefix && !startswith(resolved, inside)
        throw(ArgumentError("invalid request path"))
    end
    return resolved
end

function _fileserver_spa_fallback_path(root_path::String, spa_fallback::Union{Nothing,AbstractString})::Union{Nothing,String}
    spa_fallback === nothing && return nothing
    segments = _decoded_request_path_segments("/" * String(spa_fallback))
    isempty(segments) && throw(ArgumentError("fileserver spa_fallback must resolve to an existing file within root"))
    resolved = _join_request_path(root_path, segments)
    isfile(resolved) || throw(ArgumentError("fileserver spa_fallback must resolve to an existing file within root"))
    return resolved
end

@inline function _find_last_ascii_delim(s::AbstractString, delim::UInt8)::Int
    bytes = codeunits(s)
    @inbounds for i in length(bytes):-1:1
        bytes[i] == delim && return i
    end
    return 0
end

@inline function _looks_like_file_request_path(path::AbstractString)::Bool
    slash = _find_last_ascii_delim(path, 0x2f)
    dot = _find_last_ascii_delim(path, 0x2e)
    return dot != 0 && dot > slash
end

# No `::Response` return annotations on `_server_response`, `_redirect_response`,
# `_method_not_allowed_response`, `_finalize_servefile_source!`, `_servefile_response`,
# or `servefile`: widening to abstract `Response` prevents `juliac --trim` from
# statically dispatching HTTP's response writer on file-serving handlers.
function _server_response(
    request::Request,
    status::Integer,
    headers=Headers(),
    body::AbstractBody=EmptyBody(),
    content_length::Integer=0,
)
    return Response(
        status,
        body;
        headers=headers,
        content_length=content_length,
        proto_major=Int(request.proto_major),
        proto_minor=Int(request.proto_minor),
        request=request,
    )
end

# Collapse a same-origin redirect target down to an authority-free, single-rooted
# path so it can never be parsed by a client as a network-path or absolute-URL
# reference. A request target such as "//evil.example/" or "/\\evil.example/"
# passes _validate_request_target! (leading '/', no CTL) and the ".." check, and
# _decoded_request_path_segments drops the empty segments, yet echoing it verbatim
# into a Location header yields "//evil.example/" -- a scheme-relative
# network-path reference (RFC 3986 4.2) that browsers resolve to a foreign
# authority, i.e. an open redirect. We treat a leading backslash as a slash
# (browsers do) and collapse any run of leading '/'/'\\' to a single '/'.
function _sanitize_redirect_location(location::AbstractString)::String
    raw = String(location)
    bytes = codeunits(raw)
    i = 1
    n = length(bytes)
    # Count the run of leading slash/backslash separators.
    @inbounds while i <= n && (bytes[i] == 0x2f || bytes[i] == 0x5c) # '/' or '\\'
        i += 1
    end
    if i > 2
        # More than one leading separator: re-root at a single '/'.
        tail = i <= n ? String(SubString(raw, i, lastindex(raw))) : ""
        return "/" * tail
    elseif i == 2 && bytes[1] == 0x5c
        # Single leading backslash (e.g. "\\foo"): normalize to '/'.
        tail = i <= n ? String(SubString(raw, i, lastindex(raw))) : ""
        return "/" * tail
    end
    return raw
end

function _redirect_response(request::Request, location::AbstractString)
    headers = Headers()
    # Always normalize so a canonical redirect Location refers to this server's
    # own origin and can never set an attacker-controlled authority component.
    setheader(headers, "Location", _sanitize_redirect_location(location))
    return _server_response(request, 301, headers)
end

function _method_not_allowed_response(request::Request)
    headers = Headers()
    setheader(headers, "Allow", "GET, HEAD")
    return _server_response(request, 405, headers)
end

function _resolve_file_etag(path::String, st, etag)
    etag === nothing && return nothing
    if etag === :weak_stat
        return "W/\"$(st.size)-$(round(Int64, st.mtime))\""
    end
    if etag isa Function
        value = etag(path, st)
        value === nothing && return nothing
        return String(value)
    end
    return String(etag)
end

function _finalize_servefile_source!(response::Response, source::IO)
    if response.body isa _SeekableResponseBody
        (response.body::_SeekableResponseBody).owns_io = true
    else
        @try_ignore close(source)
    end
    return response
end

function _servefile_response(
    request::Request,
    path::String,
    request_path::String,
    query_suffix::String,
    index_file::String,
    redirect_canonical::Bool,
    etag=nothing,
    cache_control::Union{Nothing,AbstractString}=nothing,
)
    if redirect_canonical && endswith(request_path, "/" * index_file)
        location = String(SubString(request_path, firstindex(request_path), lastindex(request_path) - length(index_file)))
        return _redirect_response(request, location * query_suffix)
    end

    if isdir(path)
        if redirect_canonical && !endswith(request_path, "/")
            return _redirect_response(request, request_path * "/" * query_suffix)
        end
        path = joinpath(path, index_file)
        isfile(path) || return _server_response(request, 404)
    else
        if redirect_canonical && request_path != "/" && endswith(request_path, "/")
            trimmed = rstrip(request_path, '/')
            isempty(trimmed) && (trimmed = "/")
            return _redirect_response(request, trimmed * query_suffix)
        end
        isfile(path) || return _server_response(request, 404)
    end

    st = stat(path)
    modtime = Dates.unix2datetime(st.mtime)
    response_headers = Headers()
    cache_control === nothing || setheader(response_headers, "Cache-Control", String(cache_control))
    resolved_etag = _resolve_file_etag(path, st, etag)
    source = Base.open(path, "r")
    try
        response = servecontent(
            request,
            source;
            name=basename(path),
            size=st.size,
            modtime=modtime,
            content_type=_servefile_content_type(path),
            etag=resolved_etag,
            headers=response_headers,
        )
        return _finalize_servefile_source!(response, source)
    catch
        @try_ignore close(source)
        rethrow()
    end
end

"""
    servefile(request, path; index_file="index.html", redirect_canonical=true,
              etag=nothing, cache_control=nothing) -> Response

Build the response to `request` for the file or directory at `path`, with the
conditional and range handling of [`servecontent`](@ref). A directory is served
by its `index_file`. With `redirect_canonical`, a request for a directory
without a trailing slash, a file with one, or the index file itself is
redirected to the canonical path. Methods other than `GET` and `HEAD` get
`405`, a missing file `404`, and an unsafe request path, such as one with
`..`, `400`.

`etag` may be `:weak_stat`, for an ETag made from the file's size and
modification time, a function `(path, stat) -> String`, or a string; by default
no ETag is sent. `cache_control` sets the `Cache-Control` header.
"""
function servefile(
    request::Request,
    path::AbstractString;
    index_file::AbstractString="index.html",
    redirect_canonical::Bool=true,
    etag=nothing,
    cache_control::Union{Nothing,AbstractString}=nothing,
)
    (request.method == "GET" || request.method == "HEAD") || return _method_not_allowed_response(request)
    request_path, query_suffix = _request_path_and_query(request.target)
    try
        _decoded_request_path_segments(request_path)
    catch
        return _server_response(request, 400)
    end
    return _servefile_response(
        request,
        String(path),
        request_path,
        query_suffix,
        String(index_file),
        redirect_canonical,
        etag,
        cache_control,
    )
end

"""
    fileserver(root; index_file="index.html", redirect_canonical=true, etag=nothing,
               cache_control=nothing, spa_fallback=nothing) -> handler

Return a request handler that serves the files under the directory `root` with
[`servefile`](@ref), which describes the keywords. With `spa_fallback`, a
missing path whose last segment does not look like a file name, such as
`/users/42`, gets the file `spa_fallback` from `root`, as a single-page app
needs; a missing path such as `/app.js` still gets `404`. Throws
`ArgumentError` when `root` is not an existing directory.

Symbolic links under `root` are followed, also when they point outside it.
"""
function fileserver(
    root::AbstractString;
    index_file::AbstractString="index.html",
    redirect_canonical::Bool=true,
    etag=nothing,
    cache_control::Union{Nothing,AbstractString}=nothing,
    spa_fallback::Union{Nothing,AbstractString}=nothing,
)
    root_path = abspath(String(root))
    isdir(root_path) || throw(ArgumentError("fileserver root must be an existing directory"))
    index_name = String(index_file)
    spa_fallback_path = _fileserver_spa_fallback_path(root_path, spa_fallback)
    return function (request::Request)
        (request.method == "GET" || request.method == "HEAD") || return _method_not_allowed_response(request)
        request_path, query_suffix = _request_path_and_query(request.target)
        segments = try
            _decoded_request_path_segments(request_path)
        catch
            return _server_response(request, 400)
        end
        resolved = isempty(segments) ? root_path : _join_request_path(root_path, segments)
        response = _servefile_response(
            request,
            resolved,
            request_path,
            query_suffix,
            index_name,
            redirect_canonical,
            etag,
            cache_control,
        )
        if response.status == 404 && spa_fallback_path !== nothing && !_looks_like_file_request_path(request_path)
            return _servefile_response(
                request,
                spa_fallback_path::String,
                request_path,
                query_suffix,
                index_name,
                false,
                etag,
                cache_control,
            )
        end
        return response
    end
end
