#include <metal_stdlib>

#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "kuwahara.h"
#include "region_mask.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float resolve_tone = 0.05F;
constexpr constant float resolve_contrast = 4.0F;
constexpr constant float least_agreement = 1e-4F;
constexpr constant float2 stroke_coherence(0.15F, 0.6F);
constexpr constant uint bristle_field = 0x42727368U;
constexpr constant float bristle_contrast = 0.54F / noise_deviation;

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto brush_finish(const metal::texture2d<float, metal::access::read> source, const float4 paint, const uint2 position, const Kuwahara_finish_parameters finish) -> float4 {
    const auto held = [&] {
        const auto tap = [&](const int2 offset) { return clamped(source, int2(position), offset).rgb; };
        const float3 across = tap(int2(1, 0)) - tap(int2(-1, 0));
        const float3 down = tap(int2(0, 1)) - tap(int2(0, -1));
        const float strength = 0.5F * metal::fast::length(float2(metal::fast::length(across), metal::fast::length(down)));
        const float hold = finish.high > finish.low ? metal::smoothstep(finish.low, finish.high, strength) : float(strength >= finish.low);
        return metal::mix(paint, source.read(position), finish.hold * hold);
    };
    const float4 picture = finish.hold > 0.0F ? held() : paint;
    const Canvas_weave_parameters weave = finish.weave;
    const float2 pitch = finish.pitch * float2(1.0F, weave.pitch_ratio);
    const float narrow = metal::min(pitch.x, pitch.y);
    const auto woven = [&] {
        const uint seed = as_type<uint>(weave.seed);
        const float2 grid = (rotation(-weave.rotation) * shading::sample_position(position)) / pitch;
        const int2 yarn = int2(metal::floor(grid));
        const float2 cell = metal::fract(grid) - 0.5F;
        const float2 draws = float2(unit_draws(int4(yarn.x, yarn.y >> 2, 0, 0), seed ^ 0x4C696E65U).x, unit_draws(int4(yarn.x >> 2, yarn.y, 0, 0), seed ^ 0x57656674U).x);
        const float2 slub = metal::fma(float2(weave.slub), 2.0F * draws - 1.0F, float2(1.0F));
        const float tooth = unit_draws(int4(yarn, 0, 0), seed ^ 0x546F6F74U).x - 0.5F;
        const float2 slope = metal::sinpi(2.0F * cell) * metal::cospi(cell.yx) * slub;
        const float2 facing = ((yarn.x + yarn.y) & 1) != 0 ? slope : slope.yx;
        const float strands = metal::dot(facing, float2(weave.raised_yarn, weave.recessed_yarn)) + weave.tooth * tooth;
        const float ripple = finish.relief * metal::smoothstep(2.0F, 4.0F, narrow) * strands;
        return float4(picture.rgb * metal::fast::exp2(ripple), picture.a);
    };
    return finish.relief > 0.0F && narrow > 2.0F ? woven() : picture;
}

inline auto flattened(const metal::texture2d<float, metal::access::read> source, const Region_mask regions, const uint2 position, const Orientation flow, const float2 stated, const float sharpness)
    -> float4 {
    const float4 pixel = source.read(position);
    const float3 straight = unpremultiply(pixel).rgb;
    const uint owner = regions(int2(position));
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
                return regions(at) == owner ? clamped(source, at) : float4(0.0F);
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

[[kernel]] void kuwahara_sectors(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> structure [[texture(2)]],
    metal::texture2d<float, metal::access::read> numbers [[texture(3), function_constant(region_numbers)]],
    metal::texture2d<uint, metal::access::read> labels [[texture(3), function_constant(region_labels)]],
    constant Kuwahara_sectors_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 uv = shading::sample_position(position) / float2(texture_extent(output));
    const float radius = varied(parameters.radius, uv);
    const Region_mask regions{numbers, labels};
    const Orientation flow = parameters.eccentricity != 0.0F ? Orientation::of(structure.read(position).xyz) : Orientation{float2(1.0F, 0.0F), 0.0F};
    const float stretch = 1.0F + parameters.eccentricity * flow.coherence;
    const float4 paint = flattened(source, regions, position, flow, float2(radius * stretch, radius / stretch), parameters.sharpness);
    output.write(brush_finish(source, paint, position, parameters.finish), position);
}

[[kernel]] void brush_resolve(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> paint [[texture(2)]],
    metal::texture2d<float> structure [[texture(3)]],
    constant Brush_resolve_parameters& brush [[buffer(0)]]) {
    constexpr metal::sampler flow_sampler(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_edge);
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(output));
    const float4 pixel = source.read(position);
    const float2 center = shading::sample_position(position);
    const auto grain = [&](const float2 point) __attribute__((always_inline)) { return gradient_noise(point / brush.bristle, bristle_field); };

    struct Trace {
        Streamline path;
        float2 grain;
    };

    const auto relief = [&] {
        const auto flow = [&](const float2 point) { return Orientation::of(structure.sample(flow_sampler, point / extent).xyz); };
        const Orientation form = flow(center);
        const float length = metal::min(brush.length, float(brush_trace_steps) * brush.bristle);
        const float start = grain(center);
        const auto traced = [&](const float side) {
            return fold(Steps<brush_trace_steps>(metal::ceil(length / brush.bristle)), Trace{{center, side * form.along}, float2(start, 0.0F)}, [&](const uint step, const Trace held) {
                const float reach = metal::min(brush.bristle, length - float(step) * brush.bristle);
                const float2 point = held.path.ahead(reach);
                const float sampled = grain(point);
                return Trace{held.path.turned(reach, flow(point)), float2(sampled, metal::fma(reach, held.grain.x + sampled, held.grain.y))};
            }).grain.y;
        };
        const float mean = (traced(1.0F) + traced(-1.0F)) / (4.0F * length);
        return metal::exp2(0.5F * brush.impasto * metal::smoothstep(stroke_coherence.x, stroke_coherence.y, form.coherence) * metal::clamp(bristle_contrast * mean, -1.0F, 1.0F));
    };
    const auto painted = [&] {
        const float gain = brush.impasto > 0.0F && brush.length > 0.0F && brush.bristle >= 1.0F ? relief() : 1.0F;
        const float4 color = widened(paint, pixel, center * float2(texture_extent(paint)) / extent - 0.5F);
        return brush_finish(source, float4(gain * color.rgb, color.a), position, brush.finish);
    };
    output.write(pixel.a > 0.0F ? painted() : pixel, position);
}

[[kernel]] void imaging_kuwahara_flatten(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float> form [[texture(2)]],
    metal::texture2d<float, metal::access::read> radii [[texture(3)]],
    metal::texture2d<float, metal::access::read> numbers [[texture(4), function_constant(region_numbers)]],
    metal::texture2d<uint, metal::access::read> labels [[texture(4), function_constant(region_labels)]],
    const constant imaging_kuwahara& record [[buffer(0)]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_edge);
    const uint2 at = grid_position();
    const float2 extent = float2(texture_extent(output));
    const float2 place = shading::sample_position(at) / extent;
    const float side = metal::min(extent.x, extent.y);
    const float share = metal::is_null_texture(radii) ? 1.0F : metal::mix(record.least, 1.0F, coverage_read(radii, place));
    const Kuwahara_brush brush{record.radius * share * side, record.sharpness, record.eccentricity, record.uniformity * side};
    const Orientation flow = metal::is_null_texture(form) ? Orientation{float2(1.0F, 0.0F), 0.0F} : Orientation::of(form.sample(smooth, place).xyz);
    output.write(flattened(picture, Region_mask{numbers, labels}, at, flow, brush.reach(flow), record.sharpness), at);
}

[[kernel]] void imaging_kuwahara_widen(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> flat [[texture(2)]],
    const constant imaging_kuwahara& record [[buffer(0)]]) {
    const uint2 at = grid_position();
    const float4 pixel = picture.read(at);
    const auto finished = [&] {
        const float2 place = shading::sample_position(at) * float2(texture_extent(flat)) / float2(texture_extent(output)) - 0.5F;
        const Kuwahara_finish_parameters kept{record.hold, record.faintest, record.strongest, 0.0F, 0.0F, {}};
        return brush_finish(picture, widened(flat, pixel, place), at, kept);
    };
    output.write(pixel.a > 0.0F ? finished() : pixel, at);
}
