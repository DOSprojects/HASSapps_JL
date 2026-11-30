---
applyTo: "project/apps/**"
---

# Applications

## Settings and state

- Put settings in `app_config`: timers, entities, limits, location tables.
- Read the project location from `store.config["location"]`. A missing key crashes on purpose.
- Build values that stay the same for a run (queries, observers) once in `initialize!` and keep them in `context(app).state`.
- Name app-local pipeline steps with a leading `_step_`, for example `_step_dsmr_month_peaks!`.
- Use `dict_get(; key, state, stoptype = SILENT)` when a missing value must not stop the pipeline as an error. A null value is always SILENT.

## Pipelines

Run each section with `StepBase.section`. There is no per-app run helper:

```julia
StepBase.section(state; log = true) do
    StepBuffer.read_sint16(; state)
    Hass.StepHass.set_sensor(; id = "sensor.enovates_occp_state", state)
end
```

- `section` logs a stop as `"<trig>: <msg>"`: ERROR with `@error`, SOFT with `@info`.
- `section` catches any other exception as ERROR and stores the end in `state.stop` and `state.msg`. Callers that branch on the result read those fields.
- Publish a timestamp and its refresh with `Hass.StepHass.set_timestamp(; prefix, state)`. Get the local time from `localtime_iso(app)`.

## Modbus and HTTP calls

- Any call that can throw runs inside `StepBase.section`. An exception outside it skips status publishing and logging.
- Wrap the poll and gate the publish on `state.stop == StepBase.OK`, as `_enovates_poll!` does in `enovates.jl`.
- Read registers with `Modbus.StepModbus.read_buffer(; conn, fc, first, last, state)`. A read that needed retries logs a warning; `stoptype = StepBase.SILENT` silences it.
- App HTTP calls go through the `HttpCall` module.
- `HTTP.jl` is 2.x: `HTTP.get(url; query=..., connect_timeout=..., request_timeout=..., retries=...)`. A status of 300 or more throws `HTTP.StatusError`. A timeout throws `HTTP.TimeoutError`.

## Retries

- Per request: `retries` and `retry_delay`.
- Link down: `fail_after` (modbus, http_call), `retry`, `retry_max`; `retry_stable` (modbus, hass, mqtt).
- List all of them in the app's `AppConfig`. No hidden defaults.

## Files

- Open log files for every message. A handle kept open from `open(path, "a")` writes at its old position and leaves NUL bytes when the file is edited or cut from outside.
