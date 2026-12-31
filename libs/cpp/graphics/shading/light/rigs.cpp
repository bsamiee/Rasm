#include "rigs.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <functional>
#include <optional>
#include <ranges>
#include <tuple>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/vectors.hxx"

#include "sources.h"

#pragma clang assume_nonnull begin

namespace {

using data::outcomes::borrowed;
using graphics::shading::packed;
using graphics::shading::unpacked;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PLACEMENT]

auto directions(float azimuth, float elevation) -> simd_float3x3 {
    const auto sin_a = std::sin(azimuth);
    const auto cos_a = std::cos(azimuth);
    const auto sin_e = std::sin(elevation);
    const auto cos_e = std::cos(elevation);
    const auto toward = simd_make_float3(cos_e * sin_a, sin_e, cos_e * cos_a);
    const auto side = simd_make_float3(cos_a, 0.0F, -sin_a);
    return simd_matrix(toward, side, simd_make_float3(-sin_e * sin_a, cos_e, -sin_e * cos_a));
}

auto covered(float wide, float tall, shading_light_shape shape, float focus) -> float {
    constexpr auto ways = 512U;
    const auto power = 1.0F + 0.5F * focus;
    const auto fraction = [power](float squared) { return -std::expm1(-power * std::log1p(squared)); };
    const auto passed = [&](std::uint32_t way) {
        const auto turn = 0.25F * math_tau * (static_cast<float>(way) + 0.5F) / static_cast<float>(ways);
        const auto across = std::cos(turn) / wide;
        const auto up = std::sin(turn) / tall;
        const auto nearest = shape == shading_light_shape_ellipse ? across * across + up * up : std::max(across * across, up * up);
        return fraction(1.0F / nearest);
    };
    const auto integrated = [&] { return std::ranges::fold_left(std::views::indices(ways) | std::views::transform(passed), 0.0F, std::plus{}) / (static_cast<float>(ways) * power); };
    const bool circular = shape == shading_light_shape_distant || shape == shading_light_shape_sphere || (shape == shading_light_shape_ellipse && std::equal_to{}(wide, tall));
    return circular ? fraction(wide * wide) / power : integrated();
}

auto placed(const shading_light_rig_lamp& lamp, const simd_float3x3& axes, simd_float3 middle, std::uint32_t spectrum) -> shading_light {
    const auto& [toward, side, rise] = directions(lamp.azimuth, lamp.elevation).columns;
    const bool coned = lamp.beam < 0.9999F * math_tau;
    const bool distant = lamp.shape == shading_light_shape_distant;
    const bool ball = lamp.shape == shading_light_shape_sphere && !coned;
    const auto half = 0.5F * std::clamp(lamp.size, 0.0092502F, 3.1F);
    const auto wide = std::tan(half);
    const auto tall = distant || lamp.shape == shading_light_shape_sphere ? wide : wide / lamp.aspect;
    const auto focus = std::max(lamp.focus, 0.0F);
    const bool upright = lamp.aspect <= 1.0F;
    const auto heading = simd_mul(axes, toward);
    const auto across = lamp.distance * wide * side;
    const auto up = lamp.distance * tall * rise;
    const auto fade = (lamp.fade - 1.0F) / (lamp.fade + 1.0F);
    return {
        .shape = lamp.shape == shading_light_shape_sphere && coned ? shading_light_shape_ellipse : lamp.shape,
        .focus = focus,
        .center = packed(distant ? heading : middle + lamp.distance * heading),
        .angular_radius = distant ? half : 0.0F,
        .across = packed(ball ? simd_float3{lamp.distance * std::sin(half) * axes.columns[0]} : simd_mul(axes, upright ? up : -across)),
        .up = packed(ball ? simd_float3{} : simd_mul(axes, upright ? across : up)),
        .edge = std::clamp(lamp.edge - 1.0F, -1.0F, 0.5F),
        .radiance = packed(std::exp2(lamp.stops) / covered(wide, tall, lamp.shape, focus) * unpacked(shading_gel_color(lamp.temperature, lamp.gel))),
        .emitter = spectrum,
        .fade = upright ? fade : -fade,
        .beam = coned && !distant ? lamp.beam : 0.0F,
        .blend = lamp.blend
    };
}

auto carded(const shading_light_rig_card& card, const simd_float3x3& axes, simd_float3 middle, bool mirrored) -> shading_light_mask {
    const auto& [toward, side, rise] = simd_mul(axes, directions(mirrored ? -card.azimuth : card.azimuth, card.elevation)).columns;
    const auto wide = card.distance * std::tan(0.5F * std::min(card.size, 3.1F));
    return {.center = packed(middle + card.distance * toward), .across = packed(wide * side), .up = packed(wide / card.aspect * rise)};
}

auto surrounded(const shading_light_rig& rig, const shading_light_rig_exposure& exposure) -> shading_light_studio {
    const auto& sky = rig.sky;
    const auto color = [&] { return unpacked(shading_gel_color(sky.temperature, sky.gel)); };
    const auto graded = [&] {
        constexpr auto steepest = 0.717202F;
        const auto whole = std::lerp(steepest, 1.0F, sky.horizon);
        return shading_light_studio{.sky = packed(sky.level / whole * color()), .ground = sky.ground * whole, .gradation = sky.horizon};
    };
    const auto clear = [&] {
        constexpr auto open = 0.9437F;
        constexpr auto leaked = 0.1303F;
        constexpr auto returned = 1.4F;
        const auto height = std::max(std::sin(sky.elevation), 0.0F);
        const simd_float3 above = unpacked(exposure.day.sky) * color();
        const simd_float3 below = returned * sky.ground * (above + height * unpacked(exposure.day.sun));
        return shading_light_studio{.sky = packed(simd_max(above - leaked * below, simd_float3{}) / open), .horizon = packed(below), .horizon_height = -1.0F, .horizon_width = 0.8F};
    };
    return sky.level <= 0.0F ? rig.room : sky.kind == shading_light_sky_kind_clear ? clear() : graded();
}

}

// --- [INTERFACE]

auto shading_gel_color(float temperature, shading_light_gel gel) noexcept -> packed_float3 {
    const auto glowing = [&] {
        const auto color = shading_lamp_rendering({.spectrum = shading_lamp_spectrum_thermal, .temperature = temperature}).color;
        return unpacked(shading_transformed(color, {.x = 1.0F, .y = 1.0F, .z = 1.0F}));
    };
    const simd_float3 light = temperature > 0.0F ? unpacked(gel.color) * glowing() : unpacked(gel.color);
    const auto level = shading_luminance(packed(light));
    return packed(level > 0.0F ? light / level : simd_float3{});
}

auto shading_rig_place(
    const shading_light_rig* rig, const shading_light_daylight* days, packed_float4x4 stand, shading_light* lamps, shading_lamp* emitters, shading_light_mask* _Nullable cards) noexcept
    -> shading_light_rig_placed {
    const auto& [right, up, back, middle] = stand.rows;
    const auto axes = simd_matrix(right.xyz, up.xyz, back.xyz);
    const auto exposure = shading_light_rig_exposed(rig, days);
    const auto capacity = rig->lamps.count + shading_light_rig_added_lamps;
    const auto active = [&](std::uint32_t index) -> std::optional<shading_light_rig_lamp> {
        const auto lamp = shading_light_rig_lamp_at(rig, days, index);
        return std::isfinite(lamp.stops) ? std::optional{lamp} : std::nullopt;
    };
    const auto lights = std::views::zip(borrowed(lamps, capacity), borrowed(emitters, capacity));
    const auto indices = std::views::indices(capacity);
    const auto oriented = [&](const shading_light_rig_lamp& lamp, std::uint32_t at) {
        const auto [least, most] = std::minmax({lamp.gel.color.x, lamp.gel.color.y, lamp.gel.color.z});
        const bool thermal = lamp.temperature > 0.0F && !(least < most);
        return std::tuple{
            placed(lamp, axes, middle.xyz, thermal ? at + 1U : 0U), shading_lamp{.spectrum = thermal ? shading_lamp_spectrum_thermal : shading_lamp_spectrum_color, .temperature = lamp.temperature}
        };
    };
    const auto filled = std::ranges::transform(indices | std::views::transform(active) | std::views::join, indices, lights.begin(), oriented);
    const auto count = static_cast<std::uint32_t>(filled.out - lights.begin());
    const auto placed_cards = cards != nullptr ? rig->cards.count : 0U;
    std::ranges::transform(
        borrowed(rig->cards.first, placed_cards), borrowed(cards, placed_cards).begin(), [&](const shading_light_rig_card& card) { return carded(card, axes, middle.xyz, rig->mirrored != 0U); });
    return {.surroundings = surrounded(*rig, exposure), .illuminance = exposure.illuminance, .lamps = count, .cards = placed_cards};
}

#pragma clang assume_nonnull end
