#include "ephemeris.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <initializer_list>
#include <limits>
#include <numbers>
#include <numeric>
#include <span>

#include "air.h"
#include "graphics/shading/primitives.h"

namespace graphics::effects {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Vector {
    double x;
    double y;
    double z;

    friend auto operator*(double scale, const Vector& given) -> Vector { return {.x = scale * given.x, .y = scale * given.y, .z = scale * given.z}; }

    friend auto operator-(const Vector& first, const Vector& second) -> Vector { return {.x = first.x - second.x, .y = first.y - second.y, .z = first.z - second.z}; }

    auto dot(const Vector& other) const -> double { return x * other.x + y * other.y + z * other.z; }

    auto length() const -> double { return std::hypot(x, y, z); }

    auto unit() const -> Vector { return (1.0 / length()) * *this; }

    auto packed() const -> packed_float3 { return {.x = static_cast<float>(x), .y = static_cast<float>(y), .z = static_cast<float>(z)}; }
};

struct Orbit {
    double longitude;
    double latitude;
    double distance;

    auto ecliptic() const -> Vector { return distance * Vector{.x = std::cos(latitude) * std::cos(longitude), .y = std::cos(latitude) * std::sin(longitude), .z = std::sin(latitude)}; }
};

struct Series {
    double sine;
    double cosine;
};

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto degree = std::numbers::pi / 180.0;
constexpr auto astronomical_unit = 149'597'870.7;
constexpr auto day = 86'400.0;
constexpr auto epoch = 946'728'000.0;
constexpr auto century = 36'525.0;

constexpr std::array<std::array<double, 6>, 34> lunar_longitude{
    {{0.0, 0.0, 1.0, 0.0, 6288774.0, -20905355.0},
        {2.0, 0.0, -1.0, 0.0, 1274027.0, -3699111.0},
        {2.0, 0.0, 0.0, 0.0, 658314.0, -2955968.0},
        {0.0, 0.0, 2.0, 0.0, 213618.0, -569925.0},
        {0.0, 1.0, 0.0, 0.0, -185116.0, 48888.0},
        {0.0, 0.0, 0.0, 2.0, -114332.0, -3149.0},
        {2.0, 0.0, -2.0, 0.0, 58793.0, 246158.0},
        {2.0, -1.0, -1.0, 0.0, 57066.0, -152138.0},
        {2.0, 0.0, 1.0, 0.0, 53322.0, -170733.0},
        {2.0, -1.0, 0.0, 0.0, 45758.0, -204586.0},
        {0.0, 1.0, -1.0, 0.0, -40923.0, -129620.0},
        {1.0, 0.0, 0.0, 0.0, -34720.0, 108743.0},
        {0.0, 1.0, 1.0, 0.0, -30383.0, 104755.0},
        {2.0, 0.0, 0.0, -2.0, 15327.0, 10321.0},
        {0.0, 0.0, 1.0, 2.0, -12528.0, 0.0},
        {0.0, 0.0, 1.0, -2.0, 10980.0, 79661.0},
        {4.0, 0.0, -1.0, 0.0, 10675.0, -34782.0},
        {0.0, 0.0, 3.0, 0.0, 10034.0, -23210.0},
        {4.0, 0.0, -2.0, 0.0, 8548.0, -21636.0},
        {2.0, 1.0, -1.0, 0.0, -7888.0, 24208.0},
        {2.0, 1.0, 0.0, 0.0, -6766.0, 30824.0},
        {1.0, 0.0, -1.0, 0.0, -5163.0, -8379.0},
        {1.0, 1.0, 0.0, 0.0, 4987.0, -16675.0},
        {2.0, -1.0, 1.0, 0.0, 4036.0, -12831.0},
        {2.0, 0.0, 2.0, 0.0, 3994.0, -10445.0},
        {4.0, 0.0, 0.0, 0.0, 3861.0, -11650.0},
        {2.0, 0.0, -3.0, 0.0, 3665.0, 14403.0},
        {0.0, 1.0, -2.0, 0.0, -2689.0, -7003.0},
        {2.0, 0.0, -1.0, 2.0, -2602.0, 0.0},
        {2.0, -1.0, -2.0, 0.0, 2390.0, 10056.0},
        {1.0, 0.0, 1.0, 0.0, -2348.0, 6322.0},
        {2.0, -2.0, 0.0, 0.0, 2236.0, -9884.0},
        {0.0, 1.0, 2.0, 0.0, -2120.0, 5751.0},
        {0.0, 2.0, 0.0, 0.0, -2069.0, 0.0}}
};

constexpr std::array<std::array<double, 6>, 20> lunar_latitude{
    {{0.0, 0.0, 0.0, 1.0, 5128122.0, 0.0},
        {0.0, 0.0, 1.0, 1.0, 280602.0, 0.0},
        {0.0, 0.0, 1.0, -1.0, 277693.0, 0.0},
        {2.0, 0.0, 0.0, -1.0, 173237.0, 0.0},
        {2.0, 0.0, -1.0, 1.0, 55413.0, 0.0},
        {2.0, 0.0, -1.0, -1.0, 46271.0, 0.0},
        {2.0, 0.0, 0.0, 1.0, 32573.0, 0.0},
        {0.0, 0.0, 2.0, 1.0, 17198.0, 0.0},
        {2.0, 0.0, 1.0, -1.0, 9266.0, 0.0},
        {0.0, 0.0, 2.0, -1.0, 8822.0, 0.0},
        {2.0, -1.0, 0.0, -1.0, 8216.0, 0.0},
        {2.0, 0.0, -2.0, -1.0, 4324.0, 0.0},
        {2.0, 0.0, 1.0, 1.0, 4200.0, 0.0},
        {2.0, 1.0, 0.0, -1.0, -3359.0, 0.0},
        {2.0, -1.0, -1.0, 1.0, 2463.0, 0.0},
        {2.0, -1.0, 0.0, 1.0, 2211.0, 0.0},
        {2.0, -1.0, -1.0, -1.0, 2065.0, 0.0},
        {0.0, 1.0, -1.0, -1.0, -1870.0, 0.0},
        {4.0, 0.0, -1.0, -1.0, 1828.0, 0.0},
        {0.0, 1.0, 0.0, 1.0, -1794.0, 0.0}}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ORBITS]

auto powers(double at, std::initializer_list<double> factors) -> double {
    return std::ranges::fold_right(factors, 0.0, [at](double next, double held) { return std::fma(held, at, next); });
}

auto solar_anomaly(double centuries) -> double { return degree * powers(centuries, {357.52911, 35999.05029, -0.0001537}); }

auto sun_of(double centuries) -> Orbit {
    constexpr auto aberration = 0.00569;
    const auto anomaly = solar_anomaly(centuries);
    const auto eccentricity = powers(centuries, {0.016708634, -0.000042037});
    const auto ahead = powers(centuries, {1.914602, -0.004817}) * std::sin(anomaly) + powers(centuries, {0.019993, -0.000101}) * std::sin(2.0 * anomaly) + 0.000289 * std::sin(3.0 * anomaly);
    return {
        .longitude = degree * (powers(centuries, {280.46646, 36000.76983, 0.0003032}) + ahead - aberration),
        .latitude = 0.0,
        .distance = astronomical_unit * (1.0 - eccentricity * eccentricity) / (1.0 + eccentricity * std::cos(anomaly + degree * ahead))
    };
}

auto moon_of(double centuries) -> Orbit {
    constexpr auto mean_distance = 385'000.56;
    const std::array turns{
        degree * powers(centuries, {297.8501921, 445267.1114034, -0.0018819}),
        solar_anomaly(centuries),
        degree * powers(centuries, {134.9633964, 477198.8675055, 0.0087414}),
        degree * powers(centuries, {93.2720950, 483202.0175233, -0.0036539})
    };
    const auto rounding = powers(centuries, {1.0, -0.002516});
    const auto summed = [&](std::span<const std::array<double, 6>> terms) {
        return std::ranges::fold_left(terms, Series{}, [&](const Series& held, const std::array<double, 6>& term) {
            const auto angle = std::inner_product(turns.begin(), turns.end(), term.begin(), 0.0);
            const auto weight = std::pow(rounding, std::abs(term[1]));
            return Series{.sine = held.sine + weight * term[4] * std::sin(angle), .cosine = held.cosine + weight * term[5] * std::cos(angle)};
        });
    };
    const auto along = summed(lunar_longitude);
    return {
        .longitude = degree * (powers(centuries, {218.3164477, 481267.88123421, -0.0015786}) + 1.0e-6 * along.sine),
        .latitude = degree * 1.0e-6 * summed(lunar_latitude).sine,
        .distance = mean_distance + 1.0e-3 * along.cosine
    };
}

// --- [TURNS]

auto precessed(const Vector& given, double centuries) -> Vector {
    constexpr auto arcsecond = degree / 3600.0;
    const auto turned = [](const Vector& held, double angle) static {
        return Vector{.x = std::cos(angle) * held.x - std::sin(angle) * held.y, .y = std::sin(angle) * held.x + std::cos(angle) * held.y, .z = held.z};
    };
    const auto first = turned(given, arcsecond * powers(centuries, {0.0, 2306.2181, 0.30188, 0.017998}));
    const auto tilt = arcsecond * powers(centuries, {0.0, 2004.3109, -0.42665, -0.041833});
    const Vector tilted{.x = std::cos(tilt) * first.x - std::sin(tilt) * first.z, .y = first.y, .z = std::sin(tilt) * first.x + std::cos(tilt) * first.z};
    return turned(tilted, arcsecond * powers(centuries, {0.0, 2306.2181, 1.09468, 0.018203}));
}

struct Site {
    effect_sky_place place;
    double centuries;
    double nutation;
    double obliquity;
    double sidereal;

    static auto of(const effect_sky_place& place) -> Site {
        const auto universal = (place.time - epoch) / day;
        const auto centuries = (universal + double{place.delay} / day) / century;
        const auto node = degree * powers(centuries, {125.04452, -1934.136261});
        const auto nutation = -0.004778 * degree * std::sin(node);
        const auto obliquity = degree * (powers(centuries, {23.4392911, -0.0130042}) + 0.002558 * std::cos(node));
        const auto turned = degree * (280.46061837 + std::fmod(360.98564736629 * universal, 360.0) + 0.000387933 * centuries * centuries);
        return {.place = place, .centuries = centuries, .nutation = nutation, .obliquity = obliquity, .sidereal = turned + nutation * std::cos(obliquity) + double{place.longitude}};
    }

    auto equatorial(const Vector& ecliptic) const -> Vector {
        const auto x = std::cos(nutation) * ecliptic.x - std::sin(nutation) * ecliptic.y;
        const auto y = std::sin(nutation) * ecliptic.x + std::cos(nutation) * ecliptic.y;
        return {.x = x, .y = std::cos(obliquity) * y - std::sin(obliquity) * ecliptic.z, .z = std::sin(obliquity) * y + std::cos(obliquity) * ecliptic.z};
    }

    auto eye() const -> Vector {
        constexpr auto equator = 6378.137;
        constexpr auto flattened = 1.0 - 1.0 / 298.257223563;
        const auto latitude = double{place.latitude};
        const auto height = 1.0e-3 * double{place.elevation};
        const auto widened = equator / std::hypot(std::cos(latitude), flattened * std::sin(latitude));
        const auto level = (widened + height) * std::cos(latitude);
        return {.x = level * std::cos(sidereal), .y = level * std::sin(sidereal), .z = (flattened * flattened * widened + height) * std::sin(latitude)};
    }

    auto placed(const Vector& equatorial) const -> Vector {
        const auto latitude = double{place.latitude};
        const auto heading = double{place.north};
        const auto outward = std::cos(sidereal) * equatorial.x + std::sin(sidereal) * equatorial.y;
        const auto east = std::cos(sidereal) * equatorial.y - std::sin(sidereal) * equatorial.x;
        const auto north = std::cos(latitude) * equatorial.z - std::sin(latitude) * outward;
        const auto up = std::cos(latitude) * outward + std::sin(latitude) * equatorial.z;
        return {.x = east * std::cos(heading) + north * std::sin(heading), .y = up, .z = east * std::sin(heading) - north * std::cos(heading)};
    }

    auto seen(const Orbit& orbit) const -> Vector { return placed(equatorial(orbit.ecliptic()) - eye()); }

    auto refracted(const Vector& direction) const -> Vector {
        constexpr auto lowest = -1.0;
        constexpr auto pressure = 101'000.0;
        constexpr auto temperature = 283.0;
        const auto level = std::hypot(direction.x, direction.z);
        const auto altitude = std::atan2(direction.y, level) / degree;
        const auto held = std::max(altitude, lowest);
        const auto share = std::min((altitude + 90.0) / (lowest + 90.0), 1.0);
        const auto bent = share * 1.02 / 60.0 / std::tan(degree * (held + 10.3 / (held + 5.11))) * (double{place.pressure} / pressure) * (temperature / double{place.temperature});
        const auto raised = degree * (altitude + bent);
        const auto drawn = std::cos(raised) / std::max(level, std::numeric_limits<double>::min());
        return place.pressure > 0.0F ? Vector{.x = drawn * direction.x, .y = std::sin(raised), .z = drawn * direction.z} : direction;
    }
};

// --- [BODIES]

auto radius_seen(double radius, double distance) -> float { return static_cast<float>(std::asin(std::min(radius / distance, 1.0))); }

auto sunlit(const Site& site, const Vector& sun) -> effect_sky_body {
    constexpr auto radius = 696'000.0;
    const auto light = static_cast<float>(std::pow(astronomical_unit / sun.length(), 2.0));
    auto body = effect_sky_body_sun;
    body.direction = site.refracted(sun.unit()).packed();
    body.angular_radius = radius_seen(radius, sun.length());
    body.light = {.x = light, .y = light, .z = light};
    return body;
}

auto moonlit(const Site& site, const Vector& sun, const Vector& moon, double phase) -> effect_sky_body {
    constexpr auto radius = 1737.4;
    constexpr auto mean_distance = 384'400.0;
    constexpr auto full = 14.01;
    constexpr packed_float3 hue{.x = 1.12F, .y = 1.0F, .z = 0.8F};
    const auto turned = phase / degree;
    const auto magnitude = full + 0.026 * turned + 4.0e-9 * std::pow(turned, 4.0);
    const auto light = static_cast<float>(std::pow(10.0, -0.4 * magnitude) * std::pow(mean_distance / moon.length() * astronomical_unit / sun.length(), 2.0));
    return {
        .direction = site.refracted(moon.unit()).packed(),
        .angular_radius = radius_seen(radius, moon.length()),
        .light = {.x = light * hue.x, .y = light * hue.y, .z = light * hue.z},
        .lit = (sun - moon).unit().packed(),
        .north = site.placed(site.equatorial({.x = 0.0, .y = 0.0, .z = 1.0})).packed()
    };
}

auto bodies_of(const effect_sky_place& place) -> effect_sky_bodies {
    const auto site = Site::of(place);
    const auto sun = site.seen(sun_of(site.centuries));
    const auto moon = site.seen(moon_of(site.centuries));
    const auto phase = std::acos(std::clamp((moon - sun).unit().dot(moon.unit()), -1.0, 1.0));
    const auto turned = [&](const Vector& axis) { return site.placed(precessed(axis, site.centuries)).packed(); };
    return {
        .sun = sunlit(site, sun),
        .moon = moonlit(site, sun, moon, phase),
        .phase = static_cast<float>(phase),
        .stars = {.c0 = turned({.x = 1.0, .y = 0.0, .z = 0.0}), .c1 = turned({.x = 0.0, .y = 1.0, .z = 0.0}), .c2 = turned({.x = 0.0, .y = 0.0, .z = 1.0})}
    };
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto effect_sky_bodies_read(const effect_sky_place* place) noexcept -> effect_sky_bodies { return graphics::effects::bodies_of(*place); }
