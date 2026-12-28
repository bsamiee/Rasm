#pragma once

#ifdef __METAL_VERSION__

#include "exposure.h"
#include "fronts.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/primitives.h"
#include "scene.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Pictures>
[[gnu::always_inline]] static inline auto drawn(const effect_transition_scene& scene, const effect_transition_container& settings, const Transition_location at, const Pictures pictures) -> float4 {
    const float4 rectangle = metal::mix(settings.from_rect, settings.to_rect, at.progress);
    const float2 meters = at.meters();
    const float2 extent = metal::max(rectangle.zw * meters, at.step());
    const float2 local = at.from(rectangle.xy);
    const float2 offset = local - 0.5F * extent;
    const float distance = Rounded_rectangle{0.5F * extent, float4(metal::mix(settings.from_radius, settings.to_radius, at.progress)), 1.0F}(offset.x, offset.y).distance;
    const float filled = shape_coverage(distance, at.step().x);
    const float4 shade = premultiply(settings.shadow, settings.shadow_feather > 0.0F ? blurred_coverage(distance / at.step().x, settings.shadow_feather / at.step().x) : 0.0F);
    const float2 widths = extent / meters;
    const float2 uv = 0.5F + (metal::saturate(local / extent) - 0.5F) * widths / metal::max(widths.x, widths.y);
    const auto shown = [&] {
        const float4 picture = crossed(scene, at, uv, uv, at.steps() * (1.0F / metal::max(widths.x, widths.y)), arrived(scene.camera.dissolve, at.progress, at.progress), pictures);
        return source_over(shade * picture.a, picture * filled);
    };
    return filled > 0.0F || shade.a > 0.0F ? shown() : float4(0.0F);
}

#endif
