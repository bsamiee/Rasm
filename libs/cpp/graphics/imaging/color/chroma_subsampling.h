#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Color_planes_limit : uint32_t { color_planes_limit_ratio = 4U } Color_planes_limit;

typedef struct Color_planes {
    float red PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of red in luma, 0.2126 for high definition and 0.2627 for BT.2020");
    float blue PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of blue in luma, 0.0722 and 0.0593");
    float black MEANING("Stored luma of black, 16 / 255 in 8 bits of narrow range");
    float white MEANING("Stored luma of white, 235 / 255 in 8 bits of narrow range");
    float neutral MEANING("Stored color difference of a gray, 128 / 255 in 8 bits");
    float reach MEANING("Stored distance from there to the strongest color, 112 / 255 in 8 bits of narrow range");
    packed_float2 site PARAMETER(parameter_unit_one,
        0.0F,
        1.0F,
        "Place of a color sample among the pixels it stands for, 0 on the first, 1 on the last, across and down. MPEG-2 and H.264 place it at 0 across and one half down");

#ifdef __METAL_VERSION__
    auto joined(const float luma, const float2 chroma) const -> float3 {
        const float y = (luma - black) / (white - black);
        const float2 difference = (chroma - neutral) / reach;
        const float r = y + difference.y * (1.0F - red);
        const float b = y + difference.x * (1.0F - blue);
        return float3(r, (y - red * r - blue * b) / (1.0F - red - blue), b);
    }

    auto split(const float3 code) const -> float3 {
        const float y = metal::dot(code, float3(red, 1.0F - red - blue, blue));
        return float3(metal::mix(black, white, y), neutral + reach * (code.br - y) / (1.0F - float2(blue, red)));
    }
#endif
} Color_planes;

static_assert(sizeof(Color_planes) == 32U && alignof(Color_planes) == 4U);
