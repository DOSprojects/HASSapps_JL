"""
Timezone-aware time utilities for application code.

Wraps one IANA timezone in a [`LocalTime`](@ref) context, so every function that needs "now" or a local date takes the context instead of reading a global timezone.
The project timezone comes from `[location].time_zone` in the project configuration and is held by `ProjectStore.local_time`.

# Contents
- **Current time:** `localtime_now`, `localtime_iso`, `localtime_today`, `localtime_time`, `localtime_offset`, `localtime_tz`, `localtime_timestamp_int` and `localtime_offset_dt`.
- **Ranges:** `dt_is_between` and `now_is_between` test a clock time against a range, including ranges that cross midnight.
- **Conversions:** HHMM integers (`hhmm_to_time`, `dt_to_hhmm`), Unix timestamps (`tstamp_to_dt`, `tstamp_to_timestr`) and date-time strings with a Julia `DateFormat` pattern (`timestr_to_dt`, `timestr_to_tstamp`).
- **Truncation and differences:** `trunc_to_day`, `trunc_to_quarthour`, `quarthour_diff_sec`, `date_diff_sec` and `days_before`.

# Notes
- Offsets are in minutes and timestamps are Unix seconds. Differences are whole seconds.
- Functions that read the clock use the current UTC time, so daylight saving changes are followed.
- `TimeUtil` is a nested module of `HA_Core`, included before the other core files because `ProjectStore` holds a `LocalTime`. `HA_Core` does not re-export it: use `using .HA_Core.TimeUtil` or call `HA_Core.TimeUtil.<name>`.
"""
module TimeUtil

export LocalTime,
    localtime_now,
    localtime_iso,
    localtime_today,
    localtime_time,
    localtime_offset,
    localtime_tz,
    localtime_timestamp_int,
    localtime_offset_dt

# =============================================================================
# IMPORTS
# =============================================================================
using Dates
using TimeZones

# -----------------------------------------------------------------------------
# TIME UTILITIES
# -----------------------------------------------------------------------------
"""
Timezone context used by local-time calculations.

# Fields
- `zone::TimeZone`: IANA timezone used for local conversions.
"""
struct LocalTime
    zone::TimeZone
end

"""Create a local-time context from an IANA timezone name.

# Arguments
- `name`: IANA timezone name, such as `"Europe/Brussels"`.

# Returns
A `LocalTime` containing the configured timezone.
"""
LocalTime(name::AbstractString) = LocalTime(TimeZone(name))

"""Return current time in configured timezone.

# Returns
Current timezone-aware `ZonedDateTime`.
"""
localtime_now(value::LocalTime) = ZonedDateTime(now(UTC), value.zone; from_utc = true)

"""Return current time in configured timezone as ISO 8601 text with offset, whole seconds, as Home Assistant expects for a timestamp sensor.

# Returns
Text such as `"2026-11-18T19:02:34+01:00"`.
"""
localtime_iso(value::LocalTime) = string(floor(localtime_now(value), Second))

"""Return current date in configured timezone.

# Returns
Current local `Date`.
"""
localtime_today(value::LocalTime) = Date(localtime_now(value))

"""Return current clock time in configured timezone.

# Returns
Current local `Time`.
"""
localtime_time(value::LocalTime) = Time(localtime_now(value))

"""Return current UTC offset in minutes.

# Returns
Offset from UTC in minutes, including the active DST offset.
"""
localtime_offset(value::LocalTime) = Int(Dates.value(localtime_now(value).zone.offset) ÷ 60)

"""Return configured timezone.

# Returns
Configured `TimeZone`.
"""
localtime_tz(value::LocalTime) = value.zone

"""Return current Unix timestamp as an integer.

# Returns
Current Unix timestamp in whole seconds.
"""
localtime_timestamp_int() = floor(Int, time())

"""Return current local time shifted by a number of seconds.

# Arguments
- `seconds`: Offset in seconds; may be fractional.

# Returns
Shifted timezone-aware `ZonedDateTime`.
"""
localtime_offset_dt(value::LocalTime, seconds::Real=0) =
    localtime_now(value) + Millisecond(round(Int, seconds * 1000))

# =============================================================================
# TIME UTILITIES
# =============================================================================
"""Return whether a clock time falls within a time range, including endpoints.

# Arguments
- `value`: Time to test.
- `start_time`: Range start.
- `end_time`: Range end. A range crossing midnight is supported.

# Returns
`true` when `value` falls within the range.
"""
dt_is_between(value::Time, start_time::Time, end_time::Time) =
    start_time <= end_time ? start_time <= value <= end_time : value >= start_time || value <= end_time

"""Return whether current local time falls within a time range.

# Arguments
- `start_time`: Range start.
- `end_time`: Range end. A range crossing midnight is supported.

# Returns
`true` when current local time falls within the range.
"""
now_is_between(value::LocalTime, start_time::Time, end_time::Time) =
    dt_is_between(localtime_time(value), start_time, end_time)

"""Convert an HHMM integer to a `Time` value.

# Arguments
- `hhmm`: Four-digit hour and minute value, such as `1830`.

# Returns
Parsed `Time`.

# Throws
`ArgumentError` for invalid hours or minutes.
"""
function hhmm_to_time(hhmm::Integer)
    hour_value, minute_value = divrem(hhmm, 100)
    (0 <= hour_value <= 23 && 0 <= minute_value <= 59) ||
        throw(ArgumentError("Invalid HHMM value: $hhmm"))
    return Time(hour_value, minute_value)
end

"""Convert a `Time` value to an HHMM integer.

# Arguments
- `value`: Time to convert.

# Returns
HHMM integer.
"""
dt_to_hhmm(value::Time) = hour(value) * 100 + minute(value)

"""Convert a Unix timestamp to a timezone-aware date-time.

# Arguments
- `timestamp`: Unix timestamp in seconds.

# Returns
Timezone-aware `ZonedDateTime` in configured timezone.
"""
tstamp_to_dt(value::LocalTime, timestamp::Real) =
    astimezone(ZonedDateTime(unix2datetime(timestamp), UTC), value.zone)

"""Convert a Unix timestamp to an ISO date-time string in configured timezone.

# Arguments
- `timestamp`: Unix timestamp in seconds.

# Returns
ISO date-time string.
"""
tstamp_to_timestr(value::LocalTime, timestamp::Real) = string(tstamp_to_dt(value, timestamp))

"""Parse a date-time string in configured timezone using a `DateFormat`.

# Arguments
- `text`: Date-time string.
- `pattern`: Julia `DateFormat` pattern.

# Returns
Parsed timezone-aware `ZonedDateTime`.
"""
timestr_to_dt(value::LocalTime, text::AbstractString, pattern::AbstractString) =
    ZonedDateTime(DateTime(text, DateFormat(pattern)), value.zone)

"""Parse a date-time string and return its Unix timestamp.

# Arguments
- `text`: Date-time string.
- `pattern`: Julia `DateFormat` pattern.

# Returns
Unix timestamp in seconds.
"""
timestr_to_tstamp(value::LocalTime, text::AbstractString, pattern::AbstractString) =
    datetime2unix(DateTime(timestr_to_dt(value, text, pattern)))

"""Truncate a date-time to the start of its day.

# Arguments
- `value`: Date-time to truncate.

# Returns
Date-time at `00:00:00` on the same day.
"""
trunc_to_day(value) = floor(value, Day(1))

"""Return the time `days` calendar days before `value`, keeping the wall-clock time like Python's `timedelta`.

An ambiguous local time (the repeated hour when daylight saving ends) takes its first occurrence and a nonexistent one (the skipped hour) moves one hour later, so the result never throws.

# Arguments
- `value`: Timezone-aware date-time.
- `days`: Number of calendar days to go back.

# Returns
Timezone-aware `ZonedDateTime` in the same zone.
"""
function days_before(value::ZonedDateTime, days::Integer)
    local_time = DateTime(value) - Day(days)
    try
        return ZonedDateTime(local_time, value.timezone, 1)
    catch error
        error isa TimeZones.NonExistentTimeError || rethrow()
        return ZonedDateTime(local_time + Hour(1), value.timezone)
    end
end

"""Truncate a date-time to the previous fifteen-minute boundary.

# Arguments
- `value`: Date-time to truncate.

# Returns
Date-time at the previous quarter-hour boundary.
"""
trunc_to_quarthour(value) = floor(value, Minute(15))

"""Return seconds elapsed since the previous fifteen-minute boundary.

# Arguments
- `date`: Date-time to inspect.

# Returns
Elapsed whole seconds.
"""
quarthour_diff_sec(date) = Dates.value(date - trunc_to_quarthour(date)) ÷ 1000

"""Return difference between two date-times in whole seconds.

# Arguments
- `first`: Start date-time.
- `second`: End date-time.

# Returns
Difference in whole seconds, calculated as `second - first`.
"""
date_diff_sec(first, second) = Dates.value(second - first) ÷ 1000

end # module TimeUtil
