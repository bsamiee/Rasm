#pragma once

#include "../../shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Hatch_geometry {
    float turn;
    float duty;
    float phase;
    float filter_width;
} Hatch_geometry;

typedef struct Contours_parameters {
    metal_table_texture light;
    metal_table_texture above;
    metal_table_texture below;
    metal_table_texture burn;
    packed_float3 luminance;
    float step;
    float burn_stops;
    float saturation;
    float dim;
    float line_width;
    float zero_width;
    packed_float2 line_opacity;
    float hatch_pitch;
    float burn_opacity;
    Hatch_geometry hatch_geometry;
    float reference_light;
} Contours_parameters;

typedef struct Isolation_parameters {
    metal_table_texture mask;
    metal_table_texture outline;
    metal_table_texture hatch;
    packed_float3 luminance;
    float saturation;
    float dim;
    float line_width;
    float outline_opacity;
    float hatch_pitch;
    float hatch_opacity;
    float boundary;
    Hatch_geometry hatch_geometry;
} Isolation_parameters;

static_assert(sizeof(Hatch_geometry) == 16U && alignof(Hatch_geometry) == 4U);
static_assert(sizeof(Contours_parameters) == 104U && alignof(Contours_parameters) == 8U);
static_assert(sizeof(Isolation_parameters) == 80U && alignof(Isolation_parameters) == 8U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto hatch_coverage(const Hatch_geometry geometry, const float2 point, const float pitch) -> float {
    const auto covered = [&] {
        const float duty = metal::saturate(geometry.duty);
        const float2 normal = rotation(geometry.turn) * float2(1.0F);
        const float width = geometry.filter_width * metal::dot(metal::abs(normal), float2(1.0F)) / pitch;
        const auto filtered = [&] {
            const float span = metal::fract(width);
            const auto partial = [&] {
                const float phase = metal::fract(metal::fract(metal::dot(point, normal) / pitch) + geometry.phase);
                const float start = metal::fract(phase - metal::fract(width * 0.5F));
                const float before_wrap = metal::min(span, 1.0F - start);
                const float ink = metal::clamp(duty - start, 0.0F, before_wrap) + metal::min(span - before_wrap, duty);
                return width <= FLT_EPSILON ? float(phase < duty) : metal::saturate(duty + (ink - span * duty) / width);
            };
            return span != 0.0F || width == 0.0F ? partial() : duty;
        };
        return duty > 0.0F && duty < 1.0F && metal::isfinite(width) ? filtered() : duty;
    };
    return pitch > 0.0F ? covered() : 0.0F;
}

#endif
