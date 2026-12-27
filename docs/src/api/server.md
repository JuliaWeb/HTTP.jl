```@meta
CurrentModule = HTTP
```

# Server API

```@contents
Pages = ["api/server.md"]
Depth = 2
```

## Server Lifecycle and Request Handlers

```@docs
HTTP.Server
HTTP.Stream
HTTP.listen!
HTTP.listen
HTTP.serve!
HTTP.serve
HTTP.streamhandler
HTTP.servefile
HTTP.fileserver
HTTP.servecontent
HTTP.forceclose
HTTP.port
HTTP.startread
HTTP.startwrite
HTTP.setstatus
HTTP.addtrailer
HTTP.closeread
HTTP.peeraddr
HTTP.precompile_server
```

## Routing and Middleware

Use `HTTP.Handlers` for `handlertimeout`, `logging_middleware`,
`compression_middleware` and `static_dispatch`. The other names below are also
available directly from `HTTP`, including `HTTP.Router` and `HTTP.register!`.

```@docs
HTTP.Handlers.Handler
HTTP.Handlers.Middleware
HTTP.Handlers.Router
HTTP.Handlers.Node
HTTP.Handlers.register!
HTTP.Handlers.getroute
HTTP.Handlers.getparams
HTTP.Handlers.getparam
HTTP.Handlers.getcookies
HTTP.Handlers.handlertimeout
HTTP.Handlers.logging_middleware
HTTP.Handlers.compression_middleware
HTTP.Handlers.static_dispatch
```

## Server-Sent Events

```@docs
HTTP.SSEEvent
HTTP.SSEStream
HTTP.sse_stream
```
