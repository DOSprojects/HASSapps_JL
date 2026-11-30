using .StepBase
using .StepConversion
using .StepTolerance
using .StepRegex
using .StepBuffer

"""Astronomical almanac app.

Uses the shared almanac library to calculate the Sun, Moon, planets, daily solar events, lunar rise/set/culmination, and
corrected lunar phase forecasts for the project location. A timer publishes the current payload; the datetime command
recalculates the same payload for a selected date. Home Assistant receives one state entity with structured attributes.

# Main helpers
- `_astro_time`: the calculation time, now or the date given by the command.
- `_astro_calculate`: assemble positions, solar events, lunar events, and phase forecasts and publish them through the Hass pipeline step.
- `_astro_events`: solar and lunar events of the day.
- `_astro_time_value`: time of an event as text.

# Configuration
- `app_config`: log file, the command entity, the sensor `entity`, the timer `interval` and `offset` in seconds.
"""
# =============================================================================
# IMPORTS
# =============================================================================
#
# Astro Almanak app; calculations live in the `Almanak` module, `project/modules/almanak/almanak.jl`.
using Dates
using TimeZones
using .HA_Core
using .Almanak
import .HA_Core: app_config, initialize!

"""
App that publishes the astronomical almanac.

# Fields
- `ctx::AppContext`: Runtime context created by the core; the app never builds it.
"""
mutable struct AppAstroAlmanak <: AbstractApp
    ctx::AppContext
end

"""
Static configuration of the app: log file and level, the command entity that selects a date (`commands.command_entity`) and the
settings: the sensor `entity` that gets the result, and the timer `interval` and `offset` in seconds.
"""
app_config(::Type{AppAstroAlmanak}) = AppConfig(
    log_file = "/applog/astro_almanak.log",
    log_level = "INFO",
    commands = (; command_entity = "input_datetime.astro_almanak_cmd"),
    settings = (; entity = "sensor.astro_almanak", interval = 60, offset = 5),
)

"""
Build the observer and the time zone from the project `[location]` into `ctx.state` (`:observer`, `:zone`) and register the
timer and the command handler. A missing `[location]` key throws a `KeyError`.
"""
function initialize!(app::AppAstroAlmanak)
    ctx = context(app)
    location = ctx.store.config["location"]
    ctx.state[:observer] = AstroObserver(Float64(location["latitude"]), Float64(location["longitude"]), Float64(location["elevation"]))
    ctx.state[:zone] = TimeZone(String(location["time_zone"]))
    ctx.state[:input_time] = DateTime(2000, 1, 1)
    add_handle!(app, "timer", TrigEvery(ctx.config.settings.offset, ctx.config.settings.interval), on_astro_timer)
    add_handle!(app, "command", TrigState(ctx.config.commands.command_entity), on_astro_command)
end

"""
Return the calculation time: now, or the date from the command once one was given.

# Arguments
- `app`: the app.
"""
function _astro_time(app)
    zone = context(app).state[:zone]
    input = context(app).state[:input_time]
    value = input < DateTime(2000, 1, 2) ? now(zone) : ZonedDateTime(input, zone)
    AstroTime(value, zone)
end

"Return the time of an almanac event as text, or `nothing` when the event does not occur."
_astro_time_value(value) = isnothing(value) ? nothing : string(value.d)

"""
Return the solar events of the day and the lunar events of the day.

# Arguments
- `observer`: observer at the project location.
- `time`: calculation time.
"""
function _astro_events(observer, time)
    definitions = Dict{Symbol,Any}(
        :night_end => (; zenith = deg2rad(108), rising = true),
        :dawn => (; zenith = deg2rad(96), rising = true),
        :sunrise_start => (; zenith = deg2rad(90 + 50 / 60), rising = true),
        :sunrise_end => (; zenith = deg2rad(90.267), rising = true),
        :noon => (; zenith = 0.0, rising = true),
        :sunset_start => (; zenith = deg2rad(90.267), rising = false),
        :sunset_end => (; zenith = deg2rad(90 + 50 / 60), rising = false),
        :dusk => (; zenith = deg2rad(96), rising = false),
        :night_start => (; zenith = deg2rad(108), rising = false),
    )
    sun_transit_times(observer, time, definitions), moon_rise_set_culm(observer, time)
end

"Calculate and publish the almanac for now on every timer tick."
on_astro_timer(app, _) = _astro_calculate(app, "timer")

"""
Store the date of the command (`yyyy-mm-dd HH:MM:SS`) and calculate and publish the almanac for it; other values are ignored.

# Arguments
- `app`: the app.
- `data`: state change of the command entity; `data["new"]` holds the date text.
"""
function on_astro_command(app, data)
    command = get(data, "new", nothing)
    command isa AbstractString || return nothing
    input = try
        DateTime(command, dateformat"yyyy-mm-dd HH:MM:SS")
    catch
        @warn "AstroAlmanak command is not a datetime" command
        return nothing
    end
    context(app).state[:input_time] = input
    _astro_calculate(app, "command")
end

"""
Calculate positions of the Sun, Moon and planets, the solar and lunar events and the moon phases for the calculation time and
publish them on the sensor `settings.entity` with the details as attributes.

# Arguments
- `app`: the app.
- `trig`: name of the run, used in log lines (`"timer"` or `"command"`).
"""
function _astro_calculate(app, trig)
    time = _astro_time(app)
    observer = context(app).state[:observer]
    earth = celestial_data(AstroEarth, time)
    earth_dict = Dict(pairs(earth))
    sun = calc_sun_all(observer, time, sun_celestial_data(earth), earth_dict)
    moon = calc_moon_all(observer, time)
    sun_local = sun[:local]
    moon_local = moon.horizontal
    positions = [
        Dict(
            "name" => "Zon",
            "altitude" => sun_local.altitude,
            "azimuth" => sun_local.azimuth,
            "sun_dist" => "",
            "earth_dist" => sun.earth_dist,
        ),
        Dict(
            "name" => "Maan",
            "altitude" => rad2deg(moon_local.altitude),
            "azimuth" => rad2deg(moon_local.azimuth),
            "sun_dist" => "",
            "earth_dist" => moon.ecliptic.radiusvector,
        ),
    ]
    for (name, planet) in (
        ("Mercurius", AstroMercury),
        ("Venus", AstroVenus),
        ("Mars", AstroMars),
        ("Jupiter", AstroJupiter),
        ("Saturnus", AstroSaturn),
        ("Uranus", AstroUranus),
        ("Neptunus", AstroNeptunus),
        ("Pluto", AstroPluto),
    )
        planet_data = Dict(pairs(celestial_data(planet, time)))
        result = calc_planet_all(observer, time, planet_data, earth_dict)
        push!(
            positions,
            Dict(
                "name" => name,
                "altitude" => rad2deg(result.horizontal.altitude),
                "azimuth" => rad2deg(result.horizontal.azimuth),
                "sun_dist" => result.distance,
                "earth_dist" => result.distance,
            ),
        )
    end
    sun_times, moon_times = _astro_events(observer, time)
    phase = moon_phases(time)
    phase_names = ("new_moon", "first_quarter", "full_moon", "last_quarter")
    time0 = AstroTime(HA_Core.TimeUtil.days_before(time.d, 27), time.d.timezone)
    phase_targets = (0, 2, 4, 6)
    phase_list = Dict{String,Any}[]
    for (cycle, reference) in enumerate((time0, time))
        for (index, target) in enumerate(phase_targets)
            next_phase = moon_one_phase(reference, target)
            name = string(phase_names[index], cycle - 1)
            push!(phase_list, Dict("phase" => name, "time" => _astro_time_value(next_phase)))
        end
    end
    attrs = Dict{String,Any}(
        "pos" => positions,
        "sun_t" => [Dict("event" => String(name), "time" => _astro_time_value(value)) for (name, value) in sun_times],
        "moon_t" => [Dict("event" => String(name), "time" => _astro_time_value(value)) for (name, value) in pairs(moon_times)],
        "moon_p" => Dict("age" => phase.age, "phase" => phase.phase, "list" => phase_list),
    )
    state = StepBase.PipelineState(Dict("state" => string(time.d), "attr" => attrs); trig)
    StepBase.section(state; log = true) do
        Hass.StepHass.set_sensor_attr(; id = context(app).config.settings.entity, state = state)
    end
end
