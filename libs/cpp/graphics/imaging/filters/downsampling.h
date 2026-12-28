#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/textures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

PRESET float imaging_downsample_variance = 1.75F;

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Imaging_downsample {
    float restraint PARAMETER(parameter_unit_one,
        0.0F,
        1.0F,
        "Share of its own light by which a group of texels weighs less, 0 for the plain mean, 1 to weigh light L by 1 / (1 + L), so a single hot texel does not flicker");
} Imaging_downsample;

static_assert(sizeof(Imaging_downsample) == 4U && alignof(Imaging_downsample) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
template <typename Tap, typename Weight>
[[gnu::always_inline]] static inline auto restrained_mean(const Tap tap, const float2 position, const float2 spacing, const Weight response, const float outer = 2.0F) -> float4 {
    const auto at = [&](const float x, const float y) { return tap(position + float2(x, y) * spacing, 0.25F); };
    const auto group = [&](const metal::float2x4 sum, const float weight) { return sum * (weight * response(blur_average(sum))); };
    const auto middle = at(0.0F, 0.0F);
    const auto center = at(-1.0F, -1.0F) + at(1.0F, -1.0F) + at(-1.0F, 1.0F) + at(1.0F, 1.0F);
    const auto surrounded = [&] {
        const auto left = at(-outer, 0.0F) + middle;
        const auto right = at(outer, 0.0F) + middle;
        const auto row = [&](const float y) {
            const auto axis = at(0.0F, y);
            return group(left + at(-outer, y) + axis, 0.125F) + group(right + axis + at(outer, y), 0.125F);
        };
        return row(-outer) + row(outer);
    };
    return blur_average(group(center, 0.5F) + (outer > 0.0F ? surrounded() : group(middle * 4.0F, 0.5F)));
}

template <typename Map = Sample_identity>
[[gnu::always_inline]] static inline auto downsampled(
    const metal::texture2d<float, metal::access::sample> finer, const uint2 position, const uint2 extent, const Imaging_downsample settings, const Map map = {}) -> float4 {
    constexpr metal::sampler linear(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);
    const float2 scale = float2(texture_extent(finer)) / float2(extent);
    const float2 center = (float2(position) + 0.5F) * scale;
    const auto tap = [&](const float2 at, const float weight) { return weight * metal::float2x4(map(finer.sample(linear, at)), float4(1.0F)); };
    const auto response = [&](const float4 mean) { return 1.0F / metal::fma(settings.restraint, metal::max(rec709_luma(mean.rgb), 0.0F), 1.0F); };
    return metal::all(scale == 1.0F) ? map(finer.sample(linear, center)) : restrained_mean(tap, center, metal::select(float2(0.0F), 0.5F * scale, scale != 1.0F), response);
}
#endif
