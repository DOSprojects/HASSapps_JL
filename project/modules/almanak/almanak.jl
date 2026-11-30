"""
Astronomical helper library for almanac calculations.

Provides unit conversions, timezone-aware astronomical time handling,
planetary and lunar position calculations, coordinate transformations,
and Sun/Moon rise, set, transit, culmination, and phase calculations.
Angles are expressed in radians unless a function name or returned field
explicitly specifies degrees.
"""
module Almanak

# =============================================================================
# IMPORTS
# =============================================================================
# STANDARD LIBRARY
using Dates
using TimeZones

export AstroObserver, AstroTime,
    AstroEarth, AstroMercury, AstroVenus, AstroMars, AstroJupiter, AstroSaturn, AstroUranus, AstroNeptunus, AstroPluto,
    celestial_data, sun_celestial_data, calc_sun_all, calc_moon_all, calc_planet_all,
    sun_transit_times, moon_rise_set_culm, moon_phases, moon_one_phase

# =============================================================================
# CONSTANTS AND TYPES
# =============================================================================
"Pi."
const _PI = 3.1415926535897932384626433832795

"Half pi."
const _HALFPI = 1.5707963267948966192313216916398

"Two pi, a full turn."
const _TWOPI = 6.283185307179586476925286766559

"Seconds in a day."
const _SECS_IN_DAY = 86400.0

"Julian date of the epoch J2000."
const _J2000 = 2451545.0

"Obliquity of the ecliptic in radians."
const _EARTH_OBLIQUITY = 0.409035

"""One term in a VSOP87 planetary series."""
struct _VSOP87term
    A::Float64  # Amplitude coefficient.
    B::Float64  # Phase coefficient in radians.
    C::Float64  # Frequency coefficient.
end

"Empty VSOP87 series, for the series order a planet does not have."
const _EMPTY_TERM = ()

"""Sine/cosine coefficient pair used by Pluto and lunar series."""
struct _Twoterm
    A::Float64  # Sine coefficient.
    B::Float64  # Cosine coefficient.
end

"""Integer multiplier tuple defining a Pluto periodic argument."""
struct _Plutoterm
    J::Int  # Jupiter argument multiplier.
    S::Int  # Saturn argument multiplier.
    P::Int  # Pluto argument multiplier.
end

"""Integer multiplier tuple defining a lunar periodic argument."""
struct _Moonterm
    D::Int      # Mean elongation multiplier.
    M::Int      # Sun mean anomaly multiplier.
    Mdash::Int  # Moon mean anomaly multiplier.
    F::Int      # Argument of latitude multiplier.
end

"""Grouped longitude, latitude, and radius VSOP87 coefficient tables."""
struct _PlanetSeries
    longitude::Tuple  # Longitude coefficient tables by series order.
    latitude::Tuple   # Latitude coefficient tables by series order.
    radius::Tuple     # Radius coefficient tables by series order.
end

# -----------------------------------------------------------------------------
# DISTANCE CONVERSIONS
# -----------------------------------------------------------------------------
"""Convert astronomical units to kilometers."""
au_to_km(value::Float64) = value * 149597871

"""Convert kilometers to astronomical units."""
km_to_au(value::Float64) = value / 149597871

# -----------------------------------------------------------------------------
# ASTRO OBSERVER AND TIME
# -----------------------------------------------------------------------------

"""Observer location and local-horizon correction parameters.
"""
struct AstroObserver
    latitude_deg::Float64          # Geographic latitude in degrees.
    longitude_deg::Float64         # Geographic longitude in degrees.
    latitude::Float64              # Geographic latitude in radians.
    longitude::Float64             # Geographic longitude in radians.
    elevation::Float64             # Observer elevation in meters.
    obscuring_distance::Float64    # Horizon obstruction distance in meters.
    obscuring_height::Float64      # Horizon obstruction height in meters.
    observeradjustment::Float64    # Combined horizon adjustment in radians.
end

"""Create an observer with geographic position and horizon obstruction data.

# Arguments
- `latitude`: Geographic latitude in degrees, clamped to `[-89.8, 89.8]`.
- `longitude`: Geographic longitude in degrees.
- `elevation`: Observer elevation above sea level in meters.
- `obscuring_distance`: Distance to a horizon obstruction in meters.
- `obscuring_height`: Obstruction height in meters.

# Returns
An `AstroObserver` containing degree and radian coordinates.
"""
function AstroObserver(latitude, longitude, elevation=0.0, obscuring_distance=0.0, obscuring_height=0.0)
    lat = latitude > 89.8 ? 89.8 : (latitude < -89.8 ? -89.8 : latitude)
    theta1 = elevation <= 0.1 ? 0.0 : acos(6356900.0 / (6356900.0 + elevation))
    theta2 = (obscuring_distance <= 0.1 || obscuring_height <= 0.1) ? 0.0 :
             (obscuring_height < 0 ? -1 : 1) * atan(abs(obscuring_height), obscuring_distance)
    return AstroObserver(Float64(lat),Float64(longitude),deg2rad(lat),deg2rad(longitude),Float64(elevation),Float64(obscuring_distance),Float64(obscuring_height),theta1-theta2)
end

"""Timezone-aware time value with precomputed astronomical time scales.

# Fields
- `d`: Local `ZonedDateTime` representation.
- `ts`: Unix timestamp in seconds, normalized from UTC.
- `tzoffset`: Local offset from UTC in minutes.
- `JD`: Julian date.
- `T`, `T_2`, `T_3`, `T_4`: Julian centuries from J2000.0 and powers.
- `rho`, `rho_2`, `rho_3`, `rho_4`, `rho_5`: Scaled Julian centuries and powers.
- `GMST0`: Greenwich mean sidereal time at midnight, in radians.
"""
struct AstroTime
    d::ZonedDateTime  # Local timezone-aware date and time.
    ts::Int           # UTC Unix timestamp in seconds.
    tzoffset::Int     # Local UTC offset in minutes.
    JD::Float64       # Julian date.
    T::Float64        # Julian centuries from J2000.0.
    T_2::Float64      # Square of T.
    T_3::Float64      # Cube of T.
    T_4::Float64      # Fourth power of T.
    rho::Float64      # T divided by 10.
    rho_2::Float64    # Square of rho.
    rho_3::Float64    # Cube of rho.
    rho_4::Float64    # Fourth power of rho.
    rho_5::Float64    # Fifth power of rho.
    GMST0::Float64    # Greenwich mean sidereal time at midnight in radians.
end

"""Create a timezone-aware astronomical time value.

# Arguments
- `value`: `nothing`, `DateTime`, `ZonedDateTime`, or Unix timestamp.
- `tz`: Time zone used for the returned local representation.

# Returns
An `AstroTime` with UTC-normalized Julian date fields and preserved local time zone.

# Raises
`ArgumentError` if `value` has an unsupported type.
"""
function AstroTime(value=nothing, tz=UTC)
    zone = tz === UTC ? TimeZone("UTC") : tz
    d = if value === nothing
        ZonedDateTime(now(), zone)
    elseif value isa ZonedDateTime
        astimezone(value, zone)
    elseif value isa DateTime
        ZonedDateTime(value, zone)
    elseif value isa Real
        astimezone(ZonedDateTime(unix2datetime(value), TimeZone("UTC")), zone)
    else
        throw(ArgumentError("Expected nothing, a DateTime, ZonedDateTime, or Unix timestamp"))
    end
    utc = d.utc_datetime
    y = year(utc)
    m = month(utc)
    dayv = day(utc) + (hour(utc) + (minute(utc) + second(utc) / 60) / 60) / 24
    if m <= 2
        y -= 1
        m += 12
    end
    A = y ÷ 100
    B = 2 - A + A ÷ 4
    JD = floor(Int, 365.25 * (y + 4716)) + floor(Int, 30.6001 * (m + 1)) + dayv + B - 1524.5
    T = (JD - _J2000) / 36525
    T_2 = T^2
    T_3 = T^3
    T_4 = T^4
    rho = T / 10
    rho_2 = rho^2
    rho_3 = rho^3
    rho_4 = rho^4
    rho_5 = rho^5
    GMST0 = 4.894961 + 6.300388 * (JD - _J2000)
    tzoffset = Int(Dates.value(d.zone.offset) ÷ 60)
    return AstroTime(d, Int(round(datetime2unix(utc))), tzoffset, JD, T, T_2, T_3, T_4, rho, rho_2, rho_3, rho_4, rho_5, GMST0)
end

_add_seconds(t::AstroTime, seconds) = AstroTime(t.d + Millisecond(round(Int, seconds*1000)), t.d.timezone)
"""Truncate an astronomical time to UTC midnight for its calendar date."""
trunc_to_day(t::AstroTime) = AstroTime(DateTime(year(t.d), month(t.d), day(t.d)), t.d.timezone)
_sidereal_time(t::AstroTime, longitude) = mod(t.GMST0 + longitude, _TWOPI)
"""Convert Julian date to Julian century from J2000.0."""
jd_to_jc(value)= (value-_J2000)/36525.0

"""Convert Julian century from J2000.0 to Julian date."""
jc_to_jd(value)=value*36525.0+_J2000

"""Convert a `DateTime` to a Unix-based Julian date."""
date_to_jd(dt::DateTime)= (year(dt) <= 2 ? 0.0 : (datetime2unix(dt)/86400 + 2440587.5))

# -----------------------------------------------------------------------------
# PLANET IDENTIFIERS, VSOP87 DATA AND MOON DATA
# -----------------------------------------------------------------------------

"""
Identifier of the Earth. The data constants `AstroEarth_L0` to `AstroEarth_L4`, `AstroEarth_B0` to `AstroEarth_B4` and
`AstroEarth_R0` to `AstroEarth_R4` hold the VSOP87 series of the heliocentric longitude, latitude and radius vector; the other
planets are built the same way.
"""
const AstroEarth = :AstroEarth
const AstroEarth_L0 = (_VSOP87term(175347046.0, 0.0, 0.0), _VSOP87term(3341656.0, 4.6692568, 6283.07585), _VSOP87term(34894.0, 4.6261, 12566.1517), _VSOP87term(3497.0, 2.7441, 5753.3849), _VSOP87term(3418.0, 2.8289, 3.5231), _VSOP87term(3136.0, 3.6277, 77713.7715), _VSOP87term(2676.0, 4.4181, 7860.4194), _VSOP87term(2343.0, 6.1352, 3930.2097), _VSOP87term(1324.0, 0.7425, 11506.7698), _VSOP87term(1273.0, 2.0371, 529.691), _VSOP87term(1199.0, 1.1096, 1577.3435), _VSOP87term(990.0, 5.233, 5884.927), _VSOP87term(902.0, 2.045, 26.298), _VSOP87term(857.0, 3.508, 398.149), _VSOP87term(780.0, 1.179, 5223.694), _VSOP87term(753.0, 2.533, 5507.553), _VSOP87term(505.0, 4.583, 18849.228), _VSOP87term(492.0, 4.205, 775.523), _VSOP87term(357.0, 2.92, 0.067), _VSOP87term(317.0, 5.849, 11790.629), _VSOP87term(284.0, 1.899, 796.298), _VSOP87term(271.0, 0.315, 10977.079), _VSOP87term(243.0, 0.345, 5486.778), _VSOP87term(206.0, 4.806, 2544.314), _VSOP87term(205.0, 1.869, 5573.143), _VSOP87term(202.0, 2.458, 6069.777), _VSOP87term(156.0, 0.833, 213.299), _VSOP87term(132.0, 3.411, 2942.463), _VSOP87term(126.0, 1.083, 20.775), _VSOP87term(115.0, 0.645, 0.98), _VSOP87term(103.0, 0.636, 4694.003), _VSOP87term(102.0, 0.976, 15720.839), _VSOP87term(102.0, 4.267, 7.114), _VSOP87term(99.0, 6.21, 2146.17), _VSOP87term(98.0, 0.68, 155.42), _VSOP87term(86.0, 5.98, 161000.69), _VSOP87term(85.0, 1.3, 6275.96), _VSOP87term(85.0, 3.67, 71430.7), _VSOP87term(80.0, 1.81, 17260.15), _VSOP87term(79.0, 3.04, 12036.46), _VSOP87term(75.0, 1.76, 5088.63), _VSOP87term(74.0, 3.5, 3154.69), _VSOP87term(74.0, 4.68, 801.82), _VSOP87term(70.0, 0.83, 9437.76), _VSOP87term(62.0, 3.98, 8827.39), _VSOP87term(61.0, 1.82, 7084.9), _VSOP87term(57.0, 2.78, 6286.6), _VSOP87term(56.0, 4.39, 14143.5), _VSOP87term(56.0, 3.47, 6279.55), _VSOP87term(52.0, 0.19, 12139.55), _VSOP87term(52.0, 1.33, 1748.02), _VSOP87term(51.0, 0.28, 5856.48), _VSOP87term(49.0, 0.49, 1194.45), _VSOP87term(41.0, 5.37, 8429.24), _VSOP87term(41.0, 2.4, 19651.05), _VSOP87term(39.0, 6.17, 10447.39), _VSOP87term(37.0, 6.04, 10213.29), _VSOP87term(37.0, 2.57, 1059.38), _VSOP87term(36.0, 1.71, 2352.87), _VSOP87term(36.0, 1.78, 6812.77), _VSOP87term(33.0, 0.59, 17789.85), _VSOP87term(30.0, 0.44, 83996.85), _VSOP87term(30.0, 2.74, 1349.87), _VSOP87term(25.0, 3.16, 4690.48))
const AstroEarth_L1 = (_VSOP87term(628307584999.0, 0.0, 0.0), _VSOP87term(206059.0, 2.678235, 6283.07585), _VSOP87term(4303.0, 2.6351, 12566.1517), _VSOP87term(425.0, 1.59, 3.523), _VSOP87term(119.0, 5.796, 26.298), _VSOP87term(109.0, 2.966, 1577.344), _VSOP87term(93.0, 2.59, 18849.23), _VSOP87term(72.0, 1.14, 529.69), _VSOP87term(68.0, 1.87, 398.15), _VSOP87term(67.0, 4.41, 5507.55), _VSOP87term(59.0, 2.89, 5223.69), _VSOP87term(56.0, 2.17, 155.42), _VSOP87term(45.0, 0.4, 796.3), _VSOP87term(36.0, 0.47, 775.52), _VSOP87term(29.0, 2.65, 7.11), _VSOP87term(21.0, 5.43, 0.98), _VSOP87term(19.0, 1.85, 5486.78), _VSOP87term(19.0, 4.97, 213.3), _VSOP87term(17.0, 2.99, 6275.96), _VSOP87term(16.0, 0.03, 2544.31), _VSOP87term(16.0, 1.43, 2146.17), _VSOP87term(15.0, 1.21, 10977.08), _VSOP87term(12.0, 2.83, 1748.02), _VSOP87term(12.0, 3.26, 5088.63), _VSOP87term(12.0, 5.27, 1194.45), _VSOP87term(12.0, 2.08, 4694.0), _VSOP87term(11.0, 0.77, 553.57), _VSOP87term(10.0, 1.3, 6286.6), _VSOP87term(10.0, 4.24, 1349.87), _VSOP87term(9.0, 2.7, 242.73), _VSOP87term(9.0, 5.64, 951.72), _VSOP87term(8.0, 5.3, 2352.87), _VSOP87term(6.0, 2.65, 9437.76), _VSOP87term(6.0, 4.67, 4690.48))
const AstroEarth_L2 = (_VSOP87term(8722.0, 1.0725, 6283.0758), _VSOP87term(991.0, 3.1416, 0.0), _VSOP87term(295.0, 0.437, 12566.152), _VSOP87term(27.0, 0.05, 3.52), _VSOP87term(16.0, 5.19, 26.3), _VSOP87term(16.0, 3.69, 155.42), _VSOP87term(9.0, 0.3, 18849.23), _VSOP87term(9.0, 2.06, 77713.77), _VSOP87term(7.0, 0.83, 775.52), _VSOP87term(5.0, 4.66, 1577.34), _VSOP87term(4.0, 1.03, 7.11), _VSOP87term(4.0, 3.44, 5573.14), _VSOP87term(3.0, 5.14, 796.3), _VSOP87term(3.0, 6.05, 5507.55), _VSOP87term(3.0, 1.19, 242.73), _VSOP87term(3.0, 6.12, 529.69), _VSOP87term(3.0, 0.3, 398.15), _VSOP87term(3.0, 2.28, 553.57), _VSOP87term(2.0, 4.38, 5223.69), _VSOP87term(2.0, 3.75, 0.98))
const AstroEarth_L3 = (_VSOP87term(289.0, 5.842, 6283.076), _VSOP87term(21.0, 6.05, 12566.15), _VSOP87term(3.0, 5.2, 155.42), _VSOP87term(3.0, 3.14, 0.0), _VSOP87term(1.0, 4.72, 3.52), _VSOP87term(1.0, 5.97, 242.73), _VSOP87term(1.0, 5.54, 18849.23))
const AstroEarth_L4 = (_VSOP87term(8.0, 4.14, 6283.08), _VSOP87term(1.0, 3.28, 12566.15))
const AstroEarth_B0 = (_VSOP87term(280.0, 3.199, 84334.662), _VSOP87term(102.0, 5.422, 5507.553), _VSOP87term(80.0, 3.88, 5223.69), _VSOP87term(44.0, 3.7, 2352.87), _VSOP87term(32.0, 4.0, 1577.34))
const AstroEarth_B1 = (_VSOP87term(227778.0, 3.413766, 6283.07585), _VSOP87term(3806.0, 3.3706, 12566.1517), _VSOP87term(3620.0, 0.0, 0.0), _VSOP87term(72.0, 3.33, 18849.23), _VSOP87term(8.0, 3.89, 5507.55), _VSOP87term(8.0, 1.79, 5223.69), _VSOP87term(6.0, 5.2, 2352.87))
const AstroEarth_B2 = (_VSOP87term(9721.0, 5.1519, 6283.07585), _VSOP87term(233.0, 3.1416, 0.0), _VSOP87term(134.0, 0.644, 12566.152), _VSOP87term(7.0, 1.07, 18849.23))
const AstroEarth_B3 = (_VSOP87term(276.0, 0.595, 6283.076), _VSOP87term(17.0, 3.14, 0.0), _VSOP87term(4.0, 0.12, 12566.15))
const AstroEarth_B4 = (_VSOP87term(6.0, 2.27, 6283.08), _VSOP87term(1.0, 0.0, 0.0))
const AstroEarth_R0 = (_VSOP87term(100013989.0, 0.0, 0.0), _VSOP87term(1670700.0, 3.0984635, 6283.07585), _VSOP87term(13956.0, 3.05525, 12566.1517), _VSOP87term(3084.0, 5.1985, 77713.7715), _VSOP87term(1628.0, 1.1739, 5753.3849), _VSOP87term(1576.0, 2.8469, 7860.4194), _VSOP87term(925.0, 5.453, 11506.77), _VSOP87term(542.0, 4.564, 3930.21), _VSOP87term(472.0, 3.661, 5884.927), _VSOP87term(346.0, 0.964, 5507.553), _VSOP87term(329.0, 5.9, 5223.694), _VSOP87term(307.0, 0.299, 5573.143), _VSOP87term(243.0, 4.273, 11790.629), _VSOP87term(212.0, 5.847, 1577.344), _VSOP87term(186.0, 5.022, 10977.079), _VSOP87term(175.0, 3.012, 18849.228), _VSOP87term(110.0, 5.055, 5486.778), _VSOP87term(98.0, 0.89, 6069.78), _VSOP87term(86.0, 5.69, 15720.84), _VSOP87term(86.0, 1.27, 161000.69), _VSOP87term(65.0, 0.27, 17260.15), _VSOP87term(63.0, 0.92, 529.69), _VSOP87term(57.0, 2.01, 83996.85), _VSOP87term(56.0, 5.24, 71430.7), _VSOP87term(49.0, 3.25, 2544.31), _VSOP87term(47.0, 2.58, 775.52), _VSOP87term(45.0, 5.54, 9437.76), _VSOP87term(43.0, 6.01, 6275.96), _VSOP87term(39.0, 5.36, 4694.0), _VSOP87term(38.0, 2.39, 8827.39), _VSOP87term(37.0, 0.83, 19651.05), _VSOP87term(37.0, 4.9, 12139.55), _VSOP87term(36.0, 1.67, 12036.46), _VSOP87term(35.0, 1.84, 2942.46), _VSOP87term(33.0, 0.24, 7084.9), _VSOP87term(32.0, 0.18, 5088.63), _VSOP87term(32.0, 1.78, 398.15), _VSOP87term(28.0, 1.21, 6286.6), _VSOP87term(28.0, 1.9, 6279.55), _VSOP87term(26.0, 4.59, 10447.39))
const AstroEarth_R1 = (_VSOP87term(103019.0, 1.10749, 6283.07585), _VSOP87term(1721.0, 1.0644, 12566.1517), _VSOP87term(702.0, 3.142, 0.0), _VSOP87term(32.0, 1.02, 18849.23), _VSOP87term(31.0, 2.84, 5507.55), _VSOP87term(25.0, 1.32, 5223.69), _VSOP87term(18.0, 1.42, 1577.34), _VSOP87term(10.0, 5.91, 10977.08), _VSOP87term(9.0, 1.42, 6275.96), _VSOP87term(9.0, 0.27, 5486.78))
const AstroEarth_R2 = (_VSOP87term(4359.0, 5.7846, 6283.0758), _VSOP87term(124.0, 5.579, 12566.152), _VSOP87term(12.0, 3.14, 0.0), _VSOP87term(9.0, 3.63, 77713.77), _VSOP87term(6.0, 1.87, 5573.14), _VSOP87term(3.0, 5.47, 18849.23))
const AstroEarth_R3 = (_VSOP87term(145.0, 4.273, 6283.076), _VSOP87term(7.0, 3.92, 12566.15))
const AstroEarth_R4 = (_VSOP87term(4.0, 2.56, 6283.08),)

"Identifier of Mercury, see `AstroEarth` for its VSOP87 series."
const AstroMercury = :AstroMercury
const AstroMercury_L0 = (_VSOP87term(440250710.0, 0.0, 0.0), _VSOP87term(40989415.0, 1.48302034, 26087.90314157), _VSOP87term(5046294.0, 4.4778549, 52175.8062831), _VSOP87term(855347.0, 1.165203, 78263.709425), _VSOP87term(165590.0, 4.119692, 104351.612566), _VSOP87term(34562.0, 0.77931, 130439.51571), _VSOP87term(7583.0, 3.7135, 156527.4188), _VSOP87term(3560.0, 1.512, 1109.3786), _VSOP87term(1803.0, 4.1033, 5661.332), _VSOP87term(1726.0, 0.3583, 182615.322), _VSOP87term(1590.0, 2.9951, 25028.5212), _VSOP87term(1365.0, 4.5992, 27197.2817), _VSOP87term(1017.0, 0.8803, 31749.2352), _VSOP87term(714.0, 1.541, 24978.525), _VSOP87term(644.0, 5.303, 21535.95), _VSOP87term(451.0, 6.05, 51116.424), _VSOP87term(404.0, 3.282, 208703.225), _VSOP87term(352.0, 5.242, 20426.571), _VSOP87term(345.0, 2.792, 15874.618), _VSOP87term(343.0, 5.765, 955.6), _VSOP87term(339.0, 5.863, 25558.212), _VSOP87term(325.0, 1.337, 53285.185), _VSOP87term(273.0, 2.495, 529.691), _VSOP87term(264.0, 3.917, 57837.138), _VSOP87term(260.0, 0.987, 4551.953), _VSOP87term(239.0, 0.113, 1059.382), _VSOP87term(235.0, 0.267, 11322.664), _VSOP87term(217.0, 0.66, 13521.751), _VSOP87term(209.0, 2.092, 47623.853), _VSOP87term(183.0, 2.629, 27043.503), _VSOP87term(182.0, 2.434, 25661.305), _VSOP87term(176.0, 4.536, 51066.428), _VSOP87term(173.0, 2.452, 24498.83), _VSOP87term(142.0, 3.36, 37410.567), _VSOP87term(138.0, 0.291, 10213.286), _VSOP87term(125.0, 3.721, 39609.655), _VSOP87term(118.0, 2.781, 77204.327), _VSOP87term(106.0, 4.206, 19804.827))
const AstroMercury_L1 = (_VSOP87term(2608814706223.0, 0.0, 0.0), _VSOP87term(1126008.0, 6.2170397, 26087.9031416), _VSOP87term(303471.0, 3.055655, 52175.806283), _VSOP87term(80538.0, 6.10455, 78263.70942), _VSOP87term(21245.0, 2.83532, 104351.61257), _VSOP87term(5592.0, 5.8268, 130439.5157), _VSOP87term(1472.0, 2.5185, 156527.4188), _VSOP87term(388.0, 5.48, 182615.322), _VSOP87term(352.0, 3.052, 1109.379), _VSOP87term(103.0, 2.149, 208703.225), _VSOP87term(94.0, 6.12, 27197.28), _VSOP87term(91.0, 0.0, 24978.52), _VSOP87term(52.0, 5.62, 5661.33), _VSOP87term(44.0, 4.57, 25028.52), _VSOP87term(28.0, 3.04, 51066.43), _VSOP87term(27.0, 5.09, 234791.13))
const AstroMercury_L2 = (_VSOP87term(53050.0, 0.0, 0.0), _VSOP87term(16904.0, 4.69072, 26087.90314), _VSOP87term(7397.0, 1.3474, 52175.8063), _VSOP87term(3018.0, 4.4564, 78263.7094), _VSOP87term(1107.0, 1.2623, 104351.6126), _VSOP87term(378.0, 4.32, 130439.516), _VSOP87term(123.0, 1.069, 156527.419), _VSOP87term(39.0, 4.08, 182615.32), _VSOP87term(15.0, 4.63, 1109.38), _VSOP87term(12.0, 0.79, 208703.23))
const AstroMercury_L3 = (_VSOP87term(188.0, 0.035, 52175.806), _VSOP87term(142.0, 3.125, 26087.903), _VSOP87term(97.0, 3.0, 78263.71), _VSOP87term(44.0, 6.02, 104351.61), _VSOP87term(35.0, 0.0, 0.0), _VSOP87term(18.0, 2.78, 130439.52), _VSOP87term(7.0, 5.82, 156527.42), _VSOP87term(3.0, 2.57, 182615.32))
const AstroMercury_L4 = (_VSOP87term(114.0, 3.1416, 0.0), _VSOP87term(3.0, 2.03, 26087.9), _VSOP87term(2.0, 1.42, 78263.71), _VSOP87term(2.0, 4.5, 52175.81), _VSOP87term(1.0, 4.5, 104351.61), _VSOP87term(1.0, 1.27, 130439.52))
const AstroMercury_L5 = (_VSOP87term(1.0, 3.14, 0.0),)
const AstroMercury_B0 = (_VSOP87term(11737529.0, 1.98357499, 26087.90314157), _VSOP87term(2388077.0, 5.0373896, 52175.8062831), _VSOP87term(1222840.0, 3.1415927, 0.0), _VSOP87term(543252.0, 1.796444, 78263.709425), _VSOP87term(129779.0, 4.832325, 104351.612566), _VSOP87term(31867.0, 1.58088, 130439.51571), _VSOP87term(7963.0, 4.6097, 156527.4188), _VSOP87term(2014.0, 1.3532, 182615.322), _VSOP87term(514.0, 4.378, 208703.225), _VSOP87term(209.0, 2.02, 24978.525), _VSOP87term(208.0, 4.918, 27197.282), _VSOP87term(132.0, 1.119, 234791.128), _VSOP87term(121.0, 1.813, 53285.185), _VSOP87term(100.0, 5.657, 20426.571))
const AstroMercury_B1 = (_VSOP87term(429151.0, 3.501698, 26087.903142), _VSOP87term(146234.0, 3.141593, 0.0), _VSOP87term(22675.0, 0.01515, 52175.80628), _VSOP87term(10895.0, 0.4854, 78263.70942), _VSOP87term(6353.0, 3.4294, 104351.6126), _VSOP87term(2496.0, 0.1605, 130439.5157), _VSOP87term(860.0, 3.185, 156527.419), _VSOP87term(278.0, 6.21, 182615.322), _VSOP87term(86.0, 2.95, 208703.23), _VSOP87term(28.0, 0.29, 27197.28), _VSOP87term(26.0, 5.98, 234791.13))
const AstroMercury_B2 = (_VSOP87term(11831.0, 4.79066, 26087.90314), _VSOP87term(1914.0, 0.0, 0.0), _VSOP87term(1045.0, 1.2122, 52175.8063), _VSOP87term(266.0, 4.434, 78263.709), _VSOP87term(170.0, 1.623, 104351.613), _VSOP87term(96.0, 4.8, 130439.52), _VSOP87term(45.0, 1.61, 156527.42), _VSOP87term(18.0, 4.67, 182615.32), _VSOP87term(7.0, 1.43, 208703.23))
const AstroMercury_B3 = (_VSOP87term(235.0, 0.354, 26087.903), _VSOP87term(161.0, 0.0, 0.0), _VSOP87term(19.0, 4.36, 52175.81), _VSOP87term(6.0, 2.51, 78263.71), _VSOP87term(5.0, 6.14, 104351.61), _VSOP87term(3.0, 3.12, 130439.52), _VSOP87term(2.0, 6.27, 156527.42))
const AstroMercury_B4 = (_VSOP87term(4.0, 1.75, 26087.9), _VSOP87term(1.0, 3.14, 0.0))
const AstroMercury_R0 = (_VSOP87term(39528272.0, 0.0, 0.0), _VSOP87term(7834132.0, 6.1923372, 26087.9031416), _VSOP87term(795526.0, 2.959897, 52175.806283), _VSOP87term(121282.0, 6.010642, 78263.709425), _VSOP87term(21922.0, 2.7782, 104351.61257), _VSOP87term(4354.0, 5.8289, 130439.5157), _VSOP87term(918.0, 2.597, 156527.419), _VSOP87term(290.0, 1.424, 25028.521), _VSOP87term(260.0, 3.028, 27197.282), _VSOP87term(202.0, 5.647, 182615.322), _VSOP87term(201.0, 5.592, 31749.235), _VSOP87term(142.0, 6.253, 24978.525), _VSOP87term(100.0, 3.734, 21535.95))
const AstroMercury_R1 = (_VSOP87term(217348.0, 4.656172, 26087.903142), _VSOP87term(44142.0, 1.42386, 52175.80628), _VSOP87term(10094.0, 4.47466, 78263.70942), _VSOP87term(2433.0, 1.2423, 104351.6126), _VSOP87term(1624.0, 0.0, 0.0), _VSOP87term(604.0, 4.293, 130439.516), _VSOP87term(153.0, 1.061, 156527.419), _VSOP87term(39.0, 4.11, 182615.32))
const AstroMercury_R2 = (_VSOP87term(3118.0, 3.0823, 26087.9031), _VSOP87term(1245.0, 6.1518, 52175.8063), _VSOP87term(425.0, 2.926, 78263.709), _VSOP87term(136.0, 5.98, 104351.613), _VSOP87term(42.0, 2.75, 130439.52), _VSOP87term(22.0, 3.14, 0.0), _VSOP87term(13.0, 5.8, 156527.42))
const AstroMercury_R3 = (_VSOP87term(33.0, 1.68, 26087.9), _VSOP87term(24.0, 4.63, 52175.81), _VSOP87term(12.0, 1.39, 78263.71), _VSOP87term(5.0, 4.44, 104351.61), _VSOP87term(2.0, 1.21, 130439.52))

"Identifier of Venus, see `AstroEarth` for its VSOP87 series."
const AstroVenus = :AstroVenus
const AstroVenus_L0 = (_VSOP87term(317614667.0, 0.0, 0.0), _VSOP87term(1353968.0, 5.5931332, 10213.2855462), _VSOP87term(89892.0, 5.3065, 20426.57109), _VSOP87term(5477.0, 4.4163, 7860.4194), _VSOP87term(3456.0, 2.6996, 11790.6291), _VSOP87term(2372.0, 2.9938, 3930.2097), _VSOP87term(1664.0, 4.2502, 1577.3435), _VSOP87term(1438.0, 4.1575, 9683.5946), _VSOP87term(1317.0, 5.1867, 26.2983), _VSOP87term(1201.0, 6.1536, 30639.8566), _VSOP87term(769.0, 0.816, 9437.763), _VSOP87term(761.0, 1.95, 529.691), _VSOP87term(708.0, 1.065, 775.523), _VSOP87term(585.0, 3.998, 191.448), _VSOP87term(500.0, 4.123, 15720.839), _VSOP87term(429.0, 3.586, 19367.189), _VSOP87term(327.0, 5.677, 5507.553), _VSOP87term(326.0, 4.591, 10404.734), _VSOP87term(232.0, 3.163, 9153.904), _VSOP87term(180.0, 4.653, 1109.379), _VSOP87term(155.0, 5.57, 19651.048), _VSOP87term(128.0, 4.226, 20.775), _VSOP87term(128.0, 0.962, 5661.332), _VSOP87term(106.0, 1.537, 801.821))
const AstroVenus_L1 = (_VSOP87term(1021352943053.0, 0.0, 0.0), _VSOP87term(95708.0, 2.46424, 10213.28555), _VSOP87term(14445.0, 0.51625, 20426.57109), _VSOP87term(213.0, 1.795, 30639.857), _VSOP87term(174.0, 2.655, 26.298), _VSOP87term(152.0, 6.106, 1577.344), _VSOP87term(82.0, 5.7, 191.45), _VSOP87term(70.0, 2.68, 9437.76), _VSOP87term(52.0, 3.6, 775.52), _VSOP87term(38.0, 1.03, 529.69), _VSOP87term(30.0, 1.25, 5507.55), _VSOP87term(25.0, 6.11, 10404.73))
const AstroVenus_L2 = (_VSOP87term(54127.0, 0.0, 0.0), _VSOP87term(3891.0, 0.3451, 10213.2855), _VSOP87term(1338.0, 2.0201, 20426.5711), _VSOP87term(24.0, 2.05, 26.3), _VSOP87term(19.0, 3.54, 30639.86), _VSOP87term(10.0, 3.97, 775.52), _VSOP87term(7.0, 1.52, 1577.34), _VSOP87term(6.0, 1.0, 191.45))
const AstroVenus_L3 = (_VSOP87term(136.0, 4.804, 10213.286), _VSOP87term(78.0, 3.67, 20426.57), _VSOP87term(26.0, 0.0, 0.0))
const AstroVenus_L4 = (_VSOP87term(114.0, 3.1416, 0.0), _VSOP87term(3.0, 5.21, 20426.57), _VSOP87term(2.0, 2.51, 10213.29))
const AstroVenus_L5 = (_VSOP87term(1.0, 3.14, 0.0),)
const AstroVenus_B0 = (_VSOP87term(5923638.0, 0.2670278, 10213.2855462), _VSOP87term(40108.0, 1.14737, 20426.57109), _VSOP87term(32815.0, 3.14159, 0.0), _VSOP87term(1011.0, 1.0895, 30639.8566), _VSOP87term(149.0, 6.254, 18073.705), _VSOP87term(138.0, 0.86, 1577.344), _VSOP87term(130.0, 3.672, 9437.763), _VSOP87term(120.0, 3.705, 2352.866), _VSOP87term(108.0, 4.539, 22003.915))
const AstroVenus_B1 = (_VSOP87term(513348.0, 1.803643, 10213.285546), _VSOP87term(4380.0, 3.3862, 20426.5711), _VSOP87term(199.0, 0.0, 0.0), _VSOP87term(197.0, 2.53, 30639.857))
const AstroVenus_B2 = (_VSOP87term(22378.0, 3.38509, 10213.28555), _VSOP87term(282.0, 0.0, 0.0), _VSOP87term(173.0, 5.256, 20426.571), _VSOP87term(27.0, 3.87, 30639.86))
const AstroVenus_B3 = (_VSOP87term(647.0, 4.992, 10213.286), _VSOP87term(20.0, 3.14, 0.0), _VSOP87term(6.0, 0.77, 20426.57), _VSOP87term(3.0, 5.44, 30639.86))
const AstroVenus_B4 = (_VSOP87term(14.0, 0.32, 10213.29),)
const AstroVenus_R0 = (_VSOP87term(72334821.0, 0.0, 0.0), _VSOP87term(489824.0, 4.021518, 10213.285546), _VSOP87term(1658.0, 4.9021, 20426.5711), _VSOP87term(1632.0, 2.8455, 7860.4194), _VSOP87term(1378.0, 1.1285, 11790.6291), _VSOP87term(498.0, 2.587, 9683.595), _VSOP87term(374.0, 1.423, 3930.21), _VSOP87term(264.0, 5.529, 9437.763), _VSOP87term(237.0, 2.551, 15720.839), _VSOP87term(222.0, 2.013, 19367.189), _VSOP87term(126.0, 2.728, 1577.344), _VSOP87term(119.0, 3.02, 10404.734))
const AstroVenus_R1 = (_VSOP87term(34551.0, 0.89199, 10213.28555), _VSOP87term(234.0, 1.772, 20426.571), _VSOP87term(234.0, 3.142, 0.0))
const AstroVenus_R2 = (_VSOP87term(1407.0, 5.0637, 10213.2855), _VSOP87term(16.0, 5.47, 20426.57), _VSOP87term(13.0, 0.0, 0.0))
const AstroVenus_R3 = (_VSOP87term(50.0, 3.22, 10213.29),)

"Identifier of Mars, see `AstroEarth` for its VSOP87 series."
const AstroMars = :AstroMars
const AstroMars_L0 = (_VSOP87term(620347712.0, 0.0, 0.0), _VSOP87term(18656368.0, 5.050371, 3340.6124267), _VSOP87term(1108217.0, 5.4009984, 6681.2248534), _VSOP87term(91798.0, 5.75479, 10021.83728), _VSOP87term(27745.0, 5.9705, 3.52312), _VSOP87term(12316.0, 0.84956, 2810.92146), _VSOP87term(10610.0, 2.93959, 2281.2305), _VSOP87term(8927.0, 4.157, 0.0173), _VSOP87term(8716.0, 6.1101, 13362.4497), _VSOP87term(7775.0, 3.3397, 5621.8429), _VSOP87term(6798.0, 0.3646, 398.149), _VSOP87term(4161.0, 0.2281, 2942.4634), _VSOP87term(3575.0, 1.6619, 2544.3144), _VSOP87term(3075.0, 0.857, 191.4483), _VSOP87term(2938.0, 6.0789, 0.0673), _VSOP87term(2628.0, 0.6481, 3337.0893), _VSOP87term(2580.0, 0.03, 3344.1355), _VSOP87term(2389.0, 5.039, 796.298), _VSOP87term(1799.0, 0.6563, 529.691), _VSOP87term(1546.0, 2.9158, 1751.5395), _VSOP87term(1528.0, 1.1498, 6151.5339), _VSOP87term(1286.0, 3.068, 2146.1654), _VSOP87term(1264.0, 3.6228, 5092.152), _VSOP87term(1025.0, 3.6933, 8962.4553), _VSOP87term(892.0, 0.183, 16703.062), _VSOP87term(859.0, 2.401, 2914.014), _VSOP87term(833.0, 4.495, 3340.63), _VSOP87term(833.0, 2.464, 3340.595), _VSOP87term(749.0, 3.822, 155.42), _VSOP87term(724.0, 0.675, 3738.761), _VSOP87term(713.0, 3.663, 1059.382), _VSOP87term(655.0, 0.489, 3127.313), _VSOP87term(636.0, 2.922, 8432.764), _VSOP87term(553.0, 4.475, 1748.016), _VSOP87term(550.0, 3.81, 0.98), _VSOP87term(472.0, 3.625, 1194.447), _VSOP87term(426.0, 0.554, 6283.076), _VSOP87term(415.0, 0.497, 213.299), _VSOP87term(312.0, 0.999, 6677.702), _VSOP87term(307.0, 0.381, 6684.748), _VSOP87term(302.0, 4.486, 3532.061), _VSOP87term(299.0, 2.783, 6254.627), _VSOP87term(293.0, 4.221, 20.775), _VSOP87term(284.0, 5.769, 3149.164), _VSOP87term(281.0, 5.882, 1349.867), _VSOP87term(274.0, 0.542, 3340.545), _VSOP87term(274.0, 0.134, 3340.68), _VSOP87term(239.0, 5.372, 4136.91), _VSOP87term(236.0, 5.755, 3333.499), _VSOP87term(231.0, 1.282, 3870.303), _VSOP87term(221.0, 3.505, 382.897), _VSOP87term(204.0, 2.821, 1221.849), _VSOP87term(193.0, 3.357, 3.59), _VSOP87term(189.0, 1.491, 9492.146), _VSOP87term(179.0, 1.006, 951.718), _VSOP87term(174.0, 2.414, 553.569), _VSOP87term(172.0, 0.439, 5486.778), _VSOP87term(160.0, 3.949, 4562.461), _VSOP87term(144.0, 1.419, 135.065), _VSOP87term(140.0, 3.326, 2700.715), _VSOP87term(138.0, 4.301, 7.114), _VSOP87term(131.0, 4.045, 12303.068), _VSOP87term(128.0, 2.208, 1592.596), _VSOP87term(128.0, 1.807, 5088.629), _VSOP87term(117.0, 3.128, 7903.073), _VSOP87term(113.0, 3.701, 1589.073), _VSOP87term(110.0, 1.052, 242.729), _VSOP87term(105.0, 0.785, 8827.39), _VSOP87term(100.0, 3.243, 11773.377))
const AstroMars_L1 = (_VSOP87term(334085627474.0, 0.0, 0.0), _VSOP87term(1458227.0, 3.6042605, 3340.6124267), _VSOP87term(164901.0, 3.926313, 6681.224853), _VSOP87term(19963.0, 4.26594, 10021.83728), _VSOP87term(3452.0, 4.7321, 3.5231), _VSOP87term(2485.0, 4.6128, 13362.4497), _VSOP87term(842.0, 4.459, 2281.23), _VSOP87term(538.0, 5.016, 398.149), _VSOP87term(521.0, 4.994, 3344.136), _VSOP87term(433.0, 2.561, 191.448), _VSOP87term(430.0, 5.316, 155.42), _VSOP87term(382.0, 3.539, 796.298), _VSOP87term(314.0, 4.963, 16703.062), _VSOP87term(283.0, 3.16, 2544.314), _VSOP87term(206.0, 4.569, 2146.165), _VSOP87term(169.0, 1.329, 3337.089), _VSOP87term(158.0, 4.185, 1751.54), _VSOP87term(134.0, 2.233, 0.98), _VSOP87term(134.0, 5.974, 1748.016), _VSOP87term(118.0, 6.024, 6151.534), _VSOP87term(117.0, 2.213, 1059.382), _VSOP87term(114.0, 2.129, 1194.447), _VSOP87term(114.0, 5.428, 3738.761), _VSOP87term(91.0, 1.1, 1349.87), _VSOP87term(85.0, 3.91, 553.57), _VSOP87term(83.0, 5.3, 6684.75), _VSOP87term(81.0, 4.43, 529.69), _VSOP87term(80.0, 2.25, 8962.46), _VSOP87term(73.0, 2.5, 951.72), _VSOP87term(73.0, 5.84, 242.73), _VSOP87term(71.0, 3.86, 2914.01), _VSOP87term(68.0, 5.02, 382.9), _VSOP87term(65.0, 1.02, 3340.6), _VSOP87term(65.0, 3.05, 3340.63), _VSOP87term(62.0, 4.15, 3149.16), _VSOP87term(57.0, 3.89, 4136.91), _VSOP87term(48.0, 4.87, 213.3), _VSOP87term(48.0, 1.18, 3333.5), _VSOP87term(47.0, 1.31, 3185.19), _VSOP87term(41.0, 0.71, 1592.6), _VSOP87term(40.0, 2.73, 7.11), _VSOP87term(40.0, 5.32, 20043.67), _VSOP87term(33.0, 5.41, 6283.08), _VSOP87term(28.0, 0.05, 9492.15), _VSOP87term(27.0, 3.89, 1221.85), _VSOP87term(27.0, 5.11, 2700.72))
const AstroMars_L2 = (_VSOP87term(58016.0, 2.04979, 3340.61243), _VSOP87term(54188.0, 0.0, 0.0), _VSOP87term(13908.0, 2.45742, 6681.22485), _VSOP87term(2465.0, 2.8, 10021.8373), _VSOP87term(398.0, 3.141, 13362.45), _VSOP87term(222.0, 3.194, 3.523), _VSOP87term(121.0, 0.543, 155.42), _VSOP87term(62.0, 3.49, 16703.06), _VSOP87term(54.0, 3.54, 3344.14), _VSOP87term(34.0, 6.0, 2281.23), _VSOP87term(32.0, 4.14, 191.45), _VSOP87term(30.0, 2.0, 796.3), _VSOP87term(23.0, 4.33, 242.73), _VSOP87term(22.0, 3.45, 398.15), _VSOP87term(20.0, 5.42, 553.57), _VSOP87term(16.0, 0.66, 0.98), _VSOP87term(16.0, 6.11, 2146.17), _VSOP87term(16.0, 1.22, 1748.02), _VSOP87term(15.0, 6.1, 3185.19), _VSOP87term(14.0, 4.02, 951.72), _VSOP87term(14.0, 2.62, 1349.87), _VSOP87term(13.0, 0.6, 1194.45), _VSOP87term(12.0, 3.86, 6684.75), _VSOP87term(11.0, 4.72, 2544.31), _VSOP87term(10.0, 0.25, 382.9), _VSOP87term(9.0, 0.68, 1059.38), _VSOP87term(9.0, 3.83, 20043.67), _VSOP87term(9.0, 3.88, 3738.76), _VSOP87term(8.0, 5.46, 1751.54), _VSOP87term(7.0, 2.58, 3149.16), _VSOP87term(7.0, 2.38, 4136.91), _VSOP87term(6.0, 5.48, 1592.6), _VSOP87term(6.0, 2.34, 3097.88))
const AstroMars_L3 = (_VSOP87term(1482.0, 0.4443, 3340.6124), _VSOP87term(662.0, 0.885, 6681.225), _VSOP87term(188.0, 1.288, 10021.837), _VSOP87term(41.0, 1.65, 13362.45), _VSOP87term(26.0, 0.0, 0.0), _VSOP87term(23.0, 2.05, 155.42), _VSOP87term(10.0, 1.58, 3.52), _VSOP87term(8.0, 2.0, 16703.06), _VSOP87term(5.0, 2.82, 242.73), _VSOP87term(4.0, 2.02, 3344.14), _VSOP87term(3.0, 4.59, 3185.19), _VSOP87term(3.0, 0.65, 553.57))
const AstroMars_L4 = (_VSOP87term(114.0, 3.1416, 0.0), _VSOP87term(29.0, 5.64, 6681.22), _VSOP87term(24.0, 5.14, 3340.61), _VSOP87term(11.0, 6.03, 10021.84), _VSOP87term(3.0, 0.13, 13362.45), _VSOP87term(3.0, 3.56, 155.42), _VSOP87term(1.0, 0.49, 16703.06), _VSOP87term(1.0, 1.32, 242.73))
const AstroMars_L5 = (_VSOP87term(1.0, 3.14, 0.0), _VSOP87term(1.0, 4.04, 6681.22))
const AstroMars_B0 = (_VSOP87term(3197135.0, 3.7683204, 3340.6124267), _VSOP87term(298033.0, 4.10617, 6681.224853), _VSOP87term(289105.0, 0.0, 0.0), _VSOP87term(31366.0, 4.44651, 10021.83728), _VSOP87term(3484.0, 4.7881, 13362.4497), _VSOP87term(443.0, 5.026, 3344.136), _VSOP87term(443.0, 5.652, 3337.089), _VSOP87term(399.0, 5.131, 16703.062), _VSOP87term(293.0, 3.793, 2281.23), _VSOP87term(182.0, 6.136, 6151.534), _VSOP87term(163.0, 4.264, 529.691), _VSOP87term(160.0, 2.232, 1059.382), _VSOP87term(149.0, 2.165, 5621.843), _VSOP87term(143.0, 1.182, 3340.595), _VSOP87term(143.0, 3.213, 3340.63), _VSOP87term(139.0, 2.418, 8962.455))
const AstroMars_B1 = (_VSOP87term(350069.0, 5.368478, 3340.612427), _VSOP87term(14116.0, 3.14159, 0.0), _VSOP87term(9671.0, 5.4788, 6681.2249), _VSOP87term(1472.0, 3.2021, 10021.8373), _VSOP87term(426.0, 3.408, 13362.45), _VSOP87term(102.0, 0.776, 3337.089), _VSOP87term(79.0, 3.72, 16703.06), _VSOP87term(33.0, 3.46, 5621.84), _VSOP87term(26.0, 2.48, 2281.23))
const AstroMars_B2 = (_VSOP87term(16727.0, 0.60221, 3340.61243), _VSOP87term(4987.0, 3.1416, 0.0), _VSOP87term(302.0, 5.559, 6681.225), _VSOP87term(26.0, 1.9, 13362.45), _VSOP87term(21.0, 0.92, 10021.84), _VSOP87term(12.0, 2.24, 3337.09), _VSOP87term(8.0, 2.25, 16703.06))
const AstroMars_B3 = (_VSOP87term(607.0, 1.981, 3340.612), _VSOP87term(43.0, 0.0, 0.0), _VSOP87term(14.0, 1.8, 6681.22), _VSOP87term(3.0, 3.45, 10021.84))
const AstroMars_B4 = (_VSOP87term(13.0, 0.0, 0.0), _VSOP87term(11.0, 3.46, 3340.61), _VSOP87term(1.0, 0.5, 6681.22))
const AstroMars_R0 = (_VSOP87term(153033488.0, 0.0, 0.0), _VSOP87term(14184953.0, 3.47971284, 3340.6124267), _VSOP87term(660776.0, 3.817834, 6681.224853), _VSOP87term(46179.0, 4.15595, 10021.83728), _VSOP87term(8110.0, 5.5596, 2810.9215), _VSOP87term(7485.0, 1.7724, 5621.8429), _VSOP87term(5523.0, 1.3644, 2281.2305), _VSOP87term(3825.0, 4.4941, 13362.4497), _VSOP87term(2484.0, 4.9255, 2942.4634), _VSOP87term(2307.0, 0.0908, 2544.3144), _VSOP87term(1999.0, 5.3606, 3337.0893), _VSOP87term(1960.0, 4.7425, 3344.1355), _VSOP87term(1167.0, 2.1126, 5092.152), _VSOP87term(1103.0, 5.0091, 398.149), _VSOP87term(992.0, 5.839, 6151.534), _VSOP87term(899.0, 4.408, 529.691), _VSOP87term(807.0, 2.102, 1059.382), _VSOP87term(798.0, 3.448, 796.298), _VSOP87term(741.0, 1.499, 2146.165), _VSOP87term(726.0, 1.245, 8432.764), _VSOP87term(692.0, 2.134, 8962.455), _VSOP87term(633.0, 0.894, 3340.595), _VSOP87term(633.0, 2.924, 3340.63), _VSOP87term(630.0, 1.287, 1751.54), _VSOP87term(574.0, 0.829, 2914.014), _VSOP87term(526.0, 5.383, 3738.761), _VSOP87term(473.0, 5.199, 3127.313), _VSOP87term(348.0, 4.832, 16703.062), _VSOP87term(284.0, 2.907, 3532.061), _VSOP87term(280.0, 5.257, 6283.076), _VSOP87term(276.0, 1.218, 6254.627), _VSOP87term(275.0, 2.908, 1748.016), _VSOP87term(270.0, 3.764, 5884.927), _VSOP87term(239.0, 2.037, 1194.447), _VSOP87term(234.0, 5.105, 5486.778), _VSOP87term(228.0, 3.255, 6872.673), _VSOP87term(223.0, 4.199, 3149.164), _VSOP87term(219.0, 5.583, 191.448), _VSOP87term(208.0, 5.255, 3340.545), _VSOP87term(208.0, 4.846, 3340.68), _VSOP87term(186.0, 5.699, 6677.702), _VSOP87term(183.0, 5.081, 6684.748), _VSOP87term(179.0, 4.184, 3333.499), _VSOP87term(176.0, 5.953, 3870.303), _VSOP87term(164.0, 3.799, 4136.91))
const AstroMars_R1 = (_VSOP87term(1107433.0, 2.0325052, 3340.6124267), _VSOP87term(103176.0, 2.370718, 6681.224853), _VSOP87term(12877.0, 0.0, 0.0), _VSOP87term(10816.0, 2.70888, 10021.83728), _VSOP87term(1195.0, 3.047, 13362.4497), _VSOP87term(439.0, 2.888, 2281.23), _VSOP87term(396.0, 3.423, 3344.136), _VSOP87term(183.0, 1.584, 2544.314), _VSOP87term(136.0, 3.385, 16703.062), _VSOP87term(128.0, 6.043, 3337.089), _VSOP87term(128.0, 0.63, 1059.382), _VSOP87term(127.0, 1.954, 796.298), _VSOP87term(118.0, 2.998, 2146.165), _VSOP87term(88.0, 3.42, 398.15), _VSOP87term(83.0, 3.86, 3738.76), _VSOP87term(76.0, 4.45, 6151.53), _VSOP87term(72.0, 2.76, 529.69), _VSOP87term(67.0, 2.55, 1751.54), _VSOP87term(66.0, 4.41, 1748.02), _VSOP87term(58.0, 0.54, 1194.45), _VSOP87term(54.0, 0.68, 8962.46), _VSOP87term(51.0, 3.73, 6684.75), _VSOP87term(49.0, 5.73, 3340.6), _VSOP87term(49.0, 1.48, 3340.63), _VSOP87term(48.0, 2.58, 3149.16), _VSOP87term(48.0, 2.29, 2914.01), _VSOP87term(39.0, 2.32, 4136.91))
const AstroMars_R2 = (_VSOP87term(44242.0, 0.47931, 3340.61243), _VSOP87term(8138.0, 0.87, 6681.2249), _VSOP87term(1275.0, 1.2259, 10021.8373), _VSOP87term(187.0, 1.573, 13362.45), _VSOP87term(52.0, 3.14, 0.0), _VSOP87term(41.0, 1.97, 3344.14), _VSOP87term(27.0, 1.92, 16703.06), _VSOP87term(18.0, 4.43, 2281.23), _VSOP87term(12.0, 4.53, 3185.19), _VSOP87term(10.0, 5.39, 1059.38), _VSOP87term(10.0, 0.42, 796.3))
const AstroMars_R3 = (_VSOP87term(1113.0, 5.1499, 3340.6124), _VSOP87term(424.0, 5.613, 6681.225), _VSOP87term(100.0, 5.997, 10021.837), _VSOP87term(20.0, 0.08, 13362.45), _VSOP87term(5.0, 3.14, 0.0), _VSOP87term(3.0, 0.43, 16703.06))
const AstroMars_R4 = (_VSOP87term(20.0, 3.58, 3340.61), _VSOP87term(16.0, 4.05, 6681.22), _VSOP87term(6.0, 4.46, 10021.84), _VSOP87term(2.0, 4.84, 13362.45))

"Identifier of Jupiter, see `AstroEarth` for its VSOP87 series."
const AstroJupiter = :AstroJupiter
const AstroJupiter_L0 = (_VSOP87term(59954691.0, 0.0, 0.0), _VSOP87term(9695899.0, 5.0619179, 529.6909651), _VSOP87term(573610.0, 1.444062, 7.113547), _VSOP87term(306389.0, 5.417347, 1059.38193), _VSOP87term(97178.0, 4.14265, 632.78374), _VSOP87term(72903.0, 3.64043, 522.57742), _VSOP87term(64264.0, 3.41145, 103.09277), _VSOP87term(39806.0, 2.29377, 419.48464), _VSOP87term(38858.0, 1.27232, 316.39187), _VSOP87term(27965.0, 1.78455, 536.80451), _VSOP87term(13590.0, 5.77481, 1589.0729), _VSOP87term(8769.0, 3.63, 949.1756), _VSOP87term(8246.0, 3.5823, 206.1855), _VSOP87term(7368.0, 5.081, 735.8765), _VSOP87term(6263.0, 0.025, 213.2991), _VSOP87term(6114.0, 4.5132, 1162.4747), _VSOP87term(5305.0, 4.1863, 1052.2684), _VSOP87term(5305.0, 1.3067, 14.2271), _VSOP87term(4905.0, 1.3208, 110.2063), _VSOP87term(4647.0, 4.6996, 3.9322), _VSOP87term(3045.0, 4.3168, 426.5982), _VSOP87term(2610.0, 1.5667, 846.0828), _VSOP87term(2028.0, 1.0638, 3.1814), _VSOP87term(1921.0, 0.9717, 639.8973), _VSOP87term(1765.0, 2.1415, 1066.4955), _VSOP87term(1723.0, 3.8804, 1265.5675), _VSOP87term(1633.0, 3.582, 515.4639), _VSOP87term(1432.0, 4.2968, 625.6702), _VSOP87term(973.0, 4.098, 95.979), _VSOP87term(884.0, 2.437, 412.371), _VSOP87term(733.0, 6.085, 838.969), _VSOP87term(731.0, 3.806, 1581.959), _VSOP87term(709.0, 1.293, 742.99), _VSOP87term(692.0, 6.134, 2118.764), _VSOP87term(614.0, 4.109, 1478.867), _VSOP87term(582.0, 4.54, 309.278), _VSOP87term(495.0, 3.756, 323.505), _VSOP87term(441.0, 2.958, 454.909), _VSOP87term(417.0, 1.036, 2.448), _VSOP87term(390.0, 4.897, 1692.166), _VSOP87term(376.0, 4.703, 1368.66), _VSOP87term(341.0, 5.715, 533.623), _VSOP87term(330.0, 4.74, 0.048), _VSOP87term(262.0, 1.877, 0.963), _VSOP87term(261.0, 0.82, 380.128), _VSOP87term(257.0, 3.724, 199.072), _VSOP87term(244.0, 5.22, 728.763), _VSOP87term(235.0, 1.227, 909.819), _VSOP87term(220.0, 1.651, 543.918), _VSOP87term(207.0, 1.855, 525.759), _VSOP87term(202.0, 1.807, 1375.774), _VSOP87term(197.0, 5.293, 1155.361), _VSOP87term(175.0, 3.73, 942.062), _VSOP87term(175.0, 3.226, 1898.351), _VSOP87term(175.0, 5.91, 956.289), _VSOP87term(158.0, 4.365, 1795.258), _VSOP87term(151.0, 3.906, 74.782), _VSOP87term(149.0, 4.377, 1685.052), _VSOP87term(141.0, 3.136, 491.558), _VSOP87term(138.0, 1.318, 1169.588), _VSOP87term(131.0, 4.169, 1045.155), _VSOP87term(117.0, 2.5, 1596.186), _VSOP87term(117.0, 3.389, 0.521), _VSOP87term(106.0, 4.554, 526.51))
const AstroJupiter_L1 = (_VSOP87term(52993480757.0, 0.0, 0.0), _VSOP87term(489741.0, 4.220667, 529.690965), _VSOP87term(228919.0, 6.026475, 7.113547), _VSOP87term(27655.0, 4.57266, 1059.38193), _VSOP87term(20721.0, 5.45939, 522.57742), _VSOP87term(12106.0, 0.16986, 536.80451), _VSOP87term(6068.0, 4.4242, 103.0928), _VSOP87term(5434.0, 3.9848, 419.4846), _VSOP87term(4238.0, 5.8901, 14.2271), _VSOP87term(2212.0, 5.2677, 206.1855), _VSOP87term(1746.0, 4.9267, 1589.0729), _VSOP87term(1296.0, 5.5513, 3.1814), _VSOP87term(1173.0, 5.8565, 1052.2684), _VSOP87term(1163.0, 0.5145, 3.9322), _VSOP87term(1099.0, 5.307, 515.4639), _VSOP87term(1007.0, 0.4648, 735.8765), _VSOP87term(1004.0, 3.1504, 426.5982), _VSOP87term(848.0, 5.758, 110.206), _VSOP87term(827.0, 4.803, 213.299), _VSOP87term(816.0, 0.586, 1066.495), _VSOP87term(725.0, 5.518, 639.897), _VSOP87term(568.0, 5.989, 625.67), _VSOP87term(474.0, 4.132, 412.371), _VSOP87term(413.0, 5.737, 95.979), _VSOP87term(345.0, 4.242, 632.784), _VSOP87term(336.0, 3.732, 1162.475), _VSOP87term(234.0, 4.035, 949.176), _VSOP87term(234.0, 6.243, 309.278), _VSOP87term(199.0, 1.505, 838.969), _VSOP87term(195.0, 2.219, 323.505), _VSOP87term(187.0, 6.086, 742.99), _VSOP87term(184.0, 6.28, 543.918), _VSOP87term(171.0, 5.417, 199.072), _VSOP87term(131.0, 0.626, 728.763), _VSOP87term(115.0, 0.68, 846.083), _VSOP87term(115.0, 5.286, 2118.764), _VSOP87term(108.0, 4.493, 956.289), _VSOP87term(80.0, 5.82, 1045.15), _VSOP87term(72.0, 5.34, 942.06), _VSOP87term(70.0, 5.97, 532.87), _VSOP87term(67.0, 5.73, 21.34), _VSOP87term(66.0, 0.13, 526.51), _VSOP87term(65.0, 6.09, 1581.96), _VSOP87term(59.0, 0.59, 1155.36), _VSOP87term(58.0, 0.99, 1596.19), _VSOP87term(57.0, 5.97, 1169.59), _VSOP87term(57.0, 1.41, 533.62), _VSOP87term(55.0, 5.43, 10.29), _VSOP87term(52.0, 5.73, 117.32), _VSOP87term(52.0, 0.23, 1368.66), _VSOP87term(50.0, 6.08, 525.76), _VSOP87term(47.0, 3.63, 1478.87), _VSOP87term(47.0, 0.51, 1265.57), _VSOP87term(40.0, 4.16, 1692.17), _VSOP87term(34.0, 0.1, 302.16), _VSOP87term(33.0, 5.04, 220.41), _VSOP87term(32.0, 5.37, 508.35), _VSOP87term(29.0, 5.42, 1272.68), _VSOP87term(29.0, 3.36, 4.67), _VSOP87term(29.0, 0.76, 88.87), _VSOP87term(25.0, 1.61, 831.86))
const AstroJupiter_L2 = (_VSOP87term(47234.0, 4.32148, 7.11355), _VSOP87term(38966.0, 0.0, 0.0), _VSOP87term(30629.0, 2.93021, 529.69097), _VSOP87term(3189.0, 1.055, 522.5774), _VSOP87term(2729.0, 4.8455, 536.8045), _VSOP87term(2723.0, 3.4141, 1059.3819), _VSOP87term(1721.0, 4.1873, 14.2271), _VSOP87term(383.0, 5.768, 419.485), _VSOP87term(378.0, 0.76, 515.464), _VSOP87term(367.0, 6.055, 103.093), _VSOP87term(337.0, 3.786, 3.181), _VSOP87term(308.0, 0.694, 206.186), _VSOP87term(218.0, 3.814, 1589.073), _VSOP87term(199.0, 5.34, 1066.495), _VSOP87term(197.0, 2.484, 3.932), _VSOP87term(156.0, 1.406, 1052.268), _VSOP87term(146.0, 3.814, 639.897), _VSOP87term(142.0, 1.634, 426.598), _VSOP87term(130.0, 5.837, 412.371), _VSOP87term(117.0, 1.414, 625.67), _VSOP87term(97.0, 4.03, 110.21), _VSOP87term(91.0, 1.11, 95.98), _VSOP87term(87.0, 2.52, 632.78), _VSOP87term(79.0, 4.64, 543.92), _VSOP87term(72.0, 2.22, 735.88), _VSOP87term(58.0, 0.83, 199.07), _VSOP87term(57.0, 3.12, 213.3), _VSOP87term(49.0, 1.67, 309.28), _VSOP87term(40.0, 4.02, 21.34), _VSOP87term(40.0, 0.62, 323.51), _VSOP87term(36.0, 2.33, 728.76), _VSOP87term(29.0, 3.61, 10.29), _VSOP87term(28.0, 3.24, 838.97), _VSOP87term(26.0, 4.5, 742.99), _VSOP87term(26.0, 2.51, 1162.47), _VSOP87term(25.0, 1.22, 1045.15), _VSOP87term(24.0, 3.01, 956.29), _VSOP87term(19.0, 4.29, 532.87), _VSOP87term(18.0, 0.81, 508.35), _VSOP87term(17.0, 4.2, 2118.76), _VSOP87term(17.0, 1.83, 526.51), _VSOP87term(15.0, 5.81, 1596.19), _VSOP87term(15.0, 0.68, 942.06), _VSOP87term(15.0, 4.0, 117.32), _VSOP87term(14.0, 5.95, 316.39), _VSOP87term(14.0, 1.8, 302.16), _VSOP87term(13.0, 2.52, 88.87), _VSOP87term(13.0, 4.37, 1169.59), _VSOP87term(11.0, 4.44, 525.76), _VSOP87term(10.0, 1.72, 1581.96), _VSOP87term(9.0, 2.18, 1155.36), _VSOP87term(9.0, 3.29, 220.41), _VSOP87term(9.0, 3.32, 831.86), _VSOP87term(8.0, 5.76, 846.08), _VSOP87term(8.0, 2.71, 533.62), _VSOP87term(7.0, 2.18, 1265.57), _VSOP87term(6.0, 0.5, 949.18))
const AstroJupiter_L3 = (_VSOP87term(6502.0, 2.5986, 7.1135), _VSOP87term(1357.0, 1.3464, 529.691), _VSOP87term(471.0, 2.475, 14.227), _VSOP87term(417.0, 3.245, 536.805), _VSOP87term(353.0, 2.974, 522.577), _VSOP87term(155.0, 2.076, 1059.382), _VSOP87term(87.0, 2.51, 515.46), _VSOP87term(44.0, 0.0, 0.0), _VSOP87term(34.0, 3.83, 1066.5), _VSOP87term(28.0, 2.45, 206.19), _VSOP87term(24.0, 1.28, 412.37), _VSOP87term(23.0, 2.98, 543.92), _VSOP87term(20.0, 2.1, 639.9), _VSOP87term(20.0, 1.4, 419.48), _VSOP87term(19.0, 1.59, 103.09), _VSOP87term(17.0, 2.3, 21.34), _VSOP87term(17.0, 2.6, 1589.07), _VSOP87term(16.0, 3.15, 625.67), _VSOP87term(16.0, 3.36, 1052.27), _VSOP87term(13.0, 2.76, 95.98), _VSOP87term(13.0, 2.54, 199.07), _VSOP87term(13.0, 6.27, 426.6), _VSOP87term(9.0, 1.76, 10.29), _VSOP87term(9.0, 2.27, 110.21), _VSOP87term(7.0, 3.43, 309.28), _VSOP87term(7.0, 4.04, 728.76), _VSOP87term(6.0, 2.52, 508.35), _VSOP87term(5.0, 2.91, 1045.15), _VSOP87term(5.0, 5.25, 323.51), _VSOP87term(4.0, 4.3, 88.87), _VSOP87term(4.0, 3.52, 302.16), _VSOP87term(4.0, 4.09, 735.88), _VSOP87term(3.0, 1.43, 956.29), _VSOP87term(3.0, 4.36, 1596.19), _VSOP87term(3.0, 1.25, 213.3), _VSOP87term(3.0, 5.02, 838.97), _VSOP87term(3.0, 2.24, 117.32), _VSOP87term(2.0, 2.9, 742.99), _VSOP87term(2.0, 2.36, 942.06))
const AstroJupiter_L4 = (_VSOP87term(669.0, 0.853, 7.114), _VSOP87term(114.0, 3.142, 0.0), _VSOP87term(100.0, 0.743, 14.227), _VSOP87term(50.0, 1.65, 536.8), _VSOP87term(44.0, 5.82, 529.69), _VSOP87term(32.0, 4.86, 522.58), _VSOP87term(15.0, 4.29, 515.46), _VSOP87term(9.0, 0.71, 1059.38), _VSOP87term(5.0, 1.3, 543.92), _VSOP87term(4.0, 2.32, 1066.5), _VSOP87term(4.0, 0.48, 21.34), _VSOP87term(3.0, 3.0, 412.37), _VSOP87term(2.0, 0.4, 639.9), _VSOP87term(2.0, 4.26, 199.07), _VSOP87term(2.0, 4.91, 625.67), _VSOP87term(2.0, 4.26, 206.19), _VSOP87term(1.0, 5.26, 1052.27), _VSOP87term(1.0, 4.72, 95.98), _VSOP87term(1.0, 1.29, 1589.07))
const AstroJupiter_L5 = (_VSOP87term(50.0, 5.26, 7.11), _VSOP87term(16.0, 5.25, 14.23), _VSOP87term(4.0, 0.01, 536.8), _VSOP87term(2.0, 1.1, 522.58), _VSOP87term(1.0, 3.14, 0.0))
const AstroJupiter_B0 = (_VSOP87term(2268616.0, 3.5585261, 529.6909651), _VSOP87term(110090.0, 0.0, 0.0), _VSOP87term(109972.0, 3.908093, 1059.38193), _VSOP87term(8101.0, 3.6051, 522.5774), _VSOP87term(6438.0, 0.3063, 536.8045), _VSOP87term(6044.0, 4.2588, 1589.0729), _VSOP87term(1107.0, 2.9853, 1162.4747), _VSOP87term(944.0, 1.675, 426.598), _VSOP87term(942.0, 2.936, 1052.268), _VSOP87term(894.0, 1.754, 7.114), _VSOP87term(836.0, 5.179, 103.093), _VSOP87term(767.0, 2.155, 632.784), _VSOP87term(684.0, 3.678, 213.299), _VSOP87term(629.0, 0.643, 1066.495), _VSOP87term(559.0, 0.014, 846.083), _VSOP87term(532.0, 2.703, 110.206), _VSOP87term(464.0, 1.173, 949.176), _VSOP87term(431.0, 2.608, 419.485), _VSOP87term(351.0, 4.611, 2118.764), _VSOP87term(132.0, 4.778, 742.99), _VSOP87term(123.0, 3.35, 1692.166), _VSOP87term(116.0, 1.387, 323.505), _VSOP87term(115.0, 5.049, 316.392), _VSOP87term(104.0, 3.701, 515.464), _VSOP87term(103.0, 2.319, 1478.867), _VSOP87term(102.0, 3.153, 1581.959))
const AstroJupiter_B1 = (_VSOP87term(177352.0, 5.701665, 529.690965), _VSOP87term(3230.0, 5.7794, 1059.3819), _VSOP87term(3081.0, 5.4746, 522.5774), _VSOP87term(2212.0, 4.7348, 536.8045), _VSOP87term(1694.0, 3.1416, 0.0), _VSOP87term(346.0, 4.746, 1052.268), _VSOP87term(234.0, 5.189, 1066.495), _VSOP87term(196.0, 6.186, 7.114), _VSOP87term(150.0, 3.927, 1589.073), _VSOP87term(114.0, 3.439, 632.784), _VSOP87term(97.0, 2.91, 949.18), _VSOP87term(82.0, 5.08, 1162.47), _VSOP87term(77.0, 2.51, 103.09), _VSOP87term(77.0, 0.61, 419.48), _VSOP87term(74.0, 5.5, 515.46), _VSOP87term(61.0, 5.45, 213.3), _VSOP87term(50.0, 3.95, 735.88), _VSOP87term(46.0, 0.54, 110.21), _VSOP87term(45.0, 1.9, 846.08), _VSOP87term(37.0, 4.7, 543.92), _VSOP87term(36.0, 6.11, 316.39), _VSOP87term(32.0, 4.92, 1581.96))
const AstroJupiter_B2 = (_VSOP87term(8094.0, 1.4632, 529.691), _VSOP87term(813.0, 3.1416, 0.0), _VSOP87term(742.0, 0.957, 522.577), _VSOP87term(399.0, 2.899, 536.805), _VSOP87term(342.0, 1.447, 1059.382), _VSOP87term(74.0, 0.41, 1052.27), _VSOP87term(46.0, 3.48, 1066.5), _VSOP87term(30.0, 1.93, 1589.07), _VSOP87term(29.0, 0.99, 515.46), _VSOP87term(23.0, 4.27, 7.11), _VSOP87term(14.0, 2.92, 543.92), _VSOP87term(12.0, 5.22, 632.78), _VSOP87term(11.0, 4.88, 949.18), _VSOP87term(6.0, 6.21, 1045.15))
const AstroJupiter_B3 = (_VSOP87term(252.0, 3.381, 529.691), _VSOP87term(122.0, 2.733, 522.577), _VSOP87term(49.0, 1.04, 536.8), _VSOP87term(11.0, 2.31, 1052.27), _VSOP87term(8.0, 2.77, 515.46), _VSOP87term(7.0, 4.25, 1059.38), _VSOP87term(6.0, 1.78, 1066.5), _VSOP87term(4.0, 1.13, 543.92), _VSOP87term(3.0, 3.14, 0.0))
const AstroJupiter_B4 = (_VSOP87term(15.0, 4.53, 522.58), _VSOP87term(5.0, 4.47, 529.69), _VSOP87term(4.0, 5.44, 536.8), _VSOP87term(3.0, 0.0, 0.0), _VSOP87term(2.0, 4.52, 515.46), _VSOP87term(1.0, 4.2, 1052.27))
const AstroJupiter_B5 = (_VSOP87term(1.0, 0.09, 522.58),)
const AstroJupiter_R0 = (_VSOP87term(520887429.0, 0.0, 0.0), _VSOP87term(25209327.0, 3.4910864, 529.69096509), _VSOP87term(610600.0, 3.841154, 1059.38193), _VSOP87term(282029.0, 2.574199, 632.783739), _VSOP87term(187647.0, 2.075904, 522.577418), _VSOP87term(86793.0, 0.71001, 419.48464), _VSOP87term(72063.0, 0.21466, 536.80451), _VSOP87term(65517.0, 5.97996, 316.39187), _VSOP87term(30135.0, 2.16132, 949.17561), _VSOP87term(29135.0, 1.67759, 103.09277), _VSOP87term(23947.0, 0.27458, 7.11355), _VSOP87term(23453.0, 3.54023, 735.87651), _VSOP87term(22284.0, 4.19363, 1589.0729), _VSOP87term(13033.0, 2.96043, 1162.4747), _VSOP87term(12749.0, 2.7155, 1052.26838), _VSOP87term(9703.0, 1.9067, 206.1855), _VSOP87term(9161.0, 4.4135, 213.2991), _VSOP87term(7895.0, 2.4791, 426.5982), _VSOP87term(7058.0, 2.1818, 1265.5675), _VSOP87term(6138.0, 6.2642, 846.0828), _VSOP87term(5477.0, 5.6573, 639.8973), _VSOP87term(4170.0, 2.0161, 515.4639), _VSOP87term(4137.0, 2.7222, 625.6702), _VSOP87term(3503.0, 0.5653, 1066.4955), _VSOP87term(2617.0, 2.0099, 1581.9593), _VSOP87term(2500.0, 4.5518, 838.9693), _VSOP87term(2128.0, 6.1275, 742.9901), _VSOP87term(1912.0, 0.8562, 412.3711), _VSOP87term(1611.0, 3.0887, 1368.6603), _VSOP87term(1479.0, 2.6803, 1478.8666), _VSOP87term(1231.0, 1.8904, 323.5054), _VSOP87term(1217.0, 1.8017, 110.2063), _VSOP87term(1015.0, 1.3867, 454.9094), _VSOP87term(999.0, 2.872, 309.278), _VSOP87term(961.0, 4.549, 2118.764), _VSOP87term(886.0, 4.148, 533.623), _VSOP87term(821.0, 1.593, 1898.351), _VSOP87term(812.0, 5.941, 909.819), _VSOP87term(777.0, 3.677, 728.763), _VSOP87term(727.0, 3.988, 1155.361), _VSOP87term(655.0, 2.791, 1685.052), _VSOP87term(654.0, 3.382, 1692.166), _VSOP87term(621.0, 4.823, 956.289), _VSOP87term(615.0, 2.276, 942.062), _VSOP87term(562.0, 0.081, 543.918), _VSOP87term(542.0, 0.284, 525.759))
const AstroJupiter_R1 = (_VSOP87term(1271802.0, 2.6493751, 529.6909651), _VSOP87term(61662.0, 3.00076, 1059.38193), _VSOP87term(53444.0, 3.89718, 522.57742), _VSOP87term(41390.0, 0.0, 0.0), _VSOP87term(31185.0, 4.88277, 536.80451), _VSOP87term(11847.0, 2.4133, 419.48464), _VSOP87term(9166.0, 4.7598, 7.1135), _VSOP87term(3404.0, 3.3469, 1589.0729), _VSOP87term(3203.0, 5.2108, 735.8765), _VSOP87term(3176.0, 2.793, 103.0928), _VSOP87term(2806.0, 3.7422, 515.4639), _VSOP87term(2677.0, 4.3305, 1052.2684), _VSOP87term(2600.0, 3.6344, 206.1855), _VSOP87term(2412.0, 1.4695, 426.5982), _VSOP87term(2101.0, 3.9276, 639.8973), _VSOP87term(1646.0, 5.3095, 1066.4955), _VSOP87term(1641.0, 4.4163, 625.6702), _VSOP87term(1050.0, 3.1611, 213.2991), _VSOP87term(1025.0, 2.5543, 412.3711), _VSOP87term(806.0, 2.678, 632.784), _VSOP87term(741.0, 2.171, 1162.475), _VSOP87term(677.0, 6.25, 838.969), _VSOP87term(567.0, 4.577, 742.99), _VSOP87term(485.0, 2.469, 949.176), _VSOP87term(469.0, 4.71, 543.918), _VSOP87term(445.0, 0.403, 323.505), _VSOP87term(416.0, 5.368, 728.763), _VSOP87term(402.0, 4.605, 309.278), _VSOP87term(347.0, 4.681, 14.227), _VSOP87term(338.0, 3.168, 956.289), _VSOP87term(261.0, 5.343, 846.083), _VSOP87term(247.0, 3.923, 942.062), _VSOP87term(220.0, 4.842, 1368.66), _VSOP87term(203.0, 5.6, 1155.361), _VSOP87term(200.0, 4.439, 1045.155), _VSOP87term(197.0, 3.706, 2118.764), _VSOP87term(196.0, 3.759, 199.072), _VSOP87term(184.0, 4.265, 95.979), _VSOP87term(180.0, 4.402, 532.872), _VSOP87term(170.0, 4.846, 526.51), _VSOP87term(146.0, 6.13, 533.623), _VSOP87term(133.0, 1.322, 110.206), _VSOP87term(132.0, 4.512, 525.759))
const AstroJupiter_R2 = (_VSOP87term(79645.0, 1.35866, 529.69097), _VSOP87term(8252.0, 5.7777, 522.5774), _VSOP87term(7030.0, 3.2748, 536.8045), _VSOP87term(5314.0, 1.8384, 1059.3819), _VSOP87term(1861.0, 2.9768, 7.1135), _VSOP87term(964.0, 5.48, 515.464), _VSOP87term(836.0, 4.199, 419.485), _VSOP87term(498.0, 3.142, 0.0), _VSOP87term(427.0, 2.228, 639.897), _VSOP87term(406.0, 3.783, 1066.495), _VSOP87term(377.0, 2.242, 1589.073), _VSOP87term(363.0, 5.368, 206.186), _VSOP87term(342.0, 6.099, 1052.268), _VSOP87term(339.0, 6.127, 625.67), _VSOP87term(333.0, 0.003, 426.598), _VSOP87term(280.0, 4.262, 412.371), _VSOP87term(257.0, 0.963, 632.784), _VSOP87term(230.0, 0.705, 735.877), _VSOP87term(201.0, 3.069, 543.918), _VSOP87term(200.0, 4.429, 103.093), _VSOP87term(139.0, 2.932, 14.227), _VSOP87term(114.0, 0.787, 728.763), _VSOP87term(95.0, 1.7, 838.97), _VSOP87term(86.0, 5.14, 323.51), _VSOP87term(83.0, 0.06, 309.28), _VSOP87term(80.0, 2.98, 742.99), _VSOP87term(75.0, 1.6, 956.29), _VSOP87term(70.0, 1.51, 213.3), _VSOP87term(67.0, 5.47, 199.07), _VSOP87term(62.0, 6.1, 1045.15), _VSOP87term(56.0, 0.96, 1162.47), _VSOP87term(52.0, 5.58, 942.06), _VSOP87term(50.0, 2.72, 532.87), _VSOP87term(45.0, 5.52, 508.35), _VSOP87term(44.0, 0.27, 526.51), _VSOP87term(40.0, 5.95, 95.98))
const AstroJupiter_R3 = (_VSOP87term(3519.0, 6.058, 529.691), _VSOP87term(1073.0, 1.6732, 536.8045), _VSOP87term(916.0, 1.413, 522.577), _VSOP87term(342.0, 0.523, 1059.382), _VSOP87term(255.0, 1.196, 7.114), _VSOP87term(222.0, 0.952, 515.464), _VSOP87term(90.0, 3.14, 0.0), _VSOP87term(69.0, 2.27, 1066.5), _VSOP87term(58.0, 1.41, 543.92), _VSOP87term(58.0, 0.53, 639.9), _VSOP87term(51.0, 5.98, 412.37), _VSOP87term(47.0, 1.58, 625.67), _VSOP87term(43.0, 6.12, 419.48), _VSOP87term(37.0, 1.18, 14.23), _VSOP87term(34.0, 1.67, 1052.27), _VSOP87term(34.0, 0.85, 206.19), _VSOP87term(31.0, 1.04, 1589.07), _VSOP87term(30.0, 4.63, 426.6), _VSOP87term(21.0, 2.5, 728.76), _VSOP87term(15.0, 0.89, 199.07), _VSOP87term(14.0, 0.96, 508.35), _VSOP87term(13.0, 1.5, 1045.15), _VSOP87term(12.0, 2.61, 735.88), _VSOP87term(12.0, 3.56, 323.51), _VSOP87term(11.0, 1.79, 309.28), _VSOP87term(11.0, 6.28, 956.29), _VSOP87term(10.0, 6.26, 103.09), _VSOP87term(9.0, 3.45, 838.97))
const AstroJupiter_R4 = (_VSOP87term(129.0, 0.084, 536.805), _VSOP87term(113.0, 4.249, 529.691), _VSOP87term(83.0, 3.3, 522.58), _VSOP87term(38.0, 2.73, 515.46), _VSOP87term(27.0, 5.69, 7.11), _VSOP87term(18.0, 5.4, 1059.38), _VSOP87term(13.0, 6.02, 543.92), _VSOP87term(9.0, 0.77, 1066.5), _VSOP87term(8.0, 5.68, 14.23), _VSOP87term(7.0, 1.43, 412.37), _VSOP87term(6.0, 5.12, 639.9), _VSOP87term(5.0, 3.34, 625.67), _VSOP87term(3.0, 3.4, 1052.27), _VSOP87term(3.0, 4.16, 728.76), _VSOP87term(3.0, 2.9, 426.6))
const AstroJupiter_R5 = (_VSOP87term(11.0, 4.75, 536.8), _VSOP87term(4.0, 5.92, 522.58), _VSOP87term(2.0, 5.57, 515.46), _VSOP87term(2.0, 4.3, 543.92), _VSOP87term(2.0, 3.69, 7.11), _VSOP87term(2.0, 4.13, 1059.38), _VSOP87term(2.0, 5.49, 1066.5))

"Identifier of Saturn, see `AstroEarth` for its VSOP87 series."
const AstroSaturn = :AstroSaturn
const AstroSaturn_L0 = (_VSOP87term(87401354.0, 0.0, 0.0), _VSOP87term(11107660.0, 3.9620509, 213.29909544), _VSOP87term(1414151.0, 4.5858152, 7.113547), _VSOP87term(398379.0, 0.52112, 206.185548), _VSOP87term(350769.0, 3.303299, 426.598191), _VSOP87term(206816.0, 0.246584, 103.092774), _VSOP87term(79271.0, 3.84007, 220.41264), _VSOP87term(23990.0, 4.66977, 110.20632), _VSOP87term(16574.0, 0.43719, 419.48464), _VSOP87term(15820.0, 0.93809, 632.78374), _VSOP87term(15054.0, 2.7167, 639.89729), _VSOP87term(14907.0, 5.76903, 316.39187), _VSOP87term(14610.0, 1.56519, 3.93215), _VSOP87term(13160.0, 4.44891, 14.22709), _VSOP87term(13005.0, 5.98119, 11.0457), _VSOP87term(10725.0, 3.1294, 202.2534), _VSOP87term(6126.0, 1.7633, 277.035), _VSOP87term(5863.0, 0.2366, 529.691), _VSOP87term(5228.0, 4.2078, 3.1814), _VSOP87term(5020.0, 3.1779, 433.7117), _VSOP87term(4593.0, 0.6198, 199.072), _VSOP87term(4006.0, 2.2448, 63.7359), _VSOP87term(3874.0, 3.2228, 138.5175), _VSOP87term(3269.0, 0.7749, 949.1756), _VSOP87term(2954.0, 0.9828, 95.9792), _VSOP87term(2461.0, 2.0316, 735.8765), _VSOP87term(1758.0, 3.2658, 522.5774), _VSOP87term(1640.0, 5.505, 846.0828), _VSOP87term(1581.0, 4.3727, 309.2783), _VSOP87term(1391.0, 4.0233, 323.5054), _VSOP87term(1124.0, 2.8373, 415.5525), _VSOP87term(1087.0, 4.1834, 2.4477), _VSOP87term(1017.0, 3.717, 227.5262), _VSOP87term(957.0, 0.507, 1265.567), _VSOP87term(853.0, 3.421, 175.166), _VSOP87term(849.0, 3.191, 209.367), _VSOP87term(789.0, 5.007, 0.963), _VSOP87term(749.0, 2.144, 853.196), _VSOP87term(744.0, 5.253, 224.345), _VSOP87term(687.0, 1.747, 1052.268), _VSOP87term(654.0, 1.599, 0.048), _VSOP87term(634.0, 2.299, 412.371), _VSOP87term(625.0, 0.97, 210.118), _VSOP87term(580.0, 3.093, 74.782), _VSOP87term(546.0, 2.127, 350.332), _VSOP87term(543.0, 1.518, 9.561), _VSOP87term(530.0, 4.449, 117.32), _VSOP87term(478.0, 2.965, 137.033), _VSOP87term(474.0, 5.475, 742.99), _VSOP87term(452.0, 1.044, 490.334), _VSOP87term(449.0, 1.29, 127.472), _VSOP87term(372.0, 2.278, 217.231), _VSOP87term(355.0, 3.013, 838.969), _VSOP87term(347.0, 1.539, 340.771), _VSOP87term(343.0, 0.246, 0.521), _VSOP87term(330.0, 0.247, 1581.959), _VSOP87term(322.0, 0.961, 203.738), _VSOP87term(322.0, 2.572, 647.011), _VSOP87term(309.0, 3.495, 216.48), _VSOP87term(287.0, 2.37, 351.817), _VSOP87term(278.0, 0.4, 211.815), _VSOP87term(249.0, 1.47, 1368.66), _VSOP87term(227.0, 4.91, 12.53), _VSOP87term(220.0, 4.204, 200.769), _VSOP87term(209.0, 1.345, 625.67), _VSOP87term(208.0, 0.483, 1162.475), _VSOP87term(208.0, 1.283, 39.357), _VSOP87term(204.0, 6.011, 265.989), _VSOP87term(185.0, 3.503, 149.563), _VSOP87term(184.0, 0.973, 4.193), _VSOP87term(182.0, 5.491, 2.921), _VSOP87term(174.0, 1.863, 0.751), _VSOP87term(165.0, 0.44, 5.417), _VSOP87term(149.0, 5.736, 52.69), _VSOP87term(148.0, 1.535, 5.629), _VSOP87term(146.0, 6.231, 195.14), _VSOP87term(140.0, 4.295, 21.341), _VSOP87term(131.0, 4.068, 10.295), _VSOP87term(125.0, 6.277, 1898.351), _VSOP87term(122.0, 1.976, 4.666), _VSOP87term(118.0, 5.341, 554.07), _VSOP87term(117.0, 2.679, 1155.361), _VSOP87term(114.0, 5.594, 1059.382), _VSOP87term(112.0, 1.105, 191.208), _VSOP87term(110.0, 0.166, 1.484), _VSOP87term(109.0, 3.438, 536.805), _VSOP87term(107.0, 4.012, 956.289), _VSOP87term(104.0, 2.192, 88.866), _VSOP87term(103.0, 1.197, 1685.052), _VSOP87term(101.0, 4.965, 269.921))
const AstroSaturn_L1 = (_VSOP87term(21354295596.0, 0.0, 0.0), _VSOP87term(1296855.0, 1.8282054, 213.2990954), _VSOP87term(564348.0, 2.885001, 7.113547), _VSOP87term(107679.0, 2.277699, 206.185548), _VSOP87term(98323.0, 1.0807, 426.59819), _VSOP87term(40255.0, 2.04128, 220.41264), _VSOP87term(19942.0, 1.27955, 103.09277), _VSOP87term(10512.0, 2.7488, 14.22709), _VSOP87term(6939.0, 0.4049, 639.8973), _VSOP87term(4803.0, 2.4419, 419.4846), _VSOP87term(4056.0, 2.9217, 110.2063), _VSOP87term(3769.0, 3.6497, 3.9322), _VSOP87term(3385.0, 2.4169, 3.1814), _VSOP87term(3302.0, 1.2626, 433.7117), _VSOP87term(3071.0, 2.3274, 199.072), _VSOP87term(1953.0, 3.5639, 11.0457), _VSOP87term(1249.0, 2.628, 95.9792), _VSOP87term(922.0, 1.961, 227.526), _VSOP87term(706.0, 4.417, 529.691), _VSOP87term(650.0, 6.174, 202.253), _VSOP87term(628.0, 6.111, 309.278), _VSOP87term(487.0, 6.04, 853.196), _VSOP87term(479.0, 4.988, 522.577), _VSOP87term(468.0, 4.617, 63.736), _VSOP87term(417.0, 2.117, 323.505), _VSOP87term(408.0, 1.299, 209.367), _VSOP87term(352.0, 2.317, 632.784), _VSOP87term(344.0, 3.959, 412.371), _VSOP87term(340.0, 3.634, 316.392), _VSOP87term(336.0, 3.772, 735.877), _VSOP87term(332.0, 2.861, 210.118), _VSOP87term(289.0, 2.733, 117.32), _VSOP87term(281.0, 5.744, 2.448), _VSOP87term(266.0, 0.543, 647.011), _VSOP87term(230.0, 1.644, 216.48), _VSOP87term(192.0, 2.965, 224.345), _VSOP87term(173.0, 4.077, 846.083), _VSOP87term(167.0, 2.597, 21.341), _VSOP87term(136.0, 2.286, 10.295), _VSOP87term(131.0, 3.441, 742.99), _VSOP87term(128.0, 4.095, 217.231), _VSOP87term(109.0, 6.161, 415.552), _VSOP87term(98.0, 4.73, 838.97), _VSOP87term(94.0, 3.48, 1052.27), _VSOP87term(92.0, 3.95, 88.87), _VSOP87term(87.0, 1.22, 440.83), _VSOP87term(83.0, 3.11, 625.67), _VSOP87term(78.0, 6.24, 302.16), _VSOP87term(67.0, 0.29, 4.67), _VSOP87term(66.0, 5.65, 9.56), _VSOP87term(62.0, 4.29, 127.47), _VSOP87term(62.0, 1.83, 195.14), _VSOP87term(58.0, 2.48, 191.96), _VSOP87term(57.0, 5.02, 137.03), _VSOP87term(55.0, 0.28, 74.78), _VSOP87term(54.0, 5.13, 490.33), _VSOP87term(51.0, 1.46, 536.8), _VSOP87term(47.0, 1.18, 149.56), _VSOP87term(47.0, 5.15, 515.46), _VSOP87term(46.0, 2.23, 956.29), _VSOP87term(44.0, 2.71, 5.42), _VSOP87term(40.0, 0.41, 269.92), _VSOP87term(40.0, 3.89, 728.76), _VSOP87term(38.0, 0.65, 422.67), _VSOP87term(38.0, 2.53, 12.53), _VSOP87term(37.0, 3.78, 2.92), _VSOP87term(35.0, 6.08, 5.63), _VSOP87term(34.0, 3.21, 1368.66), _VSOP87term(33.0, 4.64, 277.03), _VSOP87term(33.0, 5.43, 1066.5), _VSOP87term(33.0, 0.3, 351.82), _VSOP87term(32.0, 4.39, 1155.36), _VSOP87term(31.0, 2.43, 52.69), _VSOP87term(30.0, 2.84, 203.0), _VSOP87term(30.0, 6.19, 284.15), _VSOP87term(30.0, 3.39, 1059.38), _VSOP87term(29.0, 2.03, 330.62), _VSOP87term(28.0, 2.74, 265.99), _VSOP87term(26.0, 4.51, 340.77))
const AstroSaturn_L2 = (_VSOP87term(116441.0, 1.179879, 7.113547), _VSOP87term(91921.0, 0.07425, 213.2991), _VSOP87term(90592.0, 0.0, 0.0), _VSOP87term(15277.0, 4.06492, 206.18555), _VSOP87term(10631.0, 0.25778, 220.41264), _VSOP87term(10605.0, 5.40964, 426.59819), _VSOP87term(4265.0, 1.046, 14.2271), _VSOP87term(1216.0, 2.9186, 103.0928), _VSOP87term(1165.0, 4.6094, 639.8973), _VSOP87term(1082.0, 5.6913, 433.7117), _VSOP87term(1045.0, 4.0421, 199.072), _VSOP87term(1020.0, 0.6337, 3.1814), _VSOP87term(634.0, 4.388, 419.485), _VSOP87term(549.0, 5.573, 3.932), _VSOP87term(457.0, 1.268, 110.206), _VSOP87term(425.0, 0.209, 227.526), _VSOP87term(274.0, 4.288, 95.979), _VSOP87term(162.0, 1.381, 11.046), _VSOP87term(129.0, 1.566, 309.278), _VSOP87term(117.0, 3.881, 853.196), _VSOP87term(105.0, 4.9, 647.011), _VSOP87term(101.0, 0.893, 21.341), _VSOP87term(96.0, 2.91, 316.39), _VSOP87term(95.0, 5.63, 412.37), _VSOP87term(85.0, 5.73, 209.37), _VSOP87term(83.0, 6.05, 216.48), _VSOP87term(82.0, 1.02, 117.32), _VSOP87term(75.0, 4.76, 210.12), _VSOP87term(67.0, 0.46, 522.58), _VSOP87term(66.0, 0.48, 10.29), _VSOP87term(64.0, 0.35, 323.51), _VSOP87term(61.0, 4.88, 632.78), _VSOP87term(53.0, 2.75, 529.69), _VSOP87term(46.0, 5.69, 440.83), _VSOP87term(45.0, 1.67, 202.25), _VSOP87term(42.0, 5.71, 88.87), _VSOP87term(32.0, 0.07, 63.74), _VSOP87term(32.0, 1.67, 302.16), _VSOP87term(31.0, 4.16, 191.96), _VSOP87term(27.0, 0.83, 224.34), _VSOP87term(25.0, 5.66, 735.88), _VSOP87term(20.0, 5.94, 217.23), _VSOP87term(18.0, 4.9, 625.67), _VSOP87term(17.0, 1.63, 742.99), _VSOP87term(16.0, 0.58, 515.46), _VSOP87term(14.0, 0.21, 838.97), _VSOP87term(14.0, 3.76, 195.14), _VSOP87term(12.0, 4.72, 203.0), _VSOP87term(12.0, 0.13, 234.64), _VSOP87term(12.0, 3.12, 846.08), _VSOP87term(11.0, 5.92, 536.8), _VSOP87term(11.0, 5.6, 728.76), _VSOP87term(11.0, 3.2, 1066.5), _VSOP87term(10.0, 4.99, 422.67), _VSOP87term(10.0, 0.26, 330.62), _VSOP87term(10.0, 4.15, 860.31), _VSOP87term(9.0, 0.46, 956.29), _VSOP87term(8.0, 2.14, 269.92), _VSOP87term(8.0, 5.25, 429.78), _VSOP87term(8.0, 4.03, 9.56), _VSOP87term(7.0, 5.4, 1052.27), _VSOP87term(6.0, 4.46, 284.15), _VSOP87term(6.0, 5.93, 405.26))
const AstroSaturn_L3 = (_VSOP87term(16039.0, 5.73945, 7.11355), _VSOP87term(4250.0, 4.5854, 213.2991), _VSOP87term(1907.0, 4.7608, 220.4126), _VSOP87term(1466.0, 5.9133, 206.1855), _VSOP87term(1162.0, 5.6197, 14.2271), _VSOP87term(1067.0, 3.6082, 426.5982), _VSOP87term(239.0, 3.861, 433.712), _VSOP87term(237.0, 5.768, 199.072), _VSOP87term(166.0, 5.116, 3.181), _VSOP87term(151.0, 2.736, 639.897), _VSOP87term(131.0, 4.743, 227.526), _VSOP87term(63.0, 0.23, 419.48), _VSOP87term(62.0, 4.74, 103.09), _VSOP87term(40.0, 5.47, 21.34), _VSOP87term(40.0, 5.96, 95.98), _VSOP87term(39.0, 5.83, 110.21), _VSOP87term(28.0, 3.01, 647.01), _VSOP87term(25.0, 0.99, 3.93), _VSOP87term(19.0, 1.92, 853.2), _VSOP87term(18.0, 4.97, 10.29), _VSOP87term(18.0, 1.03, 412.37), _VSOP87term(18.0, 4.2, 216.48), _VSOP87term(18.0, 3.32, 309.28), _VSOP87term(16.0, 3.9, 440.83), _VSOP87term(16.0, 5.62, 117.32), _VSOP87term(13.0, 1.18, 88.87), _VSOP87term(11.0, 5.58, 11.05), _VSOP87term(11.0, 5.93, 191.96), _VSOP87term(10.0, 3.95, 209.37), _VSOP87term(9.0, 3.39, 302.16), _VSOP87term(8.0, 4.88, 323.51), _VSOP87term(7.0, 0.38, 632.78), _VSOP87term(6.0, 2.25, 522.58), _VSOP87term(6.0, 1.06, 210.12), _VSOP87term(5.0, 4.64, 234.64), _VSOP87term(4.0, 3.14, 0.0), _VSOP87term(4.0, 2.31, 515.46), _VSOP87term(3.0, 2.2, 860.31), _VSOP87term(3.0, 0.59, 529.69), _VSOP87term(3.0, 4.93, 224.34), _VSOP87term(3.0, 0.42, 625.67), _VSOP87term(2.0, 4.77, 330.62), _VSOP87term(2.0, 3.35, 429.78), _VSOP87term(2.0, 3.2, 202.25), _VSOP87term(2.0, 1.19, 1066.5), _VSOP87term(2.0, 1.35, 405.26), _VSOP87term(2.0, 4.16, 223.59), _VSOP87term(2.0, 3.07, 654.12))
const AstroSaturn_L4 = (_VSOP87term(1662.0, 3.9983, 7.1135), _VSOP87term(257.0, 2.984, 220.413), _VSOP87term(236.0, 3.902, 14.227), _VSOP87term(149.0, 2.741, 213.299), _VSOP87term(114.0, 3.142, 0.0), _VSOP87term(110.0, 1.515, 206.186), _VSOP87term(68.0, 1.72, 426.6), _VSOP87term(40.0, 2.05, 433.71), _VSOP87term(38.0, 1.24, 199.07), _VSOP87term(31.0, 3.01, 227.53), _VSOP87term(15.0, 0.83, 639.9), _VSOP87term(9.0, 3.71, 21.34), _VSOP87term(6.0, 2.42, 419.48), _VSOP87term(6.0, 1.16, 647.01), _VSOP87term(4.0, 1.45, 95.98), _VSOP87term(4.0, 2.12, 440.83), _VSOP87term(3.0, 4.09, 110.21), _VSOP87term(3.0, 2.77, 412.37), _VSOP87term(3.0, 3.01, 88.87), _VSOP87term(3.0, 0.0, 853.2), _VSOP87term(3.0, 0.39, 103.09), _VSOP87term(2.0, 3.78, 117.32), _VSOP87term(2.0, 2.83, 234.64), _VSOP87term(2.0, 5.08, 309.28), _VSOP87term(2.0, 2.24, 216.48), _VSOP87term(2.0, 5.19, 302.16), _VSOP87term(1.0, 1.55, 191.96))
const AstroSaturn_L5 = (_VSOP87term(124.0, 2.259, 7.114), _VSOP87term(34.0, 2.16, 14.23), _VSOP87term(28.0, 1.2, 220.41), _VSOP87term(6.0, 1.22, 227.53), _VSOP87term(5.0, 0.24, 433.71), _VSOP87term(4.0, 6.23, 426.6), _VSOP87term(3.0, 2.97, 199.07), _VSOP87term(3.0, 4.29, 206.19), _VSOP87term(2.0, 6.25, 213.3), _VSOP87term(1.0, 5.28, 639.9), _VSOP87term(1.0, 0.24, 440.83), _VSOP87term(1.0, 3.14, 0.0))
const AstroSaturn_B0 = (_VSOP87term(4330678.0, 3.6028443, 213.2990954), _VSOP87term(240348.0, 2.852385, 426.598191), _VSOP87term(84746.0, 0.0, 0.0), _VSOP87term(34116.0, 0.57297, 206.18555), _VSOP87term(30863.0, 3.48442, 220.41264), _VSOP87term(14734.0, 2.11847, 639.89729), _VSOP87term(9917.0, 5.79, 419.4846), _VSOP87term(6994.0, 4.736, 7.1135), _VSOP87term(4808.0, 5.4331, 316.3919), _VSOP87term(4788.0, 4.9651, 110.2063), _VSOP87term(3432.0, 2.7326, 433.7117), _VSOP87term(1506.0, 6.013, 103.0928), _VSOP87term(1060.0, 5.631, 529.691), _VSOP87term(969.0, 5.204, 632.784), _VSOP87term(942.0, 1.396, 853.196), _VSOP87term(708.0, 3.803, 323.505), _VSOP87term(552.0, 5.131, 202.253), _VSOP87term(400.0, 3.359, 227.526), _VSOP87term(319.0, 3.626, 209.367), _VSOP87term(316.0, 1.997, 647.011), _VSOP87term(314.0, 0.465, 217.231), _VSOP87term(284.0, 4.886, 224.345), _VSOP87term(236.0, 2.139, 11.046), _VSOP87term(215.0, 5.95, 846.083), _VSOP87term(209.0, 2.12, 415.552), _VSOP87term(207.0, 0.73, 199.072), _VSOP87term(179.0, 2.954, 63.736), _VSOP87term(141.0, 0.644, 490.334), _VSOP87term(139.0, 4.595, 14.227), _VSOP87term(139.0, 1.998, 735.877), _VSOP87term(135.0, 5.245, 742.99), _VSOP87term(122.0, 3.115, 522.577), _VSOP87term(116.0, 3.109, 216.48), _VSOP87term(114.0, 0.963, 210.118))
const AstroSaturn_B1 = (_VSOP87term(397555.0, 5.3329, 213.299095), _VSOP87term(49479.0, 3.14159, 0.0), _VSOP87term(18572.0, 6.09919, 426.59819), _VSOP87term(14801.0, 2.30586, 206.18555), _VSOP87term(9644.0, 1.6967, 220.4126), _VSOP87term(3757.0, 1.2543, 419.4846), _VSOP87term(2717.0, 5.9117, 639.8973), _VSOP87term(1455.0, 0.8516, 433.7117), _VSOP87term(1291.0, 2.9177, 7.1135), _VSOP87term(853.0, 0.436, 316.392), _VSOP87term(298.0, 0.919, 632.784), _VSOP87term(292.0, 5.316, 853.196), _VSOP87term(284.0, 1.619, 227.526), _VSOP87term(275.0, 3.889, 103.093), _VSOP87term(172.0, 0.052, 647.011), _VSOP87term(166.0, 2.444, 199.072), _VSOP87term(158.0, 5.209, 110.206), _VSOP87term(128.0, 1.207, 529.691), _VSOP87term(110.0, 2.457, 217.231), _VSOP87term(82.0, 2.76, 210.12), _VSOP87term(81.0, 2.86, 14.23), _VSOP87term(69.0, 1.66, 202.25), _VSOP87term(65.0, 1.26, 216.48), _VSOP87term(61.0, 1.25, 209.37), _VSOP87term(59.0, 1.82, 323.51), _VSOP87term(46.0, 0.82, 440.83), _VSOP87term(36.0, 1.82, 224.34), _VSOP87term(34.0, 2.84, 117.32), _VSOP87term(33.0, 1.31, 412.37), _VSOP87term(32.0, 1.19, 846.08), _VSOP87term(27.0, 4.65, 1066.5), _VSOP87term(27.0, 4.44, 11.05))
const AstroSaturn_B2 = (_VSOP87term(20630.0, 0.50482, 213.2991), _VSOP87term(3720.0, 3.9983, 206.1855), _VSOP87term(1627.0, 6.1819, 220.4126), _VSOP87term(1346.0, 0.0, 0.0), _VSOP87term(706.0, 3.039, 419.485), _VSOP87term(365.0, 5.099, 426.598), _VSOP87term(330.0, 5.279, 433.712), _VSOP87term(219.0, 3.828, 639.897), _VSOP87term(139.0, 1.043, 7.114), _VSOP87term(104.0, 6.157, 227.526), _VSOP87term(93.0, 1.98, 316.39), _VSOP87term(71.0, 4.15, 199.07), _VSOP87term(52.0, 2.88, 632.78), _VSOP87term(49.0, 4.43, 647.01), _VSOP87term(41.0, 3.16, 853.2), _VSOP87term(29.0, 4.53, 210.12), _VSOP87term(24.0, 1.12, 14.23), _VSOP87term(21.0, 4.35, 217.23), _VSOP87term(20.0, 5.31, 440.83), _VSOP87term(18.0, 0.85, 110.21), _VSOP87term(17.0, 5.68, 216.48), _VSOP87term(16.0, 4.26, 103.09), _VSOP87term(14.0, 3.0, 412.37), _VSOP87term(12.0, 2.53, 529.69), _VSOP87term(8.0, 3.32, 202.25), _VSOP87term(7.0, 5.56, 209.37), _VSOP87term(7.0, 0.29, 323.51), _VSOP87term(6.0, 1.16, 117.32), _VSOP87term(6.0, 3.61, 860.31))
const AstroSaturn_B3 = (_VSOP87term(666.0, 1.99, 213.299), _VSOP87term(632.0, 5.698, 206.186), _VSOP87term(398.0, 0.0, 0.0), _VSOP87term(188.0, 4.338, 220.413), _VSOP87term(92.0, 4.84, 419.48), _VSOP87term(52.0, 3.42, 433.71), _VSOP87term(42.0, 2.38, 426.6), _VSOP87term(26.0, 4.4, 227.53), _VSOP87term(21.0, 5.85, 199.07), _VSOP87term(18.0, 1.99, 639.9), _VSOP87term(11.0, 5.37, 7.11), _VSOP87term(10.0, 2.55, 647.01), _VSOP87term(7.0, 3.46, 316.39), _VSOP87term(6.0, 4.8, 632.78), _VSOP87term(6.0, 0.02, 210.12), _VSOP87term(6.0, 3.52, 440.83), _VSOP87term(5.0, 5.64, 14.23), _VSOP87term(5.0, 1.22, 853.2), _VSOP87term(4.0, 4.71, 412.37), _VSOP87term(3.0, 0.63, 103.09), _VSOP87term(2.0, 3.72, 216.48))
const AstroSaturn_B4 = (_VSOP87term(80.0, 1.12, 206.19), _VSOP87term(32.0, 3.12, 213.3), _VSOP87term(17.0, 2.48, 220.41), _VSOP87term(12.0, 3.14, 0.0), _VSOP87term(9.0, 0.38, 419.48), _VSOP87term(6.0, 1.56, 433.71), _VSOP87term(5.0, 2.63, 227.53), _VSOP87term(5.0, 1.28, 199.07), _VSOP87term(1.0, 1.43, 426.6), _VSOP87term(1.0, 0.67, 647.01), _VSOP87term(1.0, 1.72, 440.83), _VSOP87term(1.0, 6.18, 639.9))
const AstroSaturn_B5 = (_VSOP87term(8.0, 2.82, 206.19), _VSOP87term(1.0, 0.51, 220.41))
const AstroSaturn_R0 = (_VSOP87term(955758136.0, 0.0, 0.0), _VSOP87term(52921382.0, 2.3922622, 213.29909544), _VSOP87term(1873680.0, 5.2354961, 206.1855484), _VSOP87term(1464664.0, 1.6476305, 426.5981909), _VSOP87term(821891.0, 5.9352, 316.39187), _VSOP87term(547507.0, 5.015326, 103.092774), _VSOP87term(371684.0, 2.271148, 220.412642), _VSOP87term(361778.0, 3.139043, 7.113547), _VSOP87term(140618.0, 5.704067, 632.783739), _VSOP87term(108975.0, 3.293136, 110.206321), _VSOP87term(69007.0, 5.941, 419.48464), _VSOP87term(61053.0, 0.94038, 639.89729), _VSOP87term(48913.0, 1.55733, 202.2534), _VSOP87term(34144.0, 0.19519, 277.03499), _VSOP87term(32402.0, 5.47085, 949.17561), _VSOP87term(20937.0, 0.46349, 735.87651), _VSOP87term(20839.0, 1.52103, 433.71174), _VSOP87term(20747.0, 5.33256, 199.072), _VSOP87term(15298.0, 3.05944, 529.69097), _VSOP87term(14296.0, 2.60434, 323.50542), _VSOP87term(12884.0, 1.64892, 138.5175), _VSOP87term(11993.0, 5.98051, 846.08283), _VSOP87term(11380.0, 1.73106, 522.57742), _VSOP87term(9796.0, 5.2048, 1265.5675), _VSOP87term(7753.0, 5.8519, 95.9792), _VSOP87term(6771.0, 3.0043, 14.2271), _VSOP87term(6466.0, 0.1773, 1052.2684), _VSOP87term(5850.0, 1.4552, 415.5525), _VSOP87term(5307.0, 0.5974, 63.7359), _VSOP87term(4696.0, 2.1492, 227.5262), _VSOP87term(4044.0, 1.6401, 209.3669), _VSOP87term(3688.0, 0.7802, 412.3711), _VSOP87term(3461.0, 1.8509, 175.1661), _VSOP87term(3420.0, 4.9455, 1581.9593), _VSOP87term(3401.0, 0.5539, 350.3321), _VSOP87term(3376.0, 3.6953, 224.3448), _VSOP87term(2976.0, 5.6847, 210.1177), _VSOP87term(2885.0, 1.3876, 838.9693), _VSOP87term(2881.0, 0.1796, 853.1964), _VSOP87term(2508.0, 3.5385, 742.9901), _VSOP87term(2448.0, 6.1841, 1368.6603), _VSOP87term(2406.0, 2.9656, 117.3199), _VSOP87term(2174.0, 0.0151, 340.7709), _VSOP87term(2024.0, 5.0541, 11.0457))
const AstroSaturn_R1 = (_VSOP87term(6182981.0, 0.2584352, 213.2990954), _VSOP87term(506578.0, 0.711147, 206.185548), _VSOP87term(341394.0, 5.796358, 426.598191), _VSOP87term(188491.0, 0.472157, 220.412642), _VSOP87term(186262.0, 3.141593, 0.0), _VSOP87term(143891.0, 1.407449, 7.113547), _VSOP87term(49621.0, 6.01744, 103.09277), _VSOP87term(20928.0, 5.09246, 639.89729), _VSOP87term(19953.0, 1.1756, 419.48464), _VSOP87term(18840.0, 1.6082, 110.20632), _VSOP87term(13877.0, 0.75886, 199.072), _VSOP87term(12893.0, 5.9433, 433.71174), _VSOP87term(5397.0, 1.2885, 14.2271), _VSOP87term(4869.0, 0.8679, 323.5054), _VSOP87term(4247.0, 0.393, 227.5262), _VSOP87term(3252.0, 1.2585, 95.9792), _VSOP87term(3081.0, 3.4366, 522.5774), _VSOP87term(2909.0, 4.6068, 202.2534), _VSOP87term(2856.0, 2.1673, 735.8765), _VSOP87term(1988.0, 2.4505, 412.3711), _VSOP87term(1941.0, 6.0239, 209.3669), _VSOP87term(1581.0, 1.2919, 210.1177), _VSOP87term(1340.0, 4.308, 853.1964), _VSOP87term(1316.0, 1.253, 117.3199), _VSOP87term(1203.0, 1.8665, 316.3919), _VSOP87term(1091.0, 0.0753, 216.4805), _VSOP87term(966.0, 0.48, 632.784), _VSOP87term(954.0, 5.152, 647.011), _VSOP87term(898.0, 0.983, 529.691), _VSOP87term(882.0, 1.885, 1052.268), _VSOP87term(874.0, 1.402, 224.345), _VSOP87term(785.0, 3.064, 838.969), _VSOP87term(740.0, 1.382, 625.67), _VSOP87term(658.0, 4.144, 309.278), _VSOP87term(650.0, 1.725, 742.99), _VSOP87term(613.0, 3.033, 63.736), _VSOP87term(599.0, 2.549, 217.231), _VSOP87term(503.0, 2.13, 3.932))
const AstroSaturn_R2 = (_VSOP87term(436902.0, 4.786717, 213.299095), _VSOP87term(71923.0, 2.5007, 206.18555), _VSOP87term(49767.0, 4.97168, 220.41264), _VSOP87term(43221.0, 3.8694, 426.59819), _VSOP87term(29646.0, 5.9631, 7.11355), _VSOP87term(4721.0, 2.4753, 199.072), _VSOP87term(4142.0, 4.1067, 433.7117), _VSOP87term(3789.0, 3.0977, 639.8973), _VSOP87term(2964.0, 1.3721, 103.0928), _VSOP87term(2556.0, 2.8507, 419.4846), _VSOP87term(2327.0, 0.0, 0.0), _VSOP87term(2208.0, 6.2759, 110.2063), _VSOP87term(2188.0, 5.8555, 14.2271), _VSOP87term(1957.0, 4.9245, 227.5262), _VSOP87term(924.0, 5.464, 323.505), _VSOP87term(706.0, 2.971, 95.979), _VSOP87term(546.0, 4.129, 412.371), _VSOP87term(431.0, 5.178, 522.577), _VSOP87term(405.0, 4.173, 209.367), _VSOP87term(391.0, 4.481, 216.48), _VSOP87term(374.0, 5.834, 117.32), _VSOP87term(361.0, 3.277, 647.011), _VSOP87term(356.0, 3.192, 210.118), _VSOP87term(326.0, 2.269, 853.196), _VSOP87term(207.0, 4.022, 735.877), _VSOP87term(204.0, 0.088, 202.253), _VSOP87term(180.0, 3.597, 632.784), _VSOP87term(178.0, 4.097, 440.825), _VSOP87term(154.0, 3.135, 625.67), _VSOP87term(148.0, 0.136, 302.165), _VSOP87term(133.0, 2.594, 191.958), _VSOP87term(132.0, 5.933, 309.278))
const AstroSaturn_R3 = (_VSOP87term(20315.0, 3.02187, 213.2991), _VSOP87term(8924.0, 3.1914, 220.4126), _VSOP87term(6909.0, 4.3517, 206.1855), _VSOP87term(4087.0, 4.2241, 7.1135), _VSOP87term(3879.0, 2.0106, 426.5982), _VSOP87term(1071.0, 4.2036, 199.072), _VSOP87term(907.0, 2.283, 433.712), _VSOP87term(606.0, 3.175, 227.526), _VSOP87term(597.0, 4.135, 14.227), _VSOP87term(483.0, 1.173, 639.897), _VSOP87term(393.0, 0.0, 0.0), _VSOP87term(229.0, 4.698, 419.485), _VSOP87term(188.0, 4.59, 110.206), _VSOP87term(150.0, 3.202, 103.093), _VSOP87term(121.0, 3.768, 323.505), _VSOP87term(102.0, 4.71, 95.979), _VSOP87term(101.0, 5.819, 412.371), _VSOP87term(93.0, 1.44, 647.01), _VSOP87term(84.0, 2.63, 216.48), _VSOP87term(73.0, 4.15, 117.32), _VSOP87term(62.0, 2.31, 440.83), _VSOP87term(55.0, 0.31, 853.2), _VSOP87term(50.0, 2.39, 209.37), _VSOP87term(45.0, 4.37, 191.96), _VSOP87term(41.0, 0.69, 522.58), _VSOP87term(40.0, 1.84, 302.16), _VSOP87term(38.0, 5.94, 88.87), _VSOP87term(32.0, 4.01, 21.34))
const AstroSaturn_R4 = (_VSOP87term(1202.0, 1.415, 220.4126), _VSOP87term(708.0, 1.162, 213.299), _VSOP87term(516.0, 6.24, 206.186), _VSOP87term(427.0, 2.469, 7.114), _VSOP87term(268.0, 0.187, 426.598), _VSOP87term(170.0, 5.959, 199.072), _VSOP87term(150.0, 0.48, 433.712), _VSOP87term(145.0, 1.442, 227.526), _VSOP87term(121.0, 2.405, 14.227), _VSOP87term(47.0, 5.57, 639.9), _VSOP87term(19.0, 5.86, 647.01), _VSOP87term(17.0, 0.53, 440.83), _VSOP87term(16.0, 2.9, 110.21), _VSOP87term(15.0, 0.3, 419.48), _VSOP87term(14.0, 1.3, 412.37), _VSOP87term(13.0, 2.09, 323.51), _VSOP87term(11.0, 0.22, 95.98), _VSOP87term(11.0, 2.46, 117.32), _VSOP87term(10.0, 3.14, 0.0), _VSOP87term(9.0, 1.56, 88.87), _VSOP87term(9.0, 2.28, 21.34), _VSOP87term(9.0, 0.68, 216.48), _VSOP87term(8.0, 1.27, 234.64))
const AstroSaturn_R5 = (_VSOP87term(129.0, 5.913, 220.413), _VSOP87term(32.0, 0.69, 7.11), _VSOP87term(27.0, 5.91, 227.53), _VSOP87term(20.0, 4.95, 433.71), _VSOP87term(20.0, 0.67, 14.23), _VSOP87term(14.0, 2.67, 206.19), _VSOP87term(14.0, 1.46, 199.07), _VSOP87term(13.0, 4.59, 426.6), _VSOP87term(7.0, 4.63, 213.3), _VSOP87term(5.0, 3.61, 639.9), _VSOP87term(4.0, 4.9, 440.83), _VSOP87term(3.0, 4.07, 647.01), _VSOP87term(3.0, 4.66, 191.96), _VSOP87term(3.0, 0.49, 323.51), _VSOP87term(3.0, 3.18, 419.48), _VSOP87term(2.0, 3.7, 88.87), _VSOP87term(2.0, 3.32, 95.98), _VSOP87term(2.0, 0.56, 117.32))

"Identifier of Uranus, see `AstroEarth` for its VSOP87 series."
const AstroUranus = :AstroUranus
const AstroUranus_L0 = (_VSOP87term(548129294.0, 0.0, 0.0), _VSOP87term(9260408.0, 0.8910642, 74.7815986), _VSOP87term(1504248.0, 3.6271926, 1.4844727), _VSOP87term(365982.0, 1.899622, 73.297126), _VSOP87term(272328.0, 3.358237, 149.563197), _VSOP87term(70328.0, 5.39254, 63.7359), _VSOP87term(68893.0, 6.09292, 76.26607), _VSOP87term(61999.0, 2.26952, 2.96895), _VSOP87term(61951.0, 2.85099, 11.0457), _VSOP87term(26469.0, 3.14152, 71.81265), _VSOP87term(25711.0, 6.1138, 454.90937), _VSOP87term(21079.0, 4.36059, 148.07872), _VSOP87term(17819.0, 1.74437, 36.64856), _VSOP87term(14613.0, 4.73732, 3.93215), _VSOP87term(11163.0, 5.82682, 224.3448), _VSOP87term(10998.0, 0.48865, 138.5175), _VSOP87term(9527.0, 2.9552, 35.1641), _VSOP87term(7546.0, 5.2363, 109.9457), _VSOP87term(4220.0, 3.2333, 70.8494), _VSOP87term(4052.0, 2.2775, 151.0477), _VSOP87term(3490.0, 5.4831, 146.5943), _VSOP87term(3355.0, 1.0655, 4.4534), _VSOP87term(3144.0, 4.752, 77.7505), _VSOP87term(2927.0, 4.629, 9.5612), _VSOP87term(2922.0, 5.3524, 85.8273), _VSOP87term(2273.0, 4.366, 70.3282), _VSOP87term(2149.0, 0.6075, 38.133), _VSOP87term(2051.0, 1.5177, 0.1119), _VSOP87term(1992.0, 4.9244, 277.035), _VSOP87term(1667.0, 3.6274, 380.1278), _VSOP87term(1533.0, 2.5859, 52.6902), _VSOP87term(1376.0, 2.0428, 65.2204), _VSOP87term(1372.0, 4.1964, 111.4302), _VSOP87term(1284.0, 3.1135, 202.2534), _VSOP87term(1282.0, 0.5427, 222.8603), _VSOP87term(1244.0, 0.9161, 2.4477), _VSOP87term(1221.0, 0.199, 108.4612), _VSOP87term(1151.0, 4.179, 33.6796), _VSOP87term(1150.0, 0.9334, 3.1814), _VSOP87term(1090.0, 1.775, 12.5302), _VSOP87term(1072.0, 0.2356, 62.2514), _VSOP87term(946.0, 1.192, 127.472), _VSOP87term(708.0, 5.183, 213.299), _VSOP87term(653.0, 0.966, 78.714), _VSOP87term(628.0, 0.182, 984.6), _VSOP87term(607.0, 5.432, 529.691), _VSOP87term(559.0, 3.358, 0.521), _VSOP87term(524.0, 2.013, 299.126), _VSOP87term(483.0, 2.106, 0.963), _VSOP87term(471.0, 1.407, 184.727), _VSOP87term(467.0, 0.415, 145.11), _VSOP87term(434.0, 5.521, 183.243), _VSOP87term(405.0, 5.987, 8.077), _VSOP87term(399.0, 0.338, 415.552), _VSOP87term(396.0, 5.87, 351.817), _VSOP87term(379.0, 2.35, 56.622), _VSOP87term(310.0, 5.833, 145.631), _VSOP87term(300.0, 5.644, 22.091), _VSOP87term(294.0, 5.839, 39.618), _VSOP87term(252.0, 1.637, 221.376), _VSOP87term(249.0, 4.746, 225.829), _VSOP87term(239.0, 2.35, 137.033), _VSOP87term(224.0, 0.516, 84.343), _VSOP87term(223.0, 2.843, 0.261), _VSOP87term(220.0, 1.922, 67.668), _VSOP87term(217.0, 6.142, 5.938), _VSOP87term(216.0, 4.778, 340.771), _VSOP87term(208.0, 5.58, 68.844), _VSOP87term(202.0, 1.297, 0.048), _VSOP87term(199.0, 0.956, 152.532), _VSOP87term(194.0, 1.888, 456.394), _VSOP87term(193.0, 0.916, 453.425), _VSOP87term(187.0, 1.319, 0.16), _VSOP87term(182.0, 3.536, 79.235), _VSOP87term(173.0, 1.539, 160.609), _VSOP87term(172.0, 5.68, 219.891), _VSOP87term(170.0, 3.677, 5.417), _VSOP87term(169.0, 5.879, 18.159), _VSOP87term(165.0, 1.424, 106.977), _VSOP87term(163.0, 3.05, 112.915), _VSOP87term(158.0, 0.738, 54.175), _VSOP87term(147.0, 1.263, 59.804), _VSOP87term(143.0, 1.3, 35.425), _VSOP87term(139.0, 5.386, 32.195), _VSOP87term(139.0, 4.26, 909.819), _VSOP87term(124.0, 1.374, 7.114), _VSOP87term(110.0, 2.027, 554.07), _VSOP87term(109.0, 5.706, 77.963), _VSOP87term(104.0, 5.028, 0.751), _VSOP87term(104.0, 1.458, 24.379), _VSOP87term(103.0, 0.681, 14.978))
const AstroUranus_L1 = (_VSOP87term(7502543122.0, 0.0, 0.0), _VSOP87term(154458.0, 5.242017, 74.781599), _VSOP87term(24456.0, 1.71256, 1.48447), _VSOP87term(9258.0, 0.4284, 11.0457), _VSOP87term(8266.0, 1.5022, 63.7359), _VSOP87term(7842.0, 1.3198, 149.5632), _VSOP87term(3899.0, 0.4648, 3.9322), _VSOP87term(2284.0, 4.1737, 76.2661), _VSOP87term(1927.0, 0.5301, 2.9689), _VSOP87term(1233.0, 1.5863, 70.8494), _VSOP87term(791.0, 5.436, 3.181), _VSOP87term(767.0, 1.996, 73.297), _VSOP87term(482.0, 2.984, 85.827), _VSOP87term(450.0, 4.138, 138.517), _VSOP87term(446.0, 3.723, 224.345), _VSOP87term(427.0, 4.731, 71.813), _VSOP87term(354.0, 2.583, 148.079), _VSOP87term(348.0, 2.454, 9.561), _VSOP87term(317.0, 5.579, 52.69), _VSOP87term(206.0, 2.363, 2.448), _VSOP87term(189.0, 4.202, 56.622), _VSOP87term(184.0, 0.284, 151.048), _VSOP87term(180.0, 5.684, 12.53), _VSOP87term(171.0, 3.001, 78.714), _VSOP87term(158.0, 2.909, 0.963), _VSOP87term(155.0, 5.591, 4.453), _VSOP87term(154.0, 4.652, 35.164), _VSOP87term(152.0, 2.942, 77.751), _VSOP87term(143.0, 2.59, 62.251), _VSOP87term(121.0, 4.148, 127.472), _VSOP87term(116.0, 3.732, 65.22), _VSOP87term(102.0, 4.188, 145.631), _VSOP87term(102.0, 6.034, 0.112), _VSOP87term(88.0, 3.99, 18.16), _VSOP87term(88.0, 6.16, 202.25), _VSOP87term(81.0, 2.64, 22.09), _VSOP87term(72.0, 6.05, 70.33), _VSOP87term(69.0, 4.05, 77.96), _VSOP87term(59.0, 3.7, 67.67), _VSOP87term(47.0, 3.54, 351.82), _VSOP87term(44.0, 5.91, 7.11), _VSOP87term(43.0, 5.72, 5.42), _VSOP87term(39.0, 4.92, 222.86), _VSOP87term(36.0, 5.9, 33.68), _VSOP87term(36.0, 3.29, 8.08), _VSOP87term(36.0, 3.33, 71.6), _VSOP87term(35.0, 5.08, 38.13), _VSOP87term(31.0, 5.62, 984.6), _VSOP87term(31.0, 5.5, 59.8), _VSOP87term(31.0, 5.46, 160.61), _VSOP87term(30.0, 1.66, 447.8), _VSOP87term(29.0, 1.15, 462.02), _VSOP87term(29.0, 4.52, 84.34), _VSOP87term(27.0, 5.54, 131.4), _VSOP87term(27.0, 6.15, 299.13), _VSOP87term(26.0, 4.99, 137.03), _VSOP87term(25.0, 5.74, 380.13))
const AstroUranus_L2 = (_VSOP87term(53033.0, 0.0, 0.0), _VSOP87term(2358.0, 2.2601, 74.7816), _VSOP87term(769.0, 4.526, 11.046), _VSOP87term(552.0, 3.258, 63.736), _VSOP87term(542.0, 2.276, 3.932), _VSOP87term(529.0, 4.923, 1.484), _VSOP87term(258.0, 3.691, 3.181), _VSOP87term(239.0, 5.858, 149.563), _VSOP87term(182.0, 6.218, 70.849), _VSOP87term(54.0, 1.44, 76.27), _VSOP87term(49.0, 6.03, 56.62), _VSOP87term(45.0, 3.91, 2.45), _VSOP87term(45.0, 0.81, 85.83), _VSOP87term(38.0, 1.78, 52.69), _VSOP87term(37.0, 4.46, 2.97), _VSOP87term(33.0, 0.86, 9.56), _VSOP87term(29.0, 5.1, 73.3), _VSOP87term(24.0, 2.11, 18.16), _VSOP87term(22.0, 5.99, 138.52), _VSOP87term(22.0, 4.82, 78.71), _VSOP87term(21.0, 2.4, 77.96), _VSOP87term(21.0, 2.17, 224.34), _VSOP87term(17.0, 2.54, 145.63), _VSOP87term(17.0, 3.47, 12.53), _VSOP87term(12.0, 0.02, 22.09), _VSOP87term(11.0, 0.08, 127.47), _VSOP87term(10.0, 5.16, 71.6), _VSOP87term(10.0, 4.46, 62.25), _VSOP87term(9.0, 4.26, 7.11), _VSOP87term(8.0, 5.5, 67.67), _VSOP87term(7.0, 1.25, 5.42), _VSOP87term(6.0, 3.36, 447.8), _VSOP87term(6.0, 5.45, 65.22), _VSOP87term(6.0, 4.52, 151.05), _VSOP87term(6.0, 5.73, 462.02))
const AstroUranus_L3 = (_VSOP87term(121.0, 0.024, 74.782), _VSOP87term(68.0, 4.12, 3.93), _VSOP87term(53.0, 2.39, 11.05), _VSOP87term(46.0, 0.0, 0.0), _VSOP87term(45.0, 2.04, 3.18), _VSOP87term(44.0, 2.96, 1.48), _VSOP87term(25.0, 4.89, 63.74), _VSOP87term(21.0, 4.55, 70.85), _VSOP87term(20.0, 2.31, 149.56), _VSOP87term(9.0, 1.58, 56.62), _VSOP87term(4.0, 0.23, 18.16), _VSOP87term(4.0, 5.39, 76.27), _VSOP87term(4.0, 0.95, 77.96), _VSOP87term(3.0, 4.98, 85.83), _VSOP87term(3.0, 4.13, 52.69), _VSOP87term(3.0, 0.37, 78.71), _VSOP87term(2.0, 0.86, 145.63), _VSOP87term(2.0, 5.66, 9.56))
const AstroUranus_L4 = (_VSOP87term(114.0, 3.142, 0.0), _VSOP87term(6.0, 4.58, 74.78), _VSOP87term(3.0, 0.35, 11.05), _VSOP87term(1.0, 3.42, 56.62))
const AstroUranus_B0 = (_VSOP87term(1346278.0, 2.6187781, 74.7815986), _VSOP87term(62341.0, 5.08111, 149.5632), _VSOP87term(61601.0, 3.14159, 0.0), _VSOP87term(9964.0, 1.616, 76.2661), _VSOP87term(9926.0, 0.5763, 73.2971), _VSOP87term(3259.0, 1.2612, 224.3448), _VSOP87term(2972.0, 2.2437, 1.4845), _VSOP87term(2010.0, 6.0555, 148.0787), _VSOP87term(1522.0, 0.2796, 63.7359), _VSOP87term(924.0, 4.038, 151.048), _VSOP87term(761.0, 6.14, 71.813), _VSOP87term(522.0, 3.321, 138.517), _VSOP87term(463.0, 0.743, 85.827), _VSOP87term(437.0, 3.381, 529.691), _VSOP87term(435.0, 0.341, 77.751), _VSOP87term(431.0, 3.554, 213.299), _VSOP87term(420.0, 5.213, 11.046), _VSOP87term(245.0, 0.788, 2.969), _VSOP87term(233.0, 2.257, 222.86), _VSOP87term(216.0, 1.591, 38.133), _VSOP87term(180.0, 3.725, 299.126), _VSOP87term(175.0, 1.236, 146.594), _VSOP87term(174.0, 1.937, 380.128), _VSOP87term(160.0, 5.336, 111.43), _VSOP87term(144.0, 5.962, 35.164), _VSOP87term(116.0, 5.739, 70.849), _VSOP87term(106.0, 0.941, 70.328), _VSOP87term(102.0, 2.619, 78.714))
const AstroUranus_B1 = (_VSOP87term(206366.0, 4.123943, 74.781599), _VSOP87term(8563.0, 0.3382, 149.5632), _VSOP87term(1726.0, 2.1219, 73.2971), _VSOP87term(1374.0, 0.0, 0.0), _VSOP87term(1369.0, 3.0686, 76.2661), _VSOP87term(451.0, 3.777, 1.484), _VSOP87term(400.0, 2.848, 224.345), _VSOP87term(307.0, 1.255, 148.079), _VSOP87term(154.0, 3.786, 63.736), _VSOP87term(112.0, 5.573, 151.048), _VSOP87term(111.0, 5.329, 138.517), _VSOP87term(83.0, 3.59, 71.81), _VSOP87term(56.0, 3.4, 85.83), _VSOP87term(54.0, 1.7, 77.75), _VSOP87term(42.0, 1.21, 11.05), _VSOP87term(41.0, 4.45, 78.71), _VSOP87term(32.0, 3.77, 222.86), _VSOP87term(30.0, 2.56, 2.97), _VSOP87term(27.0, 5.34, 213.3), _VSOP87term(26.0, 0.42, 380.13))
const AstroUranus_B2 = (_VSOP87term(9212.0, 5.8004, 74.7816), _VSOP87term(557.0, 0.0, 0.0), _VSOP87term(286.0, 2.177, 149.563), _VSOP87term(95.0, 3.84, 73.3), _VSOP87term(45.0, 4.88, 76.27), _VSOP87term(20.0, 5.46, 1.48), _VSOP87term(15.0, 0.88, 138.52), _VSOP87term(14.0, 2.85, 148.08), _VSOP87term(14.0, 5.07, 63.74), _VSOP87term(10.0, 5.0, 224.34), _VSOP87term(8.0, 6.27, 78.71))
const AstroUranus_B3 = (_VSOP87term(268.0, 1.251, 74.782), _VSOP87term(11.0, 3.14, 0.0), _VSOP87term(6.0, 4.01, 149.56), _VSOP87term(3.0, 5.78, 73.3))
const AstroUranus_B4 = (_VSOP87term(6.0, 2.85, 74.78),)
const AstroUranus_R0 = (_VSOP87term(1921264848.0, 0.0, 0.0), _VSOP87term(88784984.0, 5.60377527, 74.78159857), _VSOP87term(3440836.0, 0.328361, 73.2971259), _VSOP87term(2055653.0, 1.7829517, 149.5631971), _VSOP87term(649322.0, 4.522473, 76.266071), _VSOP87term(602248.0, 3.860038, 63.735898), _VSOP87term(496404.0, 1.401399, 454.909367), _VSOP87term(338526.0, 1.580027, 138.517497), _VSOP87term(243508.0, 1.570866, 71.812653), _VSOP87term(190522.0, 1.998094, 1.484473), _VSOP87term(161858.0, 2.791379, 148.078724), _VSOP87term(143706.0, 1.383686, 11.0457), _VSOP87term(93192.0, 0.17437, 36.64856), _VSOP87term(89806.0, 3.66105, 109.94569), _VSOP87term(71424.0, 4.24509, 224.3448), _VSOP87term(46677.0, 1.39977, 35.16409), _VSOP87term(39026.0, 3.36235, 277.03499), _VSOP87term(39010.0, 1.66971, 70.84945), _VSOP87term(36755.0, 3.88649, 146.59425), _VSOP87term(30349.0, 0.701, 151.04767), _VSOP87term(29156.0, 3.18056, 77.75054), _VSOP87term(25786.0, 3.78538, 85.8273), _VSOP87term(25620.0, 5.25656, 380.12777), _VSOP87term(22637.0, 0.72519, 529.69097), _VSOP87term(20473.0, 2.7964, 70.32818), _VSOP87term(20472.0, 1.55589, 202.2534), _VSOP87term(17901.0, 0.55455, 2.96895), _VSOP87term(15503.0, 5.35405, 38.13304), _VSOP87term(14702.0, 4.90434, 108.46122), _VSOP87term(12897.0, 2.62154, 111.43016), _VSOP87term(12328.0, 5.96039, 127.4718), _VSOP87term(11959.0, 1.75044, 984.60033), _VSOP87term(11853.0, 0.99343, 52.6902), _VSOP87term(11696.0, 3.29826, 3.93215), _VSOP87term(11495.0, 0.43774, 65.22037), _VSOP87term(10793.0, 1.42105, 213.2991), _VSOP87term(9111.0, 4.9964, 62.2514), _VSOP87term(8421.0, 5.2535, 222.8603), _VSOP87term(8402.0, 5.0388, 415.5525), _VSOP87term(7449.0, 0.7949, 351.8166), _VSOP87term(7329.0, 3.9728, 183.2428), _VSOP87term(6046.0, 5.6796, 78.7138), _VSOP87term(5524.0, 3.115, 9.5612), _VSOP87term(5445.0, 5.1058, 145.1098), _VSOP87term(5238.0, 2.6296, 33.6796), _VSOP87term(4079.0, 3.2206, 340.7709), _VSOP87term(3919.0, 4.2502, 39.6175), _VSOP87term(3802.0, 6.1099, 184.7273), _VSOP87term(3781.0, 3.4584, 456.3938), _VSOP87term(3687.0, 2.4872, 453.4249), _VSOP87term(3102.0, 4.1403, 219.8914), _VSOP87term(2963.0, 0.8298, 56.6224), _VSOP87term(2942.0, 0.4239, 299.1264), _VSOP87term(2940.0, 2.1464, 137.033), _VSOP87term(2938.0, 3.6766, 140.002), _VSOP87term(2865.0, 0.31, 12.5302), _VSOP87term(2538.0, 4.8546, 131.4039), _VSOP87term(2364.0, 0.4425, 554.07), _VSOP87term(2183.0, 2.9404, 305.3462))
const AstroUranus_R1 = (_VSOP87term(1479896.0, 3.6720571, 74.7815986), _VSOP87term(71212.0, 6.22601, 63.7359), _VSOP87term(68627.0, 6.13411, 149.5632), _VSOP87term(24060.0, 3.14159, 0.0), _VSOP87term(21468.0, 2.60177, 76.26607), _VSOP87term(20857.0, 5.24625, 11.0457), _VSOP87term(11405.0, 0.01848, 70.84945), _VSOP87term(7497.0, 0.4236, 73.2971), _VSOP87term(4244.0, 1.4169, 85.8273), _VSOP87term(3927.0, 3.1551, 71.8127), _VSOP87term(3578.0, 2.3116, 224.3448), _VSOP87term(3506.0, 2.5835, 138.5175), _VSOP87term(3229.0, 5.255, 3.9322), _VSOP87term(3060.0, 0.1532, 1.4845), _VSOP87term(2564.0, 0.9808, 148.0787), _VSOP87term(2429.0, 3.9944, 52.6902), _VSOP87term(1645.0, 2.6535, 127.4718), _VSOP87term(1584.0, 1.4305, 78.7138), _VSOP87term(1508.0, 5.06, 151.0477), _VSOP87term(1490.0, 2.6756, 56.6224), _VSOP87term(1413.0, 4.5746, 202.2534), _VSOP87term(1403.0, 1.3699, 77.7505), _VSOP87term(1228.0, 1.047, 62.2514), _VSOP87term(1033.0, 0.2646, 131.4039), _VSOP87term(992.0, 2.172, 65.22), _VSOP87term(862.0, 5.055, 351.817), _VSOP87term(744.0, 3.076, 35.164), _VSOP87term(687.0, 2.499, 77.963), _VSOP87term(647.0, 4.473, 70.328), _VSOP87term(624.0, 0.863, 9.561), _VSOP87term(604.0, 0.907, 984.6), _VSOP87term(575.0, 3.231, 447.796), _VSOP87term(562.0, 2.718, 462.023), _VSOP87term(530.0, 5.917, 213.299), _VSOP87term(528.0, 5.151, 2.969))
const AstroUranus_R2 = (_VSOP87term(22440.0, 0.69953, 74.7816), _VSOP87term(4727.0, 1.699, 63.7359), _VSOP87term(1682.0, 4.6483, 70.8494), _VSOP87term(1650.0, 3.0966, 11.0457), _VSOP87term(1434.0, 3.5212, 149.5632), _VSOP87term(770.0, 0.0, 0.0), _VSOP87term(500.0, 6.172, 76.266), _VSOP87term(461.0, 0.767, 3.932), _VSOP87term(390.0, 4.496, 56.622), _VSOP87term(390.0, 5.527, 85.827), _VSOP87term(292.0, 0.204, 52.69), _VSOP87term(287.0, 3.534, 73.297), _VSOP87term(273.0, 3.847, 138.517), _VSOP87term(220.0, 1.964, 131.404), _VSOP87term(216.0, 0.848, 77.963), _VSOP87term(205.0, 3.248, 78.714), _VSOP87term(149.0, 4.898, 127.472), _VSOP87term(129.0, 2.081, 3.181))
const AstroUranus_R3 = (_VSOP87term(1164.0, 4.7345, 74.7816), _VSOP87term(212.0, 3.343, 63.736), _VSOP87term(196.0, 2.98, 70.849), _VSOP87term(105.0, 0.958, 11.046), _VSOP87term(73.0, 1.0, 149.56), _VSOP87term(72.0, 0.03, 56.62), _VSOP87term(55.0, 2.59, 3.93), _VSOP87term(36.0, 5.65, 77.96), _VSOP87term(34.0, 3.82, 76.27), _VSOP87term(32.0, 3.6, 131.4))
const AstroUranus_R4 = (_VSOP87term(53.0, 3.01, 74.78), _VSOP87term(10.0, 1.91, 56.62))

"Identifier of Neptune, see `AstroEarth` for its VSOP87 series."
const AstroNeptunus = :AstroNeptunus
const AstroNeptunus_L0 = (_VSOP87term(531188633.0, 0.0, 0.0), _VSOP87term(1798476.0, 2.9010127, 38.1330356), _VSOP87term(1019728.0, 0.4858092, 1.4844727), _VSOP87term(124532.0, 4.830081, 36.648563), _VSOP87term(42064.0, 5.41055, 2.96895), _VSOP87term(37715.0, 6.09222, 35.16409), _VSOP87term(33785.0, 1.24489, 76.26607), _VSOP87term(16483.0, 8e-05, 491.55793), _VSOP87term(9199.0, 4.9375, 39.6175), _VSOP87term(8994.0, 0.2746, 175.1661), _VSOP87term(4216.0, 1.9871, 73.2971), _VSOP87term(3365.0, 1.0359, 33.6796), _VSOP87term(2285.0, 4.2061, 4.4534), _VSOP87term(1434.0, 2.7834, 74.7816), _VSOP87term(900.0, 2.076, 109.946), _VSOP87term(745.0, 3.19, 71.813), _VSOP87term(506.0, 5.748, 114.399), _VSOP87term(400.0, 0.35, 1021.249), _VSOP87term(345.0, 3.462, 41.102), _VSOP87term(340.0, 3.304, 77.751), _VSOP87term(323.0, 2.248, 32.195), _VSOP87term(306.0, 0.497, 0.521), _VSOP87term(287.0, 4.505, 0.048), _VSOP87term(282.0, 2.246, 146.594), _VSOP87term(267.0, 4.889, 0.963), _VSOP87term(252.0, 5.782, 388.465), _VSOP87term(245.0, 1.247, 9.561), _VSOP87term(233.0, 2.505, 137.033), _VSOP87term(227.0, 1.797, 453.425), _VSOP87term(170.0, 3.324, 108.461), _VSOP87term(151.0, 2.192, 33.94), _VSOP87term(150.0, 2.997, 5.938), _VSOP87term(148.0, 0.859, 111.43), _VSOP87term(119.0, 3.677, 2.448), _VSOP87term(109.0, 2.416, 183.243), _VSOP87term(103.0, 0.041, 0.261), _VSOP87term(103.0, 4.404, 70.328), _VSOP87term(102.0, 5.705, 0.112))
const AstroNeptunus_L1 = (_VSOP87term(3837687717.0, 0.0, 0.0), _VSOP87term(16604.0, 4.86319, 1.48447), _VSOP87term(15807.0, 2.27923, 38.13304), _VSOP87term(3335.0, 3.682, 76.2661), _VSOP87term(1306.0, 3.6732, 2.9689), _VSOP87term(605.0, 1.505, 35.164), _VSOP87term(179.0, 3.453, 39.618), _VSOP87term(107.0, 2.451, 4.453), _VSOP87term(106.0, 2.755, 33.68), _VSOP87term(73.0, 5.49, 36.65), _VSOP87term(57.0, 1.86, 114.4), _VSOP87term(57.0, 5.22, 0.52), _VSOP87term(35.0, 4.52, 74.78), _VSOP87term(32.0, 5.9, 77.75), _VSOP87term(30.0, 3.67, 388.47), _VSOP87term(29.0, 5.17, 9.56), _VSOP87term(29.0, 5.17, 2.45), _VSOP87term(26.0, 5.25, 168.05))
const AstroNeptunus_L2 = (_VSOP87term(53893.0, 0.0, 0.0), _VSOP87term(296.0, 1.855, 1.484), _VSOP87term(281.0, 1.191, 38.133), _VSOP87term(270.0, 5.721, 76.266), _VSOP87term(23.0, 1.21, 2.97), _VSOP87term(9.0, 4.43, 35.16), _VSOP87term(7.0, 0.54, 2.45))
const AstroNeptunus_L3 = (_VSOP87term(31.0, 0.0, 0.0), _VSOP87term(15.0, 1.35, 76.27), _VSOP87term(12.0, 6.04, 1.48), _VSOP87term(12.0, 6.11, 38.13))
const AstroNeptunus_L4 = (_VSOP87term(114.0, 3.142, 0.0),)
const AstroNeptunus_B0 = (_VSOP87term(3088623.0, 1.4410437, 38.1330356), _VSOP87term(27780.0, 5.91272, 76.26607), _VSOP87term(27624.0, 0.0, 0.0), _VSOP87term(15448.0, 3.50877, 39.61751), _VSOP87term(15355.0, 2.52124, 36.64856), _VSOP87term(2000.0, 1.51, 74.7816), _VSOP87term(1968.0, 4.3778, 1.4845), _VSOP87term(1015.0, 3.2156, 35.1641), _VSOP87term(606.0, 2.802, 73.297), _VSOP87term(595.0, 2.129, 41.102), _VSOP87term(589.0, 3.187, 2.969), _VSOP87term(402.0, 4.169, 114.399), _VSOP87term(280.0, 1.682, 77.751), _VSOP87term(262.0, 3.767, 213.299), _VSOP87term(254.0, 3.271, 453.425), _VSOP87term(206.0, 4.257, 529.691), _VSOP87term(140.0, 3.53, 137.033))
const AstroNeptunus_B1 = (_VSOP87term(227279.0, 3.807931, 38.133036), _VSOP87term(1803.0, 1.9758, 76.2661), _VSOP87term(1433.0, 3.1416, 0.0), _VSOP87term(1386.0, 4.8256, 36.6486), _VSOP87term(1073.0, 6.0805, 39.6175), _VSOP87term(148.0, 3.858, 74.782), _VSOP87term(136.0, 0.478, 1.484), _VSOP87term(70.0, 6.19, 35.16), _VSOP87term(52.0, 5.05, 73.3), _VSOP87term(43.0, 0.31, 114.4), _VSOP87term(37.0, 4.89, 41.1), _VSOP87term(37.0, 5.76, 2.97), _VSOP87term(26.0, 5.22, 213.3))
const AstroNeptunus_B2 = (_VSOP87term(9691.0, 5.5712, 38.133), _VSOP87term(79.0, 3.63, 76.27), _VSOP87term(72.0, 0.45, 36.65), _VSOP87term(59.0, 3.14, 0.0), _VSOP87term(30.0, 1.61, 39.62), _VSOP87term(6.0, 5.61, 74.78))
const AstroNeptunus_B3 = (_VSOP87term(273.0, 1.017, 38.133), _VSOP87term(2.0, 0.0, 0.0), _VSOP87term(2.0, 2.37, 36.65), _VSOP87term(2.0, 5.33, 76.27))
const AstroNeptunus_B4 = (_VSOP87term(6.0, 2.67, 38.13),)
const AstroNeptunus_R0 = (_VSOP87term(3007013206.0, 0.0, 0.0), _VSOP87term(27062259.0, 1.32999459, 38.13303564), _VSOP87term(1691764.0, 3.2518614, 36.6485629), _VSOP87term(807831.0, 5.185928, 1.484473), _VSOP87term(537761.0, 4.521139, 35.16409), _VSOP87term(495726.0, 1.571057, 491.557929), _VSOP87term(274572.0, 1.845523, 175.16606), _VSOP87term(135134.0, 3.372206, 39.617508), _VSOP87term(121802.0, 5.797544, 76.266071), _VSOP87term(100895.0, 0.377027, 73.297126), _VSOP87term(69792.0, 3.79617, 2.96895), _VSOP87term(46688.0, 5.74938, 33.67962), _VSOP87term(24594.0, 0.50802, 109.94569), _VSOP87term(16939.0, 1.59422, 71.81265), _VSOP87term(14230.0, 1.07786, 74.7816), _VSOP87term(12012.0, 1.92062, 1021.24889), _VSOP87term(8395.0, 0.6782, 146.5943), _VSOP87term(7572.0, 1.0715, 388.4652), _VSOP87term(5721.0, 2.5906, 4.4534), _VSOP87term(4840.0, 1.9069, 41.102), _VSOP87term(4483.0, 2.9057, 529.691), _VSOP87term(4421.0, 1.7499, 108.4612), _VSOP87term(4354.0, 0.6799, 32.1951), _VSOP87term(4270.0, 3.4134, 453.4249), _VSOP87term(3381.0, 0.8481, 183.2428), _VSOP87term(2881.0, 1.986, 137.033), _VSOP87term(2879.0, 3.6742, 350.3321), _VSOP87term(2636.0, 3.0976, 213.2991), _VSOP87term(2530.0, 5.7984, 490.0735), _VSOP87term(2523.0, 0.4863, 493.0424), _VSOP87term(2306.0, 2.8096, 70.3282), _VSOP87term(2087.0, 0.6186, 33.9402))
const AstroNeptunus_R1 = (_VSOP87term(236339.0, 0.70498, 38.133036), _VSOP87term(13220.0, 3.32015, 1.48447), _VSOP87term(8622.0, 6.2163, 35.1641), _VSOP87term(2702.0, 1.8814, 39.6175), _VSOP87term(2155.0, 2.0943, 2.9689), _VSOP87term(2153.0, 5.1687, 76.2661), _VSOP87term(1603.0, 0.0, 0.0), _VSOP87term(1464.0, 1.1842, 33.6796), _VSOP87term(1136.0, 3.9189, 36.6486), _VSOP87term(898.0, 5.241, 388.465), _VSOP87term(790.0, 0.533, 168.053), _VSOP87term(760.0, 0.021, 182.28), _VSOP87term(607.0, 1.077, 1021.249), _VSOP87term(572.0, 3.401, 484.444), _VSOP87term(561.0, 2.887, 498.671))
const AstroNeptunus_R2 = (_VSOP87term(4247.0, 5.8991, 38.133), _VSOP87term(218.0, 0.346, 1.484), _VSOP87term(163.0, 2.239, 168.053), _VSOP87term(156.0, 4.594, 182.28), _VSOP87term(127.0, 2.848, 35.164))
const AstroNeptunus_R3 = (_VSOP87term(166.0, 4.552, 38.133),)

"Identifier of Pluto; its position comes from the periodic series `AstroPluto_ARG`, `AstroPluto_LON`, `AstroPluto_LAT` and `AstroPluto_RAD`."
const AstroPluto = :AstroPluto

"Argument multipliers of the periodic terms of Pluto."
const AstroPluto_ARG = (_Plutoterm(0, 0, 1), _Plutoterm(0, 0, 2), _Plutoterm(0, 0, 3), _Plutoterm(0, 0, 4), _Plutoterm(0, 0, 5), _Plutoterm(0, 0, 6), _Plutoterm(0, 1, -1), _Plutoterm(0, 1, 0), _Plutoterm(0, 1, 1), _Plutoterm(0, 1, 2), _Plutoterm(0, 1, 3), _Plutoterm(0, 2, -2), _Plutoterm(0, 2, -1), _Plutoterm(0, 2, 0), _Plutoterm(1, -1, 0), _Plutoterm(1, -1, 1), _Plutoterm(1, 0, -3), _Plutoterm(1, 0, -2), _Plutoterm(1, 0, -1), _Plutoterm(1, 0, 0), _Plutoterm(1, 0, 1), _Plutoterm(1, 0, 2), _Plutoterm(1, 0, 3), _Plutoterm(1, 0, 4), _Plutoterm(1, 1, -3), _Plutoterm(1, 1, -2), _Plutoterm(1, 1, -1), _Plutoterm(1, 1, 0), _Plutoterm(1, 1, 1), _Plutoterm(1, 1, 3), _Plutoterm(2, 0, -6), _Plutoterm(2, 0, -5), _Plutoterm(2, 0, -4), _Plutoterm(2, 0, -3), _Plutoterm(2, 0, -2), _Plutoterm(2, 0, -1), _Plutoterm(2, 0, 0), _Plutoterm(2, 0, 1), _Plutoterm(2, 0, 2), _Plutoterm(2, 0, 3), _Plutoterm(3, 0, -2), _Plutoterm(3, 0, -1), _Plutoterm(3, 0, 0))
"Longitude coefficients (sine and cosine) of the periodic terms of Pluto."
const AstroPluto_LON = (_Twoterm(-19799805.0, 19850055.0), _Twoterm(897144.0, -4954829.0), _Twoterm(611149.0, 1211027.0), _Twoterm(-341243.0, -189585.0), _Twoterm(129287.0, -34992.0), _Twoterm(-38164.0, 30893.0), _Twoterm(20442.0, -9987.0), _Twoterm(-4063.0, -5071.0), _Twoterm(-6016.0, -3336.0), _Twoterm(-3956.0, 3039.0), _Twoterm(-667.0, 3572.0), _Twoterm(1276.0, 501.0), _Twoterm(1152.0, -917.0), _Twoterm(630.0, -1277.0), _Twoterm(2571.0, -459.0), _Twoterm(899.0, -1449.0), _Twoterm(-1016.0, 1043.0), _Twoterm(-2343.0, -1012.0), _Twoterm(7042.0, 788.0), _Twoterm(1199.0, -338.0), _Twoterm(418.0, -67.0), _Twoterm(120.0, -274.0), _Twoterm(-60.0, -159.0), _Twoterm(-82.0, -29.0), _Twoterm(-36.0, -29.0), _Twoterm(-40.0, 7.0), _Twoterm(-14.0, 22.0), _Twoterm(4.0, 13.0), _Twoterm(5.0, 2.0), _Twoterm(-1.0, 0.0), _Twoterm(2.0, 0.0), _Twoterm(-4.0, 5.0), _Twoterm(4.0, -7.0), _Twoterm(14.0, 24.0), _Twoterm(-49.0, -34.0), _Twoterm(163.0, -48.0), _Twoterm(9.0, -24.0), _Twoterm(-4.0, 1.0), _Twoterm(-3.0, 1.0), _Twoterm(1.0, 3.0), _Twoterm(-3.0, -1.0), _Twoterm(5.0, -3.0), _Twoterm(0.0, 0.0))
"Latitude coefficients (sine and cosine) of the periodic terms of Pluto."
const AstroPluto_LAT = (_Twoterm(-5452852.0, -14974862.0), _Twoterm(3527812.0, 1672790.0), _Twoterm(-1050748.0, 327647.0), _Twoterm(178690.0, -292153.0), _Twoterm(18650.0, 100340.0), _Twoterm(-30697.0, -25823.0), _Twoterm(4878.0, 11248.0), _Twoterm(226.0, -64.0), _Twoterm(2030.0, -836.0), _Twoterm(69.0, -604.0), _Twoterm(-247.0, -567.0), _Twoterm(-57.0, 1.0), _Twoterm(-122.0, 175.0), _Twoterm(-49.0, -164.0), _Twoterm(-197.0, 199.0), _Twoterm(-25.0, 217.0), _Twoterm(589.0, -248.0), _Twoterm(-269.0, 711.0), _Twoterm(185.0, 193.0), _Twoterm(315.0, 807.0), _Twoterm(-130.0, -43.0), _Twoterm(5.0, 3.0), _Twoterm(2.0, 17.0), _Twoterm(2.0, 5.0), _Twoterm(2.0, 3.0), _Twoterm(3.0, 1.0), _Twoterm(2.0, -1.0), _Twoterm(1.0, -1.0), _Twoterm(0.0, -1.0), _Twoterm(0.0, 0.0), _Twoterm(0.0, -2.0), _Twoterm(2.0, 2.0), _Twoterm(-7.0, 0.0), _Twoterm(10.0, -8.0), _Twoterm(-3.0, 20.0), _Twoterm(6.0, 5.0), _Twoterm(14.0, 17.0), _Twoterm(-2.0, 0.0), _Twoterm(0.0, 0.0), _Twoterm(0.0, 0.0), _Twoterm(0.0, 1.0), _Twoterm(0.0, 0.0), _Twoterm(1.0, 0.0))
"Radius vector coefficients (sine and cosine) of the periodic terms of Pluto."
const AstroPluto_RAD = (_Twoterm(66865439.0, 68951812.0), _Twoterm(-11827535.0, -332538.0), _Twoterm(1593179.0, -1438890.0), _Twoterm(-18444.0, 483220.0), _Twoterm(-65977.0, -85431.0), _Twoterm(31174.0, -6032.0), _Twoterm(-5794.0, 22161.0), _Twoterm(4601.0, 4032.0), _Twoterm(-1729.0, 234.0), _Twoterm(-415.0, 702.0), _Twoterm(239.0, 723.0), _Twoterm(67.0, -67.0), _Twoterm(1034.0, -451.0), _Twoterm(-129.0, 504.0), _Twoterm(480.0, -231.0), _Twoterm(2.0, -441.0), _Twoterm(-3359.0, 265.0), _Twoterm(7856.0, -7832.0), _Twoterm(36.0, 45763.0), _Twoterm(8663.0, 8547.0), _Twoterm(-809.0, -769.0), _Twoterm(263.0, -144.0), _Twoterm(-126.0, 32.0), _Twoterm(-35.0, -16.0), _Twoterm(-19.0, -4.0), _Twoterm(-15.0, 8.0), _Twoterm(-4.0, 12.0), _Twoterm(5.0, 6.0), _Twoterm(3.0, 1.0), _Twoterm(6.0, -2.0), _Twoterm(2.0, 2.0), _Twoterm(-2.0, -2.0), _Twoterm(14.0, 13.0), _Twoterm(-63.0, 13.0), _Twoterm(136.0, -236.0), _Twoterm(273.0, 1065.0), _Twoterm(251.0, 149.0), _Twoterm(-25.0, -9.0), _Twoterm(9.0, -2.0), _Twoterm(-8.0, 7.0), _Twoterm(2.0, -10.0), _Twoterm(19.0, 35.0), _Twoterm(10.0, 3.0))

"Argument multipliers of the longitude and radius terms of the Moon."
const AstroMoon_coeff1 = (_Moonterm(0, 0, 1, 0), _Moonterm(2, 0, -1, 0), _Moonterm(2, 0, 0, 0), _Moonterm(0, 0, 2, 0), _Moonterm(0, 1, 0, 0), _Moonterm(0, 0, 0, 2), _Moonterm(2, 0, -2, 0), _Moonterm(2, -1, -1, 0), _Moonterm(2, 0, 1, 0), _Moonterm(2, -1, 0, 0), _Moonterm(0, 1, -1, 0), _Moonterm(1, 0, 0, 0), _Moonterm(0, 1, 1, 0), _Moonterm(2, 0, 0, -2), _Moonterm(0, 0, 1, 2), _Moonterm(0, 0, 1, -2), _Moonterm(4, 0, -1, 0), _Moonterm(0, 0, 3, 0), _Moonterm(4, 0, -2, 0), _Moonterm(2, 1, -1, 0), _Moonterm(2, 1, 0, 0), _Moonterm(1, 0, -1, 0), _Moonterm(1, 1, 0, 0), _Moonterm(2, -1, 1, 0), _Moonterm(2, 0, 2, 0), _Moonterm(4, 0, 0, 0), _Moonterm(2, 0, -3, 0), _Moonterm(0, 1, -2, 0), _Moonterm(2, 0, -1, 2), _Moonterm(2, -1, -2, 0), _Moonterm(1, 0, 1, 0), _Moonterm(2, -2, 0, 0), _Moonterm(0, 1, 2, 0), _Moonterm(0, 2, 0, 0), _Moonterm(2, -2, -1, 0), _Moonterm(2, 0, 1, -2), _Moonterm(2, 0, 0, 2), _Moonterm(4, -1, -1, 0), _Moonterm(0, 0, 2, 2), _Moonterm(3, 0, -1, 0), _Moonterm(2, 1, 1, 0), _Moonterm(4, -1, -2, 0), _Moonterm(0, 2, -1, 0), _Moonterm(2, 2, -1, 0), _Moonterm(2, 1, -2, 0), _Moonterm(2, -1, 0, -2), _Moonterm(4, 0, 1, 0), _Moonterm(0, 0, 4, 0), _Moonterm(4, -1, 0, 0), _Moonterm(1, 0, -2, 0), _Moonterm(2, 1, 0, -2), _Moonterm(0, 0, 2, -2), _Moonterm(1, 1, 1, 0), _Moonterm(3, 0, -2, 0), _Moonterm(4, 0, -3, 0), _Moonterm(2, -1, 2, 0), _Moonterm(0, 2, 1, 0), _Moonterm(1, 1, -1, 0), _Moonterm(2, 0, 3, 0), _Moonterm(2, 0, -1, -2))
"Longitude and radius coefficients of the terms in `AstroMoon_coeff1`."
const AstroMoon_coeff2 = (_Twoterm(6288774.0, -20905355.0), _Twoterm(1274027.0, -3699111.0), _Twoterm(658314.0, -2955968.0), _Twoterm(213618.0, -569925.0), _Twoterm(-185116.0, 48888.0), _Twoterm(-114332.0, -3149.0), _Twoterm(58793.0, 246158.0), _Twoterm(57066.0, -152138.0), _Twoterm(53322.0, -170733.0), _Twoterm(45758.0, -204586.0), _Twoterm(-40923.0, -129620.0), _Twoterm(-34720.0, 108743.0), _Twoterm(-30383.0, 104755.0), _Twoterm(15327.0, 10321.0), _Twoterm(-12528.0, 0.0), _Twoterm(10980.0, 79661.0), _Twoterm(10675.0, -34782.0), _Twoterm(10034.0, -23210.0), _Twoterm(8548.0, -21636.0), _Twoterm(-7888.0, 24208.0), _Twoterm(-6766.0, 30824.0), _Twoterm(-5163.0, -8379.0), _Twoterm(4987.0, -16675.0), _Twoterm(4036.0, -12831.0), _Twoterm(3994.0, -10445.0), _Twoterm(3861.0, -11650.0), _Twoterm(3665.0, 14403.0), _Twoterm(-2689.0, -7003.0), _Twoterm(-2602.0, 0.0), _Twoterm(2390.0, 10056.0), _Twoterm(-2348.0, 6322.0), _Twoterm(2236.0, -9884.0), _Twoterm(-2120.0, 5751.0), _Twoterm(-2069.0, 0.0), _Twoterm(2048.0, -4950.0), _Twoterm(-1773.0, 4130.0), _Twoterm(-1595.0, 0.0), _Twoterm(1215.0, -3958.0), _Twoterm(-1110.0, 0.0), _Twoterm(-892.0, 3258.0), _Twoterm(-810.0, 2616.0), _Twoterm(759.0, -1897.0), _Twoterm(-713.0, -2117.0), _Twoterm(-700.0, 2354.0), _Twoterm(691.0, 0.0), _Twoterm(596.0, 0.0), _Twoterm(549.0, -1423.0), _Twoterm(537.0, -1117.0), _Twoterm(520.0, -1571.0), _Twoterm(-487.0, -1739.0), _Twoterm(-399.0, 0.0), _Twoterm(-381.0, -4421.0), _Twoterm(351.0, 0.0), _Twoterm(-340.0, 0.0), _Twoterm(330.0, 0.0), _Twoterm(327.0, 0.0), _Twoterm(-323.0, 1165.0), _Twoterm(299.0, 0.0), _Twoterm(294.0, 0.0), _Twoterm(0.0, 8752.0))
"Argument multipliers of the latitude terms of the Moon."
const AstroMoon_coeff3 = (_Moonterm(0, 0, 0, 1), _Moonterm(0, 0, 1, 1), _Moonterm(0, 0, 1, -1), _Moonterm(2, 0, 0, -1), _Moonterm(2, 0, -1, 1), _Moonterm(2, 0, -1, -1), _Moonterm(2, 0, 0, 1), _Moonterm(0, 0, 2, 1), _Moonterm(2, 0, 1, -1), _Moonterm(0, 0, 2, -1), _Moonterm(2, -1, 0, -1), _Moonterm(2, 0, -2, -1), _Moonterm(2, 0, 1, 1), _Moonterm(2, 1, 0, -1), _Moonterm(2, -1, -1, 1), _Moonterm(2, -1, 0, 1), _Moonterm(2, -1, -1, -1), _Moonterm(0, 1, -1, -1), _Moonterm(4, 0, -1, -1), _Moonterm(0, 1, 0, 1), _Moonterm(0, 0, 0, 3), _Moonterm(0, 1, -1, 1), _Moonterm(1, 0, 0, 1), _Moonterm(0, 1, 1, 1), _Moonterm(0, 1, 1, -1), _Moonterm(0, 1, 0, -1), _Moonterm(1, 0, 0, -1), _Moonterm(0, 0, 3, 1), _Moonterm(4, 0, 0, -1), _Moonterm(4, 0, -1, 1), _Moonterm(0, 0, 1, -3), _Moonterm(4, 0, -2, 1), _Moonterm(2, 0, 0, -3), _Moonterm(2, 0, 2, -1), _Moonterm(2, -1, 1, -1), _Moonterm(2, 0, -2, 1), _Moonterm(0, 0, 3, -1), _Moonterm(2, 0, 2, 1), _Moonterm(2, 0, -3, -1), _Moonterm(2, 1, -1, 1), _Moonterm(2, 1, 0, 1), _Moonterm(4, 0, 0, 1), _Moonterm(2, -1, 1, 1), _Moonterm(2, -2, 0, -1), _Moonterm(0, 0, 1, 3), _Moonterm(2, 1, 1, -1), _Moonterm(1, 1, 0, -1), _Moonterm(1, 1, 0, 1), _Moonterm(0, 1, -2, -1), _Moonterm(2, 1, -1, -1), _Moonterm(1, 0, 1, 1), _Moonterm(2, -1, -2, -1), _Moonterm(0, 1, 2, 1), _Moonterm(4, 0, -2, -1), _Moonterm(4, -1, -1, -1), _Moonterm(1, 0, 1, -1), _Moonterm(4, 0, 1, -1), _Moonterm(1, 0, -1, -1), _Moonterm(4, -1, 0, -1), _Moonterm(2, -2, 0, 1))
"Latitude coefficients of the terms in `AstroMoon_coeff3`."
const AstroMoon_coeff4 = (5128122, 280602, 277693, 173237, 55413, 46271, 32573, 17198, 9266, 8822, 8216, 4324, 4200, -3359, 2463, 2211, 2065, -1870, 1828, -1794, -1749, -1565, -1491, -1475, -1410, -1344, -1335, 1107, 1021, 833, 777, 671, 607, 596, 491, -451, 439, 422, 421, -366, -351, 331, 315, 302, -283, -229, 223, 223, -220, -220, -185, 181, -177, 176, 166, -164, 132, -119, 115, 107)

# =============================================================================
# PLANET SERIES REGISTRY AND EVALUATION
# =============================================================================

"VSOP87 series of every planet by identifier."
const _PLANET_SERIES = (
    AstroEarth = _PlanetSeries(
        (AstroEarth_L0, AstroEarth_L1, AstroEarth_L2, AstroEarth_L3, AstroEarth_L4, _EMPTY_TERM),
        (AstroEarth_B0, AstroEarth_B1, AstroEarth_B2, AstroEarth_B3, AstroEarth_B4, _EMPTY_TERM),
        (AstroEarth_R0, AstroEarth_R1, AstroEarth_R2, AstroEarth_R3, AstroEarth_R4, _EMPTY_TERM),
    ),
    AstroMercury = _PlanetSeries(
        (AstroMercury_L0, AstroMercury_L1, AstroMercury_L2, AstroMercury_L3, AstroMercury_L4, AstroMercury_L5),
        (AstroMercury_B0, AstroMercury_B1, AstroMercury_B2, AstroMercury_B3, AstroMercury_B4, _EMPTY_TERM),
        (AstroMercury_R0, AstroMercury_R1, AstroMercury_R2, AstroMercury_R3, _EMPTY_TERM, _EMPTY_TERM),
    ),
    AstroVenus = _PlanetSeries(
        (AstroVenus_L0, AstroVenus_L1, AstroVenus_L2, AstroVenus_L3, AstroVenus_L4, AstroVenus_L5),
        (AstroVenus_B0, AstroVenus_B1, AstroVenus_B2, AstroVenus_B3, AstroVenus_B4, _EMPTY_TERM),
        (AstroVenus_R0, AstroVenus_R1, AstroVenus_R2, AstroVenus_R3, _EMPTY_TERM, _EMPTY_TERM),
    ),
    AstroMars = _PlanetSeries(
        (AstroMars_L0, AstroMars_L1, AstroMars_L2, AstroMars_L3, AstroMars_L4, AstroMars_L5),
        (AstroMars_B0, AstroMars_B1, AstroMars_B2, AstroMars_B3, AstroMars_B4, _EMPTY_TERM),
        (AstroMars_R0, AstroMars_R1, AstroMars_R2, AstroMars_R3, AstroMars_R4, _EMPTY_TERM),
    ),
    AstroJupiter = _PlanetSeries(
        (AstroJupiter_L0, AstroJupiter_L1, AstroJupiter_L2, AstroJupiter_L3, AstroJupiter_L4, AstroJupiter_L5),
        (AstroJupiter_B0, AstroJupiter_B1, AstroJupiter_B2, AstroJupiter_B3, AstroJupiter_B4, AstroJupiter_B5),
        (AstroJupiter_R0, AstroJupiter_R1, AstroJupiter_R2, AstroJupiter_R3, AstroJupiter_R4, AstroJupiter_R5),
    ),
    AstroSaturn = _PlanetSeries(
        (AstroSaturn_L0, AstroSaturn_L1, AstroSaturn_L2, AstroSaturn_L3, AstroSaturn_L4, AstroSaturn_L5),
        (AstroSaturn_B0, AstroSaturn_B1, AstroSaturn_B2, AstroSaturn_B3, AstroSaturn_B4, AstroSaturn_B5),
        (AstroSaturn_R0, AstroSaturn_R1, AstroSaturn_R2, AstroSaturn_R3, AstroSaturn_R4, AstroSaturn_R5),
    ),
    AstroUranus = _PlanetSeries(
        (AstroUranus_L0, AstroUranus_L1, AstroUranus_L2, AstroUranus_L3, AstroUranus_L4, _EMPTY_TERM),
        (AstroUranus_B0, AstroUranus_B1, AstroUranus_B2, AstroUranus_B3, AstroUranus_B4, _EMPTY_TERM),
        (AstroUranus_R0, AstroUranus_R1, AstroUranus_R2, AstroUranus_R3, AstroUranus_R4, _EMPTY_TERM),
    ),
    AstroNeptunus = _PlanetSeries(
        (AstroNeptunus_L0, AstroNeptunus_L1, AstroNeptunus_L2, AstroNeptunus_L3, AstroNeptunus_L4, _EMPTY_TERM),
        (AstroNeptunus_B0, AstroNeptunus_B1, AstroNeptunus_B2, AstroNeptunus_B3, AstroNeptunus_B4, _EMPTY_TERM),
        (AstroNeptunus_R0, AstroNeptunus_R1, AstroNeptunus_R2, AstroNeptunus_R3, _EMPTY_TERM, _EMPTY_TERM),
    ),
)

@inline function _planet_series(planet::Symbol)
    if planet === AstroEarth
        return _PLANET_SERIES.AstroEarth
    elseif planet === AstroMercury
        return _PLANET_SERIES.AstroMercury
    elseif planet === AstroVenus
        return _PLANET_SERIES.AstroVenus
    elseif planet === AstroMars
        return _PLANET_SERIES.AstroMars
    elseif planet === AstroJupiter
        return _PLANET_SERIES.AstroJupiter
    elseif planet === AstroSaturn
        return _PLANET_SERIES.AstroSaturn
    elseif planet === AstroUranus
        return _PLANET_SERIES.AstroUranus
    elseif planet === AstroNeptunus
        return _PLANET_SERIES.AstroNeptunus
    else
        throw(KeyError(planet))
    end
end

@inline function _series_value(series::_PlanetSeries, component::Symbol, max_order::Int, t::AstroTime)
    tables = component === :L ? series.longitude : component === :B ? series.latitude : series.radius
    total = 0.0
    for order in 0:max_order
        rho_power = order == 0 ? 1.0 : (order == 1 ? t.rho : (order == 2 ? t.rho_2 : (order == 3 ? t.rho_3 : (order == 4 ? t.rho_4 : t.rho_5))))
        total += sum((c.A * cos(c.B + c.C * t.rho) for c in tables[order + 1]); init=0.0) * rho_power
    end
    return total / 100000000.0
end

# -----------------------------------------------------------------------------
# COORDINATE TRANSFORMATIONS
# -----------------------------------------------------------------------------
"""Convert heliocentric ecliptic coordinates to geocentric rectangular coordinates."""
function heliocentric_ecliptic_to_rectangular(planet_data::AbstractDict, earth_data::AbstractDict)
    B=planet_data[:latitude]; L=planet_data[:longitude]; B0=earth_data[:latitude]; L0=earth_data[:longitude]
    return (x=planet_data[:radiusvector]*cos(B)*cos(L)-earth_data[:radiusvector]*cos(B0)*cos(L0), y=planet_data[:radiusvector]*cos(B)*sin(L)-earth_data[:radiusvector]*cos(B0)*sin(L0), z=planet_data[:radiusvector]*sin(B)-earth_data[:radiusvector]*sin(B0))
end

"""Convert ecliptic latitude and longitude in radians to equatorial coordinates."""
function ecliptic_to_equatorial(ecliptic_lat::Float64, ecliptic_lon::Float64)
    declination=asin(sin(ecliptic_lat)*cos(_EARTH_OBLIQUITY)+cos(ecliptic_lat)*sin(_EARTH_OBLIQUITY)*sin(ecliptic_lon))
    rightascension=atan(sin(ecliptic_lon)*cos(_EARTH_OBLIQUITY)-tan(ecliptic_lat)*sin(_EARTH_OBLIQUITY), cos(ecliptic_lon))
    return (declination=declination, rightascension=rightascension)
end

"""Convert equatorial coordinates to local altitude and azimuth in radians."""
function equatorial_to_local(observer::AstroObserver,time::AstroTime,declination::Float64,rightascension::Float64)
    phi=observer.latitude; H=_sidereal_time(time,observer.longitude)-rightascension; altitude=asin(sin(phi)*sin(declination)+cos(phi)*cos(declination)*cos(H)); azimuth=atan(sin(H),cos(H)*sin(phi)-tan(declination)*cos(phi))+_PI; return (altitude=altitude, azimuth=azimuth)
end

"""Convert ecliptic coordinates to local altitude and azimuth in radians."""
function ecliptic_to_local(observer::AstroObserver, time::AstroTime, ecliptic_latitude::Float64, ecliptic_longitude::Float64)
    equatorial = ecliptic_to_equatorial(ecliptic_latitude, ecliptic_longitude)
    return equatorial_to_local(observer, time, equatorial.declination, equatorial.rightascension)
end

# -----------------------------------------------------------------------------
# PLANET AND PLUTO CALCULATIONS
# -----------------------------------------------------------------------------
"""Return a planet's ecliptic latitude in radians."""
function ecliptic_latitude(planet::Symbol, t::AstroTime)
    planet === AstroPluto && return _pluto_ecliptic_latitude(t)
    return _series_value(_planet_series(planet), :B, 4, t)
end

"""Return a planet's normalized ecliptic longitude in radians."""
function ecliptic_longitude(planet::Symbol, t::AstroTime)
    planet === AstroPluto && return _pluto_ecliptic_longitude(t)
    return mod(_series_value(_planet_series(planet), :L, 5, t), _TWOPI)
end

"""Return a planet's radius vector in astronomical units."""
function radius_vector(planet::Symbol, t::AstroTime)
    planet === AstroPluto && return _pluto_radius_vector(t)
    return _series_value(_planet_series(planet), :R, 5, t)
end

"Ecliptic latitude of Pluto in radians."
function _pluto_ecliptic_latitude(time::AstroTime)
    J = 0.599521 + 52.96909695 * time.T
    S = 0.874061 + 21.32990964 * time.T
    P = 4.170639 + 2.53002928 * time.T
    B = 0.0
    for (i, arg) in enumerate(AstroPluto_ARG)
        alpha = arg.J * J + arg.S * S + arg.P * P
        B += AstroPluto_LAT[i].A * sin(alpha) + AstroPluto_LAT[i].B * cos(alpha)
    end
    return deg2rad(B / 1000000.0 - 3.908239)
end

"Ecliptic longitude of Pluto in radians."
function _pluto_ecliptic_longitude(time::AstroTime)
    J = 0.599521 + 52.96909695 * time.T
    S = 0.874061 + 21.32990964 * time.T
    P = 4.170639 + 2.53002928 * time.T
    L = 0.0
    for (i, arg) in enumerate(AstroPluto_ARG)
        alpha = arg.J * J + arg.S * S + arg.P * P
        L += AstroPluto_LON[i].A * sin(alpha) + AstroPluto_LON[i].B * cos(alpha)
    end
    return mod(deg2rad(L / 1000000.0 + (238.958116 + 144.96 * time.T)), _TWOPI)
end

"Radius vector of Pluto in astronomical units."
function _pluto_radius_vector(time::AstroTime)
    J = 34.35 + 3034.9057 * time.T
    S = 50.08 + 1222.1138 * time.T
    P = 238.96 + 144.9600 * time.T
    R = 0.0
    for (i, arg) in enumerate(AstroPluto_ARG)
        alpha = deg2rad(arg.J * J + arg.S * S + arg.P * P)
        R += AstroPluto_RAD[i].A * sin(alpha) + AstroPluto_RAD[i].B * cos(alpha)
    end
    return R / 10000000.0 + 40.7241346
end

"""Return a planet's ecliptic latitude and longitude in radians."""
ecliptic_coords(planet, t::AstroTime) = (latitude=ecliptic_latitude(planet, t), longitude=ecliptic_longitude(planet, t))

"""Return a planet's ecliptic coordinates and radius vector."""
celestial_data(planet, t::AstroTime) = (latitude=ecliptic_latitude(planet, t), longitude=ecliptic_longitude(planet, t), radiusvector=radius_vector(planet, t))

"""Calculate geocentric, equatorial, and local data for a planet.

Input coordinates are radians and input radius vectors are astronomical units.
The returned `distance` is in astronomical units and angular fields are radians.
"""
function calc_planet_all(observer::AstroObserver, time::AstroTime, planet_data::Dict, earth_data::Dict)
    helio = heliocentric_ecliptic_to_rectangular(planet_data, earth_data)
    ecliptic_longitude_geo = atan(helio.y, helio.x)
    ecliptic_latitude_geo = atan(helio.z, hypot(helio.x, helio.y))
    distance = sqrt(helio.x^2 + helio.y^2 + helio.z^2)
    eq = ecliptic_to_equatorial(ecliptic_latitude_geo, ecliptic_longitude_geo)
    loc = equatorial_to_local(observer, time, eq.declination, eq.rightascension)
    return (
        distance=distance,
        ecliptic=(latitude=ecliptic_latitude_geo, longitude=ecliptic_longitude_geo),
        equatorial=eq,
        horizontal=loc,
    )
end

# -----------------------------------------------------------------------------
# SUN CALCULATIONS
# -----------------------------------------------------------------------------
"Mean anomaly of the Sun in radians."
function _sun_mean_anomaly(t::AstroTime)
    return mod(6.2401 + 628.30196 * t.T - 0.00000268 * t.T_2 + t.T_3 / 427431.13, _TWOPI)
end

"Eccentricity of the orbit of the Earth."
function _earth_eccentricity(t::AstroTime)
    return 0.016708634 - t.T * (0.000042037 + 0.0000001267 * t.T)
end

"Correction factor for the eccentricity of the Earth in the lunar series."
function _earth_eccentricity_factor(t::AstroTime)
    return 1.0 - 0.002516 * t.T - 0.0000074 * t.T_2
end

"""Return the Sun's ecliptic coordinates derived from Earth data."""
function sun_ecliptic_coords(earth_data)
    return (
        longitude=mod(earth_data[:longitude] + _PI, _TWOPI),
        latitude=-earth_data[:latitude],
    )
end

"""Return the Sun's ecliptic coordinates and radius vector."""
function sun_celestial_data(earth_data)
    c = sun_ecliptic_coords(earth_data)
    return (longitude=c[:longitude], latitude=c[:latitude], radiusvector=earth_data[:radiusvector])
end

"""Calculate the Sun's rectangular, ecliptic, equatorial, and local data.

The degree-based compatibility fields are named `heliocentric_ecliptic`,
`ecliptic`, `equatorial_degrees`, and `local`; `equatorial` and `horizontal`
retain radians. Distances are in astronomical units.
"""
function calc_sun_all(observer::AstroObserver, time::AstroTime, sun_data, earth_data)
    B = sun_data[:latitude]
    L = sun_data[:longitude]
    B0 = earth_data[:latitude]
    L0 = earth_data[:longitude]
    x = sun_data[:radiusvector] * cos(B) * cos(L) - earth_data[:radiusvector] * cos(B0) * cos(L0)
    y = sun_data[:radiusvector] * cos(B) * sin(L) - earth_data[:radiusvector] * cos(B0) * sin(L0)
    z = sun_data[:radiusvector] * sin(B) - earth_data[:radiusvector] * sin(B0)
    latitude = atan(z, hypot(x, y))
    longitude = atan(y, x)
    eq = ecliptic_to_equatorial(latitude, longitude)
    loc = equatorial_to_local(observer, time, eq.declination, eq.rightascension)
    return (
        rect=(x=x, y=y, z=z),
        heliocentric_ecliptic=(latitude=rad2deg(B), longitude=rad2deg(L)),
        ecliptic=(latitude=rad2deg(latitude), longitude=rad2deg(longitude)),
        equatorial=eq,
        equatorial_degrees=(declination=rad2deg(eq.declination), rightascension=rad2deg(eq.rightascension)),
        var"local"=(altitude=rad2deg(loc.altitude), azimuth=rad2deg(loc.azimuth)),
        earth_dist=sun_data[:radiusvector],
        horizontal=loc,
        radiusvector=sun_data[:radiusvector],
    )
end

"Apparent ecliptic longitude of the Sun in radians for a Julian century."
function _sun_apparent_longitude(juliancentury)
    omega = deg2rad(125.04 - 1934.136 * juliancentury)
    L0 = deg2rad(280.46646 + juliancentury * (36000.76983 + juliancentury * 0.0003032))
    return L0 - deg2rad(0.00569) - deg2rad(0.00478) * sin(omega)
end

"""Return the Sun's apparent declination in radians."""
function sun_declination(time::AstroTime)
    lambda = _sun_apparent_longitude(time.T)
    return asin(sin(_EARTH_OBLIQUITY) * sin(lambda))
end

"""Return the Sun's apparent right ascension in radians."""
function sun_right_ascension(time::AstroTime)
    lambda = _sun_apparent_longitude(time.T)
    return atan(cos(_EARTH_OBLIQUITY) * sin(lambda), cos(lambda))
end

"""Return the equation of time in minutes."""
function sun_equation_of_time(time::AstroTime)
    L0 = deg2rad(mod(280.46646 + time.T * (36000.76983 + time.T * 0.0003032), 360.0))
    e = _earth_eccentricity(time)
    m = _sun_mean_anomaly(time)
    y = tan(_EARTH_OBLIQUITY / 2)^2
    eq = y * sin(2 * L0) - 2e * sin(m) + 4e * y * sin(m) * cos(2 * L0) - 0.5 * y^2 * sin(4 * L0) - 1.25 * e^2 * sin(2 * m)
    return 4.0 * rad2deg(eq)
end

# -----------------------------------------------------------------------------
# MOON CALCULATIONS
# -----------------------------------------------------------------------------
"""Return the Moon's ecliptic latitude and longitude in radians."""
function moon_ecliptic_coords(time::AstroTime)
    return (latitude=moon_ecliptic_latitude(time), longitude=moon_ecliptic_longitude(time))
end

"""Return the Moon's ecliptic coordinates and geocentric distance in kilometers."""
function moon_celestial_data(time::AstroTime)
    return (latitude=moon_ecliptic_latitude(time), longitude=moon_ecliptic_longitude(time), radiusvector=moon_radius_vector(time))
end

"""Return the Moon's ecliptic latitude in radians."""
function moon_ecliptic_latitude(time::AstroTime)
    Ldash = moon_mean_longitude(time)
    D = moon_mean_elongation(time)
    M = _sun_mean_anomaly(time)
    Mdash = moon_mean_anomaly(time)
    F = moon_argument_of_latitude(time)
    E = _earth_eccentricity_factor(time)
    A1 = mod(119.75 + 131.849 * time.T, _TWOPI)
    A3 = mod(313.45 + 481266.484 * time.T, _TWOPI)
    SigmaB = 0.0
    for i in eachindex(AstroMoon_coeff3)
        thisSigma = AstroMoon_coeff4[i] * sin(AstroMoon_coeff3[i].D * D + AstroMoon_coeff3[i].M * M + AstroMoon_coeff3[i].Mdash * Mdash + AstroMoon_coeff3[i].F * F)
        AstroMoon_coeff3[i].M != 0 && (thisSigma *= E)
        SigmaB += thisSigma
    end
    SigmaB = deg2rad(SigmaB) - 39.008109 * sin(Ldash) + 6.667158 * sin(A3) + 3.054326 * sin(A1 - F) + 3.054326 * sin(A1 + F) + 2.216568 * sin(Ldash - Mdash) - 2.007129 * sin(Ldash + Mdash)
    return SigmaB / 1000000
end

"""Return the Moon's normalized ecliptic longitude in radians."""
function moon_ecliptic_longitude(time::AstroTime)
    Ldash = moon_mean_longitude(time)
    D = moon_mean_elongation(time)
    M = _sun_mean_anomaly(time)
    Mdash = moon_mean_anomaly(time)
    F = moon_argument_of_latitude(time)
    E = _earth_eccentricity_factor(time)
    Esqr = E * E
    A1 = mod(2.090032 + 2.301199 * time.T, _TWOPI)
    A2 = mod(0.926595 + 8364.739848 * time.T, _TWOPI)
    SigmaL = 0.0
    for i in eachindex(AstroMoon_coeff1)
        thisSigma = AstroMoon_coeff2[i].A * sin(AstroMoon_coeff1[i].D * D + AstroMoon_coeff1[i].M * M + AstroMoon_coeff1[i].Mdash * Mdash + AstroMoon_coeff1[i].F * F)
        if AstroMoon_coeff1[i].M == 1 || AstroMoon_coeff1[i].M == -1
            thisSigma *= E
        elseif AstroMoon_coeff1[i].M == 2 || AstroMoon_coeff1[i].M == -2
            thisSigma *= Esqr
        end
        SigmaL += thisSigma
    end
    SigmaL = deg2rad(SigmaL) + 69.080132 * sin(A1) + 34.243360 * sin(Ldash - F) + 5.550147 * sin(A2)
    return mod(Ldash + SigmaL / 1000000, _TWOPI)
end

"""Return the Moon's geocentric radius vector in kilometers."""
function moon_radius_vector(time::AstroTime)
    D = moon_mean_elongation(time)
    M = _sun_mean_anomaly(time)
    Mdash = moon_mean_anomaly(time)
    F = moon_argument_of_latitude(time)
    E = _earth_eccentricity_factor(time)
    SigmaR = 0.0
    for i in eachindex(AstroMoon_coeff1)
        thisSigma = AstroMoon_coeff2[i].B * cos(AstroMoon_coeff1[i].D * D + AstroMoon_coeff1[i].M * M + AstroMoon_coeff1[i].Mdash * Mdash + AstroMoon_coeff1[i].F * F)
        AstroMoon_coeff1[i].M != 0 && (thisSigma *= E)
        SigmaR += thisSigma
    end
    return 385000.56 + SigmaR / 1000
end

"""Return the Moon's mean longitude in radians."""
function moon_mean_longitude(time::AstroTime)
    return mod(3.810340 + 8399.709112 * time.T - 0.0000275518 * time.T_2 + time.T_3 / 9404.5 - time.T_3 / 1137849.9, _TWOPI)
end

"""Return the Moon's mean elongation from the Sun in radians."""
function moon_mean_elongation(time::AstroTime)
    return mod(5.198467 + 7771.377145 * time.T - 0.0000328454 * time.T_2 + time.T_3 / 9527.2 - time.T_4 / 1973356.5, _TWOPI)
end

"""Return the Moon's mean anomaly in radians."""
function moon_mean_anomaly(time::AstroTime)
    return mod(2.355556 + 8328.691425 * time.T + 0.0001525662 * time.T_2 + time.T_3 / 1216.5 - time.T_4 / 256772.8, _TWOPI)
end

"""Return the Moon's argument of latitude in radians."""
function moon_argument_of_latitude(time::AstroTime)
    return mod(1.627905 + 8433.466158 * time.T - 0.0000637726 * time.T_2 - time.T_3 / 61540.3 + time.T_4 / 15067602.0, _TWOPI)
end

"""Convert lunar radius vector in kilometers to horizontal parallax in radians."""
moon_radius_vector_to_horizontal_parallax(radiusvector::Float64) = asin(6378.14 / radiusvector)

"""Convert lunar horizontal parallax in radians to radius vector in kilometers."""
moon_horizontal_parallax_to_radius_vector(parallax::Float64) = 6378.14 / sin(parallax)

"""Return the Moon's mean longitude of the ascending node in radians."""
function moon_mean_longitude_ascending_node(time::AstroTime)
    return mod(2.182439 - 33.757046 * time.T + 0.0000362226 * time.T_2 + time.T_3 / 8158.4 - time.T_4 / 1057948.8, _TWOPI)
end

"""Return the Moon's mean longitude of perigee in radians."""
function moon_mean_longitude_perigee(time::AstroTime)
    return mod(1.454789 + 71.017687 * time.T - 0.0001801180 * time.T_2 - time.T_3 / 1397.2 + time.T_4 / 331595.1, _TWOPI)
end

"""Return the Moon's true longitude of the ascending node in radians."""
function moon_true_longitude_ascending_node(time::AstroTime)
    D = moon_mean_elongation(time)
    M = _sun_mean_anomaly(time)
    Mdash = moon_mean_anomaly(time)
    F = moon_argument_of_latitude(time)
    true_ascending_node = moon_mean_longitude_ascending_node(time) - 0.026143 * sin(2 * (D - F)) - 0.002618 * sin(M) - 0.002140 * sin(2 * D) + 0.002053 * sin(2 * F) - 0.001398 * sin(2 * (Mdash - F))
    return mod(true_ascending_node, _TWOPI)
end

"""Calculate the Moon's ecliptic, equatorial, and local data."""
function calc_moon_all(observer::AstroObserver, time::AstroTime)
    md = moon_celestial_data(time)
    eq = ecliptic_to_equatorial(md.latitude, md.longitude)
    loc = equatorial_to_local(observer, time, eq.declination, eq.rightascension)
    return (ecliptic=md, equatorial=eq, horizontal=loc)
end

# -----------------------------------------------------------------------------
# RISE, SET, TRANSIT AND CULMINATION
# -----------------------------------------------------------------------------

"Atmospheric refraction in radians at a zenith angle; 0 for a body high in the sky."
function _refraction_at_zenith(zenith)
    elevation = _HALFPI - zenith
    elevation >= 1.48 && return 0.0
    te = tan(elevation)
    correction = if elevation > 0.087
        58.1 / te - 0.07 / (te^3) + 0.000086 / (te^5)
    elseif elevation > -0.01003564
        elevation_deg = rad2deg(elevation)
        step1 = -12.79 + elevation_deg * 0.711
        step2 = 103.4 + elevation_deg * step1
        step3 = -518.2 + elevation_deg * step2
        1735.0 + elevation_deg * step3
    else
        -20.774 / te
    end
    return correction * _TWOPI / 1296000.0
end

"Time of an event as a fraction of the day after `midnight`."
function _event_time(time::AstroTime, midnight::AstroTime, fraction)
    utc_instant = midnight.d + Millisecond(round(Int, fraction * _SECS_IN_DAY * 1000))
    return AstroTime(utc_instant, time.d.timezone)
end

"Interpolate an angle at fraction `n` between three daily values, taking the shortest way round."
function _interpolate_angle(n, previous, current, next)
    first_step = mod(current - previous + _PI, _TWOPI) - _PI
    second_step = mod(next - current + _PI, _TWOPI) - _PI
    return current + n * (first_step + second_step + n * (second_step - first_step)) / 2
end

"Geocentric `sinphi` and `cosphi` of the observer, from latitude and elevation."
function _observer_rho(observer::AstroObserver)
    flattening_ratio = 0.99664719
    u = atan(flattening_ratio * tan(observer.latitude))
    return (
        sinphi=flattening_ratio * sin(u) + observer.elevation / 6356900.0 * sin(observer.latitude),
        cosphi=cos(u) + observer.elevation / 6356900.0 * cos(observer.latitude),
    )
end

"Right ascension and declination of the Moon as seen from the observer, corrected for parallax."
function _moon_topocentric(observer::AstroObserver, time::AstroTime)
    md = moon_celestial_data(time)
    eq = ecliptic_to_equatorial(md.latitude, md.longitude)
    parallax = moon_radius_vector_to_horizontal_parallax(md.radiusvector)
    rho = _observer_rho(observer)
    hour_angle = mod(_sidereal_time(time, observer.longitude) - eq.rightascension + _PI, _TWOPI) - _PI
    sin_pi = sin(parallax)
    denominator = cos(eq.declination) - rho.cosphi * sin_pi * cos(hour_angle)
    delta_ra = atan(-rho.cosphi * sin_pi * sin(hour_angle), denominator)
    declination = atan(
        (sin(eq.declination) - rho.sinphi * sin_pi) * cos(delta_ra),
        denominator,
    )
    return (rightascension=mod(eq.rightascension + delta_ra, _TWOPI), declination=declination)
end

"Positions of the Sun or the Moon at the day before, at and after `midnight`."
function _event_samples(observer::AstroObserver, midnight::AstroTime, moon::Bool)
    samples = ntuple(3) do index
        sample_time = _add_seconds(midnight, (index - 2) * _SECS_IN_DAY)
        moon ? _moon_topocentric(observer, sample_time) :
               (rightascension=sun_right_ascension(sample_time), declination=sun_declination(sample_time))
    end
    return samples
end

"""
Find the time of a rise, set or transit of the Sun or the Moon on the day of `time`, or `nothing` when it does not happen.

# Arguments
- `observer`: observer.
- `time`: a time on the day.
- `altitude`: altitude of the event in radians, or `nothing` for the transit.
- `direction`: `true` for a rise, `false` for a set.
- `moon`: `true` for the Moon, `false` for the Sun.
"""
function _event_solver(observer::AstroObserver, time::AstroTime, altitude, direction, moon::Bool)
    midnight = trunc_to_day(time)
    samples = _event_samples(observer, midnight, moon)
    sidereal_midnight = _sidereal_time(midnight, observer.longitude)
    middle = samples[2]
    if altitude !== nothing
        horizon_zenith = _HALFPI - altitude + observer.observeradjustment
        refraction = _refraction_at_zenith(horizon_zenith)
        effective_altitude = altitude - observer.observeradjustment - refraction
        ratio = (sin(effective_altitude) - sin(observer.latitude) * sin(middle.declination)) /
                (cos(observer.latitude) * cos(middle.declination))
        abs(ratio) > 1.0 && return nothing
        hour_angle = acos(max(-1.0, min(1.0, ratio)))
        target_hour_angle = direction ? hour_angle : -hour_angle
    else
        target_hour_angle = 0.0
    end
    fraction = mod(middle.rightascension + target_hour_angle - sidereal_midnight, _TWOPI) / _TWOPI
    for _ in 1:2
        coordinates = (
            rightascension=_interpolate_angle(fraction, samples[1].rightascension, samples[2].rightascension, samples[3].rightascension),
            declination=samples[2].declination + fraction * (samples[3].declination - samples[1].declination) / 2,
        )
        sidereal = sidereal_midnight + _TWOPI * 1.00273790935 * fraction
        hour_angle_now = mod(sidereal - coordinates.rightascension + _PI, _TWOPI) - _PI
        correction = altitude === nothing ? -hour_angle_now / _TWOPI :
                    (target_hour_angle - hour_angle_now) / _TWOPI
        fraction += correction
    end
    return _event_time(time, midnight, fraction)
end

# -----------------------------------------------------------------------------
# SUN AND MOON TRANSIT TIMES
# -----------------------------------------------------------------------------

"""Calculate a Sun rise, set, or transit time for an observer.

`zenith` is the event zenith angle in radians. A zero zenith requests
culmination; otherwise `direction=false` requests rising and `direction=true`
requests setting. Circumpolar events return `nothing`.
"""
function sun_transit_time(observer::AstroObserver, time::AstroTime, zenith, direction::Bool)
    altitude = zenith == 0.0 ? nothing : _HALFPI - zenith
    return _event_solver(observer, time, altitude, direction, false)
end

"""Calculate a Moon rise, set, or transit time for an observer.

`zenith` is the event zenith angle in radians. A zero zenith requests
culmination; otherwise `direction=false` requests rising and `direction=true`
requests setting. Circumpolar events return `nothing`.
"""
function moon_transit_time(observer::AstroObserver, time::AstroTime, zenith, direction::Bool)
    altitude = zenith == 0.0 ? nothing : _HALFPI - zenith
    return _event_solver(observer, time, altitude, direction, true)
end

"""Calculate named Sun transit events from a table of zenith definitions."""
function sun_transit_times(observer::AstroObserver, time::AstroTime, timedefs::Dict)
    out = Dict{Symbol, Union{AstroTime, Nothing}}()
    for (name, td) in timedefs
        out[name] = sun_transit_time(observer, time, td[:zenith], td[:rising])
    end
    return out
end

"""Calculate Moon rise, set, and culmination times."""
function moon_rise_set_culm(observer::AstroObserver, time::AstroTime, resolution::Int=600)
    check = trunc_to_day(time)
    rise = check
    sett = check
    culm = check
    max_altitude = -Inf
    previous_visible = false
    for _ in 1:ceil(Int, _SECS_IN_DAY / resolution)
        coords = moon_ecliptic_coords(check)
        horizon = ecliptic_to_local(observer, check, coords.latitude, coords.longitude)
        altitude = horizon.altitude - 0.002321 + observer.observeradjustment
        visible = altitude > 0
        if visible != previous_visible
            if visible
                rise = _add_seconds(check, -resolution / 2)
            else
                sett = _add_seconds(check, -resolution / 2)
            end
            previous_visible = visible
        end
        if altitude > max_altitude
            max_altitude = altitude
            culm = check
        end
        check = _add_seconds(check, resolution)
    end
    return (rise=rise, set=sett, culm=culm)
end

# -----------------------------------------------------------------------------
# MOON PHASES
# -----------------------------------------------------------------------------

"""Return lunar age in days using the same corrected elongation model as the legacy app."""
function moon_age(time::AstroTime)
    delta = (time.JD - 2382148)^2 / (41048480 * _SECS_IN_DAY)
    T = jd_to_jc(time.JD + delta)
    D = mod(5.198463 + 7771.377147 * T - 0.0000284489 * T^2 + T^3 / 9527.19, _TWOPI)
    M = mod(6.240076 + 628.301955 * T, _TWOPI)
    M1 = mod(2.355496 + 8328.691426 * T + 0.0001570273 * T^2 + T^3 / 1216.48, _TWOPI)
    elong = D + 0.109764 * sin(M1) - 0.036765 * sin(M) + 0.022235 * sin(2D - M1) +
        0.011484 * sin(2D) + 0.003735 * sin(2M1) + 0.001920 * sin(D)
    age = (elong + 0.112225) / _TWOPI * 28
    return age >= 28 ? age - 28 : age
end

"""Map lunar age in days to the legacy app's eight phase index."""
function moon_age_to_phase(age::Float64)
    age < 1.84566 && return 0
    age < 5.53699 && return 1
    age < 9.22831 && return 2
    age < 12.91963 && return 3
    age < 16.61096 && return 4
    age < 20.30228 && return 5
    age < 23.99361 && return 6
    age < 27.68493 && return 7
    return 0
end

"""Return the current lunar age and phase index."""
function moon_phases(time::AstroTime)
    a = moon_age(time)
    return (age=a, phase=moon_age_to_phase(a))
end

"""Calculate corrected next new, quarter, full, or last-quarter moon time."""
function moon_one_phase(time::AstroTime, phase::Int)
    phase in (0, 2, 4, 6) || throw(ArgumentError("moon phase must be 0, 2, 4 or 6"))
    d = time.d
    k = floor(12.3685 * (year(d) - 2000 + month(d) / 12 + day(d) / 365.25)) + phase / 8
    T = k / 1236.85
    T2, T3, T4 = T^2, T^3, T^4
    jde = 2451550.09766 + 29.530588861k + 0.00015437T2 - 0.000000150T3 + 0.00000000073T4
    E = 1 - 0.002516T - 0.0000074T2
    E2 = E^2
    M = mod(0.044565 + 0.507984k - 0.0000000244T2 - 0.0000000019T3, _TWOPI)
    Mdash = mod(3.517961 + 6.733776k + 0.0001877660T2 + 0.0000002161T3 - 0.000000001012T4, _TWOPI)
    F = mod(2.804933 + 6.818487k - 0.0000281312T2 - 0.0000000396T3 + 0.000000000192T4, _TWOPI)
    omega = mod(2.177728 - 0.027293k + 0.0000360794T2 + 0.0000000375T3, _TWOPI)
    angles = (
        mod(5.231973 + 0.001875k - 0.0001600991T2, _TWOPI), mod(4.396135 + 0.000285k, _TWOPI),
        mod(4.395263 + 0.465163k, _TWOPI), mod(6.098529 + 0.635518k, _TWOPI),
        mod(1.477596 + 0.317759k, _TWOPI), mod(2.473830 + 0.930326k, _TWOPI),
        mod(3.615275 + 0.042826k, _TWOPI), mod(2.702468 + 0.127529k, _TWOPI),
        mod(0.602488 + 0.475798k, _TWOPI), mod(3.616148 + 0.002126k, _TWOPI),
        mod(5.084842 + 0.032190k, _TWOPI), mod(2.822546 + 0.422337k, _TWOPI),
        mod(4.181111 + 0.445288k, _TWOPI), mod(5.786639 + 0.062701k, _TWOPI),
    )
    kfrac = round(mod(k, 1); digits = 4)
    correction = if kfrac == 0
        -0.40720sin(Mdash) + 0.17241E*sin(M) + 0.01608sin(2Mdash) + 0.01039sin(2F) +
        0.00739E*sin(Mdash-M) - 0.00514E*sin(Mdash+M) + 0.00208 * E2 * sin(2M) -
        0.00111sin(Mdash-2F) - 0.00057sin(Mdash+2F) + 0.00056E*sin(2Mdash+M) -
        0.00042sin(3Mdash) + 0.00042E*sin(M+2F) + 0.00038E*sin(M-2F) -
        0.00024E*sin(2Mdash-M) - 0.00017sin(omega) - 0.00007sin(Mdash+2M) +
        0.00004sin(2Mdash-2F) + 0.00004sin(3M)
    elseif kfrac == 0.25 || kfrac == 0.75
        value = -0.62801sin(Mdash) + 0.17172E*sin(M) - 0.01183E*sin(Mdash+M) +
            0.00862sin(2Mdash) + 0.00804sin(2F) + 0.00454E*sin(Mdash-M) +
            0.00204 * E2 * sin(2M) - 0.00180sin(Mdash-2F) - 0.00070sin(Mdash+2F) -
            0.00040sin(3Mdash) - 0.00034E*sin(2Mdash-M) + 0.00032E*sin(M+2F) +
            0.00032E*sin(M-2F) - 0.00028 * E2 * sin(Mdash+2M) + 0.00027E*sin(2Mdash+M) -
            0.00017sin(omega) - 0.00005sin(Mdash-M-2F) + 0.00004sin(2Mdash+2F) -
            0.00004sin(Mdash+M+2F) + 0.00004sin(Mdash-2M) + 0.00003sin(Mdash+M-2F) +
            0.00003sin(3M) + 0.00002sin(2Mdash-2F) + 0.00002sin(Mdash-M+2F) - 0.00002sin(3Mdash+M)
        W = 0.00306 - 0.00038E*cos(M) + 0.00026cos(Mdash) - 0.00002cos(Mdash-M) + 0.00002cos(Mdash+M) + 0.00002cos(2F)
        value + (kfrac == 0.25 ? W : -W)
    else
        -0.40614sin(Mdash) + 0.17302E*sin(M) + 0.01614sin(2Mdash) + 0.01043sin(2F) +
        0.00734E*sin(Mdash-M) - 0.00514E*sin(Mdash+M) + 0.00209 * E2 * sin(2M) -
        0.00111sin(Mdash-2F) - 0.00057sin(Mdash+2F) + 0.00056E*sin(2Mdash+M) -
        0.00042sin(3Mdash) + 0.00042E*sin(M+2F) + 0.00038E*sin(M-2F) -
        0.00024E*sin(2Mdash-M) - 0.00017sin(omega) - 0.00007sin(Mdash+2M) +
        0.00004sin(2Mdash-2F) + 0.00004sin(3M)
    end
    correction += sum(pair -> pair[1] * sin(pair[2]),
        zip((0.000325, 0.000165, 0.000164, 0.000126, 0.000110, 0.000062, 0.000060, 0.000056, 0.000047, 0.000042, 0.000040, 0.000037, 0.000035, 0.000023), angles))
    return AstroTime((jde + correction - 2440587.5) * _SECS_IN_DAY, time.d.timezone)
end

end # module Almanak
