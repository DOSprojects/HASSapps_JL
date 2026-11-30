---
applyTo: "base/modules/steps/**"
---

# Step modules (StepStat, StepTolerance, StepConversion, StepRegex, StepBuffer)

A step is one function of a pipeline. A run of steps shares one `PipelineState`, and `section` isolates a group of steps.
These modules share one step contract. Keep it identical across all of them.

- Steps take keyword arguments only: `step(; state, value = NaN, stoptype = ERROR, ...)`. `state` comes before `stoptype`. Internal helpers are keyword too.
- A step throws `PipelineStop(msg, stoptype)` to stop and returns `nothing` on pass.
- `value = NaN` means "use `state.data`". Regex uses `state.buffer` instead.
- Buffer exports use the `read_` prefix: `read_uint16`, `read_sint16_scale`. The bare names are not exported.
- Functions generated in a loop (the buffer `read_*` steps) may have no docstring. Write docstrings for everything else.
- Steps outside `base/modules/steps` (`Hass.StepHass.*`, `HttpCall.StepHttpCall.fetch_http`, `Modbus.StepModbus.read_buffer`, `Modbus.StepModbus.write_data`, `Mqtt.StepMqtt.write_data`) follow the same contract: keywords only, `state` before `stoptype`, no closures. The identifying input is a keyword too (`id`, `prefix`, `url`, `conn`).

Example:

```julia
StepBuffer.read_sint16(; state = s, stoptype = SILENT)
```
