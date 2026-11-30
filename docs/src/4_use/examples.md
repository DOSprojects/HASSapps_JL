# Examples

## Multiple trigger types

This app demonstrates event, state, repeating timer, and one-shot delay triggers:

```julia
using .HA_Core
import .HA_Core: app_config, initialize!

mutable struct AppExample1 <: AbstractApp
    ctx::AppContext
end

app_config(::Type{AppExample1}) = AppConfig(
    log_file = "/applog/example1.log",
    log_level = "INFO",
)

function initialize!(app::AppExample1)
    add_handle!(app, "ping", TrigEvent("ping"), on_ping)
    add_handle!(app, "temp", TrigState("sensor.temp"), on_temp)
    add_handle!(app, "tick",     TrigEvery(1, 30), on_tick)
        add_handle!(app, "once", TrigAfter(5), on_once)
end

on_ping(app, data) = @info "ping" data
on_temp(app, data) = @info "temp" data["old"] data["new"]
on_tick(app, data) = @info "tick"
on_once(app, data) = @info "once"
```

## Simulated Home Assistant and event publishing

This app uses `HassSim` to generate changing sensor values. Every three seconds it publishes a `state_changed` event and a `ping` event for other apps to consume:

```julia
using .HA_Core
using .HassSim
import .HA_Core: app_config

mutable struct AppExample2 <: AbstractApp
    ctx::AppContext
end

app_config(::Type{AppExample2}) = AppConfig(
    log_file = "/applog/example2.log",
    log_level = "INFO",
)

function initialize!(app::AppExample2)
    ctx = context(app)
    ctx.state[:hass] = LibHassSim(
        Dict("sensor.temp" => :sensor);
        on_change = (entity, old, new, attrs) -> fire_event!(
            ctx.engine,
            "state_changed",
            Dict{String,Any}("entity" => entity, "old" => old, "new" => new, "attrs" => attrs),
        ),
    )
    add_handle!(app, "sensor", TrigEvery(3, 3), on_sensor)
end

function on_sensor(app, data)
    ctx = context(app)
    hass = ctx.state[:hass]
    randomize!(hass)
    fire_event!(ctx.engine, "ping", Dict{String,Any}("state" => get_state(hass, "sensor.temp")))
end
```

The framework loads these examples as ordinary project apps. Documentation contains static copies; it does not include app source files automatically.
