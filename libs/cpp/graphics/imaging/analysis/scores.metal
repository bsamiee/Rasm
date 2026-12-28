#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "sorting.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint tap_rows = 1U << 6U;
constexpr constant uint tap_count = tap_rows * tap_rows;

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto counted(const float4 value) -> float4 { return metal::select(float4(0.0F), value, metal::isfinite(value)); }

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_score_samples(device uint2* const red [[buffer(0)]],
    device uint2* const green [[buffer(1)]],
    device uint2* const blue [[buffer(2)]],
    device uint2* const alpha [[buffer(3)]],
    metal::texture2d<float, metal::access::read> picture [[texture(0)]],
    constant uint2& samples [[buffer(4)]]) {
    const uint2 cell = grid_position();
    const uint2 extent = texture_extent(picture);
    const uint2 first = cell * extent / samples;
    const uint2 past = (cell + 1U) * extent / samples;
    const uint2 place = metal::min(first + uint2(unit_draws(cell.x, cell.y).xy * float2(past - first)), past - 1U);
    const float4 value = counted(picture.read(place));
    const uint index = cell.y * samples.x + cell.x;
    const auto keep = [&](device uint2* const lane, const float own) { lane[index] = uint2(ordered_float(own), index); };
    keep(red, value.r);
    keep(green, value.g);
    keep(blue, value.b);
    keep(alpha, value.a);
}

[[kernel]] void imaging_score_quantiles(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const device uint2* const red [[buffer(0)]],
    const device uint2* const green [[buffer(1)]],
    const device uint2* const blue [[buffer(2)]],
    const device uint2* const alpha [[buffer(3)]],
    constant uint& count [[buffer(4)]]) {
    const uint2 position = grid_position();
    const float below = normal_survival(-Normal_scores::score_at(float(position.x), output.get_width()));
    const float place = metal::clamp(below * float(count) - 0.5F, 0.0F, float(count - 1U));
    const uint lower = metal::min(uint(place), count - 1U);
    const uint upper = metal::min(lower + 1U, count - 1U);
    const auto held = [&](const device uint2* const lane) { return metal::mix(float_of(lane[lower].x), float_of(lane[upper].x), place - float(lower)); };
    output.write(float4(held(red), held(green), held(blue), held(alpha)), position);
}

[[kernel]] void imaging_score_values(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> quantiles [[texture(2)]]) {
    const uint2 position = grid_position();
    output.write(Normal_scores{quantiles}.scored(counted(picture.read(position))), position);
}

[[kernel]] void imaging_score_hidden(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> scores [[texture(1)]], const uint level [[threadgroup_position_in_grid]]) {
    const metal::float2x4 sums = fold_share<tap_count / least_lanes>(tap_count, Worker::active(), metal::float2x4(0.0F), [&](const uint index, const metal::float2x4 held) {
        const float2 place = (float2(uint2(index % tap_rows, index / tap_rows)) + unit_draws(index).xy) / float(tap_rows);
        const auto score = [&](const uint at) {
            const uint2 extent(scores.get_width(at), scores.get_height(at));
            return scores.read(metal::min(uint2(place * float2(extent)), extent - 1U), at);
        };
        const float4 whole = score(0U);
        const float4 apart = whole - score(level);
        return held + metal::float2x4(apart * apart, whole * whole);
    });
    const float4 hidden = metal::simd_sum(sums[0]);
    const float4 total = metal::simd_sum(sums[1]);
    metal::simd_is_first() ? output.write(metal::saturate(safe_div(hidden, total)), uint2(level, 0U)) : void();
}

[[kernel]] void imaging_score_means(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> quantiles [[texture(1)]],
    metal::texture2d<float, metal::access::read> hidden [[texture(2)]]) {
    const uint2 position = grid_position();
    const uint width = quantiles.get_width();
    const float own = Normal_scores::score_at(float(position.x), width);
    const auto averaged = [&] {
        const float4 sharpness = metal::rsqrt(metal::max(hidden.read(uint2(position.y, 0U)), 0x1p-20F));
        const metal::float2x4 first(quantiles.read(uint2(0U)), quantiles.read(uint2(0U)));
        return fold(Steps<uint(grid_longest_side)>(width - 1U), first, [&](const uint index, const metal::float2x4 held) {
            const float4 next = quantiles.read(uint2(index + 1U, 0U));
            const float4 above = normal_survival((Normal_scores::score_at(float(index) + 0.5F, width) - own) * sharpness);
            return metal::float2x4(held[0] + above * (next - held[1]), next);
        })[0];
    };
    output.write(position.y == 0U ? quantiles.read(position) : averaged(), position);
}
