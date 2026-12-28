#pragma once

#include "graphics/shading/color/transfers.h"
#include "graphics/shading/parameter.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/sequences.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Deband {
    float radius MEANING("Pixels over which a step between two codes is spread");
    float threshold MEANING("Relative contrast above which a step is an edge and stays");
    float dither MEANING("Grain added in steps of the code, 0 for none");
    float step MEANING("One step of the code the picture is stored in, as a share of its whole range: 1 / 255 for 8 bits, 1 / 1023 for 10");
} Deband;

typedef struct imaging_debanding {
    Deband deband;
    shading_transfer output MEANING("Curve from light to the code the picture is stored in. Contrast and grain are counted in that code. The linear one is for a picture that holds codes already");
} imaging_debanding;

static_assert(sizeof(Deband) == 16U && alignof(Deband) == 4U);
static_assert(sizeof(imaging_debanding) == 248U && alignof(imaging_debanding) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
template <typename Tap>
static inline auto debanded(const Tap tap, const float2 position, const int2 pixel, const Deband record) -> float4 {
    const float4 center = tap(position);
    const bool smooth = record.radius > 0.0F && record.threshold > 0.0F;
    const auto restored = [&] {
        const float coverage = association(center.a);
        const float3 base = center.rgb / coverage;
        const Sample_sequence draws = sample_sequence(uint2(pixel), 0U, 0U);
        const Steps<uint(FLT_MANT_DIG)> octaves(metal::max(metal::ceil(metal::log2(record.radius)), 1.0F));
        const auto leveled = [&](const uint step, const float3 held) {
            const uint octave = octaves.count - 1U - step;
            const float2 draw = draws(0U, octave + 1U).square;
            const float2 offset = record.radius * metal::exp2(-draw.y - float(octave)) * bearing(0.5F * M_PI_F * draw.x);
            const float2 turned(-offset.y, offset.x);
            const float4 mean = 0.25F * (tap(position + offset) + tap(position - offset) + tap(position + turned) + tap(position - turned));
            const float3 color = mean.rgb / metal::max(mean.a, FLT_MIN);
            const float3 change = metal::abs(color - base);
            const float contrast = metal::max(metal::max3(change.r, change.g, change.b), metal::abs(mean.a - center.a));
            return metal::mix(held, color, 1.0F - smootherstep(0.0F, record.threshold, contrast));
        };
        const float3 level = smooth ? fold(octaves, base, leveled) : base;
        const float grain = record.dither != 0.0F ? record.dither * record.step * triangular_quantile(draws(0U).scalar()) : 0.0F;
        return float4(metal::clamp(level + grain, metal::min(level, 0.0F), metal::max(level, 1.0F)) * coverage, center.a);
    };
    return center.a > 0.0F && (smooth || record.dither != 0.0F) ? restored() : center;
}
#endif
