# Steps

A step is one small action on a value: read registers, convert a number, suppress a spike, publish a sensor.
An app callback chains steps to turn an incoming event or a device answer into Home Assistant sensors.
The step modules are `StepBase`, `StepBuffer`, `StepConversion`, `StepRegex`, `StepStat`, `StepTolerance`
and the steps that belong to an integration: `StepHass`, `StepModbus`, `StepHttpCall` and `StepMqtt`.

## Why steps

Almost every app does the same thing: get a raw value from somewhere, clean it up, and publish it. Written by hand, each
app repeats that chain for every signal, and every link in it can fail. Steps exist to solve three problems:

- **One way to fail.** Without steps, every read, conversion and publish needs its own `try`/`catch`, its own log
  message and its own decision whether to go on. With steps, a step that cannot continue stops its group in the same way
  (see [Sections and stops](#Sections-and-stops)), the failure is logged once with the name of the run, and the rest of
  the callback goes on. One unreadable register does not take down the other sensors.
- **Small parts that can be reused and tested.** "Scale by 0.1", "ignore a spike" and "keep a daily total" are written and
  tested once in a step module. Apps combine them, so a new device is mostly a list of steps and sensor names, not new code.
- **A callback that reads like the data flow.** The steps in a section are read top to bottom: read, decode, convert,
  filter, publish. You see what happens to a value without following helper functions.

What a step does to a value stays visible in the run state (see [The run state](#The-run-state)), so the same step works
for a Modbus answer, an HTTP reply or an MQTT message.

Steps are the main building block of an app callback in this framework: the project apps are written as chains of steps,
and the framework (sections, stops, logging, the app monitor) is built around them. A callback is still an ordinary
Julia function, so plain code can sit between steps, and [a custom step](#Custom-steps-in-an-app) is just a function that
follows the same rules.

## The run state

Every callback creates one `PipelineState` and passes it from step to step:

```julia
state = StepBase.PipelineState(nothing; trig = "grid")
```

| Field | Purpose |
|---|---|
| `data` | The value that goes from step to step. A step reads it and replaces it with its result. |
| `buffer`, `bufferpos` | The raw input of steps that parse in sequence (for example Modbus registers) and the 1-based read position. |
| `vars` | Named values that live for one run, for example `state.vars[:payload]`. A step stores a value here for a later step; the app can use it too. |
| `trig` | The name of the run, used in log messages. |
| `stop`, `msg` | How the last `section` ended and its message. |

## Calling a step

A step takes keyword arguments only and ends with `state` (and often `stoptype`):

```julia
StepConversion.float_scale(; state, scale = 0.1, digits = 1)
```

- Most steps read `data`. A step that has a `value` keyword uses that value instead, when you give one.
- The result is stored in `data`, so the next step continues with it.
- Steps that need memory (a total, a moving average, a gate) are built once and called with the state. They are created
  outside the callback, one per signal:

```julia
gate = StepTolerance.in_tolerance(; tolerance = 5)
gate(state)
```

## Sections and stops

A step that cannot continue throws a `PipelineStop`; it never returns an error code. You can handle it in two ways.

**Without a section.** Let it escape the callback. The engine ends the callback and logs the stop by its type, in one line and
without a stack trace, like `stop_callback`: `ERROR` as an error, `SOFT` as info, `SILENT` and `SPAWN` not at all. The run is
counted in the app health under that type. Use this for a callback that must stop at the first failure:

```julia
function on_status(app, _)
    state = StepBase.PipelineState(nothing; trig = "status")
    Modbus.StepModbus.read_buffer(; conn = solis_conn(app), fc = 4, first = 33029, last = 33121, state)
    StepBuffer.read_uint16(; state)
    Hass.StepHass.set_sensor(; id = "sensor.solis_pv_dc_power", state)
end
```

**With a section.** `StepBase.section` catches the stop, so one failing group does not stop the rest of the callback:

```julia
StepBase.section(state; log = true) do
    StepBuffer.read_uint16(; state)
    Hass.StepHass.set_sensor(; id = "sensor.solis_pv_dc_power", state)
end
```

`section` resets `state.stop` to `OK`, runs the group, and stores the result in `state.stop` and `state.msg`. With
`log = true` an `ERROR` is logged as an error and a `SOFT` stop as info. Use a section for each group that the next groups must not depend on.

| Stop type | Meaning | Logged |
|---|---|---|
| `OK` | The group ended normally. | no |
| `ERROR` | A failure, for example a failed request or a value that cannot be converted. | yes |
| `SOFT` | A deliberate stop that you want to see in the log. | yes (info) |
| `SILENT` | A deliberate stop that is not a failure, for example a rejected spike. | no |
| `SPAWN` | A deliberate stop that is not a failure: the rest of the work continues in a separate task that was started. No step uses it yet. | no |

Every step has a `stoptype` keyword that sets how that step ends a failed run. Use `stoptype = StepBase.SILENT` for a failure you expect and do not want in the log.

## The step modules

### StepBase

`PipelineState`, `PipelineStop`, `section` and `apply_function!`. A `PipelineStop` that escapes a callback is handled like `stop_callback`. `apply_function!(state, value, f, args...)` runs your own
calculation and stores its result in `data`; it stores `nothing` when an argument is `nothing`.

### StepBuffer

Reads a buffer in sequence. `init_buffer`, `set_buffer_pos` and `move_buffer_pos` position the read pointer;
`dict_get` takes a key out of a decoded JSON object. The `read_uint16`, `read_sint16`, `read_uint32` and `read_sint32`
steps (and the `_scale` variants that also scale and round) read a value at the position and advance it. A short or
missing buffer stops the run with `ERROR`.

### StepConversion

Converts `data`: `to_bool`, `to_int`, `to_float`, `float_scale`, `float_o_scale` (offset, scale, offset), `to_compass`
(degrees to N, NNE, ...), `timestr_to_tstamp` and `tstamp_to_timestr`. A value that cannot be converted stops the run with `stoptype`.

### StepRegex

Takes numbers and timestamps out of text: `int_re`, `float_re`, `tstamp_re` and `float_and_tstamp_re`. `custom_re` takes any value: it passes the
capture groups to a function you give (`parse`), for example a text, a scaled number or a tuple.

### StepTolerance

`in_tolerance(; tolerance)` passes a value only when it is within `tolerance` of the previous value, and ends the run with
`SILENT` otherwise. Use it to keep a spike out of Home Assistant. The first value is stored but not confirmed.

### StepStat

Statistics and filters, each with its own state: `totalise`, `rolling_average`, `aggregate_simple`, `aggregate_run`,
`difference`, `derivate`, `peak_detect_d`, `outlier_detect_m`, `outlier_detect_z`, `merge_signals`, `predict`,
`analog_threshold`, `digital_filter`, `time_limiter` and `time_limiter_hyst`. Time based steps take a `clock` keyword, which makes them testable.

### Integration steps

| Module | Steps | Purpose |
|---|---|---|
| `Hass.StepHass` | `set_sensor`, `set_sensor_attr`, `set_binary_sensor`, `set_refresh`, `set_timestamp`, `get_sensor`, `get_sensor_attr`, `get_sensors_attr`, `list_entities`, `run_service`, `eval_template`, `read_history` | Publish `data` to Home Assistant, read entities, call services. |
| `Modbus.StepModbus` | `read_buffer`, `write_data`, `write_bool` | Read registers into the buffer; write `data` to a register. |
| `HttpCall.StepHttpCall` | `fetch_http` | Fetch a URL and put the decoded answer in `data` and `buffer`. |
| `Mqtt.StepMqtt` | `write_data` | Publish `data` to a topic. |

The Modbus and HttpCall steps report their requests to the link health of that integration, so a failing request is
visible in the app health and the integration health as well as in the log.

To read all entities of a Home Assistant integration, chain `list_entities` and `get_sensors_attr`. The first puts the entity IDs in `data`, the second replaces them by `Dict(id => Dict("state" => ..., "attr" => ...))`. Unknown entities are left out. See `a_demo/example_pyllant.jl`.

```julia
StepBase.section(state; log = true) do
    Hass.StepHass.list_entities(; platform = "mypyllant", state)
    Hass.StepHass.get_sensors_attr(; state)
end
```

## A complete example

A callback that reads a register block and publishes three sensors. Each signal has its own section, its own spike filter and
its own choice of how a failure ends:

```julia
# One gate per signal: it remembers the previous value of that signal.
const GRID_VOLTAGE_GATE = StepTolerance.in_tolerance(; tolerance = 10)                         # a spike ends SILENT (default)
const GRID_POWER_GATE = StepTolerance.in_tolerance(; tolerance = 5000, stoptype = StepBase.SOFT)  # a spike shows in the log as info

function on_grid(app, _)
    conn = solis_conn(app)
    state = StepBase.PipelineState(nothing; trig = "grid")

    # 1. read the block; no section: a failure ends the callback, and the engine logs it as one line
    Modbus.StepModbus.read_buffer(; conn, fc = 4, first = 33251, last = 33274, state)

    # 2. voltage: a rejected spike is skipped without a log line
    StepBase.section(state; log = true) do
        state.bufferpos = 1
        StepBuffer.read_uint16_scale(; state, scale = 0.1, digits = 1)
        GRID_VOLTAGE_GATE(state)
        Hass.StepHass.set_sensor(; id = "sensor.solis_grid_voltage", state)
    end

    # 3. power: a 32-bit signed value; a rejected spike is logged as info
    StepBase.section(state; log = true) do
        state.bufferpos = 3
        StepBuffer.read_sint32_scale(; state, scale = 0.001, digits = 3)
        GRID_POWER_GATE(state)
        Hass.StepHass.set_sensor(; id = "sensor.solis_grid_power", state)
    end

    # 4. an optional register: when it is missing this is expected, so it must not be logged as an error
    StepBase.section(state; log = true) do
        state.bufferpos = 20
        StepBuffer.read_uint16(; state, stoptype = StepBase.SILENT)
        Hass.StepHass.set_sensor(; id = "sensor.solis_grid_option", state)
    end
    return nothing
end
```

1. The block read is not in a section. If the request fails, `read_buffer` stops with `ERROR`, the callback ends and the engine
   logs one error line. Nothing else can run without the block.
2. A failure in one of the sections ends only that section. The sections below it still run, so a bad voltage does not
   stop the power sensor.
3. The stop type decides what you see: the spike gate ends `SILENT` by default, the power gate ends `SOFT` (an info line), and the
   optional register uses `stoptype = StepBase.SILENT`, so a missing value does not show up as an error. A step you do not
   configure ends `ERROR`.
4. `bufferpos` is the 1-based register position in the block. A 16-bit read moves it by one register and a 32-bit read by two.
   The project apps set it at the start of each section, so a section does not depend on the sections before it.

## Custom steps in an app

When no ready-made step does what you need, write an app-local step. It is a plain function in the app file, in the same
shape as the ready-made steps, so it can sit between them in a section.

```julia
"""
Step: the dew point of `value` (temperature) and `humidity`, stored in `state.data`.

# Keywords
- `value=NaN`: the temperature; when `NaN` the step uses `state.data` instead.
- `humidity=NaN`: the relative humidity in %; when `NaN` the step uses `state.vars[:humidity]`.
- `digits::Integer=1`: decimals of the result.
- `state::StepBase.PipelineState`: the run state, `data` is set.
- `stoptype::StepBase.StopType=StepBase.ERROR`: stop type when an input is missing or out of range.
"""
function _step_pws_dewpoint(; value = NaN, humidity = NaN, digits::Integer = 1, state::StepBase.PipelineState, stoptype::StepBase.StopType = StepBase.ERROR)
    t = value isa Real && isnan(value) ? state.data : value
    h = humidity isa Real && isnan(humidity) ? get(state.vars, :humidity, nothing) : humidity
    t isa Real && h isa Real || throw(StepBase.PipelineStop("dewpoint needs temperature and humidity, got $(repr(t)) and $(repr(h))", stoptype))
    0 < h <= 100 || throw(StepBase.PipelineStop("dewpoint humidity $h is outside 0..100", stoptype))
    state.data = dewpoint(t, h, digits)
    return nothing
end

# the humidity of the post is kept for the dew point; a missing humidity is expected at night, so it ends SILENT
StepBase.section(state; log = true) do
    StepBuffer.dict_get(; state, key = "humidity")
    StepConversion.to_int(; state)
    state.vars[:humidity] = state.data
end
StepBase.section(state; log = true) do
    StepBuffer.dict_get(; state, key = "tempf")
    StepConversion.float_o_scale(; state, offset1 = -32, scale = 1 / 1.8, offset2 = 0, digits = 1)
    _step_pws_dewpoint(; state, stoptype = StepBase.SILENT)
    Hass.StepHass.set_sensor(; id = "sensor.pws_out_dewpoint", state)
end
```

The example follows the shape of the ready-made steps: keywords only, `value` that falls back to `state.data`, `state` and
`stoptype` last. A failure ends `ERROR` by default; the caller decides per call, here with `stoptype = StepBase.SILENT`
because a post without humidity is not an error.

What to take into account:

- **Name.** Start the name with `_step_`, for example `_step_dsmr_month_peaks!`. The `_` keeps it internal to the app.
- **Signature.** Use keywords only, like the ready-made steps: `value` (falls back to `state.data` when `NaN`), the settings of the step,
  then `state` and `stoptype = StepBase.ERROR`. Take `stoptype` as a keyword, so the caller decides per call how a failure ends.
  A short helper that is used once may take the state as a positional argument instead.
- **Input and output.** Read `state.data` (or `state.buffer` / `state.vars`) and put the result back in `state.data`.
  The next step continues with it, so a publishing step such as `set_sensor` can follow directly. Return `nothing`.
- **Failure.** Throw `StepBase.PipelineStop(message, stoptype)` and never return an error code or log it yourself.
  Use `ERROR` for something that should not happen, `SILENT` for an expected skip such as a missing optional value, and
  `SOFT` for a stop that should be in the log as info. Pass the `stoptype` keyword to every `PipelineStop` the step throws. Any other exception is caught by `section` as an `ERROR` too, but
  a `PipelineStop` gives a clear message and the stop type you chose.
- **Section or not.** A `PipelineStop` that escapes the callback ends it with one log line. Put the step in a
  `StepBase.section` when the rest of the callback must continue after a failure.
- **Wrap a plain function.** For a calculation that already exists, `StepBase.apply_function!(state, state.data, f, args...)`
  is enough: it stores `f(args...)` in `data` and stores `nothing` when an argument is `nothing`.
  Pass `skip_missing = false` to give `f` the `nothing` as well.
- **State between calls.** `PipelineState` lives for one callback run only. A value that must survive the run (a rolling
  mean, the previous reading) goes in `context(app).state`, not in a global. A step with memory of its own that is reused
  for several signals is a `StepBase.AbstractStep` struct that is callable with the state, like `in_tolerance`; create
  one per signal.
- **Test it.** Build a `PipelineState`, call the step and check `state.data`; check a failing input with `section` and
  `state.stop`.

A step with memory:

```julia
"Step with memory: the highest number seen so far, in `state.data`."
mutable struct _StepPeak <: StepBase.AbstractStep
    peak::Float64
    stoptype::StepBase.StopType
end

_peak(; stoptype::StepBase.StopType = StepBase.ERROR) = _StepPeak(-Inf, stoptype)

function (self::_StepPeak)(state::StepBase.PipelineState; stoptype::StepBase.StopType = self.stoptype)
    state.data isa Real || throw(StepBase.PipelineStop("peak needs a number, got $(repr(state.data))", stoptype))
    self.peak = max(self.peak, state.data)
    state.data = self.peak
    return nothing
end
```

Create it once, outside the callback (for example `const DAY_PEAK = _peak()`, or in `initialize!` and keep it in `context(app).state`), and call it with the state of every run: `DAY_PEAK(state)`. A per-call `DAY_PEAK(state; stoptype = StepBase.SILENT)` overrides the default of the step.
