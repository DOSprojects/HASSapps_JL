"""
Sunrise and sunset times, and the `TrigSun` trigger.

Computes the time of sunrise or sunset for a date and place, and fires a callback every day at sunrise or sunset. It uses the almanac algorithm for the Sun's position (sunrise and sunset when the Sun's centre is 90.833 degrees from the zenith, which includes refraction), accurate to a few minutes.

`TrigSun` is a wall-clock trigger: it subtypes `HA_Core.AbstractScheduledTrigger` and adds a `next_fire` method, so the core arms its timer like that of `TrigDaily`. The place comes from `[location]` in `project.toml`. List `"sun"` under `[modules].core` and write `using .Sun` in an app that uses it.

Types and functions:
- `TrigSun(event, offset)`: runs the callback every day at `:sunrise` or `:sunset`, shifted by `offset` minutes.
- `sun_time(date, latitude, longitude, event)`: UTC `DateTime` of `:sunrise` or `:sunset`, or `nothing` when the sun does not rise or set that day (polar day or night).
"""
module Sun

export TrigSun, sun_time

using Dates
import ..HA_Core: AbstractScheduledTrigger, ProjectStore, next_fire

"""
Fires the callback every day at `:sunrise` or `:sunset`, shifted by `offset` minutes.

# Fields
- `event::Symbol`: `:sunrise` or `:sunset`.
- `offset::Float64`: Shift in minutes; negative runs earlier.
"""
struct TrigSun <: AbstractScheduledTrigger
    event::Symbol
    offset::Float64
    TrigSun(event::Symbol, offset::Real = 0) =
        event in (:sunrise, :sunset) ? new(event, offset) :
        error("TrigSun event must be :sunrise or :sunset")
end

"Local time of the next sunrise or sunset, shifted by the trigger offset, after `from`; an error when none follows within 3 days."
function next_fire(trig::TrigSun, store::ProjectStore, from::DateTime)
    location = store.config["location"]
    offset = Minute(round(Int, Dates.value(now() - now(UTC)) / 60_000))
    from_utc = from - offset
    shift = Millisecond(round(Int, trig.offset * 60_000))
    for day = Date(from_utc):Day(1):(Date(from_utc)+Day(2))
        t = sun_time(day, location["latitude"], location["longitude"], trig.event)
        t === nothing && continue
        t += shift
        t > from_utc && return t + offset
    end
    error("No $(trig.event) within the next 3 days")
end

"UTC time of `:sunrise` or `:sunset` on `date`, or `nothing` when the sun does not rise or set."
function sun_time(date::Date, latitude::Real, longitude::Real, event::Symbol)
    rising = event === :sunrise
    lng_hour = longitude / 15
    t = dayofyear(date) + ((rising ? 6 : 18) - lng_hour) / 24
    anomaly = 0.9856t - 3.289
    sun_lng = mod(anomaly + 1.916sind(anomaly) + 0.020sind(2anomaly) + 282.634, 360)
    ra = mod(atand(0.91764 * tand(sun_lng)), 360)
    ra += floor(sun_lng / 90) * 90 - floor(ra / 90) * 90
    sin_dec = 0.39782 * sind(sun_lng)
    cos_dec = cos(asin(sin_dec))
    cos_h = (cosd(90.833) - sin_dec * sind(latitude)) / (cos_dec * cosd(latitude))
    abs(cos_h) > 1 && return nothing
    hour_angle = (rising ? 360 - acosd(cos_h) : acosd(cos_h)) / 15
    utc_hours = mod(hour_angle + ra / 15 - 0.06571t - 6.622 - lng_hour, 24)
    return DateTime(date) + Millisecond(round(Int, utc_hours * 3_600_000))
end

end # module Sun
