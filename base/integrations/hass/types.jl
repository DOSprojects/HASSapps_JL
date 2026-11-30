"""
Hass types.

Types and shared helpers of the Home Assistant client. Nothing here talks to Home Assistant; `connection.jl` and `hass.jl` build on it.

Types:
- [`HassError`](@ref): the one exception of the module. Its `code` is the Home Assistant error code, an HTTP status, or `"timeout"`, `"disconnected"` or `"not_connected"`. Stack traces are not logged for it (see `HA_Core.log_backtrace`).
- [`EntityState`](@ref): snapshot of one entity (ID, state, attributes, change times), built from the JSON Home Assistant sends. Its attributes are shared with the cache, do not modify them.
- `Conn`: one websocket connection with its pending requests and message ID counter. A reconnect creates a new `Conn`, so requests and tasks of the old one end on their own.
- [`Client`](@ref): the single client with the entity cache, config, service definitions, settings and current `Conn`. Created by `start!`; its lock protects the cache, config and definitions. The access token lives here and is never logged or shown.

Helpers:
- `plain` and `parse_msg` turn JSON3 values into plain `Dict`s and `Vector`s, so callers never see JSON3 types.
- `check_entity` accepts only the Home Assistant entity ID format, because IDs end up in URL paths.
- `ws_url` derives the websocket URL from the base URL.
- `emit` fires an engine event, unless the event bus is closed.
- `CLIENT` holds the one client of the module.
"""

# =============================================================================
# TYPES
# =============================================================================

"""
Error reported by Home Assistant or by the connection (`code` `\"timeout\"`, `\"disconnected\"`, `\"not_connected\"`, HTTP status, ...).

# Fields
- `code::String`: Error code.
- `message::String`: Error description.
"""
struct HassError <: Exception
    code::String
    message::String
end

Base.showerror(io::IO, e::HassError) = print(io, "HassError(", e.code, "): ", e.message)

# The error says what failed; the stack trace only shows the module internals.
HA_Core.log_backtrace(::HassError) = false

"""
Snapshot of one entity. `attributes` is shared with the cache, do not modify it.

# Fields
- `id::String`: Entity ID.
- `state::String`: State value.
- `attributes::Dict{String,Any}`: Entity attributes.
- `last_changed::String`: Time of the last state change.
- `last_updated::String`: Time of the last state or attribute update.
"""
struct EntityState
    id::String
    state::String
    attributes::Dict{String,Any}
    last_changed::String
    last_updated::String
end

EntityState(d::AbstractDict) = EntityState(
    d["entity_id"],
    string(d["state"]),
    d["attributes"],
    get(d, "last_changed", ""),
    get(d, "last_updated", ""),
)

"""
One websocket connection. A reconnect makes a new `Conn`, so requests and tasks of the old one end on their own.

# Fields
- `ws::Any`: WebSocket.
- `lock::ReentrantLock`: Protects `pending` and `next_id`.
- `pending::Dict{Int,Channel{Any}}`: Requests waiting for a reply, by message ID.
- `next_id::Int`: Last message ID used.
- `alive::Bool`: False once the connection ended.
- `setup_task::Union{Task,Nothing}`: Background setup task for this connection.
"""
mutable struct Conn
    ws::Any
    lock::ReentrantLock
    pending::Dict{Int,Channel{Any}}
    next_id::Int
    alive::Bool
    setup_task::Union{Task,Nothing}
end

Conn(ws) = Conn(ws, ReentrantLock(), Dict{Int,Channel{Any}}(), 0, true, nothing)

"""
Home Assistant client with entity cache, configuration, service definitions, and one WebSocket connection.

Create with [`start!`](@ref).

# Fields
- `engine::Engine`: Engine that receives events.
- `url::String`: Home Assistant base URL.
- `token::String`: Long-lived access token; never log it.
- `event_types::Union{Vector{String},Nothing}`: Event types to subscribe to; `nothing` = all.
- `timeout::Float64`: Seconds to wait for a reply.
- `retry::Float64`: First delay in seconds before a reconnect; it grows with every failed attempt (see `backoff`).
- `refresh::Float64`: Seconds between cache refreshes; 0 = off.
- `lock::ReentrantLock`: Protects the cache, config and definitions.
- `cache::Dict{String,EntityState}`: Entity states by ID.
- `config::Dict{String,Any}`: Home Assistant configuration.
- `defs::Dict{String,Any}`: Service definitions.
- `conn::Union{Conn,Nothing}`: Current connection.
- `connected::Bool`: Websocket is up and the cache is loaded.
- `running::Bool`: False once stopped.
- `task::Union{Task,Nothing}`: Connection task.
- `monitor_sensor::String`: Entity that shows the app monitor status; empty = off.
- `monitor_command::String`: `input_text` entity whose value runs monitor commands; empty = off.
- `backoff::HA_Core.BackoffUtil.Backoff`: Delay policy of the reconnect loop.
- `stable::Float64`: Seconds a connection must stay up before the reconnect delay starts again at `retry`.
- `rest_backoff::HA_Core.BackoffUtil.Backoff`: Delay policy of the REST calls after a connect failure or timeout.
- `rest_block_until::Float64`: Time before which REST calls fail at once; 0 = open.
- `rest_error::String`: Short description of the failure that closed the REST calls.
- `n_reconnect::Int`: Reconnect attempts since the start.
"""
mutable struct Client
    engine::Engine
    url::String
    token::String
    event_types::Union{Vector{String},Nothing}
    timeout::Float64
    retry::Float64
    refresh::Float64
    lock::ReentrantLock
    cache::Dict{String,EntityState}
    config::Dict{String,Any}
    defs::Dict{String,Any}
    conn::Union{Conn,Nothing}
    connected::Bool
    running::Bool
    task::Union{Task,Nothing}
    monitor_sensor::String
    monitor_command::String
    backoff::HA_Core.BackoffUtil.Backoff
    stable::Float64
    rest_backoff::HA_Core.BackoffUtil.Backoff
    rest_block_until::Float64
    rest_error::String
    n_reconnect::Int

    Client(engine, url, token, event_types, timeout, retry, refresh) = new(
        engine,
        url,
        token,
        event_types,
        timeout,
        retry,
        refresh,
        ReentrantLock(),
        Dict{String,EntityState}(),
        Dict{String,Any}(),
        Dict{String,Any}(),
        nothing,
        false,
        true,
        nothing,
        "",
        "",
        HA_Core.BackoffUtil.Backoff(; initial = retry, max = max(60.0, retry)),
        30.0,
        HA_Core.BackoffUtil.Backoff(; initial = 2.0, max = 30.0),
        0.0,
        "",
        0,
    )
end

Base.show(io::IO, c::Client) =
    print(io, "Hass.Client(", c.url, ", connected=", c.connected, ")")

"The one client of this module."
const CLIENT = Ref{Union{Client,Nothing}}(nothing)

# =============================================================================
# HELPERS
# =============================================================================

"""
Convert JSON3 objects and arrays to plain `Dict{String,Any}` and `Vector{Any}` so callers never see JSON3 types.

# Arguments
- `x`: parsed JSON value.
"""
plain(x::AbstractDict) = Dict{String,Any}(string(k) => plain(v) for (k, v) in pairs(x))
plain(x::AbstractVector) = Any[plain(v) for v in x]
plain(x) = x

"""
Parse a raw websocket message into a plain `Dict`.

# Arguments
- `raw`: message text or bytes.
"""
parse_msg(raw) = plain(JSON3.read(raw))

"""
Return `entity` when it has the Home Assistant ID format. Entity IDs end up in a URL path, so nothing else is
accepted; throws `ArgumentError` otherwise.

# Arguments
- `entity::AbstractString`: entity ID.
"""
function check_entity(entity::AbstractString)
    occursin(r"^[a-z0-9_]+\.[a-z0-9_]+$", entity) ||
        throw(ArgumentError("Invalid entity id: $entity"))
    return entity
end

"""
Return the websocket URL of the client.

# Arguments
- `c::Client`: Home Assistant client.
"""
ws_url(c::Client) = replace(rstrip(c.url, '/'), r"^http" => "ws") * "/api/websocket"

"""
Fire an engine event unless the event bus is closed.

# Arguments
- `c::Client`: Home Assistant client.
- `name::String`: event name.
- `data::Dict{String,Any}`: event data.
"""
emit(c::Client, name::String, data::Dict{String,Any}) =
    isopen(c.engine.events) && fire_event!(c.engine, name, data)
