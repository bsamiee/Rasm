#pragma once

#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Shape_layer {
    metal_packed_float3x2 frame;
    field_noise edge MEANING("Noise that tears the edge, in the lengths of the shape. It stands still, and its origin moves it");
    float band;
    float outline_offset;
    float outline_width;
    float roughness;
    uint32_t inverted;
} Shape_layer;

static_assert(sizeof(Shape_layer) == sizeof(field_noise) + 44U && alignof(Shape_layer) == 4U && __builtin_offsetof(Shape_layer, edge) == 24U
              && __builtin_offsetof(Shape_layer, band) == sizeof(field_noise) + 24U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto shape_coverages(const Shape_layer style, const Shape_sample<float> shape, const float growth) -> float2 {
    const auto coverage = [&](const float offset) { return shape_coverage(shape, offset + growth, style.band); };
    const float fill = coverage(0.0F);
    const float inner = style.outline_offset == 0.0F ? fill : coverage(style.outline_offset);
    return float2(fill, style.outline_width > 0.0F ? coverage(style.outline_offset + style.outline_width) - inner : 0.0F);
}

[[gnu::always_inline]] static inline auto shape_banded(const Shape_layer style, const Shape_sample<float> shape) -> bool {
    const float margin = metal::abs(style.roughness) + style.band * 0.5F;
    const float outer = style.outline_offset + style.outline_width;
    return style.roughness != 0.0F && shape.distance >= metal::min(style.outline_offset, 0.0F) - margin && shape.distance <= metal::max(outer, 0.0F) + margin;
}

[[gnu::always_inline]] static inline auto shape_coverages(const Shape_layer style, const Shape_sample<float> field, const float2 point, const float pixel, const uint key = 0U) -> float2 {
    const Shape_sample<float> shape = style.inverted != 0U ? shape_inverted(field) : field;
    const auto torn = [&] {
        const Field_site place(Surface_location{float3(point, 0.0F), float3(pixel, 0.0F, 0.0F), float3(0.0F, pixel, 0.0F)});
        return metal::saturate(with<&field_noise::seed>(style.edge, branch(style.edge.seed, key)).share(place).value);
    };
    return shape_coverages(style, shape, shape_banded(style, shape) ? -style.roughness * (2.0F * torn() - 1.0F) : 0.0F);
}

static inline auto shape_paint(const float2 coverage, const float4 fill, const float4 ink) -> float4 { return source_over(premultiply(fill, coverage.x), premultiply(ink, coverage.y)); }
#endif
