#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/perceptual.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

enum { match_bins = 256U };

typedef struct Color_match_round {
    uint32_t round MEANING("Directions matched so far. The first starts from the picture as it is");
    uint32_t seed MEANING("Set of directions and sample places");
    float adaptation MEANING("Share of the difference closed along each direction, 0 to 1");
    float span MEANING("Oklab distance from gray the histograms reach");
    float clipping MEANING("Light at which a channel stops recording. Clipped pixels are left out, as their color is unknown");
} Color_match_round;

typedef struct Color_match {
    float strength MEANING("Share of the whole match applied");
    float tone MEANING("Share of light and contrast taken from the reference");
    float color MEANING("Share of cast and palette taken from the reference");
    float limit MEANING("Greatest change of any color as an Oklab distance, approached smoothly");
    float neutral_protection MEANING("Share of the color change kept off grays");
    float neutral_reach MEANING("Oklab chroma at which a color stops counting as gray");
    packed_float3 protected_color MEANING("Oklab color to leave alone, such as skin");
    float protected_reach MEANING("Oklab distance over which that color is left alone");
    float protection MEANING("Share of the change kept off that color");
} Color_match;

static_assert(sizeof(Color_match_round) == 20U && alignof(Color_match_round) == 4U);
static_assert(sizeof(Color_match) == 44U && alignof(Color_match) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
namespace color_matching {

static inline auto direction(const Color_match_round settings) -> float3 { return sample_sequence(uint2(0U), settings.round, settings.seed)(0U).sphere(); }

template <typename Cumulative>
static inline auto correction(const uint bin, const uint bins, const Cumulative cumulative) -> float {
    const float2 totals = cumulative(bins - 1U);
    const float place = (float(bin) + 0.5F) / float(bins);
    const auto moved = [&] {
        const float before = bin > 0U ? cumulative(bin - 1U).x : 0.0F;
        const float target = metal::min(0.5F * (before + cumulative(bin).x) * (totals.y / totals.x), totals.y);
        const uint found = partition_point(0U, bins - 1U, [&](const uint at) { return cumulative(at).y < target; });
        const float through = cumulative(found).y;
        const auto interpolated = [&] {
            const float below = found > 0U ? cumulative(found - 1U).y : 0.0F;
            return (float(found) + (target - below) / (through - below)) / float(bins);
        };
        const auto gap = [&] {
            const uint end = partition_point(found + 1U, bins, [&](const uint at) { return cumulative(at).y <= target; });
            return metal::clamp(place, target > 0.0F ? float(found + 1U) / float(bins) : 0.0F, float(end) / float(bins));
        };
        return through > target ? interpolated() : gap();
    };
    return metal::all(totals > 0.0F) ? moved() - place : 0.0F;
}

struct Displacement_lattice {
    metal::texture2d<float, metal::access::sample> values;
    uint side;

    Displacement_lattice(const metal::texture2d<float, metal::access::sample> stored)
        : values(stored), side(stored.get_height()) {}

    static auto node(const uint2 texel, const uint count) -> uint3 { return uint3(texel.x % count, texel.y, texel.x / count); }

    auto at(const int3 cell) const -> float3 { return values.read(uint2(cell.xy) + uint2(uint(cell.z) * side, 0U)).rgb; }

    auto operator()(const float3 rgb) const -> float3 {
        constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
        const float3 place = metal::powr(metal::saturate(rgb), 1.0F / 3.0F) * float(side - 1U);
        const float slice = metal::min(metal::floor(place.z), float(side - 2U));
        const auto sliced = [&](const float layer) { return values.sample(linear, place.xy + 0.5F + float2(layer * float(side), 0.0F)).rgb; };
        return metal::mix(sliced(slice), sliced(slice + 1.0F), place.z - slice);
    }
};

static inline auto matched(const float3 rgb, const float3 displacement, const Color_match settings) -> float3 {
    const float3 lab = rgb_to_oklab(rgb);
    const float chroma = metal::length(lab.yz) / settings.neutral_reach;
    const float gray = settings.neutral_protection / (1.0F + chroma * chroma);
    const float3 offset = (lab - float3(settings.protected_color)) / settings.protected_reach;
    const float held = settings.protection * metal::exp(-0.5F * metal::length_squared(offset));
    const float3 change = displacement * (settings.strength * (1.0F - held)) * float2(settings.tone, settings.color * (1.0F - gray)).xyy;
    const float excess = metal::length(change) / settings.limit;
    return oklab_to_rgb(lab + change / metal::sqrt(1.0F + excess * excess));
}

}
#endif
