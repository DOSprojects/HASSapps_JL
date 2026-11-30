"""
MQTT client module, built on the engine event bus.

Self-contained: it only uses the public engine API (`fire_event!`, `Engine.events`) and keeps its single client and its
topic registry in module variables. An app registers a topic filter, and every accepted message on it becomes the event
`"mqtt_<name>"`, so apps react with a normal `TrigEvent("mqtt_<name>")`. The step `StepMqtt.write_data` publishes the data of a run. The module connects to the broker in the
background and reconnects with a growing delay (`retry` doubling up to `retry_max`); the registered topics are subscribed again after every reconnect.

The event data holds `"topic"` (the topic of the message) and `"payload"` (the payload as text).

# Configuration
```toml
[integrations.mqtt]
client_host = "mosquitto"
client_port = 1883
client_user = "user"           # optional
client_password = "secret"     # optional
client_id = "hassapps_jl"      # optional, must be unique at the broker
retry = 5.0                    # seconds before the first reconnect attempt, doubles per failure
retry_max = 60.0               # largest reconnect delay in seconds
retry_stable = 30.0            # seconds a connection must last before the delay starts again at retry
keep_alive = 30                # optional, seconds; also how fast a lost connection is noticed
```

# Usage
An app owns its topics: it adds them in `initialize!` and removes them in `terminate!`.
```julia
function initialize!(app::MyApp)
    Mqtt.add_topic!("p1"; topic = "emon01/dev/p1_raw", interval = 15, accept = (topic, payload) -> length(payload) > 1100)
    add_handle!(app, "p1", TrigEvent("mqtt_p1"), on_p1)             # on_p1(app, data) gets "topic" and "payload"
end
terminate!(::MyApp) = Mqtt.delete_topic!("p1")
```

# Messages
`accept(topic, payload)` runs first and drops a message when it returns `false`; a dropped message does not start the
`interval` gate, so a bad message cannot block the next good one. `interval` is the minimum number of seconds between
two accepted messages of that topic.

# Files
This module is one file plus `step_mqtt.jl` with the pipeline step. `MQTTClient` is precompiled in the Linux image only, see the Docker installation page.
"""
module Mqtt

import MQTTClient

import ..HA_Core
import ..Engine, ..fire_event!
import ..StepBase

# =============================================================================
# TOPICS
# =============================================================================

"""
One registered topic filter with its accept function and its rate gate. Mutable because the gate keeps its next allowed time.

# Fields
- `name::String`: Topic name, used in the event name.
- `filter::String`: MQTT topic filter, may use `+` and `#`.
- `interval::Float64`: Minimum seconds between accepted messages.
- `accept::Union{Function,Nothing}`: `(topic, payload) -> Bool`; `nothing` accepts everything.
- `next_ts::Float64`: Time of the next accepted message.
- `lock::ReentrantLock`: Protects `next_ts`.
"""
mutable struct _Topic
    name::String
    filter::String
    interval::Float64
    accept::Union{Function,Nothing}
    next_ts::Float64
    lock::ReentrantLock
end

"Registered topics by name; every access holds `_LOCK`."
const _TOPICS = Dict{String,_Topic}()

"Lock for every access to `_TOPICS`."
const _LOCK = ReentrantLock()

"True and the next allowed time are stored when the topic accepts a message at `now`; false while gated."
function _gate!(t::_Topic, now::Float64)
    lock(t.lock) do
        now < t.next_ts && return false
        t.next_ts = now + t.interval
        return true
    end
end

"""
Subscribe to `t` on `client`. The callback runs in the receive loop of the client, so it must never throw: an error
there would end the connection.
"""
function _subscribe(client::MQTTClient.Client, engine::Engine, t::_Topic)
    MQTTClient.subscribe(client, t.filter, (topic, payload) -> _on_message(engine, t, topic, payload); qos = MQTTClient.QOS_0)
    return nothing
end

"Check, gate and forward one message as the event `\"mqtt_<name>\"`; errors are logged and never propagate."
function _on_message(engine::Engine, t::_Topic, topic::AbstractString, payload::Vector{UInt8})
    try
        isopen(engine.events) || return nothing
        HA_Core.link_ok!("mqtt"; kind = :message)
        text = String(payload)
        t.accept === nothing || Base.invokelatest(t.accept, String(topic), text) || return nothing
        _gate!(t, time()) || return nothing
        fire_event!(engine, "mqtt_" * t.name, Dict{String,Any}("topic" => String(topic), "payload" => text))
    catch e
        @error "MQTT message handling failed" topic = topic exception = (e, catch_backtrace())
    end
    return nothing
end

"""
Register the topic `name` and subscribe to it, now when connected and otherwise after the next connect. Registering the
same name again replaces the earlier registration (an app reload). Accepted messages fire the event `"mqtt_<name>"`.

# Arguments
- `name::AbstractString`: topic name, used in the event name.

# Keywords
- `topic::AbstractString`: MQTT topic filter, may use `+` and `#`.
- `interval::Real`: minimum seconds between accepted messages, default `0`.
- `accept::Union{Function,Nothing}`: `(topic, payload) -> Bool`, checked before the interval gate; default accepts all.
"""
function add_topic!(name::AbstractString; topic::AbstractString, interval::Real = 0, accept::Union{Function,Nothing} = nothing)
    interval >= 0 || error("Mqtt topic $name interval must not be negative")
    MQTTClient.filter_wildcard_len_check(String(topic))
    t = _Topic(String(name), String(topic), Float64(interval), accept, 0.0, ReentrantLock())
    lock(_LOCK) do
        for other in values(_TOPICS)
            other.name != t.name && other.filter == t.filter &&
                error("Mqtt topic $name uses filter $(t.filter), already used by $(other.name)")
        end
        old = get(_TOPICS, t.name, nothing)
        _TOPICS[t.name] = t
        c = CLIENT[]
        if c !== nothing && c.conn !== nothing && MQTTClient.isconnected(c.conn)
            old !== nothing && old.filter != t.filter && MQTTClient.unsubscribe(c.conn, old.filter)
            _subscribe(c.conn, c.engine, t)
        end
    end
    return nothing
end

"Remove the topic `name` and unsubscribe from it; unknown names are ignored."
function delete_topic!(name::AbstractString)
    lock(_LOCK) do
        t = pop!(_TOPICS, String(name), nothing)
        c = CLIENT[]
        if t !== nothing && c !== nothing && c.conn !== nothing && MQTTClient.isconnected(c.conn)
            try
                MQTTClient.unsubscribe(c.conn, t.filter)
            catch e
                @warn "MQTT unsubscribe failed" topic = t.filter exception = e
            end
        end
    end
    return nothing
end

# =============================================================================
# CLIENT
# =============================================================================

"""
The single MQTT client: broker settings and the connection that is currently up.

# Fields
- `engine::Engine`: Engine that receives the message events.
- `host::String`: Broker host name or address.
- `port::Int`: Broker port.
- `user::String`: User name; empty = anonymous.
- `password::String`: Password; never log it.
- `client_id::String`: Client ID at the broker.
- `backoff::HA_Core.BackoffUtil.Backoff`: Delay policy between reconnect attempts.
- `stable::Float64`: Seconds a connection must stay up before the delay starts again at its first value.
- `keep_alive::Int`: MQTT keep-alive in seconds.
- `running::Bool`: False once `stop!` was called.
- `conn::Union{MQTTClient.Client,Nothing}`: Current connection; `nothing` while disconnected.
- `task::Union{Task,Nothing}`: Task that connects and reconnects.
"""
mutable struct Client
    engine::Engine
    host::String
    port::Int
    user::String
    password::String
    client_id::String
    backoff::HA_Core.BackoffUtil.Backoff
    stable::Float64
    keep_alive::Int
    running::Bool
    conn::Union{MQTTClient.Client,Nothing}
    task::Union{Task,Nothing}
end

"The client started with [`start!`](@ref), or `nothing`."
const CLIENT = Ref{Union{Client,Nothing}}(nothing)

"Return whether the client is connected to the broker."
function connected()
    c = CLIENT[]
    return c !== nothing && c.conn !== nothing && MQTTClient.isconnected(c.conn)
end

"""
Open one connection, subscribe the registered topics and stay until the connection ends or `stop!` is called.

# Arguments
- `c::Client`: client with the broker settings.
"""
function _connect_once(c::Client)
    settings = MQTTClient.MakeConnection(
        c.host,
        c.port;
        client_id = c.client_id,
        keep_alive = c.keep_alive,
        user = MQTTClient.User(c.user, c.password),
    )
    client, connection = settings
    result = MQTTClient.connect(client, connection)
    result isa Exception && throw(result)
    lock(_LOCK) do
        for t in values(_TOPICS)
            _subscribe(client, c.engine, t)
        end
        c.conn = client
    end
    HA_Core.link_state!("mqtt", :up; kind = :message)
    @info "MQTT connected" host = c.host port = c.port
    while c.running && MQTTClient.isconnected(client)
        sleep(0.2)
    end
    lock(_LOCK) do
        c.conn === client && (c.conn = nothing)
    end
    if MQTTClient.isconnected(client)
        try
            MQTTClient.disconnect(client)
        catch e
            @warn "MQTT disconnect failed" exception = e
        end
    end
    c.running && HA_Core.link_state!("mqtt", :down; kind = :message, error = "connection lost")
    c.running && @warn "MQTT connection lost" host = c.host port = c.port
    return nothing
end

"""
Connect, and reconnect with a growing delay (`c.backoff`), until `stop!`. The delay starts again after a connection that
stayed up for `c.stable` seconds.

# Arguments
- `c::Client`: client with the broker settings.
"""
function _run(c::Client)
    HA_Core.link_state!("mqtt", :down; kind = :message)
    while c.running
        started = time()
        try
            _connect_once(c)
        catch e
            c.running && @warn "MQTT connection failed" host = c.host port = c.port exception = e
            c.running && HA_Core.link_fail!("mqtt", sprint(showerror, e); kind = :message)
        end
        time() - started >= c.stable && HA_Core.BackoffUtil.reset_backoff!(c.backoff)
        HA_Core.link_reconnect!("mqtt"; kind = :message)
        HA_Core.BackoffUtil.backoff_wait(c.backoff, () -> c.running)
    end
    return nothing
end

"""
Connect to the broker in the background. There is one client; starting a second one is an error. The client stops by
itself when the engine event bus closes (`stop_engine!`), or earlier with [`stop!`](@ref).

# Arguments
- `engine::Engine`: engine that receives the message events.

# Keywords
- `host::AbstractString`: broker host name or address; a leading `http://` is ignored.
- `port::Integer`: broker port.
- `user::AbstractString`: user name, default anonymous.
- `password::AbstractString`: password.
- `client_id::AbstractString`: client ID, default `"hassapps_jl"`; two clients with one ID disconnect each other.
- `retry::Real`: seconds before the first reconnect attempt, default `5`; the delay doubles per failed attempt.
- `retry_max::Real`: largest reconnect delay in seconds, default `60`.
- `retry_stable::Real`: seconds a connection must stay up before the delay starts again at `retry`, default `30`.
- `keep_alive::Integer`: MQTT keep-alive in seconds, default `30`; a lost connection is noticed within about this time.

# Returns
The [`Client`](@ref).
"""
function start!(engine::Engine; host::AbstractString, port::Integer, user::AbstractString = "", password::AbstractString = "", client_id::AbstractString = "hassapps_jl", retry::Real = 5.0, retry_max::Real = 60.0, retry_stable::Real = 30.0, keep_alive::Integer = 30)
    CLIENT[] === nothing || error("MQTT client already started")
    bare = replace(strip(String(host)), r"^[a-z]+://"i => "", r"/+$" => "")
    isempty(bare) && error("Mqtt requires a non-empty host")
    keep_alive > 0 || error("Mqtt keep_alive must be positive")
    c = Client(engine, bare, Int(port), String(user), String(password), String(client_id), HA_Core.BackoffUtil.Backoff(; initial = retry, max = max(retry_max, retry)), Float64(retry_stable), Int(keep_alive), true, nothing, nothing)
    CLIENT[] = c
    c.task = Threads.@spawn _run(c)
    Threads.@spawn begin
        while c.running && isopen(engine.events)
            sleep(0.5)
        end
        stop!(c)
    end
    return c
end

"""
Disconnect from the broker and stop reconnecting.

# Arguments
- `c::Client`: MQTT client.
"""
function stop!(c::Client)
    c.running || return nothing
    c.running = false
    c.task === nothing || wait(c.task)
    HA_Core.link_remove!("mqtt")
    CLIENT[] === c && (CLIENT[] = nothing)
    return nothing
end

"""
Publish `payload` to `topic`. Throws when the client is not connected.

# Arguments
- `topic::AbstractString`: topic to publish to; wildcards are not allowed.
- `payload`: text or bytes.

# Keywords
- `retain::Bool=false`: ask the broker to keep the message.
- `qos::Integer=0`: quality of service, 0, 1 or 2; 1 and 2 wait for the acknowledgement.
"""
function publish(topic::AbstractString, payload; retain::Bool = false, qos::Integer = 0)
    c = CLIENT[]
    client = c === nothing ? nothing : c.conn
    (client === nothing || !MQTTClient.isconnected(client)) && error("MQTT is not connected")
    0 <= qos <= 2 || error("Mqtt qos must be 0, 1 or 2")
    level = (MQTTClient.QOS_0, MQTTClient.QOS_1, MQTTClient.QOS_2)[qos+1]
    MQTTClient.publish(client, String(topic), payload; retain = retain, qos = level)
    HA_Core.link_ok!("mqtt"; kind = :message)
    return nothing
end

# =============================================================================
# STARTUP
# =============================================================================

"""
Start the MQTT client from the integration configuration.

# Arguments
- `engine`: engine that receives the message events.
- `config`: `[integrations.mqtt]` table with `client_host`, `client_port`, `retry`, `retry_max` and `retry_stable` (required); optional `client_user`, `client_password`,
  `client_id` and `keep_alive`.
"""
function start_integration!(engine, config)
    for key in ("client_host", "client_port", "retry", "retry_max", "retry_stable")
        haskey(config, key) || error("Missing required configuration: [integrations.mqtt].$key")
    end
    options = Dict{Symbol,Any}()
    for (key, option) in (("client_user", :user), ("client_password", :password), ("client_id", :client_id), ("retry", :retry), ("retry_max", :retry_max), ("retry_stable", :retry_stable), ("keep_alive", :keep_alive))
        haskey(config, key) && (options[option] = config[key])
    end
    start!(engine; host = String(config["client_host"]), port = Int(config["client_port"]), options...)
end

HA_Core.register_integration_startup!("mqtt", start_integration!)

include("step_mqtt.jl")

end # module Mqtt
