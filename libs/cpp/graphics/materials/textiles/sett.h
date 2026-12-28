#pragma once

#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_sett_runs = 32, material_sett_dyes = 12 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_sett {
    uint8_t dyes PARAMETER(parameter_unit_one, 0, material_sett_dyes, "Dye of each run of yarns, 0 the yarn's own color")[material_sett_runs];
    uint16_t counts PARAMETER(parameter_unit_one, 0, 65535, "Yarns in each run")[material_sett_runs];
    uint32_t runs PARAMETER(parameter_unit_one, 0, material_sett_runs, "Runs in the order, 0 for one color");
    uint32_t mirrored PARAMETER(parameter_unit_one, 0, 1, "1 where the order turns back at its ends, as a tartan does");
} material_sett;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ORDERS]

static inline auto sett_yarns(const material_sett& sett) -> uint {
    return fold(Steps<material_sett_runs>(sett.runs), 0U, [&](const uint run, const uint sum) { return sum + sett.counts[run]; }) * (sett.mirrored != 0U ? 2U : 1U);
}

static inline auto sett_mean(const material_sett& sett, const uint yarns, const float3 own, const packed_float3 (&palette)[material_sett_dyes], const float2 ends) -> float3 {
    const auto ordered = [&](const float period) {
        const float2 turns = metal::floor(ends / period);
        const float2 inside = ends - period * turns;
        const float sides = sett.mirrored != 0U ? 2.0F : 1.0F;
        const auto summed = [&](const uint run, const float4 held) {
            const float count = float(sett.counts[run]);
            const auto reached = [&](const float start) { return metal::clamp(inside - start, 0.0F, count); };
            const float2 part = reached(held.w) + (sides - 1.0F) * reached(period - held.w - count);
            const uint dye = metal::min(uint(sett.dyes[run]), uint(material_sett_dyes));
            return float4(held.rgb + (sides * count * (turns.y - turns.x) + part.y - part.x) * (dye == 0U ? own : float3(palette[dye - 1U])), held.w + count);
        };
        return fold(Steps<material_sett_runs>(sett.runs), float4(0.0F), summed).rgb / (ends.y - ends.x);
    };
    return yarns > 0U ? ordered(float(yarns)) : own;
}

// --- [REPEATS]

static inline auto yarn_repeat(const uint first, const uint second) -> uint {
    const uint2 common = fold(Steps<32U>(), uint2(first, second), [](const uint, const uint2 held) { return uint2(held.y, held.x % held.y); }, [](const uint2 held) { return held.y > 0U; });
    const ulong common_period = ulong(first / common.x) * second;
    return second > 0U && common_period <= ulong(1U << 24U) ? uint(common_period) : first;
}

#endif
