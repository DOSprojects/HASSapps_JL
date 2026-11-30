"""
Home Assistant plugin, built on the engine event bus.

Self-contained: it only uses the public engine API (`fire_event!`, `Engine.events`) and keeps its single client in a module variable, so nothing here is added to the engine types or registry.

One websocket per client: authenticate, subscribe to events, wait until Home Assistant is `RUNNING`, load all states into a local cache, then keep the cache current from `state_changed` events.
The client reconnects with a growing delay (`retry` to `retry_max`) and reloads the cache each time.

# Events fired on the engine bus
Every Home Assistant event is fired under its own `event_type` with the Home Assistant event data plus `"metadata"` (`origin`, `time_fired`, `context`).
`"state_changed"` also has `"entity"`, `"old"` and `"new"` (state strings, so core `TrigState` works) and `"old_state"` and `"new_state"` ([`EntityState`](@ref) or `nothing`, with attributes).
`"plugin_started"` (cache loaded and one REST call made as warm-up, data has `"metadata"` = the Home Assistant config) and `"plugin_stopped"` (connection lost) tell an app when to start and stop working.

# Usage
```julia
Hass.start!(engine; url="http://ha:8123", token=ENV["HA_TOKEN"])      # once, e.g. in HASSapp.jl

function initialize!(app::MyApp)
    ha = Hass.client()
    S = Hass.services(ha)
    Hass.entity_state(ha, "sensor.temp").state
    S.light.turn_on(entity_id="light.kitchen", brightness=120)
    S.notify.notify(message="Hello")
end
```

# Files
`types.jl` types and helpers, `connection.jl` websocket, events, reconnect, start and stop, `step_hass.jl` Home Assistant steps. The client functions (cache reads, services, REST and templates) are in this file.
"""

# =============================================================================
# MODULE DEFINITION
# =============================================================================
module Hass

# =============================================================================
# IMPORTS
# =============================================================================
# Standard library imports
using HTTP
using JSON3
import Dates
# Local library imports
import ..HA_Core
import ..StepBase, ..StepConversion, ..StepTolerance, ..StepRegex, ..StepBuffer
import ..Engine, ..fire_event!
# Local imports
include("types.jl")
include("connection.jl")

# =============================================================================
# CLIENT API
# =============================================================================
# Functions that act on a `Client`; apps call them qualified on the client from `Hass.client()`, e.g. `Hass.entity_state(ha, id)`. Nothing is exported.
# - Cache reads (no network call): `is_connected`, `entity_state`, `entity_states_cache`, `entity_exists`, `config`, `service_defs`.
# - Services and websocket actions: `services`, `call_service`, `fire_event`, `call_ws`, `ping`.
# - REST: `rest`, `set_state`, `remove_entity`, `get_history`, `get_logbook`.
# - Templates: `render_template`, `template_value`.
# - Helpers of these functions, not meant for apps: `_response_flag`, `_iso`, `_period`, `_merged_attributes`.
# Cache reads return data kept current by the connection (see `connection.jl`). Websocket and REST calls throw
# `HassError` on failure. Entity IDs are checked before they are used in a request path.

# -----------------------------------------------------------------------------
# Cache reads (no network call)
# -----------------------------------------------------------------------------

"""
Return whether the websocket is up and the cache loaded.

# Arguments
- `c::Client`: Home Assistant client.
"""
is_connected(c::Client) = c.connected

"""
Return the cached [`EntityState`](@ref) of `id`, or `nothing`.

# Arguments
- `c::Client`: Home Assistant client.
- `id::AbstractString`: entity ID.
"""
entity_state(c::Client, id::AbstractString) = lock(() -> get(c.cache, id, nothing), c.lock)

"""
Return all cached states as `id => EntityState`.

# Arguments
- `c::Client`: Home Assistant client.

# Keywords
- `domain::Union{AbstractString,Nothing}=nothing`: only entities of this domain, e.g. `"light"`.
"""
entity_states_cache(c::Client; domain::Union{AbstractString,Nothing} = nothing) = lock(
    () -> filter(p -> domain === nothing || startswith(p.first, domain * "."), c.cache),
    c.lock,
)

"""
Return whether the entity exists, in the cache or, with `remote=true`, in Home Assistant itself.

# Arguments
- `c::Client`: Home Assistant client.
- `id::AbstractString`: entity ID.

# Keywords
- `remote::Bool=false`: ask Home Assistant instead of the cache.
"""
function entity_exists(c::Client, id::AbstractString; remote::Bool = false)
    check_entity(id)
    remote || return lock(() -> haskey(c.cache, id), c.lock)
    try
        rest(c, "GET", "api/states/$id")
        return true
    catch e
        e isa HassError && e.code == "404" && return false
        rethrow()
    end
end

"""
Return a copy of the Home Assistant config as last fetched (version, time zone, `state`, ...).

# Arguments
- `c::Client`: Home Assistant client.
"""
config(c::Client) = lock(() -> deepcopy(c.config), c.lock)

"""
Return a copy of the service definitions as last fetched: domain => service => details.

# Arguments
- `c::Client`: Home Assistant client.
"""
service_defs(c::Client) = lock(() -> deepcopy(c.defs), c.lock)

# -----------------------------------------------------------------------------
# Services
# -----------------------------------------------------------------------------

"""
All services of a client; `getproperty` returns the [`ServiceDomain`](@ref) of a domain.

# Fields
- `c::Client`: Home Assistant client.
"""
struct Services
    c::Client
end

"""
The services of one domain; `getproperty` returns a function that calls the service.

# Fields
- `c::Client`: Home Assistant client.
- `domain::Symbol`: Service domain, e.g. `:light`.
"""
struct ServiceDomain
    c::Client
    domain::Symbol
end

"""
Return every Home Assistant service as a call: `S = Hass.services(ha)`, then
`S.light.turn_on(entity_id="light.kitchen", brightness=120)`, `S.notify.notify(message="Hello")`,
`S.homeassistant.turn_off(entity_id="switch.x")`. Keywords are passed to [`call_service`](@ref). The domains
and services come from Home Assistant, so tab completion lists them.

# Arguments
- `c::Client`: Home Assistant client.
"""
services(c::Client) = Services(c)

Base.getproperty(s::Services, domain::Symbol) = ServiceDomain(getfield(s, :c), domain)
Base.propertynames(s::Services, ::Bool = false) =
    Tuple(Symbol.(sort!(collect(keys(service_defs(getfield(s, :c)))))))

Base.getproperty(d::ServiceDomain, service::Symbol) =
    (; kw...) -> call_service(getfield(d, :c), "$(getfield(d, :domain))/$service"; kw...)
Base.propertynames(d::ServiceDomain, ::Bool = false) = Tuple(
    Symbol.(
        sort!(
            collect(
                keys(
                    get(
                        service_defs(getfield(d, :c)),
                        string(getfield(d, :domain)),
                        Dict{String,Any}(),
                    ),
                ),
            ),
        ),
    ),
)

"""
Return the `response` flag for a service call: set when the service must return a response, and when it may
return one unless the caller chose.

# Arguments
- `c::Client`: Home Assistant client.
- `domain`: service domain.
- `service`: service name.
- `requested`: the caller's choice, or `nothing`.
"""
function _response_flag(c::Client, domain, service, requested)
    info = lock(
        () -> get(get(c.defs, domain, Dict{String,Any}()), service, Dict{String,Any}()),
        c.lock,
    )
    resp = get(info, "response", nothing)
    resp isa Dict || return requested
    get(resp, "optional", true) === false && return true
    return requested === nothing ? true : requested
end

"""
Call `"domain/service"`. Extra keywords are the service data (`nothing` values are dropped). `return_response` is
set automatically for services that return a response. Throws [`HassError`](@ref) on failure.

# Arguments
- `c::Client`: Home Assistant client.
- `service::AbstractString`: `"domain/service"`.

# Keywords
- `target=nothing`: target of the call, e.g. `Dict("entity_id" => ...)`.
- `entity_id=nothing`: shorthand for `target=Dict("entity_id" => ...)`.
- `return_response=nothing`: ask for a response; `nothing` lets the service definition decide.
- `timeout=nothing`: seconds to wait for the reply; `nothing` uses the client timeout.
- `data...`: service data.

# Returns
The result, which holds the `"response"` when one was requested.
"""
function call_service(c::Client, service::AbstractString; target = nothing, entity_id = nothing, return_response = nothing, timeout = nothing, data...)
    parts = split(service, '/'; limit = 2)
    length(parts) == 2 ||
        throw(ArgumentError("Service must look like \"domain/service\": $service"))
    payload = Dict{String,Any}(
        "type" => "call_service",
        "domain" => parts[1],
        "service" => parts[2],
    )
    sdata = Dict{String,Any}(string(k) => v for (k, v) in data if v !== nothing)
    isempty(sdata) || (payload["service_data"] = sdata)
    flag = _response_flag(c, parts[1], parts[2], return_response)
    flag === nothing || (payload["return_response"] = flag)
    if target !== nothing
        payload["target"] = target
    elseif entity_id !== nothing
        payload["target"] = Dict("entity_id" => entity_id)
    end
    return command(c, payload; timeout = timeout === nothing ? c.timeout : timeout)
end

"""
Fire an event in Home Assistant: `fire_event(c, "my_event"; key=value)`.

# Arguments
- `c::Client`: Home Assistant client.
- `event::AbstractString`: event type.

# Keywords
- `data...`: event data.
"""
fire_event(c::Client, event::AbstractString; data...) = command(
    c,
    Dict{String,Any}(
        "type" => "fire_event",
        "event_type" => event,
        "event_data" => Dict{String,Any}(string(k) => v for (k, v) in data),
    ),
)

"""
Send any websocket message, e.g. `call_ws(c, Dict("type" => "get_panels"))`; `id` is added.

# Arguments
- `c::Client`: Home Assistant client.
- `payload::AbstractDict`: message to send.

# Keywords
- `timeout=nothing`: seconds to wait for the reply; `nothing` uses the client timeout.

# Returns
The result of the reply.
"""
call_ws(c::Client, payload::AbstractDict; timeout = nothing) = command(
    c,
    Dict{String,Any}(string(k) => v for (k, v) in pairs(payload));
    timeout = timeout === nothing ? c.timeout : timeout,
)

"""
Measure the round trip time to Home Assistant.

# Arguments
- `c::Client`: Home Assistant client.

# Keywords
- `timeout::Real=1.0`: seconds to wait for the reply.

# Returns
The round trip time in seconds.
"""
function ping(c::Client; timeout::Real = 1.0)
    t0 = time()
    command(c, Dict{String,Any}("type" => "ping"); timeout)
    return time() - t0
end

# -----------------------------------------------------------------------------
# REST
# -----------------------------------------------------------------------------

"""
Call the Home Assistant REST API with the access token.

# Arguments
- `c::Client`: Home Assistant client.
- `method::String`: HTTP method.
- `path::AbstractString`: path below the base URL, e.g. `"api/states/sensor.x"`.

# Keywords
- `query=nothing`: query parameters; `nothing` values are dropped.
- `body=nothing`: value sent as JSON.
- `timeout::Real=10.0`: connect and read timeout in seconds.

# Returns
The parsed JSON when the reply is JSON, otherwise the body text. Throws [`HassError`](@ref) on an HTTP error status.
"""
function rest(c::Client, method::String, path::AbstractString; query = nothing, body = nothing, timeout::Real = 10.0)
    url = rstrip(c.url, '/') * "/" * lstrip(path, '/')
    if query !== nothing
        q = Dict(string(k) => v for (k, v) in pairs(query) if v !== nothing)
        isempty(q) || (url *= "?" * HTTP.URIs.escapeuri(q))
    end
    headers = ["Authorization" => "Bearer $(c.token)"]
    body === nothing || push!(headers, "Content-Type" => "application/json")
    wait = c.rest_block_until - time()
    wait > 0 && throw(HassError("not_connected", "Home Assistant REST paused for $(ceil(Int, wait)) s after: $(c.rest_error)"))
    try
        r = HTTP.request(
            method,
            url,
            headers,
            body === nothing ? UInt8[] : JSON3.write(body);
            read_idle_timeout = ceil(Int, timeout),
            connect_timeout = ceil(Int, timeout),
        )
        HA_Core.BackoffUtil.reset_backoff!(c.rest_backoff)
        HA_Core.link_ok!("hass:rest"; kind = :request)
        startswith(HTTP.header(r, "Content-Type", ""), "application/json") ?
        parse_msg(r.body) : String(r.body)
    catch e
        if e isa HTTP.StatusError
            HA_Core.link_ok!("hass:rest"; kind = :request)
            throw(HassError(string(e.status), "HTTP $method $path failed"))
        end
        # A dead Home Assistant would otherwise hold every caller for the full timeout.
        delay = HA_Core.BackoffUtil.next_delay!(c.rest_backoff)
        c.rest_block_until = time() + delay
        c.rest_error = "$method $path: " * first(sprint(showerror, e), 200)
        HA_Core.link_fail!("hass:rest", c.rest_error; kind = :request)
        @warn "Home Assistant REST call failed, calls paused for $(round(delay; digits = 1)) s: $(c.rest_error)"
        rethrow()
    end
end

"""
Write a state to Home Assistant through the REST API. Like AppDaemon, the cached attributes of the entity are kept and
`attributes` are merged into them, so an update with only a value keeps the unit and device class. The cache updates
when Home Assistant reports the change. The entity is not restored after a Home Assistant restart.

# Arguments
- `c::Client`: Home Assistant client.
- `id::AbstractString`: entity ID.
- `state`: new state; converted to a string.

# Keywords
- `attributes=Dict()`: attributes to set; they override cached attributes of the same name.
- `replace::Bool=false`: send only `attributes` and drop the cached ones.
"""
function set_state(c::Client, id::AbstractString, state; attributes = Dict{String,Any}(), replace::Bool = false)
    check_entity(id)
    return rest(
        c,
        "POST",
        "api/states/$id";
        body = Dict("state" => string(state), "attributes" => _merged_attributes(c, id, attributes, replace)),
    )
end

"Return the attributes to send for `id`: the cached ones with `attributes` on top, or only `attributes` with `replace`."
function _merged_attributes(c::Client, id::AbstractString, attributes, replace::Bool)
    new = Dict{String,Any}(string(k) => v for (k, v) in attributes)
    replace && return new
    old = lock(() -> get(c.cache, id, nothing), c.lock)
    old === nothing && return new
    return merge(old.attributes, new)
end

"""
Delete an entity in Home Assistant through the REST API.

# Arguments
- `c::Client`: Home Assistant client.
- `id::AbstractString`: entity ID.
"""
function remove_entity(c::Client, id::AbstractString)
    check_entity(id)
    return rest(c, "DELETE", "api/states/$id")
end

"Format a time for the REST API: strings pass through, a `DateTime` is taken as UTC."
_iso(x::AbstractString) = String(x)
_iso(x::Dates.AbstractDateTime) =
    Dates.format(Dates.DateTime(x), "yyyy-mm-ddTHH:MM:SS") * "+00:00"

"""
Return `(start_time, end_time)`; `days` counts back from `end_time` (default now) and replaces `start_time`.

# Arguments
- `start_time`: start of the period, or `nothing`.
- `end_time`: end of the period, or `nothing`.
- `days`: number of days to look back, or `nothing`.
"""
function _period(start_time, end_time, days)
    days === nothing && return start_time, end_time
    end_time === nothing && (end_time = Dates.now(Dates.UTC))
    end_time isa Dates.AbstractDateTime ||
        throw(ArgumentError("end_time must be a DateTime when days is used"))
    return end_time - Dates.Day(days), end_time
end

"""
Return the state history from `/api/history/period`, one list per entity.

# Arguments
- `c::Client`: Home Assistant client.
- `ids=nothing`: one entity ID or a vector; `nothing` returns all entities.

# Keywords
- `days=nothing`: look back this many days from `end_time` (default now); replaces `start_time`.
- `start_time=nothing`: `DateTime` (taken as UTC) or ISO 8601 string with an offset.
- `end_time=nothing`: same formats as `start_time`.
- `minimal_response=nothing`: return only changed states and times.
- `no_attributes=nothing`: leave out attributes.
- `significant_changes_only=nothing`: return only significant state changes.
"""
function get_history(c::Client, ids::Union{AbstractString,AbstractVector{<:AbstractString},Nothing} = nothing; days = nothing, start_time = nothing, end_time = nothing, minimal_response = nothing, no_attributes = nothing, significant_changes_only = nothing)
    list = ids isa AbstractString ? [ids] : ids
    list === nothing || foreach(check_entity, list)
    start_time, end_time = _period(start_time, end_time, days)
    path =
        "api/history/period" *
        (start_time === nothing ? "" : "/" * HTTP.URIs.escapeuri(_iso(start_time)))
    return rest(
        c,
        "GET",
        path;
        query = (
            filter_entity_id = list === nothing ? nothing : join(list, ","),
            end_time = end_time === nothing ? nothing : _iso(end_time),
            minimal_response = minimal_response,
            no_attributes = no_attributes,
            significant_changes_only = significant_changes_only,
        ),
    )
end

"""
Return the logbook entries from `/api/logbook`.

# Arguments
- `c::Client`: Home Assistant client.
- `id=nothing`: only this entity; `nothing` returns all.

# Keywords
- `days=nothing`, `start_time=nothing`, `end_time=nothing`: time range as in [`get_history`](@ref).
"""
function get_logbook(c::Client, id = nothing; days = nothing, start_time = nothing, end_time = nothing)
    id === nothing || check_entity(id)
    start_time, end_time = _period(start_time, end_time, days)
    path =
        "api/logbook" *
        (start_time === nothing ? "" : "/" * HTTP.URIs.escapeuri(_iso(start_time)))
    return rest(
        c,
        "GET",
        path;
        query = (entity = id, end_time = end_time === nothing ? nothing : _iso(end_time)),
    )
end

# -----------------------------------------------------------------------------
# Templates
# -----------------------------------------------------------------------------

"""
Render a Home Assistant template and return the text.

# Arguments
- `c::Client`: Home Assistant client.
- `template::AbstractString`: template text.

# Keywords
- `variables=nothing`: values passed to the template.
"""
function render_template(c::Client, template::AbstractString; variables = nothing)
    body = Dict{String,Any}("template" => template)
    variables === nothing || (body["variables"] = variables)
    return rest(c, "POST", "api/template"; body)
end

"""
Evaluate a template expression and return it as a native value (number, `Bool`, `String`, list, `Dict`).
Pass values through `variables` instead of building them into the text:
`template_value(c, "device_entities(dev)"; variables=Dict("dev" => id))`, `template_value(c, "states('sensor.x')")`.

# Arguments
- `c::Client`: Home Assistant client.
- `expression::AbstractString`: template expression.

# Keywords
- `variables=nothing`: values passed to the template.
"""
template_value(c::Client, expression::AbstractString; variables = nothing) =
    parse_msg(render_template(c, "{{ ($expression) | tojson }}"; variables))

include("step_hass.jl")

# =============================================================================
# STARTUP
# =============================================================================

"""
Start the Home Assistant connection from the integration configuration.

# Arguments
- `engine`: engine that receives the Home Assistant events.
- `config`: `[integrations.hass]` table with `url`, `token`, `retry`, `retry_max`, `retry_stable` (seconds) and a `monitor` table with `sensor` (all required); optional `port`, `events` (list of event types),
  `timeout` and `refresh` (seconds), and `monitor.command` (the `input_text` entity for monitor commands).
"""
function start_integration!(engine, config)
    for key in ("retry", "retry_max", "retry_stable")
        haskey(config, key) || error("Missing required configuration: [integrations.hass].$key")
    end
    url = String(config["url"])
    port = get(config, "port", nothing)
    port === nothing || (url = string(rstrip(url, '/'), ":", port))
    options = Dict{Symbol,Any}(Symbol(k) => config[k] for k in ("timeout", "retry", "retry_max", "retry_stable", "refresh") if haskey(config, k))
    haskey(config, "events") && (options[:events] = String.(config["events"]))
    monitor = get(config, "monitor", Dict{String,Any}())
    haskey(monitor, "sensor") || error("Missing required configuration: [integrations.hass.monitor].sensor")
    options[:monitor_sensor] = String(monitor["sensor"])
    haskey(monitor, "command") && (options[:monitor_command] = String(monitor["command"]))
    start!(engine; url = url, token = String(config["token"]), options...)
end

HA_Core.register_integration_startup!("hass", start_integration!)

end # module Hass
