"""
Outbound HTTP calls for apps, as plain functions and as pipeline steps.

Self-contained apart from the `Step*` modules: it needs no engine and keeps no state, so it is load-only and has no startup hook.
`request` sends one HTTP request and returns the decoded response; `fetch_http` (in `StepHttpCall`) wraps it as a step that puts the
response in the run.

A response is decoded as JSON when possible and kept as text otherwise. JSON comes back as plain `Dict{String,Any}`,
`Vector{Any}`, numbers, strings, booleans and `nothing` (JSON `null`), never as lazy `JSON3` objects.
A status of 300 or more, a timeout and a connection failure throw; redirects are followed.
By default a request is tried once: an app that polls tries again at its next interval. A `GET` can ask for `retries`
extra attempts after a connection failure, a timeout, a 5xx status or 429 (it honours `Retry-After`), with a wait that doubles
from `retry_delay`. A host that fails to connect or answer `fail_after` calls in a row is skipped at once for a growing window
(`retry` seconds, doubling per further failure up to `retry_max`), so a dead service does not hold every callback for the
full timeout; one answer ends the window. `fail_after = 0` turns the window off.

# Usage
```julia
function on_weather(app, data)
    s = StepBase.PipelineState(nothing)
    StepBase.section(s) do
        HttpCall.StepHttpCall.fetch_http(; state = s, url = "https://api.open-meteo.com/v1/forecast", query = ["latitude" => 51.12, "longitude" => 3.67], timeout = 8)
        StepBuffer.dict_get(; state = s, key = "current")
    end
    s.stop == StepBase.OK || @error("Weather: \$(s.msg)")
end
```

# Functions
- `request`: send one request and return `(; status, data, is_json)`.
- `StepHttpCall.fetch_http`: a step that fetches a URL into `data` and `buffer` of a pipeline run.
- `_decode`, `_plain`: internal helpers that turn a response body into plain Julia values.
- `_check_host`, `_host_failed!`, `_host_ok!`: internal per-host failure window.
"""
module HttpCall

using HTTP
using JSON3

import ..StepBase, ..StepConversion, ..StepTolerance, ..StepRegex, ..StepBuffer
import ..HA_Core

# =============================================================================
# HOST FAILURE WINDOW
# =============================================================================

"""
Failure state of one host.

# Fields
- `failures::Int`: calls in a row that got no answer.
- `block_until::Float64`: time before which calls to the host fail at once.
"""
mutable struct _Host
    failures::Int
    block_until::Float64
end

"Failure window per host and port, see `_Host`; every access holds `_HOSTS_LOCK`."
const _HOSTS = Dict{String,_Host}()

"Lock for every access to `_HOSTS`."
const _HOSTS_LOCK = ReentrantLock()

"Host and port of `url`, the key of the failure window."
function _host_key(url::AbstractString)
    uri = HTTP.URI(String(url))
    return string(uri.host, ":", uri.port)
end

"Throw while the window of the host is open."
function _check_host(key::String)
    wait = lock(_HOSTS_LOCK) do
        h = get(_HOSTS, key, nothing)
        h === nothing ? 0.0 : h.block_until - time()
    end
    wait > 0 && HA_Core.link_state!(_link_name(key), :backoff)
    wait > 0 && error("HttpCall host $key is unreachable, next attempt in $(round(wait; digits = 1)) s")
    return nothing
end

"Name of the link of a host in the link health; only a host that failed has one."
_link_name(key::AbstractString) = string("http_call:", key)

"Count a call that got no answer; from the `fail_after`th in a row the window opens at `retry` seconds and doubles per further failure up to `retry_max`."
function _host_failed!(key::String, fail_after::Integer, retry::Real, retry_max::Real, message::AbstractString)
    lock(_HOSTS_LOCK) do
        h = get!(() -> _Host(0, 0.0), _HOSTS, key)
        h.failures += 1
        h.failures >= fail_after && (h.block_until = time() + min(retry * 2.0^(h.failures - fail_after), retry_max))
    end
    HA_Core.link_fail!(_link_name(key), message)
    return nothing
end

"Forget the failures of a host that answered, and its link."
function _host_ok!(key::String)
    lock(_HOSTS_LOCK) do
        delete!(_HOSTS, key)
    end
    HA_Core.link_remove!(_link_name(key))
    return nothing
end

# =============================================================================
# REQUESTS
# =============================================================================

"Return `x` as plain Julia values: `JSON3.Object` becomes `Dict{String,Any}` and `JSON3.Array` becomes `Vector{Any}`."
_plain(x::JSON3.Object) = Dict{String,Any}(String(k) => _plain(v) for (k, v) in pairs(x))
_plain(x::JSON3.Array) = Any[_plain(v) for v in x]
_plain(x) = x

"Decode a response body: `(value, true)` for JSON and `(text, false)` for anything else."
function _decode(text::AbstractString)
    try
        return _plain(JSON3.read(text)), true
    catch
        return String(text), false
    end
end

"""
Send one HTTP request and return the decoded response.

# Arguments
- `method::AbstractString`: `"GET"`, `"POST"`, `"PUT"`, `"PATCH"` or `"DELETE"`.
- `url::AbstractString`: URL without the query string when `query` is used.

# Keywords
- `query`: query parameters, a vector of pairs (keeps the order and may repeat a key) or a `Dict`.
- `headers`: request headers as pairs.
- `json`: payload that is sent as JSON; only for `POST`, `PUT` and `PATCH`.
- `timeout::Real=10`: seconds for connecting and for the whole request.
- `retries::Integer=0`: extra attempts of a `GET` after a connection failure, a timeout, a 5xx status or 429; other methods must keep `0`.
- `retry_delay::Real=1`: seconds before the first extra attempt; doubles per attempt.
- `fail_after::Integer=3`: calls in a row without an answer before the host is skipped at once; `0` turns this off.
- `retry::Real=5`: seconds the host is skipped after that; doubles per further failure.
- `retry_max::Real=120`: largest skip time in seconds.
- `attempts::Union{Nothing,Base.RefValue{Int}}=nothing`: receives the number of attempts made, also when the request fails.
# Returns
`(; status, data, is_json)`: the status code, the decoded body and whether it was JSON.
"""
function request(
    method::AbstractString,
    url::AbstractString;
    query = nothing,
    headers = Pair{String,String}[],
    json = nothing,
    timeout::Real = 10,
    retries::Integer = 0,
    retry_delay::Real = 1,
    fail_after::Integer = 3,
    retry::Real = 5,
    retry_max::Real = 120,
    attempts::Union{Nothing,Base.RefValue{Int}} = nothing,
)
    timeout > 0 || error("HttpCall timeout must be above 0")
    retries >= 0 || error("HttpCall retries must not be negative")
    fail_after >= 0 || error("HttpCall fail_after must not be negative")
    retry > 0 && retry_max >= retry || error("HttpCall retry must be above 0 and retry_max not below retry")
    verb = uppercase(String(method))
    verb in ("GET", "POST", "PUT", "PATCH", "DELETE") || error("Unsupported HTTP method: $method")
    retries == 0 || verb == "GET" || error("HttpCall retries are only for GET")
    json === nothing || verb in ("POST", "PUT", "PATCH") || error("HttpCall $verb does not send a payload")
    hdrs = Pair{String,String}[String(k) => String(v) for (k, v) in headers]
    options = (; headers = hdrs, connect_timeout = timeout, request_timeout = timeout, retries = 0)
    query === nothing || (options = merge(options, (; query)))
    if json !== nothing
        any(p -> lowercase(first(p)) == "content-type", hdrs) || push!(hdrs, "Content-Type" => "application/json")
        options = merge(options, (; body = JSON3.write(json)))
    end
    key = _host_key(url)
    breaker = fail_after > 0
    breaker && _check_host(key)
    for attempt = 0:retries
        attempts === nothing || (attempts[] = attempt + 1)
        try
            response = HTTP.request(verb, String(url); options...)
            breaker && _host_ok!(key)
            data, is_json = _decode(String(copy(response.body)))
            return (; status = Int(response.status), data, is_json)
        catch e
            status = e isa HTTP.StatusError ? e.status : 0
            # A status below 500 means the host answered.
            breaker && status != 0 && status < 500 && _host_ok!(key)
            if attempt == retries || !(status == 0 || status == 429 || status >= 500)
                breaker && status == 0 && _host_failed!(key, fail_after, retry, retry_max, sprint(showerror, e))
                rethrow()
            end
            delay = Float64(retry_delay) * 2.0^attempt
            if status == 429
                after = tryparse(Float64, HTTP.header(e.response, "Retry-After", ""))
                after === nothing || (delay = min(after, 30.0))
            end
            sleep(delay)
        end
    end
end

include("step_http_call.jl")

end # module HttpCall
