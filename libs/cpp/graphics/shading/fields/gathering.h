#pragma once

#ifdef __METAL_VERSION__
#include "gradient_noise.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "repeats.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto gathered_draw(const float own, const float2 center, const float2 reach, const float coherence, const float2 period, const uint seed, const float opened = 0.0F) -> float {
    const auto grouped = [&] {
        const Lattice_repeat repeat = Lattice_repeat::fitted(period, reach);
        const Lattice<2> lattice = Lattice<2>::at(center / repeat.pitch, int2(repeat.count));
        const float2 between = metal::saturate((lattice.local - 0.5F) / metal::max(1.0F - opened, FLT_EPSILON) + 0.5F);
        const float2 share = metal::select(smootherstep(between), float2(0.0F), repeat.count == 1.0F);
        const float4 weights = float4(1.0F - share.y, 1.0F - share.y, share.y, share.y) * float4(1.0F - share.x, share.x, 1.0F - share.x, share.x);
        const float4 samples = lanes_of<4, float>([&](const int bit) { return normal_draws(lattice.neighbor<true>(int2(bit & 1, bit >> 1)), seed).x; });
        const float local = metal::dot(weights, samples) / metal::length(weights);
        const float independent = metal::sqrt(metal::max(1.0F - coherence * coherence, 0.0F)) * normal_quantile(own);
        return normal_survival(-(coherence * local + independent));
    };
    return metal::all(reach > 0.0F) && coherence > 0.0F ? grouped() : own;
}

#endif
