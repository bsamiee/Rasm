#include <metal_stdlib>

#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "kuwahara.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float resolve_tone = 0.05F;
constexpr constant float resolve_contrast = 4.0F;
constexpr constant float least_agreement = 1e-4F;

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto edge_strength(const metal::texture2d<float, metal::access::read> picture, const int2 at) -> float {
    const auto tap = [&](const int2 offset) { return clamped(picture, at, offset).rgb; };
    const float3 across = tap(int2(1, 0)) - tap(int2(-1, 0));
    const float3 down = tap(int2(0, 1)) - tap(int2(0, -1));
    return 0.5F * metal::fast::length(float2(metal::fast::length(across), metal::fast::length(down)));
}

template <typename Same_region>
inline auto flattened(
    const metal::texture2d<float, metal::access::read> source, const Same_region same_region, const uint2 position, const Orientation flow, const float2 stated, const float sharpness) -> float4 {
    const float4 pixel = source.read(position);
    const float3 straight = unpremultiply(pixel).rgb;
    const float stride = metal::max(metal::ceil(metal::max(stated.x, stated.y) / float(kuwahara_reach)), 1.0F);
    const auto filtered = [&] {
        const float2 radii = stated / stride;
        const metal::float2x2 axes(flow.along / radii.x, float2(-flow.along.y, flow.along.x) / radii.y);
        const metal::float2x2 form = axes * metal::transpose(axes);
        const float determinant = 1.0F / (radii.x * radii.x * radii.y * radii.y);
        const float feather = metal::saturate(metal::abs(radii.x - radii.y));
        const float padding = 0.5F * metal::sqrt(metal::max(metal::length_squared(float2(1.0F) * axes), metal::length_squared(float2(1.0F, -1.0F) * axes)));
        const float support = 1.0F + (feather > 0.0F ? padding : 0.0F);
        const int2 bound = int2(metal::floor(float2(metal::length(radii * flow.along), metal::length(radii * flow.along.yx)) + 0.5F));
        const Brush_reader read{
            [&](const float2 offset) __attribute__((always_inline)) {
                const int2 at = int2(position) + int(stride) * int2(offset);
                return same_region(at) ? clamped(source, at) : float4(0.0F);
            },
            pixel,
            straight
        };
        const auto sectors = fold(Steps<kuwahara_reach + 1U>(uint(bound.y + 1)), read.start(), [&](const uint row, const Brush_sectors held) {
            const float down = float(row);
            const float reach = metal::sqrt(metal::max(metal::fma(-determinant * down, down, support * support * form[0].x), 0.0F));
            const float2 ends = (float2(-reach, reach) - form[0].y * down) / form[0].x;
            const int2 span = metal::clamp(int2(float2(metal::ceil(ends.x), metal::floor(ends.y))), -bound.x, bound.x);
            const int first = row == 0U ? 1 : span.x;
            return fold(Steps<2U * kuwahara_reach + 1U>(uint(metal::max(0, span.y - first + 1))), held, [&](const uint column, const Brush_sectors sum) {
                const int2 at(first + int(column), int(row));
                const float2 disk = float2(at) * axes;
                const float distance = metal::length(disk);
                const float2 slope = metal::abs(axes * disk);
                const float soft = metal::saturate(0.5F + safe_div((1.0F - distance) * distance, slope.x + slope.y));
                const float coverage = metal::mix(float(distance <= 1.0F), soft, feather);
                return coverage > 0.0F ? sum.with(coverage * Brush_sectors::weights(disk), read(float2(at))) : sum;
            });
        });
        return sectors.flattened(pixel, straight, sharpness);
    };
    return pixel.a > 0.0F && metal::max(stated.x, stated.y) > 0.5F ? filtered() : pixel;
}

inline auto widened(const metal::texture2d<float, metal::access::read> paint, const float4 pixel, const float2 at) -> float4 {
    const float3 straight = unpremultiply(pixel).rgb;
    const float2 corner = metal::floor(at);
    const float2 blend = at - corner;
    const float tone = resolve_tone + metal::max(metal::dot(straight, float3(1.0F / 3.0F)), 0.0F);
    const auto agreed = [&](const float4 stored, const float share) __attribute__((always_inline)) {
        const float4 color = unpremultiply(stored);
        const float agreement = metal::exp(-resolve_contrast * metal::length_squared((color.rgb - straight) / tone)) + least_agreement;
        return float4(color.rgb, 1.0F) * (share * color.a * agreement);
    };
    const auto row = [&](const int down, const float share) {
        const auto [left, right] = clamped_pair<2, 1>(paint, int2(corner), int2(0, down));
        return agreed(left, (1.0F - blend.x) * share) + agreed(right, blend.x * share);
    };
    const float4 sum = row(0, 1.0F - blend.y) + row(1, blend.y);
    return float4(safe_div(sum.rgb, float3(sum.a), straight) * pixel.a, pixel.a);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_kuwahara_flatten(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float> form [[texture(2)]],
    metal::texture2d<float, metal::access::read> radii [[texture(3)]],
    metal::texture2d<uint, metal::access::read> labels [[texture(4)]],
    metal::texture2d<float, metal::access::read> numbers [[texture(5)]],
    const constant imaging_kuwahara& stated [[buffer(0)]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_edge);
    const uint2 at = grid_position();
    const float2 extent = float2(texture_extent(output));
    const float2 place = shading::sample_position(at) / extent;
    const float side = metal::min(extent.x, extent.y);
    const imaging_kuwahara record = stated;
    const imaging_kuwahara brush = record.scaled(side, metal::is_null_texture(radii) ? 1.0F : metal::mix(record.least, 1.0F, coverage_read(radii, place)));
    const auto labeled = same_chart(labels, at);
    const auto numbered = same_chart(numbers, at);
    const auto same_region = [&](const int2 beside) __attribute__((always_inline)) {
        const uint2 held = uint2(metal::clamp(beside, int2(0), int2(extent) - 1));
        return labeled(held) && numbered(held);
    };
    const Orientation flow = metal::is_null_texture(form) ? Orientation{float2(1.0F, 0.0F), 0.0F} : Orientation::of(form.sample(smooth, place).xyz);
    output.write(flattened(picture, same_region, at, flow, brush.reach(flow), brush.sharpness), at);
}

[[kernel]] void imaging_kuwahara_widen(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> flat [[texture(2)]],
    const constant imaging_kuwahara& record [[buffer(0)]]) {
    const uint2 at = grid_position();
    const float4 pixel = picture.read(at);
    const auto finished = [&] {
        const float2 place = shading::sample_position(at) * float2(texture_extent(flat)) / float2(texture_extent(output)) - 0.5F;
        const float4 paint = widened(flat, pixel, place);
        const auto held = [&] {
            const float strength = edge_strength(picture, int2(at));
            const float share = record.strongest > record.faintest ? metal::smoothstep(record.faintest, record.strongest, strength) : float(strength >= record.faintest);
            return metal::mix(paint, pixel, record.hold * share);
        };
        return record.hold > 0.0F ? held() : paint;
    };
    output.write(pixel.a > 0.0F ? finished() : pixel, at);
}
