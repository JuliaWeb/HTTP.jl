include("trim_workload_common.jl")

function run_http_trim_open_fileserver()::Nothing
    try
        fixture_dir = joinpath(@__DIR__, "fileserver_fixture")
        handler = HT.fileserver(fixture_dir;
            etag = :weak_stat,
            redirect_canonical = true,
            spa_fallback = "index.html",
        )
        handler isa Function || error("expected fileserver to return a callable handler")

        route_resp = handler(HT.Request("GET", "/gallery"))
        route_resp.status == 200 || error("expected route response status 200")
        chomp(trim_body_string(route_resp.body)) == "<p>shell</p>" || error("unexpected SPA route response body")

        nested_resp = handler(HT.Request("GET", "/gallery/featured"))
        nested_resp.status == 200 || error("expected nested route response status 200")
        chomp(trim_body_string(nested_resp.body)) == "<p>shell</p>" || error("unexpected nested SPA route response body")

        asset_resp = handler(HT.Request("GET", "/assets/app.js"))
        asset_resp.status == 200 || error("expected asset response status 200")
        chomp(trim_body_string(asset_resp.body)) == "console.log('ok');" || error("unexpected asset response body")

        missing_asset = handler(HT.Request("GET", "/assets/missing.js"))
        missing_asset.status == 404 || error("expected missing asset status 404")

        dotted_route = handler(HT.Request("GET", "/gallery.v2"))
        dotted_route.status == 404 || error("expected dotted route status 404")

        # Without `content_type` or a typed `name`, servecontent sniffs the body.
        sniffed = HT.servecontent(HT.Request("GET", "/"), collect(codeunits("<html><p>hi</p></html>")))
        HT.header(sniffed, "Content-Type") == "text/html; charset=utf-8" || error("unexpected sniffed content type")
        HT.sniff("{\"ok\":true}") == "application/json; charset=utf-8" || error("unexpected sniffed JSON content type")

        # servecontent returns concrete response types, so callers can read the
        # body (here a byte range) without dynamic dispatch.
        ranged = HT.servecontent(HT.Request("GET", "/", ["Range" => "bytes=0-3"]), collect(codeunits("<html>")))
        ranged.status == 206 || error("expected range response status 206")
        trim_body_string(ranged.body) == "<htm" || error("unexpected range response body")

        # servecontent over a seekable IO without explicit size stays trim-safe.
        io_ranged = HT.servecontent(HT.Request("GET", "/", ["Range" => "bytes=1-4"]), IOBuffer(collect(codeunits("abcdef"))))
        io_ranged.status == 206 || error("expected IO range status 206")
        trim_body_string(io_ranged.body) == "bcde" || error("unexpected IO range body")

        # Direct servefile also returns a concrete union (EmptyBody / _SeekableResponseBody{IOStream}).
        direct = HT.servefile(HT.Request("GET", "/assets/app.js"), joinpath(fixture_dir, "assets", "app.js"))
        direct.status == 200 || error("expected direct servefile status 200")
        chomp(trim_body_string(direct.body)) == "console.log('ok');" || error("unexpected direct servefile body")
    finally
        trim_shutdown_runtime()
    end
    return nothing
end

function @main(args::Vector{String})::Cint
    _ = args
    run_http_trim_open_fileserver()
    return 0
end

Base.Experimental.entrypoint(main, (Vector{String},))
