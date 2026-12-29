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

#include "data/parameters/vectors.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/iteration.h"

namespace graphics::imaging {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto reference = double{imaging_aces_reference};
constexpr auto hues = double{imaging_aces_hues};
constexpr shading_color_gamut acescg{
    .to_xyz =
        {.c0 = {.x = 0.6624541811F, .y = 0.2722287168F, .z = -0.0055746495F},
            .c1 = {.x = 0.1340042065F, .y = 0.6740817658F, .z = 0.0040607335F},
            .c2 = {.x = 0.1561876870F, .y = 0.0536895174F, .z = 1.0103391003F}},
    .from_xyz = {
        .c0 = {.x = 1.6410233797F, .y = -0.6636628587F, .z = 0.0117218943F},
        .c1 = {.x = -0.3248032942F, .y = 1.6153315917F, .z = -0.0082844420F},
        .c2 = {.x = -0.2364246952F, .y = 0.0167563477F, .z = 0.9883948585F}
    }
};
constexpr shading_color_gamut cones{
    .to_xyz = {.c0 = {.x = 4.804610951F, .y = 1.0F, .z = -0.04092219F}, .c1 = {.x = -1.627259704F, .y = 1.0F, .z = -0.054915069F}, .c2 = {.x = -0.696F, .y = 1.0F, .z = -8.304F}},
    .from_xyz = {
        .c0 = {.x = 0.1554375873F, .y = -0.1557012553F, .z = 0.0002636679554F},
        .c1 = {.x = 0.2539009575F, .y = 0.7523254621F, .z = -0.006226419571F},
        .c2 = {.x = 0.01754773563F, .y = 0.1036480655F, .z = -0.1211958011F}
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto scaled(const packed_float3& color, float share) -> packed_float3 { return {.x = share * color.x, .y = share * color.y, .z = share * color.z}; }

auto adapted(const shading_color_gamut& gamut, float adaptation) -> shading_color_gamut {
    const auto& [red, green, blue] = gamut.to_xyz;
    const auto white = shading_transformed(cones.from_xyz, {.x = red.x + green.x + blue.x, .y = red.y + green.y + blue.y, .z = red.z + green.z + blue.z});
    const packed_float3 gain{.x = adaptation / white.x, .y = adaptation / white.y, .z = adaptation / white.z};
    const auto taken = [&](const packed_float3& primary) {
        const auto cone = shading_transformed(cones.from_xyz, primary);
        return packed_float3{.x = cone.x * gain.x, .y = cone.y * gain.y, .z = cone.z * gain.z};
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

auto rendered(double peak, const shading_color_gamut& limit) -> imaging_aces_rendering {
    constexpr double field = 5.0 * reference;
    constexpr double background = 20.0;
    constexpr double surround = 0.59;
    constexpr auto contrast = double{imaging_aces_contrast};
    constexpr float chroma = 4.0F * 100.0F * 43.0F * 0.9F;
    const double dark = 1.0 / std::pow(field + 1.0, 4.0);
    const double adaptation = (0.2 * dark * field) + (0.1 * (1.0 - dark) * (1.0 - dark) * std::cbrt(field));
    const double white = compressed(adaptation);
    const double gamma = surround * (1.48 + std::sqrt(background / reference));
    const auto unit = static_cast<float>(1.0 / (3.05 * white));
    const packed_float3x3 opponents{
        .c0 = {.x = 2.0F * unit, .y = chroma, .z = chroma / 9.0F},
        .c1 = {.x = unit, .y = -12.0F / 11.0F * chroma, .z = chroma / 9.0F},
        .c2 = {.x = unit / 20.0F, .y = chroma / 11.0F, .z = -2.0F / 9.0F * chroma}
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
    const auto opponent = [&](const shading_color_gamut& from, const packed_float3& light) {
        const auto cone = shading_transformed(from.to_xyz, light);
        const auto response = [](float taken) static { return static_cast<float>(compressed(double{taken})); };
        return shading_transformed(opponents, {.x = response(cone.x), .y = response(cone.y), .z = response(cone.z)});
    };
    const auto hue = [&](const shading_color_gamut& from, const packed_float3& light) {
        const auto aab = opponent(from, light);
        const double turned = std::atan2(double{aab.z}, double{aab.y}) * (hues / (2.0 * std::numbers::pi));
        return static_cast<float>(turned < 0.0 ? turned + hues : turned);
    };
    const auto reached = [&](const packed_float3& corner) {
        constexpr auto halvings = 48U;
        const double achromatic = std::pow(brightest / reference, 1.0 / gamma);
        const auto span = graphics::shading::bisected<halvings>(
            graphics::shading::Bisection{.before = 0.0, .after = 8.0 * hit}, [&](double light) { return double{opponent(reach_cones, scaled(corner, static_cast<float>(light))).x} < achromatic; });
        return scaled(corner, static_cast<float>(span.after));
    };
    constexpr std::array<packed_float3, 6> corners{
        {{.x = 1.0F, .y = 0.0F, .z = 0.0F},
            {.x = 1.0F, .y = 1.0F, .z = 0.0F},
            {.x = 0.0F, .y = 1.0F, .z = 0.0F},
            {.x = 0.0F, .y = 1.0F, .z = 1.0F},
            {.x = 0.0F, .y = 0.0F, .z = 1.0F},
            {.x = 1.0F, .y = 0.0F, .z = 1.0F}}
    };
    std::vector<float> knots;
    knots.append_range(corners | std::views::transform([&](const packed_float3& corner) { return hue(reach_cones, reached(corner)); }));
    knots.append_range(corners | std::views::transform([&](const packed_float3& corner) { return hue(limit_cones, scaled(corner, static_cast<float>(ceiling))); }));
    std::ranges::sort(knots);
    const auto repeated = std::ranges::unique(knots);
    knots.erase(repeated.begin(), repeated.end());

    imaging_aces_rendering rendering{
        .aab_from_cone = opponents,
        .cone_from_aab =
            {.c0 = scaled({.x = 460.0F, .y = 460.0F, .z = 460.0F}, 1.0F / (1403.0F * unit)),
                .c1 = scaled({.x = 451.0F, .y = -891.0F, .z = -220.0F}, per_opponent),
                .c2 = scaled({.x = 288.0F, .y = -261.0F, .z = -6300.0F}, per_opponent)},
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

extern "C" auto imaging_aces_rendering_for(float peak, shading_color_gamut limit) noexcept -> imaging_aces_rendering { return rendered(double{peak}, limit); }

}
