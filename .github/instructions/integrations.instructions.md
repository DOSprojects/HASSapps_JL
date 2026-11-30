---
applyTo: "base/integrations/**,base/core/**"
---

# Integrations and core lifecycle

## Ownership

- `HA_Core` owns generic lifecycle infrastructure and the integration startup registry.
- `Hass` owns the Home Assistant URL, port, token and connection startup details.
- App lifecycle stays `register_app!`, `start_app!`, `stop_app!`, `reload_app!`.
- Nested modules `HA_Core.TimeUtil` and `HA_Core.BackoffUtil` are not re-exported. Apps write `using .HA_Core.TimeUtil`. Integrations call `HA_Core.BackoffUtil.<name>`.
- A wall-clock trigger outside the core subtypes `AbstractScheduledTrigger` and adds a `next_fire` method; `Sun.TrigSun` is the example. The core stays free of the sun maths.

## Shutdown and background work

- Shutdown guards test `engine.stopping`, which only `stop_engine!` sets. Never use `engine.running`: tests drive engines that were never started.
- Spawn shutdown-sensitive background tasks with `_spawn_auxiliary!` so `stop_engine!` waits for them.
- A callback that runs inside a library loop (for example the `MQTTClient` receive loop) must never throw. The library ends the connection on an error.

## Reload

- App file reload uses `Revise`. Run `Revise.revise()` once per watcher poll when one or more files changed.
- A failed reload leaves the previous `mtime` unchanged so the watcher retries.

## Load order

1. `time_util` (`HA_Core.TimeUtil`, `base/core/time_util.jl`) first in the core, because `ProjectStore` holds a `LocalTime`.
2. Configured step modules, in listed order.
3. Integrations.

Integrations import only the step module they use (`StepBase`, `StepConversion`, `StepTolerance`, `StepRegex` or `StepBuffer`). A module must not depend on an integration. Tests and `docs/make.jl` load step modules before `hass`.

## Hass state

- `Hass.set_state` keeps the cached attributes of the entity and merges new ones on top, like AppDaemon. `replace=true` overwrites. Without the merge, Home Assistant loses the unit and draws a bar timeline instead of a graph.

## Startup hooks

- An integration that needs startup registers a public `start_integration!(engine, config)` with `HA_Core.register_integration_startup!`.
- An integration without a startup hook is load-only.
- Keep startup details in the integration, not in bootstrap code.
