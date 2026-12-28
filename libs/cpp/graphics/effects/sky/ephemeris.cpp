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
#include "graphics/shading/vectors.h"

namespace graphics::effects {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Orbit {
    double longitude;
    double latitude;
    double distance;

    auto ecliptic() const -> simd_double3 { return distance * simd_make_double3(std::cos(latitude) * std::cos(longitude), std::cos(latitude) * std::sin(longitude), std::sin(latitude)); }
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

// --- [VECTORS]

auto packed(simd_double3 held) -> packed_float3 { return {.x = static_cast<float>(held.x), .y = static_cast<float>(held.y), .z = static_cast<float>(held.z)}; }

auto unit(simd_double3 way) -> simd_double3 { return way / simd_length(way); }

template <int From, int To>
auto rotated(simd_double3 given, double angle) -> simd_double3 {
    auto made = given;
    made[From] = std::cos(angle) * given[From] - std::sin(angle) * given[To];
    made[To] = std::sin(angle) * given[From] + std::cos(angle) * given[To];
    return made;
}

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
        return std::ranges::fold_left(terms, simd_double2{}, [&](simd_double2 held, const std::array<double, 6>& term) -> simd_double2 {
            const auto angle = std::inner_product(turns.begin(), turns.end(), term.begin(), 0.0);
            return held + std::pow(rounding, std::abs(term[1])) * simd_make_double2(term[4] * std::sin(angle), term[5] * std::cos(angle));
        });
    };
    const auto along = summed(lunar_longitude);
    return {
        .longitude = degree * (powers(centuries, {218.3164477, 481267.88123421, -0.0015786}) + 1.0e-6 * along.x),
        .latitude = degree * 1.0e-6 * summed(lunar_latitude).x,
        .distance = mean_distance + 1.0e-3 * along.y
    };
}

// --- [TURNS]

auto precessed(simd_double3 given, double centuries) -> simd_double3 {
    const auto by = [centuries](std::initializer_list<double> arcseconds) { return degree / 3600.0 * powers(centuries, arcseconds); };
    const auto tilted = rotated<0, 2>(rotated<0, 1>(given, by({0.0, 2306.2181, 0.30188, 0.017998})), by({0.0, 2004.3109, -0.42665, -0.041833}));
    return rotated<0, 1>(tilted, by({0.0, 2306.2181, 1.09468, 0.018203}));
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

    auto equatorial(simd_double3 ecliptic) const -> simd_double3 { return rotated<1, 2>(rotated<0, 1>(ecliptic, nutation), obliquity); }

    auto eye() const -> simd_double3 {
        constexpr auto equator = 6378.137;
        constexpr auto flattened = 1.0 - 1.0 / 298.257223563;
        const auto latitude = double{place.latitude};
        const auto height = 1.0e-3 * double{place.elevation};
        const auto widened = equator / std::hypot(std::cos(latitude), flattened * std::sin(latitude));
        return rotated<0, 1>(simd_make_double3((widened + height) * std::cos(latitude), 0.0, (flattened * flattened * widened + height) * std::sin(latitude)), sidereal);
    }

    auto placed(simd_double3 equatorial) const -> simd_double3 {
        const auto risen = rotated<0, 2>(rotated<0, 1>(equatorial, -sidereal), -double{place.latitude});
        const auto level = rotated<1, 2>(risen, -double{place.north});
        return simd_make_double3(level.y, level.x, -level.z);
    }

    auto seen(const Orbit& orbit) const -> simd_double3 { return placed(equatorial(orbit.ecliptic()) - eye()); }

    auto refracted(simd_double3 direction) const -> simd_double3 {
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
        return place.pressure > 0.0F ? simd_make_double3(drawn * direction.x, std::sin(raised), drawn * direction.z) : direction;
    }
};

// --- [BODIES]

auto radius_seen(double radius, double distance) -> float { return static_cast<float>(std::asin(std::min(radius / distance, 1.0))); }

auto sunlit(const Site& site, simd_double3 sun) -> effect_sky_body {
    constexpr auto radius = 696'000.0;
    const auto light = static_cast<float>(std::pow(astronomical_unit / simd_length(sun), 2.0));
    auto body = effect_sky_body_sun;
    body.direction = packed(site.refracted(unit(sun)));
    body.angular_radius = radius_seen(radius, simd_length(sun));
    body.light = {.x = light, .y = light, .z = light};
    return body;
}

auto moonlit(const Site& site, simd_double3 sun, simd_double3 moon, double phase) -> effect_sky_body {
    constexpr auto radius = 1737.4;
    constexpr auto mean_distance = 384'400.0;
    constexpr auto full = 14.01;
    constexpr packed_float3 hue{.x = 1.12F, .y = 1.0F, .z = 0.8F};
    const auto turned = phase / degree;
    const auto magnitude = full + 0.026 * turned + 4.0e-9 * std::pow(turned, 4.0);
    const auto light = static_cast<float>(std::pow(10.0, -0.4 * magnitude) * std::pow(mean_distance / simd_length(moon) * astronomical_unit / simd_length(sun), 2.0));
    return {
        .direction = packed(site.refracted(unit(moon))),
        .angular_radius = radius_seen(radius, simd_length(moon)),
        .light = {.x = light * hue.x, .y = light * hue.y, .z = light * hue.z},
        .lit = packed(unit(sun - moon)),
        .north = packed(site.placed(site.equatorial(simd_make_double3(0.0, 0.0, 1.0))))
    };
}

auto bodies_of(const effect_sky_place& place) -> effect_sky_bodies {
    const auto site = Site::of(place);
    const auto sun = site.seen(sun_of(site.centuries));
    const auto moon = site.seen(moon_of(site.centuries));
    const auto phase = std::acos(std::clamp(simd_dot(unit(moon - sun), unit(moon)), -1.0, 1.0));
    const auto fixed = [&](double x, double y, double z) { return packed(site.placed(precessed(simd_make_double3(x, y, z), site.centuries))); };
    return {
        .sun = sunlit(site, sun),
        .moon = moonlit(site, sun, moon, phase),
        .phase = static_cast<float>(phase),
        .stars = {.c0 = fixed(1.0, 0.0, 0.0), .c1 = fixed(0.0, 1.0, 0.0), .c2 = fixed(0.0, 0.0, 1.0)}
    };
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto effect_sky_bodies_read(const effect_sky_place* place) noexcept -> effect_sky_bodies { return graphics::effects::bodies_of(*place); }
