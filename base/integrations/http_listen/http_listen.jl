"""
Inbound HTTP endpoints, built on the engine event bus.

Self-contained: it only uses the public engine API (`fire_event!`, `Engine.events`) and keeps its single server and
endpoint registry in module variables. Every endpoint turns an accepted request into the event `"http_<name>"`, so
apps react with a normal `TrigEvent("http_<name>")`.

The request body is parsed into the event data: JSON objects when the content type is JSON, otherwise
`application/x-www-form-urlencoded` fields (the format weather stations post). Event data values of form fields are strings.

# Configuration
```toml
[integrations.http_listen]
host = "0.0.0.0"
port = 5051
retry = 5.0                    # seconds before the first attempt to bind or restart again, doubles per failure
retry_max = 60.0               # largest delay in seconds
retry_stable = 30.0            # seconds the server must run before the delay starts again at retry
```

A port that is busy at the start, or a server that stops by itself, is retried with that growing delay instead of ending the integration.

# Responses
`200` accepted (also while the interval gate is active), `400` bad payload, `401` bad token, `404` unknown path,
`405` wrong method.

# Usage
An app owns its endpoint: it adds it in `initialize!` and removes it in `terminate!`.
```julia
const ENDPOINT = (path = "pwsdata", method = "POST", interval = 60)

function initialize!(app::MyApp)
    HttpListen.add_endpoint!("pws"; ENDPOINT...)                    # fires "http_pws"
    add_handle!(app, "pws", TrigEvent("http_pws"), on_pws)          # on_pws(app, data) gets the payload
end
terminate!(::MyApp) = HttpListen.delete_endpoint!("pws")
```
"""
module HttpListen

using HTTP
using JSON3

import ..HA_Core
import ..Engine, ..fire_event!

# =============================================================================
# ENDPOINTS
# =============================================================================

"""
HTTP endpoint settings and its rate gate. Mutable because the gate keeps its next allowed time.

# Fields
- `name::String`: Endpoint name, used in the event name.
- `path::String`: Request path without slashes at the ends.
- `method::String`: Accepted HTTP method.
- `token::Union{String,Nothing}`: Required `token` query value; `nothing` = open.
- `interval::Float64`: Minimum seconds between accepted requests.
- `next_ts::Float64`: Time of the next accepted request.
- `lock::ReentrantLock`: Protects `next_ts`.
"""
mutable struct _Endpoint
    name::String
    path::String
    method::String
    token::Union{String,Nothing}
    interval::Float64
    next_ts::Float64
    lock::ReentrantLock
end

"Registered endpoints by name; every access holds `_LOCK`."
const _ENDPOINTS = Dict{String,_Endpoint}()

"Lock for every access to `_ENDPOINTS`."
const _LOCK = ReentrantLock()

"""
Register endpoint `name`, replacing an earlier registration of the same name (an app reload). Accepted requests fire
the event `"http_<name>"`.

# Arguments
- `name::AbstractString`: endpoint name, used in the event name.

# Keywords
- `path::AbstractString`: request path, with or without a leading slash.
- `method::AbstractString`: HTTP method, default `"POST"`.
- `interval::Real`: minimum seconds between accepted requests, default `0`.
- `token::Union{AbstractString,Nothing}`: when set, must match the `token` query parameter.
- `expect_every::Real`: seconds without an accepted request before the link health shows `:stale`, default `0` (never).
"""
function add_endpoint!(name::AbstractString; path::AbstractString, method::AbstractString = "POST", interval::Real = 0, token::Union{AbstractString,Nothing} = nothing, expect_every::Real = 0)
    p = strip(String(path), '/')
    isempty(p) && error("HttpListen endpoint $name requires a non-empty path")
    interval >= 0 || error("HttpListen endpoint $name interval must not be negative")
    expect_every >= 0 || error("HttpListen endpoint $name expect_every must not be negative")
    ep = _Endpoint(String(name), p, uppercase(String(method)), token === nothing ? nothing : String(token), Float64(interval), 0.0, ReentrantLock())
    lock(_LOCK) do
        for other in values(_ENDPOINTS)
            other.name != ep.name && other.path == ep.path && other.method == ep.method &&
                error("HttpListen endpoint $name uses $(ep.method) /$(ep.path), already used by $(other.name)")
        end
        _ENDPOINTS[ep.name] = ep
    end
    HA_Core.link_expect!(_link_name(ep.name), expect_every; kind = :message)
    return nothing
end

"Remove endpoint `name`; unknown names are ignored."
function delete_endpoint!(name::AbstractString)
    lock(() -> delete!(_ENDPOINTS, String(name)), _LOCK)
    HA_Core.link_remove!(_link_name(name))
    return nothing
end

"Name of the link of an endpoint in the link health."
_link_name(name::AbstractString) = string("http_listen:", name)

# =============================================================================
# REQUEST HANDLING
# =============================================================================

"Headers of every answer of the server."
const _JSON_HEADERS = ["Content-Type" => "application/json"]

"Answer with `status` and the JSON `body`."
_reply(status::Integer, body::AbstractDict) = HTTP.Response(status, _JSON_HEADERS, JSON3.write(body))

"Answer with `status` and an error `reason`."
_reply_error(status::Integer, reason::AbstractString) = _reply(status, Dict("status" => "error", "reason" => reason))

"Return the payload of a request as a Dict, or `nothing` when the body is empty or not a JSON object or form."
function _parse_payload(req::HTTP.Request)
    body = String(req.body)
    isempty(strip(body)) && return nothing
    if occursin("json", lowercase(HTTP.header(req, "Content-Type", "")))
        try
            data = JSON3.read(body, Dict{String,Any})
            return data
        catch
            return nothing
        end
    end
    return Dict{String,Any}(k => v for (k, v) in HTTP.URIs.queryparams(body))
end

"True and the next allowed time are stored when the endpoint accepts a request at `now`; false while gated."
function _gate!(ep::_Endpoint, now::Float64)
    lock(ep.lock) do
        now < ep.next_ts && return false
        ep.next_ts = now + ep.interval
        return true
    end
end

"Route `req` to its endpoint, validate it and fire the endpoint event on the engine bus."
function _handle(engine::Engine, req::HTTP.Request)
    uri = HTTP.URI(req.target)
    path = strip(uri.path, '/')
    same_path = lock(() -> filter(ep -> ep.path == path, collect(values(_ENDPOINTS))), _LOCK)
    isempty(same_path) && return _reply_error(404, "not found")
    idx = findfirst(ep -> ep.method == req.method, same_path)
    idx === nothing && return _reply_error(405, "method not allowed")
    ep = same_path[idx]
    if ep.token !== nothing && get(HTTP.queryparams(uri), "token", nothing) != ep.token
        @warn "HTTP request rejected: invalid token" endpoint = ep.name
        return _reply_error(401, "unauthorized")
    end
    payload = _parse_payload(req)
    if payload === nothing
        @warn "HTTP payload rejected: not a JSON object or form data" endpoint = ep.name
        return _reply_error(400, "bad payload")
    end
    HA_Core.link_ok!(_link_name(ep.name); kind = :message)
    _gate!(ep, time()) || return _reply(200, Dict("status" => "accepted"))
    fire_event!(engine, "http_" * ep.name, payload)
    return _reply(200, Dict("status" => "accepted"))
end

# =============================================================================
# SERVER
# =============================================================================

"The running server, or `nothing`."
const SERVER = Ref{Union{HTTP.Server,Nothing}}(nothing)

"True between `start!` and the stop of the server; a restart after `stop!` must not revive the old supervisor."
const _ACTIVE = Ref(false)

"Generation of the supervisor; a supervisor of an older generation ends."
const _GEN = Ref(0)

"""
Start the HTTP server and keep it running: when it cannot bind or stops by itself, bind again with a growing delay. The
server stops when the engine event bus closes.

# Arguments
- `engine::Engine`: engine whose event bus receives the endpoint events.

# Keywords
- `host::AbstractString`: address to listen on.
- `port::Integer`: port to listen on.
- `retry::Real`: seconds before the first new attempt, default `5`; the delay doubles per failure.
- `retry_max::Real`: largest delay in seconds, default `60`.
- `retry_stable::Real`: seconds the server must run before the delay starts again at `retry`, default `30`.

# Returns
The server, or `nothing` when the first attempt to bind failed and the retries continue in the background.
"""
function start!(engine::Engine; host::AbstractString, port::Integer, retry::Real = 5.0, retry_max::Real = 60.0, retry_stable::Real = 30.0)
    _ACTIVE[] && error("HTTP listen server already started")
    # `host` may be written as a URL (http://0.0.0.0); the server needs the bare address
    host = replace(strip(String(host)), r"^https?://"i => "", r"/+$" => "")
    isempty(host) && error("HttpListen requires a non-empty host")
    backoff = HA_Core.BackoffUtil.Backoff(; initial = retry, max = max(retry_max, retry))
    _ACTIVE[] = true
    gen = (_GEN[] += 1)
    server = _bind(engine, host, Int(port))
    Threads.@spawn _supervise(engine, host, Int(port), backoff, Float64(retry_stable), gen, server)
    return server
end

"Bind the server, or log why not and return `nothing`."
function _bind(engine::Engine, host::String, port::Int)
    try
        server = HTTP.serve!(req -> _handle(engine, req), host, port; verbose = false)
        SERVER[] = server
        @info "HTTP listen started" host = host port = port
        return server
    catch e
        @warn "HTTP listen cannot start" host = host port = port exception = e
        return nothing
    end
end

"""
Watch the server and bind it again with a growing delay until the generation changes or the event bus closes.

# Arguments
- `engine::Engine`: engine whose event bus keeps the supervisor alive.
- `host::String`, `port::Int`: address to bind.
- `backoff`: delay policy between bind attempts.
- `stable::Float64`: seconds of good service after which the delay starts again.
- `gen::Int`: generation of this supervisor.
- `server`: the server that is already running, or `nothing`.
"""
function _supervise(engine::Engine, host::String, port::Int, backoff::HA_Core.BackoffUtil.Backoff, stable::Float64, gen::Int, server::Union{HTTP.Server,Nothing})
    alive() = _GEN[] == gen && isopen(engine.events)
    while alive()
        started = time()
        server === nothing && (server = _bind(engine, host, port))
        if server !== nothing
            while alive() && isopen(server)
                sleep(0.5)
            end
            alive() && @warn "HTTP listen server stopped by itself" host = host port = port
            SERVER[] === server && (SERVER[] = nothing)
            try
                close(server)
            catch
            end
            server = nothing
        end
        alive() || break
        time() - started >= stable && HA_Core.BackoffUtil.reset_backoff!(backoff)
        HA_Core.BackoffUtil.backoff_wait(backoff, alive)
    end
    # The engine stopped: release the port and allow a new start.
    if _GEN[] == gen
        _GEN[] += 1
        _ACTIVE[] = false
    end
    return nothing
end

"Close the server and stop the supervisor."
function stop!(server::HTTP.Server)
    SERVER[] === server || return nothing
    SERVER[] = nothing
    _GEN[] += 1
    _ACTIVE[] = false
    close(server)
    return nothing
end

"Start the HTTP server from configured integration values."
function start_integration!(engine, config)
    haskey(config, "port") || error("Missing required configuration: [integrations.http_listen].port")
    for key in ("retry", "retry_max", "retry_stable")
        haskey(config, key) || error("Missing required configuration: [integrations.http_listen].$key")
    end
    options = Dict{Symbol,Any}(Symbol(k) => config[k] for k in ("retry", "retry_max", "retry_stable") if haskey(config, k))
    start!(engine; host = String(get(config, "host", "0.0.0.0")), port = Int(config["port"]), options...)
end

HA_Core.register_integration_startup!("http_listen", start_integration!)

end # module HttpListen
