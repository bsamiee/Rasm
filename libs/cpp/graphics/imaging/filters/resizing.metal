#include <metal_stdlib>

#include "graphics/imaging/pixel_format.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "resizing.hpp"

// --- [VALUES] --------------------------------------------------------------------------

constant uint resizing_filter [[function_constant(resizing_constant_filter)]];
constant bool reads_color [[function_constant(resizing_constant_reads_color)]];
constant bool writes_color [[function_constant(resizing_constant_writes_color)]];
constexpr constant uint most_taps = 2U * uint(metal_sampling_limit_reach) * uint(pixel_maximum_texture_side) + 2U;

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Resampler {
    imaging_resampling shape;
    float breadth;
    float place;

    auto cubic(const float x) const -> float {
        const float2 bend(shape.softness, shape.overshoot);
        const float near = metal::fma(metal::fma(12.0F - metal::dot(bend, float2(9.0F, 6.0F)), x, metal::dot(bend, float2(12.0F, 6.0F)) - 18.0F), x * x, 6.0F - 2.0F * bend.x);
        const float far = metal::fma(metal::fma(metal::fma(-metal::dot(bend, float2(1.0F, 6.0F)), x, metal::dot(bend, float2(6.0F, 30.0F))), x, -metal::dot(bend, float2(12.0F, 48.0F))),
            x,
            metal::dot(bend, float2(8.0F, 24.0F)));
        return x < 1.0F ? near : x < 2.0F ? far : 0.0F;
    }

    auto weight(const float tap) const -> float {
        const float away = tap + 0.5F - place;
        const float span = metal::abs(away) / metal::max(breadth, 1.0F);
        switch (imaging_resampling_filter(resizing_filter)) {
        case imaging_resampling_filter_box:
            return metal::max(metal::min(away, 0.5F * (breadth - 1.0F)) - metal::max(away, 0.5F * (1.0F - breadth)) + 1.0F, 0.0F);
        case imaging_resampling_filter_nearest:
            return 1.0F;
        case imaging_resampling_filter_linear:
            return metal::max(1.0F - span, 0.0F);
        case imaging_resampling_filter_cubic:
            return cubic(span);
        case imaging_resampling_filter_lanczos:
            return span < float(shape.lobes) ? sinc(span) * sinc(span / float(shape.lobes)) : 0.0F;
        }
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_resize(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> picture [[texture(1)]], constant Resized_axis& stated [[buffer(0)]]) {
    const Resized_axis axis = stated;
    const uint2 position = grid_position();
    const uint2 along(1U - axis.upright, axis.upright);
    const uint pixel = axis.origin + position[axis.upright];
    const ulong steps = 2UL * axis.whole;
    const ulong middle = (2UL * (axis.mirrored != 0U ? axis.whole - 1U - pixel : pixel) + 1UL) * axis.texels;
    const int center = int(middle / steps);
    const Resampler resampler{axis.shape, float(axis.texels) / float(axis.whole), float(middle % steps) / float(steps)};
    const float reach = resampling_reach(axis.shape, resampler.breadth);
    const int last = int(texture_extent(picture)[axis.upright ^ axis.transposed]) - 1;
    const int first = int(metal::floor(resampler.place - reach));
    const auto light = [&](const int tap) {
        const int at = wrapped_index(axis.beyond, center + tap, int(axis.texels));
        const auto read = [&] {
            const uint2 place = position * along.yx + uint(metal::clamp(axis.first + at, 0, last)) * along;
            return picture.read(axis.transposed != 0U ? place.yx : place);
        };
        const float4 texel = at >= 0 ? read() : float4(0.0F);
        const float4 color = reads_color ? display_decoded(texel, axis.pixels) : texel;
        return !reads_color || color.a > 0.0F ? color : float4(0.0F);
    };
    const Steps<most_taps> taps(uint(int(metal::floor(resampler.place + reach)) + 1 - first));
    const metal::float2x4 sum = fold(taps, metal::float2x4(0.0F), [&](const uint index, const metal::float2x4 held) {
        const int tap = first + int(index);
        const float weight = resampler.weight(float(tap));
        return weight != 0.0F ? held + weight * metal::float2x4(light(tap), float4(1.0F)) : held;
    });
    const float4 mean = sum[0] / sum[1];
    output.write(writes_color ? display_encoded(mean * safe_div(metal::saturate(mean.a), mean.a, 1.0F), axis.pixels) : mean, position);
}
