#pragma once

#ifdef __METAL_VERSION__

#include "exposure.h"
#include "fronts.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/lobes.h"
#include "scene.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

struct Funnel_section {
    float center;
    float width;
};

struct Funnel_sample {
    float2 point;
    float2 scale;
};

template <typename Profile>
static inline auto funnel_source(const float2 point, const float2 ends, const float source_center, const Profile profile) -> Funnel_sample {
    const float height = metal::max(ends.y - ends.x, 1e-4F);
    const float along = (point.y - ends.x) / height;
    const Funnel_section section = profile(along);
    const float width = metal::max(section.width, 1e-3F);
    return {float2(source_center + (point.x - section.center) / width, along), float2(width, height)};
}

static inline auto funneled(const effect_transition_genie& genie, const float2 uv, const float progress) -> Funnel_sample {
    const bool sideways = genie.edge == effect_transition_edge_left || genie.edge == effect_transition_edge_right;
    const bool mirrored = genie.edge == effect_transition_edge_top || genie.edge == effect_transition_edge_left;
    const auto turned = [&](const float2 place) { return metal::select(place, place.yx, sideways); };
    const auto flipped = [&](const float2 place) { return float2(place.x, mirrored ? 1.0F - place.y : place.y); };
    const auto passed = [&](const float2 range) { return range.x < range.y ? metal::smoothstep(range.x, range.y, progress) : metal::step(range.x, progress); };
    const float4 into(genie.into);
    const float2 low = flipped(turned(into.xy));
    const float2 high = flipped(turned(into.xy + into.zw));
    const float2 phases(passed(genie.near), passed(genie.far));
    const float2 ends = metal::mix(float2(0.0F, 1.0F), float2(metal::max(low.y, high.y)), phases.yx);
    const Funnel_sample source = funnel_source(flipped(turned(uv)), ends, 0.5F, [&](const float along) -> Funnel_section {
        const float share = phases.x * (0.5F - 0.5F * metal::cospi(metal::saturate(along)));
        return {metal::mix(0.5F, 0.5F * (low.x + high.x), share), metal::mix(1.0F, high.x - low.x, share)};
    });
    return {turned(flipped(source.point)), turned(source.scale)};
}

template <typename Pictures>
[[gnu::always_inline]] static inline auto drawn(const effect_transition_scene& scene, const effect_transition_genie& settings, const Transition_location at, const Pictures pictures) -> float4 {
    const Funnel_sample source = funneled(settings, at.uv, at.progress);
    const auto beside = [&](const float2 pixels) { return funneled(settings, at.beside(pixels).uv, at.progress).point - source.point; };
    const float held = framed(source.point, source.scale * at.extent / at.pixel) * (1.0F - left(scene.camera.dissolve, at.progress));
    const metal::float2x2 steps(beside(float2(1.0F, 0.0F)), beside(float2(0.0F, 1.0F)));
    const Sheet_layer sheet = held > 0.0F ? sheet_layer(scene, at, metal::saturate(source.point), steps, {.opacity = held}, pictures) : Sheet_layer{};
    return sheet.open() ? sheet.over(bared(scene, at, pictures.second(at.uv + sheet.beyond), 0.0F)) : sheet.color;
}

#endif
