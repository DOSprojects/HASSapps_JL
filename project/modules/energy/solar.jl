"""
Solar module for photovoltaic power calculations.
Provides structures and functions for solar installations, panel specifications,
obstructions, and related calculations.

# Example

```julia
include("solar.jl")
using .Solar
using TimeZones

spec = SolarSpec(50.8, 4.35, 35, 180, 0.4,
                 0.5, 2.0, 4,
                 -0.004, 45, 25, 0.01, 10,
                 TimeZone("Europe/Brussels"),
                 [(0.0, 0.0, 1.0, 1.0, 0.0, 1.0)])
tstamp = 1706702400.0  # one UTC instant; selects the local calendar day

calc_pv_power(spec, tstamp, 25.0)
# 0.36471478790267603

day_total, hourly_power = calc_day_power(spec, tstamp)  # cloud-free power for 24 local hours
# day_total == 2.437295179881923
round.(hourly_power, digits=3)
# [0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
#  0.03, 0.14, 0.234, 0.306, 0.351, 0.365, 0.347, 0.299,
#  0.223, 0.126, 0.017, 0.0, 0.0, 0.0, 0.0, 0.0]

calc_panel_shadows(spec, tstamp)         # one Boolean value per panel
# Bool[0, 1, 1, 0]

daily_shadows = calc_day_shadows(spec, tstamp)
length(daily_shadows)                    # one entry per local hour
# 24

daily_panel_shadows = calc_day_panel_shadows(spec, tstamp)
daily_panel_shadows[14]                  # panel flags for the 14th local hour
# Bool[0, 1, 1, 0]

clouds = fill(50, 24)                    # 50 percent cloud for every hour
max_power = fill(2.0, 24)
shadows = daily_panel_shadows            # one Boolean panel array per hour
real_total, real_hourly = calc_real_power_shadow(clouds, max_power, shadows)
real_total
# 36.703125
round.(real_hourly, digits=3)
# [1.812, 1.812, 1.812, 1.812, 1.812, 1.812, 1.812, 1.812,
#  1.812, 1.812, 0.906, 0.906, 0.453, 0.906, 0.453, 0.906,
#  1.359, 1.812, 1.812, 1.812, 1.812, 1.812, 1.812, 1.812]
```

Angles supplied to `SolarSpec` and obstruction tuples are in degrees. Timestamps
are UTC Unix timestamps. Obstruction tuples contain
`(distance, azimuth, width, depth, orientation, height)`.

"""
# =============================================================================
# MODULE SOLAR
# =============================================================================

module Solar

using Dates
using TimeZones

export SolarSpec, calc_real_power, calc_real_power_shadow,
    calc_ometeo_clouds, calc_pv_power, calc_day_power, calc_shadows, calc_day_shadows,
    calc_panel_shadows, calc_day_panel_shadows

const _SOLAR_CONSTANT = 1.361
const _DIFFUSE_FRACTION = 0.1
# Fraction of a panel area that must be covered before it is considered shaded.
const _SHADE_FRACTION_THRESHOLD = 0.15

"Fixed geographic location for a solar installation. Angles are stored in radians.

Fields:
- `latitude`: geographic latitude in radians.
- `longitude`: geographic longitude in degrees for the solar-time correction.
- `timezone`: installation timezone.
"
struct _SolarLocation
    latitude::Float64
    longitude::Float64
    timezone::TimeZone
end

"Construct `_SolarLocation` from degree coordinates and a timezone.

# Arguments
- `latitude`, `longitude`: geographic coordinates in degrees.
- `timezone`: installation timezone.

# Returns
An internal location with latitude stored in radians.
"
function _SolarLocation(latitude::Real, longitude::Real, timezone::TimeZone)
    _SolarLocation(deg2rad(Float64(latitude)), Float64(longitude), timezone)
end

"Panel, thermal and inverter specification for one installation.

Panel tilt and azimuth are stored in radians. Width and height describe one
panel; `panels_n` panels are arranged in one row along the array width.
"
struct _InstallationSpec
    inverter_power::Float64
    panels_n::Int
    panel_width::Float64
    panel_height::Float64
    panel_tilt::Float64
    panel_azimuth::Float64
    panel_power::Float64
    panel_temp_coefficient::Float64
    panel_noct::Float64
    panel_temp_rated::Float64
    panel_roof_effect_coeff::Float64
end

"Construct the internal installation specification from public units.

# Arguments
- `inverter_power`: inverter limit in kW.
- `panel_width`, `panel_height`: dimensions of one panel in metres.
- `panels_n`: number of panels in the row.
- Remaining arguments: panel orientation and thermal parameters.

# Returns
An internal installation with tilt and azimuth stored in radians.
"
function _InstallationSpec(inverter_power::Real, panel_width::Real, panel_height::Real, panels_n::Integer,
                           panel_tilt::Real, panel_azimuth::Real, panel_power::Real,
                           panel_temp_coefficient::Real, panel_noct::Real, panel_temp_rated::Real, panel_roof_effect_coeff::Real)
    if panels_n <= 0
        throw(ArgumentError("panels_n must be positive"))
    end
    _InstallationSpec(Float64(inverter_power), Int(panels_n), Float64(panel_width), Float64(panel_height),
                      deg2rad(Float64(panel_tilt)), deg2rad(Float64(panel_azimuth)),
                      Float64(panel_power),
                      Float64(panel_temp_coefficient),
                      Float64(panel_noct), Float64(panel_temp_rated),
                      Float64(panel_roof_effect_coeff))
end

"One fixed rectangular box relative to the centre of the PV array.

`distance` and `azimuth` locate the obstruction centre. Distance is measured
in metres; azimuth is measured clockwise from north and stored internally as
east/north centre coordinates. `width` and `depth` are horizontal footprint
dimensions in metres. `orientation` is the footprint width-axis bearing,
measured clockwise from north and stored internally in radians. `height` is
the vertical box dimension in metres above the roof or ground plane.
"
struct _Obstruction
    center_x::Float64
    center_y::Float64
    width::Float64
    depth::Float64
    orientation::Float64
    height::Float64
end

"Construct an internal cuboid obstruction from polar position and degree angles.

# Arguments
- `distance`, `azimuth`: obstruction centre relative to the array.
- `width`, `depth`, `height`: cuboid dimensions in metres.
- `orientation`: footprint width-axis bearing in degrees.

# Returns
An obstruction with east/north centre coordinates and radian orientation.
"
function _Obstruction(distance::Real, azimuth::Real, width::Real, depth::Real,
                      orientation::Real, height::Real)
    distance_value = Float64(distance)
    azimuth_rad = deg2rad(Float64(azimuth))
    _Obstruction(distance_value * sin(azimuth_rad), distance_value * cos(azimuth_rad),
                 Float64(width), Float64(depth), deg2rad(Float64(orientation)),
                 Float64(height))
end

"Fixed collection of obstructions; solar position varies by calculation time.

The coordinate convention is x=east, y=north, z=up. Obstruction azimuth
locates the object relative to the array; the sun azimuth determines the
direction of its shadow.
"
struct _ShadowSpec
    obstructions::Vector{_Obstruction}
end

"Normalize an iterable of obstruction tuples into internal obstruction objects.

# Arguments
- `obstructions`: obstruction objects or six-value obstruction tuples.

# Returns
An internal static obstruction collection.
"
function _ShadowSpec(obstructions)
    _ShadowSpec([obstruction isa _Obstruction ? obstruction :
                 _Obstruction(obstruction[1], obstruction[2], obstruction[3],
                              obstruction[4], obstruction[5], obstruction[6])
                 for obstruction in obstructions])
end

"PV array composed of a location, installation specification, and obstructions.

The public constructor accepts angles in degrees and stores them in radians in
the internal specifications.
"
struct SolarSpec
    location::_SolarLocation
    installation::_InstallationSpec
    shadow::_ShadowSpec
end

"Construct a public solar specification from installation and obstruction inputs.

# Arguments
- Positional arguments define location, panel installation, timezone, and obstructions.

# Returns
A `SolarSpec` containing internal location, installation, and shadow data.
"
function SolarSpec(latitude::Real, longitude::Real, panel_tilt::Real, panel_azimuth::Real, panel_power::Real,
                 panel_width::Real, panel_height::Real, panels_n::Integer,
                 panel_temp_coefficient::Real, panel_noct::Real, panel_temp_rated::Real,
                 panel_roof_effect_coeff::Real, inverter_power::Real, timezone::TimeZone,
                 obstructions)
    SolarSpec(_SolarLocation(latitude, longitude, timezone),
              _InstallationSpec(inverter_power, panel_width, panel_height, panels_n, panel_tilt, panel_azimuth, panel_power,
                                panel_temp_coefficient, panel_noct, panel_temp_rated,
                                panel_roof_effect_coeff),
          _ShadowSpec(obstructions))
end

# =============================================================================
# LOCAL SOLAR POWER CALCULATIONS
# =============================================================================

"Clamp power to the physical inverter range.

# Arguments
- `power`: raw power in kW.
- `inverter_power`: non-negative inverter limit in kW.

# Returns
Non-negative inverter-limited power in kW.
"
_inverter_power(power::Real, inverter_power::Real) = max(0.0, min(power, inverter_power))

"Calculate bypassed array power after removing shaded panels.

# Arguments
- `n_panels`: total panel count.
- `n_shaded_panels`: panels removed by bypass diodes.
- `power_per_panel`: power per panel in kW.

# Returns
Remaining array power in kW.
"
_panel_bypass(n_panels::Integer, n_shaded_panels::Integer, power_per_panel::Real) = (n_panels - n_shaded_panels) * power_per_panel

"Extract the 24 local-hour cloud forecast for the date containing `tstamp`.

# Arguments
- `tstamp`: UTC Unix timestamp.
- `times`: Open-Meteo local-time labels in `yyyy-mm-ddTHH:MM` format.
- `clouds`: integer cloud percentages corresponding to `times`.
- `tz`: IANA timezone name used by the forecast labels.

# Returns
`(mean_cloud, hourly_clouds)`, where `hourly_clouds` has 24 entries and
missing hours default to 100 percent cloud.
"
function calc_ometeo_clouds(tstamp::Real, times, clouds, tz::AbstractString="Europe/Brussels")
    zone = TimeZone(tz)
    local_time = astimezone(ZonedDateTime(unix2datetime(tstamp), tz"UTC"), zone)
    day_start = ZonedDateTime(Date(local_time), zone)
    cloud_daily = fill(100, 24)
    cloud_mean = 0
    for hour_index in 0:23
        instant = day_start.utc_datetime + Hour(hour_index)
        label = Dates.format(astimezone(ZonedDateTime(instant, tz"UTC"), zone), dateformat"yyyy-mm-ddTHH:MM")
        index = findfirst(==(label), times)
        if index === nothing
            continue
        end
        cloud_daily[hour_index + 1] = clouds[index]
        cloud_mean += clouds[index]
    end
    return cloud_mean / 24, cloud_daily
end

# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
# SOLAR POWER CALCULATIONS
# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -

"Calculate instantaneous PV output in kW.

# Arguments
- `array`: solar installation specification.
- `tstamp`: UTC Unix timestamp.
- `temp`: ambient temperature in degrees Celsius.

# Returns
PV output in kW, or zero when the sun is below the usable horizon or the
panel faces away from the sun.
"
function calc_pv_power(array::SolarSpec, tstamp::Real, temp::Real)
    sun_elevation, sun_azimuth = _solar_position(array, tstamp)
    if sun_elevation <= 0
        return 0.0
    end
    zenith = deg2rad(90 - sun_elevation)
    cos_zenith = cos(zenith)
    tilt_rad = array.installation.panel_tilt
    az_rad = array.installation.panel_azimuth
    cos_incidence = cos(zenith) * cos(tilt_rad) + sin(zenith) * sin(tilt_rad) * cos(deg2rad(sun_azimuth) - az_rad)
    if cos_incidence <= 0 || zenith >= deg2rad(96.07995)
        return 0.0
    end
    air_mass = 1 / (cos(zenith) + 0.50572 * (96.07995 - rad2deg(zenith))^(-1.6364))
    extraterrestrial = _SOLAR_CONSTANT * 0.7^(air_mass^0.678)
    direct = extraterrestrial * cos_incidence
    if !isfinite(direct) || direct <= 0
        return 0.0
    end
    global_irradiance = direct + extraterrestrial * _DIFFUSE_FRACTION
    temperature_correction = array.installation.panel_temp_coefficient * (temp + ((array.installation.panel_noct - 20) / 800) * global_irradiance + array.installation.panel_roof_effect_coeff * global_irradiance - array.installation.panel_temp_rated)
    return global_irradiance * array.installation.panel_power * (1 + temperature_correction)
end

"Calculate cloud-free hourly PV output for the local calendar day.

# Arguments
- `array`: solar installation specification.
- `tstamp`: UTC Unix timestamp used to select the local calendar date.

# Returns
`(total_power, hourly_power)`, with 24 inverter-limited hourly kW values.
"
function calc_day_power(array::SolarSpec, tstamp::Real)
    zone = array.location.timezone
    local_time = astimezone(ZonedDateTime(unix2datetime(tstamp), tz"UTC"), zone)
    day_start = ZonedDateTime(Date(local_time), zone)
    powers = Float64[]
    power_total = 0.0
    for hour_index in 0:23
        instant = day_start.utc_datetime + Hour(hour_index)
        power = _inverter_power(calc_pv_power(array, datetime2unix(instant), array.installation.panel_temp_rated), array.installation.inverter_power)
        push!(powers, power)
        power_total += power
    end
    return power_total, powers
end

"Apply the cloud attenuation model to hourly maximum power.

# Arguments
- `clouds`: cloud percentages in the range 0..100.
- `max_power`: cloud-free hourly power values in kW.

# Returns
`(total_power, hourly_power)` with one attenuated value per input hour.
"
function calc_real_power(clouds, max_power)
    if length(clouds) != length(max_power)
        throw(ArgumentError("clouds and max_power must have equal lengths"))
    end
    powers = Float64[]
    power_total = 0.0
    for (cloud, max_power_value) in zip(clouds, max_power)
        power = (1 - 0.75 * (cloud / 100)^3) * max_power_value
        push!(powers, power)
        power_total += power
    end
    return (power_total, powers)
end

"Apply cloud attenuation and panel shading to hourly maximum power.

# Arguments
- `clouds`: cloud percentages in the range 0..100.
- `max_power`: cloud-free hourly power values in kW.
- `shadows`: one Boolean panel-shading vector per hour.

# Returns
`(total_power, hourly_power)` with one cloud- and shade-adjusted value per hour.
"
function calc_real_power_shadow(clouds, max_power, shadows)
    if length(clouds) != length(max_power)
        throw(ArgumentError("clouds and max_power must have equal lengths"))
    end
    if length(shadows) != length(max_power)
        throw(ArgumentError("shadows and max_power must have equal lengths"))
    end
    powers = Float64[]
    power_total = 0.0
    for (cloud, max_power_value, panel_shadows) in zip(clouds, max_power, shadows)
        if isempty(panel_shadows)
            throw(ArgumentError("each hourly shadow vector must contain at least one panel"))
        end
        shaded_panels = count(identity, panel_shadows)
        unshaded_fraction = (length(panel_shadows) - shaded_panels) / length(panel_shadows)
        power = (1 - 0.75 * (cloud / 100)^3) * max_power_value
        power *= unshaded_fraction
        push!(powers, power)
        power_total += power
    end
    return (power_total, powers)
end

# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
# SOLAR POWER CALCULATIONS WITH CLOUDS
# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
"Calculate each obstruction's shaded area at one UTC timestamp.

# Arguments
- `array`: solar installation with a static obstruction collection.
- `tstamp`: UTC Unix timestamp.

# Returns
One named result tuple per obstruction, containing `polygon`, `area`, and `fraction`.
"
function calc_shadows(array::SolarSpec, tstamp::Real)
    elevation, azimuth = _solar_position(array, tstamp)
    return [_project_obstruction_shadow(array, obstruction, elevation, azimuth)
            for obstruction in array.shadow.obstructions]
end

"Calculate obstruction shadow areas for each hour of the local calendar day.

# Arguments
- `array`: solar installation with a static obstruction collection.
- `tstamp`: UTC Unix timestamp used to select the local calendar date.

# Returns
A 24-element vector containing the per-obstruction results from `calc_shadows`.
"
function calc_day_shadows(array::SolarSpec, tstamp::Real)
    zone = array.location.timezone
    local_time = astimezone(ZonedDateTime(unix2datetime(tstamp), tz"UTC"), zone)
    day_start = ZonedDateTime(Date(local_time), zone)
    return [calc_shadows(array, datetime2unix(day_start.utc_datetime + Hour(hour_index)))
            for hour_index in 0:23]
end

"Return one shade flag per panel for one UTC timestamp.

Panels are arranged in one row along the array width. 
A panel is shaded when more than `_SHADE_FRACTION_THRESHOLD` of its rectangle is covered by at least one obstruction shadow.

# Arguments
- `array`: solar installation with one row of equal-sized panels.
- `tstamp`: UTC Unix timestamp.

# Returns
A Boolean vector with one entry per panel.
"
function calc_panel_shadows(array::SolarSpec, tstamp::Real)
    shadow_results = calc_shadows(array, tstamp)
    panel_width = array.installation.panel_width
    panel_height = array.installation.panel_height
    panel_area = panel_width * panel_height
    total_width = array.installation.panels_n * panel_width
    shaded = falses(array.installation.panels_n)
    for panel_index in eachindex(shaded)
        x_min = -total_width / 2 + (panel_index - 1) * panel_width
        x_max = x_min + panel_width
        for result in shadow_results
            clipped = _clip_to_bounds(result.polygon, x_min, x_max,
                                      -panel_height / 2, panel_height / 2)
            fraction = _polygon_area(clipped) / panel_area
            if fraction > _SHADE_FRACTION_THRESHOLD
                shaded[panel_index] = true
                break
            end
        end
    end
    return shaded
end

"Return one panel shade-flag array for each hour of the local calendar day.

# Arguments
- `array`: solar installation with one row of equal-sized panels.
- `tstamp`: UTC Unix timestamp used to select the local calendar date.

# Returns
A 24-element vector of Boolean panel arrays.
"
function calc_day_panel_shadows(array::SolarSpec, tstamp::Real)
    zone = array.location.timezone
    local_time = astimezone(ZonedDateTime(unix2datetime(tstamp), tz"UTC"), zone)
    day_start = ZonedDateTime(Date(local_time), zone)
    return [calc_panel_shadows(array, datetime2unix(day_start.utc_datetime + Hour(hour_index)))
            for hour_index in 0:23]
end

# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
# LOCAL FUNCTIONS
# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
"Calculate solar elevation and azimuth for a UTC timestamp.

# Arguments
- `array`: solar installation providing location and longitude.
- `tstamp`: UTC Unix timestamp.

# Returns
`(elevation_deg, azimuth_deg)`, with azimuth measured clockwise from north.
"
function _solar_position(array::SolarSpec, tstamp::Real)
    timestamp = unix2datetime(tstamp)
    day_of_year = dayofyear(timestamp)
    latitude = array.location.latitude
    local_hour = hour(timestamp) + minute(timestamp) / 60 + second(timestamp) / 3600
    b = deg2rad((day_of_year - 81.0) * 360.0 / 365.0)
    equation_of_time = 9.87 * sin(2b) - 7.53 * cos(b) - 1.5 * sin(b)
    solar_time = local_hour + (4 * array.location.longitude + equation_of_time) / 60
    hour_angle = deg2rad(15 * (solar_time - 12.0))
    declination = deg2rad(23.45) * sin(2pi / 365 * (day_of_year - 81))
    sin_elevation = clamp(sin(latitude) * sin(declination) +
                          cos(latitude) * cos(declination) * cos(hour_angle), -1.0, 1.0)
    elevation = asin(sin_elevation)
    azimuth = mod(atan(sin(hour_angle),
                       cos(hour_angle) * sin(latitude) - tan(declination) * cos(latitude)) + pi,
                  2pi)
    return rad2deg(elevation), rad2deg(azimuth)
end

"Project one cuboid obstruction onto the array plane and clip it to the array.

# Arguments
- `array`: installation containing the roof and panel geometry.
- `obstruction`: fixed rectangular obstruction.
- `sun_elevation`: solar elevation in degrees.
- `sun_azimuth`: solar azimuth in degrees clockwise from north.

# Returns
A named tuple with the clipped polygon, shaded area in square metres, and shaded fraction of the full array.
"
function _project_obstruction_shadow(array::SolarSpec, obstruction::_Obstruction, sun_elevation::Real, sun_azimuth::Real)
    if sun_elevation <= 0
        return (polygon=NTuple{2, Float64}[], area=0.0, fraction=0.0)
    end
    inclination = array.installation.panel_tilt
    roof_azimuth = array.installation.panel_azimuth
    normal, width_axis, height_axis = _roof_basis(inclination, roof_azimuth)
    sun = (cosd(sun_elevation) * sind(sun_azimuth),
           cosd(sun_elevation) * cosd(sun_azimuth), sind(sun_elevation))
    shadow_ray = _scale(sun, -1.0)
    denominator = _dot(normal, shadow_ray)
    if abs(denominator) <= eps(Float64)
        return (polygon=NTuple{2, Float64}[], area=0.0, fraction=0.0)
    end
    object_width_axis = (sin(obstruction.orientation), cos(obstruction.orientation), 0.0)
    object_depth_axis = (cos(obstruction.orientation), -sin(obstruction.orientation), 0.0)
    corners = NTuple{2, Float64}[]
    for (width_sign, depth_sign) in ((-1.0, -1.0), (1.0, -1.0),
                                     (1.0, 1.0), (-1.0, 1.0))
        base_x = obstruction.center_x + width_sign * obstruction.width / 2 * object_width_axis[1] + depth_sign * obstruction.depth / 2 * object_depth_axis[1]
        base_y = obstruction.center_y + width_sign * obstruction.width / 2 * object_width_axis[2] + depth_sign * obstruction.depth / 2 * object_depth_axis[2]
        base_z = -tan(inclination) * (base_x * sin(roof_azimuth) + base_y * cos(roof_azimuth))
        top = (base_x, base_y, base_z + obstruction.height)
        distance = -_dot(normal, top) / denominator
        projected = (top[1] + shadow_ray[1] * distance,
                     top[2] + shadow_ray[2] * distance,
                     top[3] + shadow_ray[3] * distance)
        push!(corners, (_dot(projected, width_axis), _dot(projected, height_axis)))
    end
    total_width = array.installation.panels_n * array.installation.panel_width
    total_height = array.installation.panel_height
    clipped = _clip_to_array(corners, total_width, total_height)
    area = _polygon_area(clipped)
    array_area = total_width * total_height
    fraction = array_area > 0 ? area / array_area : 0.0
    return (polygon=clipped, area=area, fraction=fraction)
end

"Build the roof normal and two orthogonal roof-plane basis vectors.

# Arguments
- `inclination`: roof inclination in radians.
- `azimuth`: roof-facing azimuth in radians.

# Returns
`(normal, width_axis, height_axis)` as 3D vectors.
"
function _roof_basis(inclination, azimuth)
    normal = (sin(inclination) * sin(azimuth), sin(inclination) * cos(azimuth), cos(inclination))
    width_axis = (cos(azimuth), -sin(azimuth), 0.0)
    height_axis = (cos(inclination) * sin(azimuth), cos(inclination) * cos(azimuth), -sin(inclination))
    return normal, width_axis, height_axis
end

"Clip a convex polygon against one axis-aligned half-plane.

# Arguments
- `polygon`: ordered 2D polygon vertices.
- `axis`: coordinate index, 1 for x or 2 for y.
- `bound`: clipping coordinate.
- `keep_greater`: whether points greater than the bound are retained.

# Returns
The clipped polygon vertices.
"
function _clip_half_plane(polygon, axis, bound, keep_greater)
    isempty(polygon) && return NTuple{2, Float64}[]
    result = NTuple{2, Float64}[]
    previous = polygon[end]
    previous_inside = keep_greater ? previous[axis] >= bound : previous[axis] <= bound
    for current in polygon
        current_inside = keep_greater ? current[axis] >= bound : current[axis] <= bound
        if current_inside != previous_inside
            fraction = (bound - previous[axis]) / (current[axis] - previous[axis])
            push!(result, (previous[1] + fraction * (current[1] - previous[1]),
                           previous[2] + fraction * (current[2] - previous[2])))
        end
        if current_inside
            push!(result, current)
        end
        previous, previous_inside = current, current_inside
    end
    return result
end

"Clip a polygon to a rectangle centred at the array origin.

# Arguments
- `polygon`: ordered 2D polygon vertices.
- `width`, `height`: rectangle dimensions.

# Returns
The clipped polygon vertices.
"
function _clip_to_array(polygon, width, height)
    clipped = _clip_half_plane(polygon, 1, -width / 2, true)
    clipped = _clip_half_plane(clipped, 1, width / 2, false)
    clipped = _clip_half_plane(clipped, 2, -height / 2, true)
    return _clip_half_plane(clipped, 2, height / 2, false)
end

"Clip a polygon to arbitrary axis-aligned rectangle bounds.

# Arguments
- `polygon`: ordered 2D polygon vertices.
- `x_min`, `x_max`, `y_min`, `y_max`: rectangle limits.

# Returns
The clipped polygon vertices.
"
function _clip_to_bounds(polygon, x_min, x_max, y_min, y_max)
    clipped = _clip_half_plane(polygon, 1, x_min, true)
    clipped = _clip_half_plane(clipped, 1, x_max, false)
    clipped = _clip_half_plane(clipped, 2, y_min, true)
    return _clip_half_plane(clipped, 2, y_max, false)
end

"Return the absolute area of a 2D polygon using the shoelace formula.

# Arguments
- `polygon`: ordered 2D polygon vertices.

# Returns
Polygon area in square metres.
"
function _polygon_area(polygon)
    length(polygon) < 3 && return 0.0
    area = 0.0
    for index in eachindex(polygon)
        next_index = index == lastindex(polygon) ? firstindex(polygon) : index + 1
        area += polygon[index][1] * polygon[next_index][2] - polygon[next_index][1] * polygon[index][2]
    end
    return abs(area) / 2
end

"Return the dot product of two 3D vectors.

# Arguments
- `a`, `b`: 3-component vectors.

# Returns
Scalar dot product.
"
_dot(a, b) = a[1] * b[1] + a[2] * b[2] + a[3] * b[3]

"Scale a 3D vector by `factor`.

# Arguments
- `a`: 3-component vector.
- `factor`: scalar multiplier.

# Returns
Scaled 3-component vector.
"
_scale(a, factor) = (a[1] * factor, a[2] * factor, a[3] * factor)


end # module Solar
