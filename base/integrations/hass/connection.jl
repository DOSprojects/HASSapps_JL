"""
Hass connection.

Owns the single websocket to Home Assistant and everything that happens on it.

Lifecycle of one connection (`run` repeats it until `stop!`):
1. `connect_once` opens the websocket, `authenticate` performs the token handshake, and a new `Conn` is made.
2. `setup` runs in its own task, so the receive loop stays free to deliver replies: it subscribes to events,
   waits until Home Assistant reports `RUNNING`, loads config, services and the entity cache, sets
   `connected` and fires `plugin_started`, then keeps the cache fresh with `refresh_loop`.
3. The receive loop passes every message to `on_message`, which completes pending requests (`command`) and
   turns events into engine events (`on_event`, `on_state_changed`).
4. When the socket ends, `disconnect!` fails all waiting requests at once, clears `connected` and fires
   `plugin_stopped`. `run` then waits `retry` seconds and connects again, which reloads the cache.

The app monitor is wired in here too: `publish_monitor` writes the app status to a sensor entity and
`run_monitor_command` runs commands typed into a helper entity (see `start!`).

Entry points: `start!`, `stop!` and `client`. Everything else is internal to the module.
Never log the access token.
"""

# =============================================================================
# REQUESTS
# =============================================================================
"""
Send a websocket request and wait for the reply with the same ID; must not run in the receive task.

# Arguments
- `c::Client`: client with an open connection.
- `payload::Dict{String,Any}`: message to send; the message ID is added.

# Keywords
- `timeout::Real=c.timeout`: seconds to wait for the reply.

# Returns
The `result` field of the reply (`nothing` when absent). Throws `HassError` when not connected, on timeout or when Home Assistant reports an error.
"""
function command(c::Client, payload::Dict{String,Any}; timeout::Real = c.timeout)
    conn = c.conn
    conn === nothing && throw(HassError("not_connected", "Home Assistant is not connected"))
    ch = Channel{Any}(2)
    id = lock(conn.lock) do
        conn.alive || throw(HassError("disconnected", "Home Assistant connection lost"))
        id = (conn.next_id += 1)
        conn.pending[id] = ch
        return id
    end
    timer = Timer(_ -> put!(ch, :timeout), timeout)
    try
        lock(conn.lock) do
            HTTP.WebSockets.send(
                conn.ws,
                JSON3.write(merge(payload, Dict{String,Any}("id" => id))),
            )
        end
        res = take!(ch)
        res === :timeout && throw(
            HassError("timeout", "No reply from Home Assistant for $(payload["type"])"),
        )
        if get(res, "type", "") != "pong" && get(res, "success", false) !== true
            err = get(res, "error", Dict{String,Any}())
            throw(
                HassError(
                    string(get(err, "code", "unknown")),
                    string(get(err, "message", res)),
                ),
            )
        end
        return get(res, "result", nothing)
    finally
        close(timer)
        lock(conn.lock) do
            delete!(conn.pending, id)
        end
    end
end

# =============================================================================
# INCOMING MESSAGES
# =============================================================================

"""
Update the cache from a `state_changed` event and add `entity`, `old` and `new` to the event data.

# Arguments
- `c::Client`: Home Assistant client.
- `data::Dict{String,Any}`: event data; changed in place.
"""
function on_state_changed(c::Client, data::Dict{String,Any})
    id = data["entity_id"]
    old = data["old_state"] === nothing ? nothing : EntityState(data["old_state"])
    new = data["new_state"] === nothing ? nothing : EntityState(data["new_state"])
    lock(c.lock) do
        new === nothing ? delete!(c.cache, id) : (c.cache[id] = new)
    end
    # `entity`, `old`, `new` match the core `state_changed` event so `TrigState` works; the states carry the attributes.
    data["entity"] = id
    data["old"] = old === nothing ? nothing : old.state
    data["new"] = new === nothing ? nothing : new.state
    data["old_state"] = old
    data["new_state"] = new
    if !isempty(c.monitor_command) && id == c.monitor_command && new !== nothing && !isempty(new.state)
        HA_Core._spawn_auxiliary!(c.engine, () -> run_monitor_command(c, new.state))
    end
end

"""
Run a command written to the monitor helper, then clear the helper so the same command can be sent again.

# Arguments
- `c::Client`: Home Assistant client.
- `text::String`: command text, e.g. `app:restart`.
"""
function run_monitor_command(c::Client, text::String)
    try
        HA_Core.health_command!(c.engine, text)
        call_service(c, "input_text/set_value"; entity_id = c.monitor_command, value = "")
    catch e
        @error "Monitor command failed" command = text exception = HA_Core._logged_exception(e, catch_backtrace())
    end
end

"""
Monitor hook: show the app status and the links in the sensor. Nothing is sent while Home Assistant is not connected.

# Arguments
- `c::Client`: Home Assistant client.
- `snapshot::Dict{String,Any}`: monitor snapshot.
"""
function publish_monitor(c::Client, snapshot::Dict{String,Any})
    c.connected || return nothing
    apps = Dict{String,Any}[]
    for row in snapshot["apps"]
        for name in row["names"]
            push!(apps, Dict{String,Any}(
        "name" => name,
        "mstat" => 1,
        "astat" => row["status"] == "running" ? 1 : 0,
        "hb" => row["run"],
        "run" => row["run"],
        "ok" => row["ok"],
        "fail" => row["fail"],
        "retry" => row["retry"],
        "reconn" => row["reconn"],
            ))
        end
    end
    links = Dict{String,Any}[
        Dict{String,Any}(
            "name" => row["name"],
            "state" => row["state"],
            "last_ok" => row["last_ok"],
            "ok" => row["n_ok"],
            "fail" => row["n_fail"],
            "reconn" => row["n_reconnect"],
            "error" => row["last_error"],
        ) for row in snapshot["links"]
    ]
    attributes = Dict{String,Any}(
        "apps" => apps,
        "links" => links,
        "links_down" => count(l -> l["state"] in ("down", "stale"), links),
        "monitor_interval" => snapshot["interval"],
    )
    set_state(c, c.monitor_sensor, snapshot["live"] ? "on" : "off"; attributes, replace = true)
    return nothing
end

"""
Turn a Home Assistant event into an engine event, updating the cache first for `state_changed`.

# Arguments
- `c::Client`: Home Assistant client.
- `ev::Dict{String,Any}`: the `event` part of the message.
"""
function on_event(c::Client, ev::Dict{String,Any})
    type = ev["event_type"]
    data = get(ev, "data", nothing)
    data isa Dict{String,Any} || (data = Dict{String,Any}())
    data["metadata"] = Dict{String,Any}(
        k => ev[k] for
        k in ("origin", "time_fired", "context") if get(ev, k, nothing) !== nothing
    )
    if type == "state_changed"
        on_state_changed(c, data)
    elseif type == "service_registered"
        Threads.@spawn try
            refresh_services!(c)
        catch
        end
    end
    emit(c, type, data)
end

"""
Handle one incoming message: complete the waiting request for a result or pong, pass an event on.

# Arguments
- `c::Client`: Home Assistant client.
- `conn::Conn`: connection the message came from.
- `msg::Dict{String,Any}`: parsed message.
"""
function on_message(c::Client, conn::Conn, msg::Dict{String,Any})
    type = get(msg, "type", "")
    if type == "result" || type == "pong"
        ch = lock(() -> get(conn.pending, msg["id"], nothing), conn.lock)
        ch === nothing || put!(ch, msg)
    elseif type == "event"
        on_event(c, msg["event"])
    end
end

# =============================================================================
# CONNECTION
# =============================================================================

"""
Fetch the Home Assistant config and store it in the client.

# Arguments
- `c::Client`: Home Assistant client.

# Returns
The config, or an empty `Dict` when the reply is not a `Dict`.
"""
function refresh_config!(c::Client)
    cfg = command(c, Dict{String,Any}("type" => "get_config"))
    cfg isa Dict{String,Any} || return Dict{String,Any}()
    lock(() -> c.config = cfg, c.lock)
    return cfg
end

"""
Fetch the service definitions and store them in the client.

# Arguments
- `c::Client`: Home Assistant client.
"""
function refresh_services!(c::Client)
    defs = command(c, Dict{String,Any}("type" => "get_services"))
    defs isa Dict{String,Any} && lock(() -> c.defs = defs, c.lock)
    return nothing
end

"""
Replace the entity state cache with all states from Home Assistant.

# Arguments
- `c::Client`: Home Assistant client.
"""
function load_cache!(c::Client)
    states = command(c, Dict{String,Any}("type" => "get_states"))
    cache = Dict{String,EntityState}(s["entity_id"] => EntityState(s) for s in states)
    lock(() -> c.cache = cache, c.lock)
end

"""
Reload config, services and the cache every `c.refresh` seconds, like AppDaemon, so a missed event cannot leave
them stale. A failed refresh is only logged; a dead connection ends the loop.

# Arguments
- `c::Client`: Home Assistant client.
- `conn::Conn`: connection to keep fresh.
"""
function refresh_loop(c::Client, conn::Conn)
    c.refresh > 0 || return
    while conn.alive
        until = time() + c.refresh
        while conn.alive && time() < until
            sleep(0.5)
        end
        conn.alive || return
        try
            refresh_config!(c)
            refresh_services!(c)
            load_cache!(c)
        catch e
            conn.alive && @warn "Home Assistant refresh failed, retrying in $(c.refresh)s" exception = e
        end
    end
end

"""
Make one `GET api/` call before the client is marked connected and log its duration. The first REST call of a process sets up
the HTTP connection and compiles the HTTP code, which can exceed the connect timeout and pause the REST calls of every app.
A failure is logged and does not stop the setup; the REST pause it opens is cleared by `setup`.

# Arguments
- `c::Client`: Home Assistant client.
"""
function _warm_up_rest!(c::Client)
    started = time()
    try
        rest(c, "GET", "api/")
        @info "Home Assistant REST warm-up" seconds = round(time() - started; digits = 2)
    catch e
        @warn "Home Assistant REST warm-up failed" seconds = round(time() - started; digits = 2) exception = e
    end
    return nothing
end

"""
Prepare a new connection: subscribe to events, wait for `RUNNING`, load config, services and cache, call the REST API once
to warm it up, then mark the client connected. Runs next to the receive loop, which has to stay free to deliver the replies.

# Arguments
- `c::Client`: Home Assistant client.
- `conn::Conn`: new connection.
"""
function setup(c::Client, conn::Conn)
    try
        if c.event_types === nothing
            command(c, Dict{String,Any}("type" => "subscribe_events"))
        else
            for type in c.event_types
                command(
                    c,
                    Dict{String,Any}("type" => "subscribe_events", "event_type" => type),
                )
            end
        end
        cfg = refresh_config!(c)
        while conn.alive && get(cfg, "state", "") != "RUNNING"
            sleep(1)
            cfg = refresh_config!(c)
        end
        conn.alive || return
        refresh_services!(c)
        load_cache!(c)
        _warm_up_rest!(c)
        c.connected = true
        HA_Core.link_state!("hass", :up; kind = :request)
        c.rest_block_until = 0.0
        emit(c, "plugin_started", Dict{String,Any}("metadata" => config(c)))
        refresh_loop(c, conn)
    catch e
        conn.alive && @error "Home Assistant setup failed, reconnecting" exception=(
            e,
            catch_backtrace(),
        )
        try
            close(conn.ws)
        catch
        end
    end
end

"""
Perform the token handshake on a new websocket. Throws when authentication fails.

# Arguments
- `ws`: open websocket.
- `token::String`: long-lived access token.
"""
function authenticate(ws, token::String)
    msg = parse_msg(HTTP.WebSockets.receive(ws))
    get(msg, "type", "") == "auth_required" ||
        error("Unexpected first message from Home Assistant")
    HTTP.WebSockets.send(ws, JSON3.write(Dict("type" => "auth", "access_token" => token)))
    msg = parse_msg(HTTP.WebSockets.receive(ws))
    get(msg, "type", "") == "auth_ok" || error("Home Assistant authentication failed")
end

"""
End the connection: fail every waiting request at once instead of letting each one time out, then fire
`plugin_stopped` when the client was connected.

# Arguments
- `c::Client`: Home Assistant client.
- `conn::Conn`: connection that ended.
"""
function disconnect!(c::Client, conn::Conn)
    lost = Dict{String,Any}(
        "type" => "result",
        "success" => false,
        "error" => Dict(
            "code" => "disconnected",
            "message" => "Home Assistant connection lost",
        ),
    )
    lock(conn.lock) do
        conn.alive = false
        for ch in values(conn.pending)
            isready(ch) || put!(ch, lost)
        end
    end
    c.conn === conn && (c.conn = nothing)
    was = c.connected
    c.connected = false
    was && HA_Core.link_state!("hass", :down; kind = :request, error = "connection lost")
    was && emit(c, "plugin_stopped", Dict{String,Any}())
end

"""
Open one websocket, authenticate and receive messages until the socket ends.

# Arguments
- `c::Client`: Home Assistant client.
"""
function connect_once(c::Client)
    HTTP.WebSockets.open(ws_url(c); connect_timeout = ceil(Int, c.timeout)) do ws
        authenticate(ws, c.token)
        conn = Conn(ws)
        c.conn = conn
        try
            conn.setup_task = Threads.@spawn setup(c, conn)
            for raw in ws
                on_message(c, conn, parse_msg(raw))
            end
        finally
            disconnect!(c, conn)
            conn.setup_task === nothing || wait(conn.setup_task)
        end
    end
end

"""
Connect, and reconnect with a growing delay (`c.backoff`), until `stop!`. The delay starts again at `c.retry` after a
connection that stayed up for `c.stable` seconds.

# Arguments
- `c::Client`: Home Assistant client.
"""
function run(c::Client)
    HA_Core.link_state!("hass", :down; kind = :request)
    while c.running
        started = time()
        try
            connect_once(c)
        catch e
            c.running && @warn "Home Assistant connection lost" exception=e
            c.running && HA_Core.link_fail!("hass", sprint(showerror, e); kind = :request)
        end
        time() - started >= c.stable && HA_Core.BackoffUtil.reset_backoff!(c.backoff)
        c.n_reconnect += 1
        HA_Core.link_reconnect!("hass"; kind = :request)
        delay = HA_Core.BackoffUtil.backoff_wait(c.backoff, () -> c.running)
        c.running && @info "Home Assistant reconnecting" attempt = c.backoff.failures waited = round(delay; digits = 1)
    end
end

# =============================================================================
# START, STOP, LOOKUP
# =============================================================================
"""
Connect to Home Assistant in the background. There is one client; starting a second one is an error. The client
stops by itself when the engine event bus closes (`stop_engine!`), or earlier with [`stop!`](@ref).

# Arguments
- `engine::Engine`: engine that receives the events.

# Keywords
- `url::String`: base URL, e.g. `"http://ha:8123"`.
- `token::String`: long-lived access token.
- `events`: event types to subscribe to; `nothing` subscribes to all, like AppDaemon.
- `timeout`: seconds to wait for a reply and to connect.
- `retry`: seconds before the first reconnect attempt; the delay doubles per failed attempt up to `retry_max`.
- `retry_max`: largest reconnect delay in seconds, default `60` (at least `retry`).
- `retry_stable`: seconds a connection must stay up before the delay starts again at `retry`, default `30`.
- `refresh`: seconds between reloads of config, services and the state cache while connected; `0` turns it off.
- `monitor_sensor`: entity that shows the app monitor status (live bit and per-app rows), updated every monitor cycle.
- `monitor_command`: `input_text` entity; writing `app:restart` or `app:snapshot` to it runs that command.

# Returns
The [`Client`](@ref).
"""
function start!(engine::Engine; url::AbstractString, token::AbstractString, events::Union{Vector{String},Nothing} = nothing, timeout::Real = 10.0, retry::Real = 5.0, retry_max::Real = 60.0, retry_stable::Real = 30.0, refresh::Real = 600.0, monitor_sensor::AbstractString = "", monitor_command::AbstractString = "")
    occursin(r"^https?://", url) ||
        throw(ArgumentError("url must start with http:// or https://"))
    isempty(monitor_sensor) || check_entity(monitor_sensor)
    isempty(monitor_command) || check_entity(monitor_command)
    CLIENT[] === nothing || error("Home Assistant client already started")
    c = Client(engine, String(url), String(token), events, Float64(timeout), Float64(retry), Float64(refresh))
    c.backoff = HA_Core.BackoffUtil.Backoff(; initial = retry, max = max(retry_max, retry))
    c.stable = Float64(retry_stable)
    c.monitor_sensor = monitor_sensor
    c.monitor_command = monitor_command
    isempty(monitor_sensor) ||
        HA_Core.register_health_hook!("hass", (_, snapshot) -> publish_monitor(c, snapshot))
    CLIENT[] = c
    c.task = Threads.@spawn run(c)
    Threads.@spawn begin
        while c.running && isopen(engine.events)
            sleep(0.5)
        end
        stop!(c)
    end
    return c
end

"""
Close the connection and stop reconnecting.

# Arguments
- `c::Client`: Home Assistant client.
"""
function stop!(c::Client)
    c.running || return nothing
    c.running = false
    isempty(c.monitor_sensor) || HA_Core.delete_health_hook!("hass")
    conn = c.conn
    conn === nothing || try
        close(conn.ws)
    catch
    end
    c.task === nothing || wait(c.task)
    HA_Core.link_remove!("hass")
    HA_Core.link_remove!("hass:rest")
    CLIENT[] === c && (CLIENT[] = nothing)
    return nothing
end

"The client started with [`start!`](@ref). Use it once in `initialize!`: `ha = Hass.client()`."
function client()
    c = CLIENT[]
    c === nothing && throw(ArgumentError("No Home Assistant client started"))
    return c
end
