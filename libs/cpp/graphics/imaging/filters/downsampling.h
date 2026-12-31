#pragma once

#include "data/parameters/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

CONSTANT float imaging_downsample_variance = 1.75F;

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct imaging_downsample {
    float restraint PARAMETER(parameter_unit_one,
        0.0F,
        1.0F,
        "Share of its own light by which a read of four texels weighs less, 0 for the plain mean, which keeps the sum of the light, 1 to weigh light L by 1 / (1 + L), so a single hot texel does not "
        "flicker");
    uint32_t repeats PARAMETER(parameter_unit_one, 0, 3, "Axes along which it goes on from its far side past its border, 1 across, 2 down and 3 for a tile. Along the others it turns back there");
} imaging_downsample;

static_assert(sizeof(imaging_downsample) == 8U && alignof(imaging_downsample) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline float imaging_downsample_level(const float deviation) {
    const float widened = deviation * deviation / (imaging_downsample_variance / 3.0F + 1.0F / 6.0F);
    return widened > 1.0F ? 0.5F * __builtin_log2f(widened) : 0.0F;
}

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Map = Sample_identity>
[[gnu::always_inline]] static inline auto downsampled(
    const metal::texture2d<float, metal::access::sample> finer, const uint2 position, const uint2 extent, const imaging_downsample settings, const Map map = {}) -> float4 {
    struct Axis {
        float4 places;
        float4 shares;
        uint taps;
    };

    const uint2 size = texture_extent(finer);
    const auto past = [&](const uint axis) { return (settings.repeats & axis) != 0U ? shading_texture_wrap_periodic : shading_texture_wrap_mirror; };
    const auto along = [](const uint place, const uint pixels, const uint cells) {
        const auto halved = [&] {
            const uint odd = pixels - 2U * cells;
            const float3 area = float3(float(cells - odd * place), float(cells), float(odd * (place + 1U))) / float(pixels);
            const float4 left(area.x, 2.0F - area.z, 1.0F + area.y + area.z, area.z);
            const float4 right(1.0F + area.x - area.z, 2.0F, 1.0F + area.z - area.x, 0.0F);
            return Axis{float(2U * place) + float4(-1.5F, 0.5F, 2.5F, 4.5F) + right / (left + right + float4(0.0F, 0.0F, 0.0F, FLT_MIN)), 0.125F * (left + right), 3U + odd};
        };
        return pixels == cells ? Axis{float4(float(place) + 0.5F), float4(1.0F), 1U} : halved();
    };
    const Axis across = along(position.x, size.x, extent.x);
    const Axis down = along(position.y, size.y, extent.y);
    const metal::float2x4 sum = fold(Steps<4U>(down.taps), metal::float2x4(0.0F), [&](const uint row, const metal::float2x4 above) {
        return fold(Steps<4U>(across.taps), above, [&](const uint column, const metal::float2x4 held) {
            const float4 light = map(trilinear(finer, float2(across.places[column], down.places[row]), 0.0F, past(1U), past(2U)));
            const float weight = across.shares[column] * down.shares[row] / metal::fma(settings.restraint, metal::max(luminance(light.rgb), 0.0F), 1.0F);
            return held + weight * metal::float2x4(light, float4(1.0F));
        });
    });
    return sum[0] / sum[1];
}

#endif
