#pragma once

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/effects/effect.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct effect_image {
    shading_color_encoding encoding MEANING("Form of the colors of the picture, premultiplied");
} effect_image;

typedef struct effect_fill {
    packed_float4 color MEANING("Linear Rec.709 and opacity");
    uint32_t numbers PARAMETER(parameter_unit_one, 0U, 1U, "1 to write the four numbers as they are, for a share, a radius or a height another pass reads");
} effect_fill;

static_assert(sizeof(effect_image) == 4U && alignof(effect_image) == 2U);
static_assert(sizeof(effect_fill) == 20U && alignof(effect_fill) == 4U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto drawn(const effect_image record, const Site at) -> float4 {
    const float2 cells = metal::rint(at.bounds.zw / at.pixel);
    const bool matched = metal::all(at.image.size() == cells) && at.contains(at.position);
    const float4 color = matched ? at.image.read(uint2(at.texel())) : at.image.sample(at.uv());
    return at.image.held() ? convert_display_encoding(color, record.encoding, at.encoding) : at.color;
}

static inline auto drawn(const effect_fill record, const Site at) -> float4 {
    const float4 color(record.color);
    return record.numbers != 0U ? color : at.shown(premultiply(color));
}

#endif
