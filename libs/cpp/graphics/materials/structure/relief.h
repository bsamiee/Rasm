#pragma once

#include "../stage.h"
#include "fractures.h"

#ifdef __METAL_VERSION__

#include "../../shading/noise.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float farthest_deviation = 3.0F;
constexpr constant float finest_relief = 1.0e-4F;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SELF_AFFINE]

static inline auto undulation(const Surface_location at, const float3 pitch, const uint seed) -> Dual<2> {
    return along(gradient_noise(seed).scaled(1.0F / pitch)(at), at) * (1.0F / noise_deviation);
}

static inline auto ruggedness(const Surface_location at, const float3 pitch, const float persistence, const uint seed) -> Dual<2> {
    constexpr Lattice_kernel kernel = lattice_quadratures[2];
    constexpr float steepness = (0.5F + kernel.falloff / 3.0F) / kernel.width;
    const Surface_location scaled = at * (1.0F / pitch);
    const float drawable = metal::max(metal::log2(metal::min3(pitch.x, pitch.y, pitch.z) / finest_relief), 0.0F);
    const float octaves = metal::clamp(-metal::log2(scaled.footprint()), 0.0F, drawable);
    const float lasting = persistence * persistence;
    const float growth = 4.0F * lasting;
    const float finer = safe_div(metal::powr(growth, drawable + 1.0F) - metal::powr(growth, octaves + 1.0F), growth - 1.0F, drawable - octaves);
    const float kept = 1.0F - metal::powr(persistence, octaves + 1.0F);
    const float whole = kept * metal::sqrt((1.0F + persistence) / (1.0F - persistence)) / noise_deviation;
    const Dual<2> drawn = along(fbm(seed, {octaves, persistence, 2.0F}).scaled(1.0F / pitch)(at), at) * whole;
    return drawn + scaled.hidden(2.0F * steepness * (1.0F - lasting) * finer);
}

static inline auto uneven(const float3 at, const float size, const float hurst, const float deviation, const float blur, const uint seed) -> float {
    const auto gathered = [&] {
        const float kept = metal::exp2(-2.0F * metal::max(hurst, 0x1p-6F));
        const float resolved = metal::clamp(metal::log2(size / metal::max(blur, FLT_MIN)), 0.0F, float(wander_octaves));
        const float finest = metal::fract(resolved);
        const float seen = 1.0F - metal::powr(kept, metal::floor(resolved)) * (1.0F - finest * finest * (1.0F - kept));
        const float visible = metal::sqrt(seen / (1.0F - metal::powr(kept, float(wander_octaves))));
        return lognormal(deviation * visible, safe_div(wander(at, size, hurst, 1.0F, blur, seed).standard().x, visible));
    };
    return deviation > 0.0F && size > 0.0F ? gathered() : 1.0F;
}

// --- [PROFILES]

template <typename Section>
static inline auto swept(const Section section, const Dual<2> across) -> Dual<2> {
    const float width = metal::max(metal::length(across.slope), FLT_MIN);
    const float3 level(section(across.value - 0.5F * width), section(across.value), section(across.value + 0.5F * width));
    const float bend = level.x - 2.0F * level.y + level.z;
    const Dual<2> mean = across.mapped((level.x + 4.0F * level.y + level.z) / 6.0F, (level.z - level.x) / width);
    return mean + Dual<2>(0.0F, 0.0F, metal::float2x2(0.0F), 0.0F, 4.0F / 3.0F * bend * bend);
}

static inline auto rounded(const float share, const float fullness) -> float { return 1.0F - metal::powr(metal::max(1.0F - metal::powr(share, fullness), 0.0F), 1.0F / fullness); }

#endif
