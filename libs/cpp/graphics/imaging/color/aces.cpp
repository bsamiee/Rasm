#include "aces.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <numbers>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/primitives.h"

namespace graphics::imaging {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Triple {
    double x;
    double y;
    double z;

    friend auto operator*(double scale, const Triple& value) -> Triple { return {scale * value.x, scale * value.y, scale * value.z}; }
};

struct Columns {
    Triple c0;
    Triple c1;
    Triple c2;

    auto operator*(const Triple& value) const -> Triple {
        return {(c0.x * value.x) + (c1.x * value.y) + (c2.x * value.z), (c0.y * value.x) + (c1.y * value.y) + (c2.y * value.z), (c0.z * value.x) + (c1.z * value.y) + (c2.z * value.z)};
    }

    auto inverse() const -> Columns {
        const auto crossed = [](const Triple& a, const Triple& b) static { return Triple{(a.y * b.z) - (a.z * b.y), (a.z * b.x) - (a.x * b.z), (a.x * b.y) - (a.y * b.x)}; };
        const Triple first = crossed(c1, c2);
        const Triple second = crossed(c2, c0);
        const Triple third = crossed(c0, c1);
        const double share = 1.0 / ((c0.x * first.x) + (c0.y * first.y) + (c0.z * first.z));
        return {.c0 = share * Triple{first.x, second.x, third.x}, .c1 = share * Triple{first.y, second.y, third.y}, .c2 = share * Triple{first.z, second.z, third.z}};
    }

    auto packed() const -> metal_packed_float3x3 {
        const auto narrowed = [](const Triple& column) static { return packed_float3{static_cast<float>(column.x), static_cast<float>(column.y), static_cast<float>(column.z)}; };
        return {.c0 = narrowed(c0), .c1 = narrowed(c1), .c2 = narrowed(c2)};
    }
};

// --- [VALUES] --------------------------------------------------------------------------

constexpr double reference = 100.0;
constexpr double hues = 360.0;
constexpr metal_packed_float3x3 acescg_to_xyz{
    .c0 = {0.6624541811F, 0.2722287168F, -0.0055746495F}, .c1 = {0.1340042065F, 0.6740817658F, 0.0040607335F}, .c2 = {0.1561876870F, 0.0536895174F, 1.0103391003F}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto cones_of(const metal_packed_float3x3& to_xyz, double adaptation) -> Columns {
    const auto tristimulus = [](double x, double y) static { return Triple{x / y, 1.0, (1.0 - x - y) / y}; };
    const Columns cones = Columns{.c0 = tristimulus(0.8336, 0.1735), .c1 = tristimulus(2.3854, -1.4659), .c2 = tristimulus(0.087, -0.125)}.inverse();
    const auto taken = [&](const packed_float3& primary) { return cones * Triple{primary.x, primary.y, primary.z}; };
    const Triple red = taken(to_xyz.c0);
    const Triple green = taken(to_xyz.c1);
    const Triple blue = taken(to_xyz.c2);
    const auto adapted = [&](const Triple& cone) {
        return Triple{adaptation * cone.x / (red.x + green.x + blue.x), adaptation * cone.y / (red.y + green.y + blue.y), adaptation * cone.z / (red.z + green.z + blue.z)};
    };
    return {.c0 = adapted(red), .c1 = adapted(green), .c2 = adapted(blue)};
}

auto compressed(double response) -> double {
    constexpr double exponent = 0.42;
    constexpr double offset = 0.2713 * reference;
    const double raised = std::pow(std::abs(response), exponent);
    return std::copysign(raised / (offset + raised), response);
}

auto flared(double level) -> double {
    constexpr double flare = 0.04;
    return 0.5 * (level + std::sqrt(level * (level + (4.0 * flare))));
}

auto rendered(double peak, const metal_working_gamut& limit) -> Aces_rendering {
    constexpr double field = 5.0 * reference;
    constexpr double background = 20.0;
    constexpr double surround = 0.59;
    constexpr double contrast = 1.15;
    constexpr double chroma = 4.0 * reference * 43.0 * 0.9;
    const double k = 1.0 / std::pow(field + 1.0, 4.0);
    const double adaptation = (0.2 * k * field) + (0.1 * (1.0 - k) * (1.0 - k) * std::cbrt(field));
    const double white = compressed(adaptation);
    const double gamma = surround * (1.48 + std::sqrt(background / reference));
    const double unit = 1.0 / (3.05 * white);
    const Columns opponents{.c0 = {2.0 * unit, chroma, chroma / 9.0}, .c1 = {unit, -12.0 / 11.0 * chroma, chroma / 9.0}, .c2 = {unit / 20.0, chroma / 11.0, -2.0 / 9.0 * chroma}};
    const auto lightness = [&](double luminance) { return reference * std::pow(compressed(luminance * adaptation / reference) / white, gamma); };

    // --- [TONE]

    const double ceiling = peak / reference;
    const double hit = std::lerp(128.0, 896.0, std::log(ceiling) / std::log(10'000.0 / reference));
    const double top = flared(ceiling);
    const double gray = 10.013 / reference * (1.0 + (std::log2(ceiling) * 0.14));
    const double reach = hit / top;
    const double lifted = std::pow(flared(gray) / (top / std::pow(reach / (reach + 1.0), contrast)), 1.0 / contrast);
    const double weight = 0.18 / (top * lifted / (1.0 - lifted));
    const double shoulder = std::pow(reach / (reach + weight), contrast);
    const double decades = std::log10(ceiling);
    const double brightest = lightness(peak);

    // --- [HUES]

    const Columns reach_to_cone = cones_of(acescg_to_xyz, adaptation);
    const Columns limit_to_cone = cones_of(limit.to_xyz, adaptation);
    const auto opponent = [&](const Columns& to_cone, const Triple& light) {
        const Triple cone = to_cone * light;
        return opponents * Triple{compressed(cone.x), compressed(cone.y), compressed(cone.z)};
    };
    const auto hue = [&](const Columns& to_cone, const Triple& light) {
        const Triple aab = opponent(to_cone, light);
        const double turned = std::atan2(aab.z, aab.y) * (hues / (2.0 * std::numbers::pi));
        return static_cast<float>(turned < 0.0 ? turned + hues : turned);
    };
    const auto reached = [&](const Triple& corner) {
        constexpr auto halvings = 48;
        const double achromatic = std::pow(brightest / reference, 1.0 / gamma);
        const auto span = std::ranges::fold_left(std::views::indices(halvings), std::array{0.0, 8.0 * hit}, [&](const std::array<double, 2>& held, int) {
            const double middle = std::midpoint(held[0], held[1]);
            return opponent(reach_to_cone, middle * corner).x < achromatic ? std::array{middle, held[1]} : std::array{held[0], middle};
        });
        return span[1] * corner;
    };
    constexpr std::array<Triple, 6> corners{{{1.0, 0.0, 0.0}, {1.0, 1.0, 0.0}, {0.0, 1.0, 0.0}, {0.0, 1.0, 1.0}, {0.0, 0.0, 1.0}, {1.0, 0.0, 1.0}}};
    std::vector<float> knots;
    knots.append_range(corners | std::views::transform([&](const Triple& corner) { return hue(reach_to_cone, reached(corner)); }));
    knots.append_range(corners | std::views::transform([&](const Triple& corner) { return hue(limit_to_cone, ceiling * corner); }));
    std::ranges::sort(knots);
    const auto repeated = std::ranges::unique(knots);
    knots.erase(repeated.begin(), repeated.end());

    Aces_rendering rendering{
        .aab_from_cone = opponents.packed(),
        .cone_from_aab = opponents.inverse().packed(),
        .reach_to_cone = reach_to_cone.packed(),
        .reach_from_cone = reach_to_cone.inverse().packed(),
        .limit_to_cone = limit_to_cone.packed(),
        .limit_from_cone = limit_to_cone.inverse().packed(),
        .adaptation = static_cast<float>(adaptation),
        .white = static_cast<float>(white),
        .gamma = static_cast<float>(gamma),
        .ceiling = static_cast<float>(ceiling),
        .forward_limit = static_cast<float>(8.0 * hit),
        .inverse_limit = static_cast<float>(ceiling / shoulder),
        .s2 = static_cast<float>(weight * top),
        .m2 = static_cast<float>(top / shoulder),
        .limit_j = static_cast<float>(brightest),
        .mid_j = static_cast<float>(lightness(gray * reference)),
        .saturation = static_cast<float>(std::max(0.2, 1.3 - (1.3 * 0.69 * decades))),
        .saturation_threshold = static_cast<float>(0.5 / peak),
        .compression = static_cast<float>(2.4 + (2.4 * 3.3 * decades)),
        .chroma_scale = static_cast<float>(std::pow(0.03379 * peak, 0.30596) - 0.45135),
        .focus_distance = static_cast<float>(1.35 + (1.35 * 1.75 * decades)),
        .lower_hull_gamma_inverse = static_cast<float>(1.0 / (1.14 + (0.07 * decades))),
        .nominal_hues = {},
        .nominal_counts = {},
        .nominal_length = static_cast<std::uint32_t>(knots.size())
    };
    std::ranges::copy(knots, std::ranges::begin(rendering.nominal_hues));
    const std::span<std::int32_t> counts{rendering.nominal_counts};
    std::ranges::for_each(std::views::indices(knots.size()), [&](std::size_t at) {
        const auto least = at > 0UZ ? counts[at - 1UZ] + 1 : knots[at] > 0.0F ? 1 : 0;
        const auto most = static_cast<std::int32_t>(hues) - static_cast<std::int32_t>(knots.size() - at);
        counts[at] = std::clamp(static_cast<std::int32_t>(std::lround(knots[at])), least, most);
    });
    return rendering;
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_aces_rendering_for(float peak, metal_working_gamut limit) noexcept -> Aces_rendering { return graphics::imaging::rendered(peak, limit); }
