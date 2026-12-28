#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

PRESET float imaging_downsample_variance = 1.75F;

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Imaging_downsample {
    float restraint PARAMETER(parameter_unit_one,
        0.0F,
        1.0F,
        "Share of its own light by which a read of four texels weighs less, 0 for the plain mean, which keeps the sum of the light, 1 to weigh light L by 1 / (1 + L), so a single hot texel does not "
        "flicker");
    uint32_t repeats PARAMETER(parameter_unit_one, 0, 1, "1 for a tile, which goes on from its far side past its border. 0 for a picture, which turns back there");
} Imaging_downsample;

static_assert(sizeof(Imaging_downsample) == 8U && alignof(Imaging_downsample) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline float imaging_downsample_level(const float deviation) {
    const float widened = deviation * deviation / (imaging_downsample_variance / 3.0F + 1.0F / 6.0F);
    return widened > 1.0F ? 0.5F * __builtin_log2f(widened) : 0.0F;
}

#ifdef __METAL_VERSION__
template <typename Tap, typename Weight>
[[gnu::always_inline]] static inline auto restrained_mean(const Tap tap, const float2 position, const float2 spacing, const Weight response, const float outer = 2.0F) -> float4 {
    const auto at = [&](const float x, const float y) { return tap(position + float2(x, y) * spacing, 0.25F); };
    const auto mean = [](const metal::float2x4 sum) { return safe_div(float4(sum[0]), float4(sum[1])); };
    const auto group = [&](const metal::float2x4 sum, const float weight) { return sum * (weight * response(mean(sum))); };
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
    return mean(group(center, 0.5F) + (outer > 0.0F ? surrounded() : group(middle * 4.0F, 0.5F)));
}

struct Halving_axis {
    float4 places;
    float4 shares;
    uint taps;
};

static inline auto halving_axis(const uint position, const uint finer, const uint coarser) -> Halving_axis {
    const auto halved = [&] {
        const uint odd = finer - 2U * coarser;
        const float3 area = float3(float(coarser - odd * position), float(coarser), float(odd * (position + 1U))) / float(finer);
        const float4 left(area.x, 2.0F - area.z, 1.0F + area.y + area.z, area.z);
        const float4 right(1.0F + area.x - area.z, 2.0F, 1.0F + area.z - area.x, 0.0F);
        return Halving_axis{float(2U * position) + float4(-1.5F, 0.5F, 2.5F, 4.5F) + right / (left + right + float4(0.0F, 0.0F, 0.0F, FLT_MIN)), 0.125F * (left + right), 3U + odd};
    };
    return finer == coarser ? Halving_axis{float4(float(position) + 0.5F), float4(1.0F), 1U} : halved();
}

template <typename Map = Sample_identity>
[[gnu::always_inline]] static inline auto downsampled(
    const metal::texture2d<float, metal::access::sample> finer, const uint2 position, const uint2 extent, const Imaging_downsample settings, const Map map = {}) -> float4 {
    constexpr metal::sampler mirrored(metal::coord::normalized, metal::filter::linear, metal::address::mirrored_repeat);
    constexpr metal::sampler repeated(metal::coord::normalized, metal::filter::linear, metal::address::repeat);
    const uint2 size = texture_extent(finer);
    const float2 texel = 1.0F / float2(size);
    const Halving_axis across = halving_axis(position.x, size.x, extent.x);
    const Halving_axis down = halving_axis(position.y, size.y, extent.y);
    const metal::float2x4 sum = fold(Steps<4U>(down.taps), metal::float2x4(0.0F), [&](const uint row, const metal::float2x4 above) {
        return fold(Steps<4U>(across.taps), above, [&](const uint column, const metal::float2x4 held) {
            const float2 place = texel * float2(across.places[column], down.places[row]);
            const float4 light = map(settings.repeats != 0U ? finer.sample(repeated, place) : finer.sample(mirrored, place));
            const float weight = across.shares[column] * down.shares[row] / metal::fma(settings.restraint, metal::max(luminance(light.rgb), 0.0F), 1.0F);
            return held + weight * metal::float2x4(light, float4(1.0F));
        });
    });
    return sum[0] / sum[1];
}
#endif
