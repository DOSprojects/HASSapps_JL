"""
Dummy Home Assistant connector.

An in-memory stand-in for Home Assistant, for tests and for apps that run without a real connection (see `example2.jl`). It keeps states and attributes for configured entities and can produce random values for them.

Contents:
- `LibHassSim`: the connector with its entities, states, attributes, random number generator and connection state.
- `get_state`, `get_states`: read the state of one entity or of all.
- `set_state!`: write a state with optional attributes; the `on_change` callback gets `(entity, old, new, attrs)`.
- `randomize!`: give every configured entity a new random value that fits its domain (`random_value`).
- `connect!`, `disconnect!`, `isconnected`: simulate the connection; the `on_connection` callback gets `up`.
- `configured_entities`: the entity IDs the connector knows.

Requests to an entity that is not configured, or while disconnected, are explicit errors.
"""
module HassSim

using Random

export LibHassSim,
    get_state,
    get_states,
    set_state!,
    randomize!,
    configured_entities,
    isconnected,
    connect!,
    disconnect!

# =============================================================================
# TYPES
# =============================================================================

"""
In-memory Home Assistant connector used by tests and simulation apps.

# Fields
- `entities::Dict{String,Symbol}`: Entity ID => domain.
- `states::Dict{String,Any}`: Current values by entity ID.
- `attributes::Dict{String,Dict{String,Any}}`: Attributes by entity ID.
- `rng::AbstractRNG`: Source of random values.
- `on_change::Union{Nothing,Function}`: Called as `on_change(entity, old, new, attrs)`.
- `connected::Bool`: Whether requests are served.
- `on_connection::Union{Nothing,Function}`: Called as `on_connection(up)` on a change.
"""
mutable struct LibHassSim
    entities::Dict{String,Symbol}
    states::Dict{String,Any}
    attributes::Dict{String,Dict{String,Any}}
    rng::AbstractRNG
    on_change::Union{Nothing,Function}
    connected::Bool
    on_connection::Union{Nothing,Function}
end

"""
Create a dummy connector for configured Home Assistant entities.

`entities` maps entity IDs to Home Assistant domains:

```julia
Dict(
    "sensor.temperature" => :sensor,
    "binary_sensor.motion" => :binary_sensor,
    "light.living_room" => :light,
)
```

With `connected=false` the connector starts down, like Home Assistant that is not reachable yet.
`get_state` and `set_state!` then throw until `connect!`. `on_connection(up::Bool)` is called on every
change, not at construction, so an app can turn it into an event and read initial state on connect.

`on_change(entity, old, new, attrs)` is called when a value changes. `attrs` are the entity's attributes,
set with `set_state!(...; attrs=...)`. An attribute-only change updates `get_state` but calls nothing.

# Arguments
- `entities::AbstractDict`: entity ID => domain.

# Keywords
- `rng::AbstractRNG=Random.default_rng()`: source of random values.
- `on_change::Union{Nothing,Function}=nothing`: called when a value changes.
- `connected::Bool=true`: initial connection state.
- `on_connection::Union{Nothing,Function}=nothing`: called as `on_connection(up)` on a connection change.
"""
function LibHassSim(entities::AbstractDict; rng::AbstractRNG = Random.default_rng(), on_change::Union{Nothing,Function} = nothing, connected::Bool = true, on_connection::Union{Nothing,Function} = nothing)
    configured = Dict{String,Symbol}(
        string(entity_id) => Symbol(replace(string(domain), "-" => "_")) for
        (entity_id, domain) in entities
    )
    return LibHassSim(
        configured,
        Dict{String,Any}(),
        Dict{String,Dict{String,Any}}(),
        rng,
        on_change,
        connected,
        on_connection,
    )
end

LibHassSim(; rng::AbstractRNG = Random.default_rng()) =
    LibHassSim(Dict{String,Symbol}(); rng = rng)

"Return whether the connector can serve requests."
isconnected(connector::LibHassSim) = connector.connected

"Mark the connector connected and call `on_connection(true)` when that is a change."
connect!(connector::LibHassSim) = set_connected!(connector, true)

"Mark the connector disconnected and call `on_connection(false)` when that is a change."
disconnect!(connector::LibHassSim) = set_connected!(connector, false)

"Set the connected flag and call `on_connection(up)` when it changed."
function set_connected!(connector::LibHassSim, up::Bool)
    connector.connected == up && return nothing
    connector.connected = up
    connector.on_connection === nothing || connector.on_connection(up)
    return nothing
end

"Throw an error when the connector is not connected."
require_connected(connector::LibHassSim) =
    connector.connected || error("Home Assistant is not connected")

"Return the configured entity IDs in sorted order."
configured_entities(connector::LibHassSim) = sort!(collect(keys(connector.entities)))

"""Return a random value appropriate for a Home Assistant domain."""
function random_value(connector::LibHassSim, domain::Symbol)
    domain == :binary_sensor && return rand(connector.rng, Bool) ? "on" : "off"
    domain == :sensor && return round(rand(connector.rng) * 100; digits = 2)
    domain in (:light, :switch, :input_boolean, :fan, :lock) &&
        return rand(connector.rng, ("on", "off"))
    domain == :cover && return rand(connector.rng, ("open", "closed"))
    domain == :number && return rand(connector.rng) * 100
    domain == :input_number && return rand(connector.rng) * 100
    domain == :input_select &&
        return rand(connector.rng, ("option_a", "option_b", "option_c"))
    domain == :climate && return rand(connector.rng, 16.0:0.5:28.0)
    domain == :media_player && return rand(connector.rng, ("playing", "paused", "off"))
    return rand(connector.rng, ("on", "off"))
end

"""
Return a random state dictionary for one configured entity.

# Arguments
- `connector::LibHassSim`: connector to read.
- `entity_id::AbstractString`: configured entity ID.
"""
function get_state(connector::LibHassSim, entity_id::AbstractString)
    require_connected(connector)
    id = String(entity_id)
    domain = get(connector.entities, id) do
        error("Entity '$id' is not configured")
    end
    value = get!(connector.states, id) do
        random_value(connector, domain)
    end
    return Dict{String,Any}(
        "entity_id" => id,
        "domain" => String(domain),
        "state" => value,
        "attributes" => copy(get(connector.attributes, id, Dict{String,Any}())),
    )
end

"""Return random state dictionaries for all configured entities."""
function get_states(connector::LibHassSim)
    Dict(
        entity_id => get_state(connector, entity_id) for
        entity_id in configured_entities(connector)
    )
end

"""
Set an entity value, and its attributes when `attrs` is given, and notify the state-change callback.

# Arguments
- `connector::LibHassSim`: connector to change.
- `entity_id::AbstractString`: configured entity ID.
- `value`: new value.

# Keywords
- `attrs::Union{Nothing,AbstractDict}=nothing`: new attributes; `nothing` keeps the old ones.
"""
function set_state!(connector::LibHassSim, entity_id::AbstractString, value; attrs::Union{Nothing,AbstractDict} = nothing)
    require_connected(connector)
    id = String(entity_id)
    haskey(connector.entities, id) || error("Entity '$id' is not configured")
    old = get(connector.states, id, nothing)
    connector.states[id] = value
    attrs === nothing ||
        (connector.attributes[id] = Dict{String,Any}(string(k) => v for (k, v) in attrs))
    old == value ||
        connector.on_change === nothing ||
        connector.on_change(
            id,
            old,
            value,
            copy(get(connector.attributes, id, Dict{String,Any}())),
        )
    return nothing
end

"""Generate and publish new random values for all configured entities."""
function randomize!(connector::LibHassSim)
    for (entity_id, domain) in connector.entities
        set_state!(connector, entity_id, random_value(connector, domain))
    end
    return get_states(connector)
end

end
