#pragma once

#include "primitives.h"
#ifdef __METAL_VERSION__
#include "sampling.h"
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct metal_varying_parameters {
    metal_table_texture coverage;
    float value;
    float least;
} metal_varying_parameters;

static_assert(sizeof(metal_varying_parameters) == 16U && alignof(metal_varying_parameters) == 8U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto coverage_read(const metal_table_texture plane, const float2 uv) -> float {
    const float2 point = metal::saturate(uv) * float2(texture_extent(plane));
    return metal::saturate(bilinear(plane, point, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp).r);
}

static inline auto varied(const float value, const float least, const float coverage) -> float { return value * metal::fma(1.0F - coverage, least, coverage); }

static inline auto varying_maximum(const metal_varying_parameters number) -> float { return metal::max(number.value, number.value * number.least); }

static inline auto varied(const metal_varying_parameters number, const float2 uv) -> float {
    const bool fixed = number.value == 0.0F || number.least == 1.0F || metal::is_null_texture(number.coverage);
    return fixed ? number.value : varied(number.value, number.least, coverage_read(number.coverage, uv));
}

static inline auto varied_across(const float2 extent) {
    const float side = metal::max(metal::min(extent.x, extent.y), 0.0F);
    return [scale = side / metal::max(extent, FLT_MIN)](const metal_varying_parameters number, const float2 point) __attribute__((always_inline)) { return varied(number, point * scale + 0.5F); };
}
#endif
