# zlib's stream interface, for WebSocket messages and compressed responses.

using Zlib_jll: libz

# z_stream, mirroring zlib's layout (see zlib.h). Field order/types are ABI; a
# round-trip test guards against drift.
mutable struct _ZStream
    next_in::Ptr{UInt8}
    avail_in::Cuint
    total_in::Culong
    next_out::Ptr{UInt8}
    avail_out::Cuint
    total_out::Culong
    msg::Ptr{UInt8}
    state::Ptr{Cvoid}
    zalloc::Ptr{Cvoid}
    zfree::Ptr{Cvoid}
    opaque::Ptr{Cvoid}
    data_type::Cint
    adler::Culong
    reserved::Culong
end
_ZStream() = _ZStream(C_NULL, 0, 0, C_NULL, 0, 0, C_NULL, C_NULL, C_NULL, C_NULL, C_NULL, 0, 0, 0)

const _Z_OK = Cint(0)
const _Z_STREAM_END = Cint(1)
const _Z_STREAM_ERROR = Cint(-2)
const _Z_BUF_ERROR = Cint(-5)
const _Z_NO_FLUSH = Cint(0)
const _Z_SYNC_FLUSH = Cint(2)
const _Z_FINISH = Cint(4)
const _Z_DEFLATED = Cint(8)

_zlib_version() = unsafe_string(ccall((:zlibVersion, libz), Ptr{UInt8}, ()))

# `windowbits` is zlib's own: 9 to 15 for the zlib format, 16 more for gzip, and
# negative for raw DEFLATE without a header or checksum. memLevel 8 and strategy
# 0 are zlib's defaults.
_deflate_init!(z::_ZStream, level::Integer, windowbits::Integer) =
    ccall((:deflateInit2_, libz), Cint,
        (Ref{_ZStream}, Cint, Cint, Cint, Cint, Cint, Cstring, Cint),
        z, level, _Z_DEFLATED, windowbits, 8, 0, _zlib_version(), sizeof(_ZStream))
_deflate_bound(z::_ZStream, n::Integer) = ccall((:deflateBound, libz), Culong, (Ref{_ZStream}, Culong), z, n)
_deflate!(z::_ZStream, flush::Integer) = ccall((:deflate, libz), Cint, (Ref{_ZStream}, Cint), z, flush)
_deflate_reset!(z::_ZStream) = ccall((:deflateReset, libz), Cint, (Ref{_ZStream},), z)
_deflate_end!(z::_ZStream) = ccall((:deflateEnd, libz), Cint, (Ref{_ZStream},), z)
_inflate_init!(z::_ZStream, windowbits::Integer) =
    ccall((:inflateInit2_, libz), Cint, (Ref{_ZStream}, Cint, Cstring, Cint),
        z, windowbits, _zlib_version(), sizeof(_ZStream))
_inflate!(z::_ZStream, flush::Integer) = ccall((:inflate, libz), Cint, (Ref{_ZStream}, Cint), z, flush)
_inflate_reset!(z::_ZStream) = ccall((:inflateReset, libz), Cint, (Ref{_ZStream},), z)
_inflate_get_dictionary!(z::_ZStream, dict::Vector{UInt8}, len::Ref{Cuint}) =
    ccall((:inflateGetDictionary, libz), Cint, (Ref{_ZStream}, Ptr{UInt8}, Ref{Cuint}), z, dict, len)
_inflate_set_dictionary!(z::_ZStream, dict::Vector{UInt8}, len::Integer) =
    ccall((:inflateSetDictionary, libz), Cint, (Ref{_ZStream}, Ptr{UInt8}, Cuint), z, dict, len)
_inflate_end!(z::_ZStream) = ccall((:inflateEnd, libz), Cint, (Ref{_ZStream},), z)
