# Project configuration

`project/_config/project.toml` selects runtime paths, modules and integrations. App files live in `project/_config/apps.toml`:

```toml
[engine]
app_dir = "project/apps"
integration_dir = "project/integrations"
module_dir = "project/modules"

[modules]
core = ["sun", "steps/step_base", "steps/step_conversion", "steps/step_tolerance", "steps/step_regex", "steps/step_buffer"]
project = ["energy", "almanak"]

[integrations]
core = ["hass", "mqtt"]
project = []

[logs]
log_dir = "log"
log_main = "main.log"
log_health = "health.log"
log_level = "INFO"
log_size = 1048576
log_generations = 2
```

`log_size` accepts either a byte integer or an `MB` string such as `"1.2MB"`.

A module is shared code in one Julia module (`StepBase`, `Energy`, `Almanak`): it needs no engine and has no startup. `modules.core` names modules under `base/modules` and `modules.project` names modules under `module_dir`; they load first, in the listed order, so a module that another one imports comes first. An integration connects to a system and starts with the engine (`hass`, `mqtt`, `modbus`, ...): `integrations.core` names integrations under `base/integrations` and `integrations.project` names integrations under `integration_dir`. The `apps` list in
`apps.toml` names Julia files relative to `app_dir`. All lists are required; startup fails if a configured module, integration
or app file is missing or invalid.

## Home Assistant

`[integrations.hass]` needs `url`, `token`, `retry`, `retry_max`, `retry_stable` and a `[integrations.hass.monitor]` table with `sensor` (and optionally `port`). Optional values, like AppDaemon's plugin settings:

```toml
[integrations.hass]
retry = 5          # seconds before the first reconnect attempt, doubles per failure (required)
retry_max = 60     # largest reconnect delay in seconds (required)
retry_stable = 30  # seconds a connection must last before the delay starts again at retry (required)
timeout = 10       # seconds to wait for a connect or reply
refresh = 600      # seconds between reloads of config, services and states while connected; 0 = off
events = ["state_changed"]   # event types to subscribe to; default all

[integrations.hass.monitor]       # required, see "App monitor"
sensor = "binary_sensor.hassapps_jl_status"   # status sensor, updated every monitor cycle (required)
command = "input_text.hassapps_jl_cmd"        # optional: write "app:restart" or "app:snapshot" to run a command
```

## App monitor

The engine supervises every app. It counts how callbacks end (`ok`, `fail`, and `soft`/`silent` for callbacks that
end with `stop_callback(StopSoft, "reason")`, `StopSilent` or `StopSpawn` when the work continues in another task), per app and per callback, and restarts an app that stalls.
An app opts in through `AppConfig(heartbeat_timeout = 300, lastrun_timeout = 600)` (seconds, `0` = off): it is restarted
when it did not call `heartbeat!(app)` or finish a callback for that long. Restarts wait `restart_delay`, doubled
after each restart up to `restart_max`, and the delay resets once the app is healthy. A callback that never returns
keeps the app lock; the restart gives up after `restart_lock_timeout` and the app shows `restart_failed` with stop
info `lock_timeout`.

```toml
[engine.supervisor]          # all optional, seconds unless noted
scheduler_interval = 60
startup_check_delay = 10
log_interval = 10            # cycles between status log lines; 0 = off
restart_delay = 120
restart_throttle = 2
restart_max = 7200
restart_lock_timeout = 30
```

With `[integrations.hass.monitor]` the status goes to a Home Assistant sensor: state `on`/`off` toggles every cycle
(a frozen value means the monitor stopped) and the attributes hold one row per app and per callback.

## HTTP listen

The `http_listen` integration serves inbound HTTP on a configured `port` (required) and `host` (optional, default `0.0.0.0`, all interfaces). Endpoints belong to
apps: an app calls `HttpListen.add_endpoint!` in `initialize!` and `HttpListen.delete_endpoint!` in `terminate!`.
Every accepted request fires the event `http_<name>` with the parsed JSON or form body as event data, so the app
reacts with `TrigEvent("http_<name>")`.

```toml
[integrations.http_listen]
host = "0.0.0.0"                 # optional bind address, default "0.0.0.0"
port = { secret = "app_port" }
```

Responses are `200` accepted (also while the interval gate is active), `400` bad payload, `401` bad token, `404`
unknown path and `405` wrong method. The `a_http/pws.jl` app is an example that converts weather station data.

## Retry and reconnect settings

The same words are used everywhere. Per request (`modbus`, `http_call`): `retries` extra attempts and `retry_delay` seconds between them. When a link is down (`hass`, `mqtt`, `http_listen`, `modbus`, `http_call`): `retry` seconds before the first new attempt, doubling per further failure up to `retry_max`, and `retry_stable` seconds of good service before the wait starts again at `retry`. `modbus` and `http_call` count `fail_after` failed requests in a row before the link counts as down. `hass`, `mqtt` and `http_listen` take these keys in their `[integrations.<name>]` table; `modbus` and `http_call` take them as app settings. An app lists them all in its `app_config`, so no value is hidden in the code.

## HTTP call

The `http_call` integration has no configuration and no startup: it only has to be listed in `[integrations].core`. Apps call
`HttpCall.StepHttpCall.fetch_http` as a pipeline step or `HttpCall.request` directly; a request times out after the given `timeout`
seconds. A `GET` can set `retries` and `retry_delay`, and `fail_after`, `retry` and `retry_max` skip a host that keeps failing. The `a_http/openmeteo.jl` app polls the Open-Meteo weather and air quality services this way
and takes the location from `[location]`.

## Modbus

The `modbus` integration has no configuration and no startup: it only has to be listed in `[integrations].core`. Each app that talks
to a device creates its own `Modbus.Connection` in `initialize!` and closes it in `terminate!`; the device settings
belong to the app and are defined in its `app_config(::Type{...})` as `AppConfig.settings.modbus`:

```julia
app_config(::Type{AppEnovates}) = AppConfig(
	log_file = "/applog/enovates.log",
	settings = (; modbus = (; host = "", port = 502, device_id = 1, timeout = 2, retries = 2, retry_delay = 0.25, fail_after = 2, retry = 10, retry_max = 120, retry_stable = 60)),
)
```

The connection opens on the first request, so a charger that is off at startup does not block the app. The state of the
connection is part of the integration health (link `modbus:host:port`), not of separate sensors.
