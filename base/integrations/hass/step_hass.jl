"""
Hass pipeline steps.

Steps for `Hass` sections that write and read Home Assistant entities. A step
takes keyword arguments only, like the steps of the `Step*` modules: `step(; id, state, stoptype = ERROR)`. The client comes from `Hass.client()`, so apps pass none.
A missing entity or a value of the wrong type ends the run with `stoptype`; use `StepBase.section` to isolate that.
The set steps leave the value of the run (`data`) unchanged.

Steps:
- `set_sensor`: write `data` as the state of an entity; the attributes known to Home Assistant are kept.
- `set_sensor_attr`: write `data["state"]` and the attributes in `data["attr"]` of an entity.
- `set_binary_sensor`: write a `Bool` `data` as `"on"` or `"off"`.
- `set_refresh`: write the seconds since the previous run of the step for that entity; the first run only stores the time.
- `set_timestamp`: write `data` as the timestamp sensor of a source and its refresh sensor.
- `get_sensor`: replace `data` with the cached state string of an entity.
- `get_sensor_attr`: replace `data` with `Dict("state" => ..., "attr" => ...)` of an entity, the counterpart of `set_sensor_attr`.
- `run_service`: call a Home Assistant service; a response of the service replaces `data`.
- `eval_template`: replace `data` with the value of a template expression.
- `list_entities`: replace `data` with the entity IDs of an integration (platform).
- `get_sensors_attr`: replace `data` with `Dict(id => Dict("state" => ..., "attr" => ...))` for a vector of entity IDs; unknown entities are left out.
- `read_history`: replace `data` with the state history of entities.
"""

# =============================================================================
# MODULE StepHass
# =============================================================================

module StepHass

# =============================================================================
# IMPORTS
# =============================================================================

import ..StepBase
import ..client, ..entity_exists, ..entity_state, ..set_state, ..call_service, ..template_value, ..get_history, ..HassError

# =============================================================================
# EXPORTS
# =============================================================================

export set_sensor, set_sensor_attr, set_binary_sensor, set_refresh, set_timestamp, get_sensor, get_sensor_attr, get_sensors_attr, run_service, eval_template, list_entities, read_history

# =============================================================================
# TYPES
# =============================================================================

"Time of the previous run of each [`set_refresh`](@ref) step, by entity ID; every access holds `_REFRESH_LOCK`."
const _LAST_REFRESH = Dict{String,Float64}()
const _REFRESH_LOCK = ReentrantLock()

# =============================================================================
# STEPS
# =============================================================================

"Return the stop that ends a run when `id` is not known to Home Assistant."
_missing_entity(id::AbstractString, action::AbstractString, stoptype::StepBase.StopType) =
    StepBase.PipelineStop("Entity $id not found for $action", stoptype)

"""
Write `data` as the state of the entity `id`, converted to a string. Attributes are merged as in [`set_state`](@ref).
A `data` without value (`nothing`, a `null` from a web service) stops the run with `SILENT` and leaves the entity alone.

# Keywords
- `id::AbstractString`: entity ID, e.g. `"sensor.pws_out_temp"`.
- `state::StepBase.PipelineState`: the run state, `data` is written.
- `stoptype::StepBase.StopType=ERROR`: stop type when the entity is not known to Home Assistant.
"""
function set_sensor(; id::AbstractString, state::StepBase.PipelineState, stoptype::StepBase.StopType = StepBase.ERROR)
    state.data === nothing && throw(StepBase.PipelineStop("No value for $id", StepBase.SILENT))
    c = client()
    entity_exists(c, id) || throw(_missing_entity(id, "sensor update", stoptype))
    set_state(c, id, state.data)
    return nothing
end

"""
Write `data["state"]` and the attributes in `data["attr"]` of the entity `id`, merged as in [`set_state`](@ref).
Without a `"state"` value the state of the entity stays as it is and only the attributes change.

# Keywords
- `id::AbstractString`: entity ID, e.g. `"sensor.ometeo_clouds"`.
- `state::StepBase.PipelineState`: the run state, `data` is written.
- `stoptype::StepBase.StopType=ERROR`: stop type when `data` is no dictionary or the entity is not known to Home Assistant.
"""
function set_sensor_attr(; id::AbstractString, state::StepBase.PipelineState, stoptype::StepBase.StopType = StepBase.ERROR)
    state.data isa AbstractDict ||
        throw(StepBase.PipelineStop("set_sensor_attr needs a dictionary with \"state\" and \"attr\", got $(repr(state.data))", stoptype))
    c = client()
    entity_exists(c, id) || throw(_missing_entity(id, "sensor update", stoptype))
    value = get(state.data, "state", nothing)
    value === nothing && (value = entity_state(c, id).state)
    set_state(c, id, value; attributes = get(state.data, "attr", Dict{String,Any}()))
    return nothing
end

"""
Write a `Bool` `data` as `"on"` or `"off"` to the entity `id`. Other values stop the run, so put `to_bool` first.

# Keywords
- `id::AbstractString`: entity ID, e.g. `"binary_sensor.door"`.
- `state::StepBase.PipelineState`: the run state, `data` is written.
- `stoptype::StepBase.StopType=ERROR`: stop type when `data` is no `Bool` or the entity is not known to Home Assistant.
"""
function set_binary_sensor(; id::AbstractString, state::StepBase.PipelineState, stoptype::StepBase.StopType = StepBase.ERROR)
    state.data isa Bool ||
        throw(StepBase.PipelineStop("set_binary_sensor needs a Bool, got $(repr(state.data)); use to_bool first", stoptype))
    c = client()
    entity_exists(c, id) || throw(_missing_entity(id, "binary_sensor update", stoptype))
    set_state(c, id, state.data ? "on" : "off")
    return nothing
end

"""
Replace `data` with the seconds since this step last ran for the entity `id` and write it as the state of `id`.
The first run after a start only stores the time and stops the run with `SILENT`.

# Keywords
- `id::AbstractString`: entity ID, e.g. `"sensor.pws_refresh"`.
- `state::StepBase.PipelineState`: the run state, `data` is replaced.
- `stoptype::StepBase.StopType=ERROR`: stop type when the entity is not known to Home Assistant.
"""
function set_refresh(; id::AbstractString, state::StepBase.PipelineState, stoptype::StepBase.StopType = StepBase.ERROR)
    now_ts = time()
    previous = lock(_REFRESH_LOCK) do
        old = get(_LAST_REFRESH, id, nothing)
        _LAST_REFRESH[id] = now_ts
        old
    end
    previous === nothing && throw(StepBase.PipelineStop("First refresh of $id", StepBase.SILENT))
    state.data = round(now_ts - previous; digits = 1)
    return set_sensor(; id, state, stoptype)
end

"""
Write `data` to `<prefix>_timestamp` and the seconds since the previous run to `<prefix>_refresh`.
The first run writes the timestamp and stops the refresh with `SILENT`.

# Keywords
- `prefix::AbstractString`: entity ID without suffix, e.g. `"sensor.pws"`.
- `state::StepBase.PipelineState`: the run state, `data` is kept.
- `stoptype::StepBase.StopType=ERROR`: stop type when an entity is not known to Home Assistant.
"""
function set_timestamp(; prefix::AbstractString, state::StepBase.PipelineState, stoptype::StepBase.StopType = StepBase.ERROR)
    set_sensor(; id = "$(prefix)_timestamp", state, stoptype)
    data = state.data
    try
        set_refresh(; id = "$(prefix)_refresh", state, stoptype)
    finally
        state.data = data
    end
    return nothing
end

"""
Replace `data` with the cached state string of the entity `id`.

# Keywords
- `id::AbstractString`: entity ID, e.g. `"sensor.temp"`.
- `state::StepBase.PipelineState`: the run state, `data` is replaced.
- `stoptype::StepBase.StopType=ERROR`: stop type when the entity is not known to Home Assistant.
"""
function get_sensor(; id::AbstractString, state::StepBase.PipelineState, stoptype::StepBase.StopType = StepBase.ERROR)
    entity = entity_state(client(), id)
    entity === nothing && throw(_missing_entity(id, "sensor read", stoptype))
    state.data = entity.state
    return nothing
end

"""
Replace `data` with `Dict("state" => ..., "attr" => ...)` of the entity `id`, from the cache. The attributes are a copy.
The result has the shape [`set_sensor_attr`](@ref) writes.

# Keywords
- `id::AbstractString`: entity ID, e.g. `"sensor.temp"`.
- `state::StepBase.PipelineState`: the run state, `data` is replaced.
- `stoptype::StepBase.StopType=ERROR`: stop type when the entity is not known to Home Assistant.
"""
function get_sensor_attr(; id::AbstractString, state::StepBase.PipelineState, stoptype::StepBase.StopType = StepBase.ERROR)
    entity = entity_state(client(), id)
    entity === nothing && throw(_missing_entity(id, "sensor read", stoptype))
    state.data = Dict{String,Any}("state" => entity.state, "attr" => deepcopy(entity.attributes))
    return nothing
end

"""
Replace `data` with `Dict(id => Dict("state" => ..., "attr" => ...))` for several entities, from the cache. The attributes are copies.
Without `ids`, `data` must be a vector of entity IDs, e.g. from [`list_entities`](@ref). Entities that are not known to Home Assistant are left
out of the result, so compare the keys with the IDs when every entity is required. An invalid `ids` or `data` stops the run with `stoptype`.

# Keywords
- `state::StepBase.PipelineState`: the run state, `data` is replaced.
- `stoptype::StepBase.StopType=ERROR`: stop type when `ids` or `data` is not a vector of entity IDs.
- `ids=nothing`: vector of entity IDs; `nothing` uses `data`.
"""
function get_sensors_attr(; state::StepBase.PipelineState, stoptype::StepBase.StopType = StepBase.ERROR, ids = nothing)
    list = ids === nothing ? state.data : ids
    list isa AbstractVector{<:AbstractString} || throw(StepBase.PipelineStop("Entity IDs must be a vector of strings, got $(typeof(list))", stoptype))
    c = client()
    result = Dict{String,Any}()
    for id in list
        entity = entity_state(c, id)
        entity === nothing && continue
        result[id] = Dict{String,Any}("state" => entity.state, "attr" => deepcopy(entity.attributes))
    end
    state.data = result
    return nothing
end

"""
Call the Home Assistant service `"domain/service"`. When the service returns a response, it replaces `data`; otherwise `data` is unchanged.
A failed call stops the run with `stoptype` and the reason of Home Assistant as message.

# Keywords
- `service::AbstractString`: `"domain/service"`, e.g. `"input_number/set_value"`.
- `state::StepBase.PipelineState`: the run state, `data` is replaced by a response.
- `stoptype::StepBase.StopType=ERROR`: stop type when the call fails.
- `entity_id=nothing`, `target=nothing`: what the service acts on, see [`call_service`](@ref).
- `service_data::AbstractDict=Dict()`: the service data, e.g. `Dict("value" => 3)`; `nothing` values are dropped.
- `timeout=nothing`: seconds to wait for the reply; `nothing` uses the client timeout.
"""
function run_service(;
    service::AbstractString,
    state::StepBase.PipelineState,
    stoptype::StepBase.StopType = StepBase.ERROR,
    entity_id = nothing,
    target = nothing,
    service_data::AbstractDict = Dict{String,Any}(),
    timeout = nothing,
)
    data = (Symbol(k) => v for (k, v) in service_data)
    result = try
        call_service(client(), service; entity_id, target, timeout, data...)
    catch e
        e isa HassError || rethrow()
        throw(StepBase.PipelineStop("Service $service failed: $(e.message)", stoptype))
    end
    result isa AbstractDict && haskey(result, "response") && (state.data = result["response"])
    return nothing
end

"""
Replace `data` with the value of a Home Assistant template expression, as a native value (number, `Bool`, `String`, list, `Dict`).
Pass values through `variables` instead of building them into the text. A failed request stops the run with `stoptype`.

# Keywords
- `expression::AbstractString`: template expression, e.g. `"states('sensor.x')"`.
- `state::StepBase.PipelineState`: the run state, `data` is replaced.
- `stoptype::StepBase.StopType=ERROR`: stop type when the request fails.
- `variables=nothing`: values passed to the template, e.g. `Dict("dev" => id)`.
"""
function eval_template(; expression::AbstractString, state::StepBase.PipelineState, stoptype::StepBase.StopType = StepBase.ERROR, variables = nothing)
    state.data = try
        template_value(client(), expression; variables)
    catch e
        e isa HassError || rethrow()
        throw(StepBase.PipelineStop("Template failed: $(e.message)", stoptype))
    end
    return nothing
end

"""
Replace `data` with the entity IDs of one Home Assistant integration (platform), e.g. `"mypyllant"`, as a `Vector{String}`.
A failed request, or a platform without entities (usually a wrong platform name), stops the run with `stoptype`.

# Keywords
- `platform::AbstractString`: integration name as in the entity registry.
- `state::StepBase.PipelineState`: the run state, `data` is replaced.
- `stoptype::StepBase.StopType=ERROR`: stop type when the request fails or the platform has no entities.
"""
function list_entities(; platform::AbstractString, state::StepBase.PipelineState, stoptype::StepBase.StopType = StepBase.ERROR)
    ids = try
        template_value(client(), "integration_entities(platform)"; variables = Dict("platform" => platform))
    catch e
        e isa HassError || rethrow()
        throw(StepBase.PipelineStop("Entity list of $platform failed: $(e.message)", stoptype))
    end
    ids isa AbstractVector && !isempty(ids) || throw(StepBase.PipelineStop("No entities for platform $platform", stoptype))
    state.data = String[string(id) for id in ids]
    return nothing
end

"""
Replace `data` with the state history of one or more entities, one list per entity, as returned by Home Assistant.
A failed request or an invalid entity ID stops the run with `stoptype`.

# Keywords
- `ids=nothing`: one entity ID or a vector of them; `nothing` returns all entities.
- `state::StepBase.PipelineState`: the run state, `data` is replaced.
- `stoptype::StepBase.StopType=ERROR`: stop type when the request fails or an entity ID is invalid.
- `days=nothing`: look back this many days from `end_time` (default now); replaces `start_time`.
- `start_time=nothing`, `end_time=nothing`: `DateTime` (taken as UTC) or ISO 8601 string with an offset.
- `minimal_response=nothing`, `no_attributes=nothing`, `significant_changes_only=nothing`: reduce the answer, see [`get_history`](@ref).
"""
function read_history(;
    ids = nothing,
    state::StepBase.PipelineState,
    stoptype::StepBase.StopType = StepBase.ERROR,
    days = nothing,
    start_time = nothing,
    end_time = nothing,
    minimal_response = nothing,
    no_attributes = nothing,
    significant_changes_only = nothing,
)
    state.data = try
        get_history(client(), ids; days, start_time, end_time, minimal_response, no_attributes, significant_changes_only)
    catch e
        e isa Union{HassError,ArgumentError} || rethrow()
        throw(StepBase.PipelineStop("History failed: $(e isa HassError ? e.message : e.msg)", stoptype))
    end
    return nothing
end

end # module StepHass
