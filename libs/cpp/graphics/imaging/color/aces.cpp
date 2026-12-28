#include "aces.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <numbers>
#include <numeric>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/primitives.h"

namespace graphics::imaging {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto reference = double{imaging_aces_reference};
constexpr auto hues = double{imaging_aces_hues};
constexpr metal_working_gamut acescg{
    .to_xyz = {.c0 = {0.6624541811F, 0.2722287168F, -0.0055746495F}, .c1 = {0.1340042065F, 0.6740817658F, 0.0040607335F}, .c2 = {0.1561876870F, 0.0536895174F, 1.0103391003F}},
    .from_xyz = {.c0 = {1.6410233797F, -0.6636628587F, 0.0117218943F}, .c1 = {-0.3248032942F, 1.6153315917F, -0.0082844420F}, .c2 = {-0.2364246952F, 0.0167563477F, 0.9883948585F}}
};
constexpr metal_working_gamut cones{
    .to_xyz = {.c0 = {4.804610951F, 1.0F, -0.04092219F}, .c1 = {-1.627259704F, 1.0F, -0.054915069F}, .c2 = {-0.696F, 1.0F, -8.304F}},
    .from_xyz = {.c0 = {0.1554375873F, -0.1557012553F, 0.0002636679554F}, .c1 = {0.2539009575F, 0.7523254621F, -0.006226419571F}, .c2 = {0.01754773563F, 0.1036480655F, -0.1211958011F}}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto scaled(const packed_float3& color, float share) -> packed_float3 { return {share * color.x, share * color.y, share * color.z}; }

auto adapted(const metal_working_gamut& gamut, float adaptation) -> metal_working_gamut {
    const auto& [red, green, blue] = gamut.to_xyz;
    const auto white = shading_transformed(cones.from_xyz, {red.x + green.x + blue.x, red.y + green.y + blue.y, red.z + green.z + blue.z});
    const packed_float3 gain{adaptation / white.x, adaptation / white.y, adaptation / white.z};
    const auto taken = [&](const packed_float3& primary) {
        const auto cone = shading_transformed(cones.from_xyz, primary);
        return packed_float3{cone.x * gain.x, cone.y * gain.y, cone.z * gain.z};
    };
    const auto given = [&](const packed_float3& cone, float share) { return shading_transformed(gamut.from_xyz, scaled(cone, 1.0F / share)); };
    return {
        .to_xyz = {.c0 = taken(red), .c1 = taken(green), .c2 = taken(blue)},
        .from_xyz = {.c0 = given(cones.to_xyz.c0, gain.x), .c1 = given(cones.to_xyz.c1, gain.y), .c2 = given(cones.to_xyz.c2, gain.z)}
    };
}

auto compressed(double response) -> double {
    const double raised = std::pow(std::abs(response), double{imaging_aces_cone_exponent});
    return std::copysign(raised / (double{imaging_aces_cone_offset} + raised), response);
}

auto flared(double level) -> double { return 0.5 * (level + std::sqrt(level * (level + (4.0 * double{imaging_aces_flare})))); }

auto rendered(double peak, const metal_working_gamut& limit) -> Aces_rendering {
    constexpr double field = 5.0 * reference;
    constexpr double background = 20.0;
    constexpr double surround = 0.59;
    constexpr auto contrast = double{imaging_aces_contrast};
    constexpr float chroma = 4.0F * 100.0F * 43.0F * 0.9F;
    const double k = 1.0 / std::pow(field + 1.0, 4.0);
    const double adaptation = (0.2 * k * field) + (0.1 * (1.0 - k) * (1.0 - k) * std::cbrt(field));
    const double white = compressed(adaptation);
    const double gamma = surround * (1.48 + std::sqrt(background / reference));
    const auto unit = static_cast<float>(1.0 / (3.05 * white));
    const metal_packed_float3x3 opponents{
        .c0 = {2.0F * unit, chroma, chroma / 9.0F}, .c1 = {unit, -12.0F / 11.0F * chroma, chroma / 9.0F}, .c2 = {unit / 20.0F, chroma / 11.0F, -2.0F / 9.0F * chroma}
    };
    constexpr float per_opponent = 1.0F / (1403.0F * chroma);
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

    const auto reach_cones = adapted(acescg, static_cast<float>(adaptation));
    const auto limit_cones = adapted(limit, static_cast<float>(adaptation));
    const auto opponent = [&](const metal_working_gamut& from, const packed_float3& light) {
        const auto cone = shading_transformed(from.to_xyz, light);
        const auto response = [](float taken) static { return static_cast<float>(compressed(double{taken})); };
        return shading_transformed(opponents, {response(cone.x), response(cone.y), response(cone.z)});
    };
    const auto hue = [&](const metal_working_gamut& from, const packed_float3& light) {
        const auto aab = opponent(from, light);
        const double turned = std::atan2(double{aab.z}, double{aab.y}) * (hues / (2.0 * std::numbers::pi));
        return static_cast<float>(turned < 0.0 ? turned + hues : turned);
    };
    const auto reached = [&](const packed_float3& corner) {
        constexpr auto halvings = 48;
        const double achromatic = std::pow(brightest / reference, 1.0 / gamma);
        const auto span = std::ranges::fold_left(std::views::indices(halvings), std::array{0.0, 8.0 * hit}, [&](const std::array<double, 2>& held, int) {
            const double middle = std::midpoint(held[0], held[1]);
            return double{opponent(reach_cones, scaled(corner, static_cast<float>(middle))).x} < achromatic ? std::array{middle, held[1]} : std::array{held[0], middle};
        });
        return scaled(corner, static_cast<float>(span[1]));
    };
    constexpr std::array<packed_float3, 6> corners{{{1.0F, 0.0F, 0.0F}, {1.0F, 1.0F, 0.0F}, {0.0F, 1.0F, 0.0F}, {0.0F, 1.0F, 1.0F}, {0.0F, 0.0F, 1.0F}, {1.0F, 0.0F, 1.0F}}};
    std::vector<float> knots;
    knots.append_range(corners | std::views::transform([&](const packed_float3& corner) { return hue(reach_cones, reached(corner)); }));
    knots.append_range(corners | std::views::transform([&](const packed_float3& corner) { return hue(limit_cones, scaled(corner, static_cast<float>(ceiling))); }));
    std::ranges::sort(knots);
    const auto repeated = std::ranges::unique(knots);
    knots.erase(repeated.begin(), repeated.end());

    Aces_rendering rendering{
        .aab_from_cone = opponents,
        .cone_from_aab =
            {.c0 = scaled({460.0F, 460.0F, 460.0F}, 1.0F / (1403.0F * unit)), .c1 = scaled({451.0F, -891.0F, -220.0F}, per_opponent), .c2 = scaled({288.0F, -261.0F, -6300.0F}, per_opponent)},
        .reach_to_cone = reach_cones.to_xyz,
        .reach_from_cone = reach_cones.from_xyz,
        .limit_to_cone = limit_cones.to_xyz,
        .limit_from_cone = limit_cones.from_xyz,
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

extern "C" auto imaging_aces_rendering_for(float peak, metal_working_gamut limit) noexcept -> Aces_rendering { return rendered(double{peak}, limit); }

}
