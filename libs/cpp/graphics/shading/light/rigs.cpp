#include "rigs.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <numbers>
#include <optional>
#include <ranges>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "sources.h"

#pragma clang assume_nonnull begin

namespace {

using data::outcomes::borrowed;

// --- [TYPES] ---------------------------------------------------------------------------

struct Stand {
    simd_float3 right;
    simd_float3 up;
    simd_float3 back;
    simd_float3 middle;

    explicit Stand(const packed_float4x4& rows)
        : right{direction(rows.rows[0])}, up{direction(rows.rows[1])}, back{direction(rows.rows[2])}, middle{direction(rows.rows[3])} {}

    auto operator()(simd_float3 local) const -> simd_float3 { return local.x * right + local.y * up + local.z * back; }

private:
    static auto direction(packed_float4 row) -> simd_float3 { return {row.x, row.y, row.z}; }
};

struct Facing {
    simd_float3 toward;
    simd_float3 side;
    simd_float3 rise;

    Facing(float azimuth, float elevation)
        : toward{std::cos(elevation) * std::sin(azimuth), std::sin(elevation), std::cos(elevation) * std::cos(azimuth)},
          side{std::cos(azimuth), 0.0F, -std::sin(azimuth)},
          rise{-std::sin(elevation) * std::sin(azimuth), std::cos(elevation), -std::sin(elevation) * std::cos(azimuth)} {}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto stored(simd_float3 value) -> packed_float3 { return {.x = value.x, .y = value.y, .z = value.z}; }

auto loaded(packed_float3 value) -> simd_float3 { return {value.x, value.y, value.z}; }

auto covered(float wide, float tall, shading_light_shape shape, float focus) -> float {
    constexpr auto ways = 512U;
    const auto power = 1.0F + 0.5F * focus;
    const auto fraction = [power](float squared) { return -std::expm1(-power * std::log1p(squared)); };
    const auto passed = [&](std::uint32_t way) {
        const auto turn = 0.5F * std::numbers::pi_v<float> * (static_cast<float>(way) + 0.5F) / static_cast<float>(ways);
        const auto across = std::cos(turn) / wide;
        const auto up = std::sin(turn) / tall;
        const auto nearest = shape == shading_light_shape_ellipse ? across * across + up * up : std::max(across * across, up * up);
        return fraction(1.0F / nearest);
    };
    const auto integrated = [&] { return std::ranges::fold_left(std::views::indices(ways) | std::views::transform(passed), 0.0F, std::plus{}) / (static_cast<float>(ways) * power); };
    return shape == shading_light_shape_distant || shape == shading_light_shape_sphere ? fraction(wide * wide) / power : integrated();
}

auto placed(const shading_light_rig_lamp& lamp, const Stand& stand, std::uint32_t spectrum) -> shading_light {
    constexpr auto turn = 2.0F * std::numbers::pi_v<float>;
    const Facing facing{lamp.azimuth, lamp.elevation};
    const bool coned = lamp.beam < 0.9999F * turn;
    const bool distant = lamp.shape == shading_light_shape_distant;
    const bool ball = lamp.shape == shading_light_shape_sphere && !coned;
    const auto half = 0.5F * std::clamp(lamp.size, 0.0092502F, 3.1F);
    const auto wide = std::tan(half);
    const auto tall = distant || lamp.shape == shading_light_shape_sphere ? wide : wide / lamp.aspect;
    const auto focus = std::max(lamp.focus, 0.0F);
    const bool upright = lamp.aspect <= 1.0F;
    const simd_float3 side = lamp.distance * wide * facing.side;
    const simd_float3 rise = lamp.distance * tall * facing.rise;
    const auto fade = (lamp.fade - 1.0F) / (lamp.fade + 1.0F);
    return {
        .shape = lamp.shape == shading_light_shape_sphere && coned ? shading_light_shape_ellipse : lamp.shape,
        .focus = focus,
        .center = stored(distant ? stand(facing.toward) : simd_float3{stand.middle + lamp.distance * stand(facing.toward)}),
        .angular_radius = distant ? half : 0.0F,
        .across = stored(ball ? simd_float3{lamp.distance * std::sin(half) * stand.right} : stand(upright ? rise : -side)),
        .up = stored(ball ? simd_float3{} : stand(upright ? side : rise)),
        .edge = std::clamp(lamp.edge - 1.0F, -1.0F, 0.5F),
        .radiance = stored(std::exp2(lamp.stops) / covered(wide, tall, lamp.shape, focus) * loaded(shading_gel_color(lamp.temperature, lamp.gel))),
        .emitter = spectrum,
        .fade = upright ? fade : -fade,
        .beam = coned && !distant ? lamp.beam : 0.0F,
        .blend = lamp.blend
    };
}

auto carded(const shading_light_rig_card& card, const Stand& stand, bool mirrored) -> shading_light_mask {
    const Facing facing{mirrored ? -card.azimuth : card.azimuth, card.elevation};
    const auto wide = card.distance * std::tan(0.5F * std::min(card.size, 3.1F));
    return {.center = stored(stand.middle + card.distance * stand(facing.toward)), .across = stored(wide * stand(facing.side)), .up = stored(wide / card.aspect * stand(facing.rise))};
}

auto surrounded(const shading_light_rig& rig, const shading_light_rig_exposure& exposure) -> shading_light_studio {
    const auto sky = rig.sky;
    const simd_float3 color = loaded(shading_gel_color(sky.temperature, sky.gel));
    const auto graded = [&] {
        constexpr auto steepest = 0.717202F;
        const auto whole = std::lerp(steepest, 1.0F, sky.horizon);
        return shading_light_studio{.sky = stored(sky.level / whole * color), .ground = sky.ground * whole, .gradation = sky.horizon};
    };
    const auto clear = [&] {
        constexpr auto open = 0.9437F;
        constexpr auto leaked = 0.1303F;
        constexpr auto returned = 1.4F;
        const auto height = std::max(std::sin(sky.elevation), 0.0F);
        const simd_float3 above = loaded(exposure.day.sky) * color;
        const simd_float3 below = returned * sky.ground * (above + height * loaded(exposure.day.sun));
        return shading_light_studio{.sky = stored(simd_max(above - leaked * below, simd_float3{}) / open), .horizon = stored(below), .horizon_height = -1.0F, .horizon_width = 0.8F};
    };
    return sky.level <= 0.0F ? rig.room : sky.kind == shading_light_sky_kind_clear ? clear() : graded();
}

}

// --- [INTERFACE]

auto shading_gel_color(float temperature, shading_light_gel gel) noexcept -> packed_float3 {
    const auto glowing = [&] {
        const auto [red, green, blue] = shading_lamp_rendering({.spectrum = shading_lamp_spectrum_thermal, .temperature = temperature}).color;
        return simd_float3{loaded(red) + loaded(green) + loaded(blue)};
    };
    const simd_float3 light = temperature > 0.0F ? loaded(gel.color) * glowing() : loaded(gel.color);
    const auto level = shading_luminance(stored(light));
    return stored(level > 0.0F ? light / level : simd_float3{});
}

auto shading_rig_place(
    const shading_light_rig* rig, const shading_light_daylight* days, packed_float4x4 stand, shading_light* lamps, shading_lamp* emitters, shading_light_mask* _Nullable cards) noexcept
    -> shading_light_rig_placed {
    const Stand frame{stand};
    const auto exposure = shading_light_rig_exposed(rig, days);
    const auto capacity = rig->lamps.count + shading_light_rig_added_lamps;
    const auto active = [&](std::uint32_t index) -> std::optional<shading_light_rig_lamp> {
        const auto lamp = shading_light_rig_lamp_at(rig, days, index);
        return std::isfinite(lamp.stops) ? std::optional{lamp} : std::nullopt;
    };
    const auto lights = borrowed(lamps, capacity);
    const auto spectra = borrowed(emitters, capacity);
    std::uint32_t count{};
    std::ranges::for_each(std::views::indices(capacity) | std::views::transform(active) | std::views::join, [&](const shading_light_rig_lamp& lamp) {
        const auto [least, most] = std::minmax({lamp.gel.color.x, lamp.gel.color.y, lamp.gel.color.z});
        const bool thermal = lamp.temperature > 0.0F && !(least < most);
        spectra[count] = {.spectrum = thermal ? shading_lamp_spectrum_thermal : shading_lamp_spectrum_color, .temperature = lamp.temperature};
        lights[count] = placed(lamp, frame, thermal ? count + 1U : 0U);
        ++count;
    });
    const auto placed_cards = cards != nullptr ? rig->cards.count : 0U;
    std::ranges::transform(
        borrowed(rig->cards.first, placed_cards), borrowed(cards, placed_cards).begin(), [&](const shading_light_rig_card& card) { return carded(card, frame, rig->mirrored != 0U); });
    return {.surroundings = surrounded(*rig, exposure), .illuminance = exposure.illuminance, .lamps = count, .cards = placed_cards};
}

#pragma clang assume_nonnull end
