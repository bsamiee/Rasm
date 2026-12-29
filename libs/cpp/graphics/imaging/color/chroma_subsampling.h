#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#else
#include <stdint.h>
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_color_planes_limit : uint32_t { imaging_color_planes_limit_ratio = 4U } imaging_color_planes_limit;

typedef struct imaging_color_planes {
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
    auto reaches() const -> float2 { return reach / (1.0F - float2(blue, red)); }

    auto joined(const float luma, const float2 chroma) const -> float3 { return component_code(float3((luma - black) / (white - black), (chroma - neutral) / reaches()), float2(red, blue)); }

    auto split(const float3 code) const -> float3 {
        const float3 signal = component_signal(code, float2(red, blue));
        return float3(metal::mix(black, white, signal.x), neutral + reaches() * signal.yz);
    }
#endif
} imaging_color_planes;

static_assert(sizeof(imaging_color_planes) == 32U && alignof(imaging_color_planes) == 4U);
