#pragma once

#include "graphics/imaging/video/displays.h"
#include "graphics/imaging/video/panels.h"
#include "graphics/shading/parameter.h"
#ifdef __METAL_VERSION__
#include "graphics/effects/effect.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct effect_flat_panel {
    Display_view view MEANING("How the panel is looked at. Its Display_panel follows the record");
} effect_flat_panel;

static_assert(sizeof(effect_flat_panel) == 88U && alignof(effect_flat_panel) == 4U);

#ifdef __METAL_VERSION__

template <typename Level>
struct Panel_zones {
    uint2 count;
    Level level;

    auto get_width() const -> uint { return count.x; }

    auto get_height() const -> uint { return count.y; }

    auto read(const uint2 zone) const -> float4 { return float4(level(zone)); }
};

template <typename Level>
Panel_zones(uint2, Level) -> Panel_zones<Level>;

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const thread effect_flat_panel& record, const Layer_site<Layer> at) -> float4 {
    constexpr uint most_across = 4U;
    const Site site = at;
    const device Display_panel* const panel = site.items<Display_panel>();
    const Display_face face = panel->screen.face;
    const Display_backlight backlight = panel->backlight;
    const float2 size = face.size;
    const float2 inset = 0.5F * site.pixel / site.bounds.zw;
    const auto tap = [&](const float2 share) { return site.linear(at.clamped(site.bounds.xy + share * site.bounds.zw)).rgb; };
    const auto fold_taps = [&](const float2 center, const float2 extent, const auto start, const auto step) {
        const uint2 taps = uint2(metal::clamp(metal::ceil(0.25F * extent / inset), 1.0F, float(most_across)));
        const float count = float(taps.x * taps.y);
        return fold(Steps<most_across * most_across>(taps.x * taps.y), start, [&](const uint index, const auto held) {
            return step(held, tap(center + ((float2(index % taps.x, index / taps.x) + 0.5F) / float2(taps) - 0.5F) * extent) / count, count);
        });
    };
    const auto read = [&](const display::Wall_face shown, const display::Footprint cell, const bool) {
        return fold_taps(shown.place(cell.center), cell.extent / shown.span, float3(0.0F), [](const float3 held, const float3 light, const float) { return held + light; });
    };
    const auto level = [&](const uint2 zone) {
        const float2 count(backlight.columns, backlight.rows);
        const float2 seen = fold_taps((float2(zone) + 0.5F) / count, 1.0F / count, float2(0.0F), [](const float2 held, const float3 light, const float taps) {
            const float most = metal::max3(light.r, light.g, light.b);
            return float2(held.x + most, metal::max(held.y, taps * most));
        });
        return metal::mix(seen.x, seen.y, 0.75F);
    };
    const auto zones = [&](const float2 place) {
        const Panel_zones dimmed{uint2(backlight.columns, backlight.rows), level};
        return metal::all(dimmed.count > 0U) ? metal::saturate(bilinear(dimmed, place * float2(dimmed.count)).r) : 1.0F;
    };
    const auto glow = [&](const float2 point, const display::Wall_face shown) {
        const float2 share = shown.place(point + 0.5F * size);
        const float deviation = face.glass.thickness > 0.0F && face.glass.index > 1.0F ? M_SQRT1_2_F * display::halo_radius(face.glass) : 0.0F;
        const float2 spread = deviation / shown.span * site.bounds.zw;
        return metal::all(share == metal::saturate(share)) ? at.soft(site.bounds.xy + share * site.bounds.zw, metal::float2x2(float2(spread.x, 0.0F), float2(0.0F, spread.y))).rgb : float3(0.0F);
    };
    const auto surface = [](const float2) { return float3(1.0F); };
    const display::Mask mask{&panel->screen, display::No_tile{}};
    return site.shown(display::panel_seen(panel, record.view, site.texel(), site.extent() / site.pixel, mask, read, zones, glow, surface));
}

#endif
