#pragma once

#include "../stage.h"

#ifdef __METAL_VERSION__

#include "../../shading/noise.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float farthest_deviation = 3.0F;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SELF_AFFINE]

static inline auto undulation(const Surface_location at, const float3 pitch, const uint seed) -> Dual<2> {
    return along(gradient_noise(seed).scaled(1.0F / pitch)(at), at) * (1.0F / noise_deviation);
}

static inline auto ruggedness(const Surface_location at, const float3 pitch, const float persistence, const uint seed) -> Dual<2> {
    constexpr float finest = 14.0F;
    const float octaves = metal::fmin(metal::fmax(-metal::log2((at * (1.0F / pitch)).footprint()), 0.0F), finest);
    const float kept = 1.0F - metal::powr(persistence, octaves + 1.0F);
    const float whole = kept * metal::sqrt((1.0F + persistence) / (1.0F - persistence)) / noise_deviation;
    return along(fbm(seed, {octaves, persistence, 2.0F}).scaled(1.0F / pitch)(at), at) * whole;
}

// --- [PROFILES]

template <typename Section>
static inline auto swept(const Section section, const Dual<2> across) -> Dual<2> {
    const float width = metal::max(metal::length(across.slope), FLT_MIN);
    const float3 level(section(across.value - 0.5F * width), section(across.value), section(across.value + 0.5F * width));
    const float bend = level.x - 2.0F * level.y + level.z;
    const Dual<2> mean = across.mapped((level.x + 4.0F * level.y + level.z) / 6.0F, (level.z - level.x) / width);
    return mean + Dual<2>(0.0F, 0.0F, metal::float2x2(0.0F), 0.0F, bend * bend);
}

static inline auto rounded(const float share, const float fullness) -> float { return 1.0F - metal::powr(metal::max(1.0F - metal::powr(share, fullness), 0.0F), 1.0F / fullness); }

#endif
