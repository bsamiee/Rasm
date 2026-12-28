#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "optical_flow.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [FLOW_ESTIMATION]

[[kernel]] void imaging_flow_match(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> reference [[texture(1)]],
    metal::texture2d<float> target [[texture(2)]],
    metal::texture2d<float> coarse [[texture(3)]],
    constant Imaging_flow& settings [[buffer(0)]]) {
    const uint2 id = grid_position();
    output.write(flow_matching::matched(reference, target, coarse, settings, id), id);
}

[[kernel]] void imaging_flow_cut(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> forward [[texture(1)]],
    metal::texture2d<float> backward [[texture(2)]],
    metal::texture2d<float, metal::access::read> picture [[texture(3)]],
    constant Imaging_flow& settings [[buffer(0)]]) {
    constexpr uint most_side = 64U;
    constexpr float least_textured = 1.0F / 64.0F;
    const uint2 extent = texture_extent(picture);
    const uint2 points = metal::min(extent, most_side);
    const uint count = points.x * points.y;
    const float2 sums = metal::simd_sum(fold_share<most_side * most_side>(count, Worker::active(), float2(0.0F), [&](const uint index, const float2 held) {
        const uint2 at = (2U * uint2(index % points.x, index / points.x) + 1U) * extent / (2U * points);
        const auto light = [&](const int2 offset) { return metal::sqrt(metal::max(clamped(picture, int2(at), offset).rgb, 0.0F)); };
        const int2 right(1, 0);
        const float steepness = 0.25F * (metal::length_squared(light(right) - light(-right)) + metal::length_squared(light(right.yx) - light(-right.yx)));
        const float textured = steepness / (steepness + settings.contrast * settings.contrast);
        return held + textured * float2(flow_matching::agreement(forward, backward, settings, at), 1.0F);
    }));
    const bool cut = sums.y > least_textured * float(count) && sums.x < settings.cut * sums.y;
    metal::simd_is_first() ? output.write(float4(float(cut)), uint2(0U)) : void();
}

[[kernel]] void imaging_flow_agreement(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> forward [[texture(1)]],
    metal::texture2d<float> backward [[texture(2)]],
    metal::texture2d<float, metal::access::read> cut [[texture(3)]],
    constant Imaging_flow& settings [[buffer(0)]]) {
    const uint2 id = grid_position();
    const float confidence = read_or(cut, uint2(0U), float4(0.0F)).r > 0.0F ? -1.0F : flow_matching::agreement(forward, backward, settings, id);
    output.write(float4(forward.read(id).xy, confidence, 0.0F), id);
}

// --- [FRAME_INTERPOLATION]

[[kernel]] void imaging_fastest_motion(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> motion [[texture(1)]],
    constant uint& tile [[buffer(0)]],
    const uint2 group [[dispatch_threads_per_threadgroup]],
    const uint lane [[thread_index_in_simdgroup]]) {
    const uint2 place = grid_position() / group;
    const uint2 extent = texture_extent(motion);
    const float3 held = fold_share<uint(imaging_flow_most_tile) * uint(imaging_flow_most_tile)>(tile * tile, Worker::active(), float3(0.0F), [&](const uint index, const float3 fastest) {
        const uint2 at = place * tile + uint2(index % tile, index / tile);
        const float3 candidate = metal::all(at < extent) ? motion.read(at).xyz : float3(0.0F);
        return candidate.z > 0.0F && metal::length_squared(candidate.xy) > metal::length_squared(fastest.xy) ? candidate : fastest;
    });
    const float speed = metal::length_squared(held.xy);
    const float3 fastest = metal::simd_shuffle(held, ushort(metal::simd_min(speed == metal::simd_max(speed) ? lane : UINT_MAX)));
    metal::simd_is_first() ? output.write(float4(fastest.xy, 0.0F, fastest.z), place) : void();
}

[[kernel]] void imaging_frame_between(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> first [[texture(1)]],
    metal::texture2d<float> second [[texture(2)]],
    metal::texture2d<float, metal::access::read> forward [[texture(3)]],
    metal::texture2d<float, metal::access::read> backward [[texture(4)]],
    metal::texture2d<float, metal::access::read> first_fastest [[texture(5)]],
    metal::texture2d<float, metal::access::read> second_fastest [[texture(6)]],
    constant Imaging_frame_between& between [[buffer(0)]],
    constant Imaging_flow& flow [[buffer(1)]]) {
    const uint2 id = grid_position();
    const float2 at = shading::sample_position(id);
    const float moment = forward.read(id).z < 0.0F ? metal::round(between.moment) : between.moment;
    const auto carried =
        [&](const metal::texture2d<float> picture, const metal::texture2d<float, metal::access::read> motion, const metal::texture2d<float, metal::access::read> fastest, const float share) {
            return shading::Motion_blur_sampler<flow_matching::Flat_depth>{picture, motion, fastest, {}, 0.0F, flow.reach, share, between.tile}.sample(at, -share);
        };
    const auto joined = [&] {
        const shading::Motion_blur_sample before = carried(first, forward, first_fastest, moment);
        const shading::Motion_blur_sample after = carried(second, backward, second_fastest, 1.0F - moment);
        const float2 weight = (float2(before.share, after.share) + FLT_EPSILON) * float2(1.0F - moment, moment);
        return metal::float2x4(before.color, after.color) * weight / (weight.x + weight.y);
    };
    output.write(moment <= 0.0F ? first.sample(shading::flow_nearest, at) : moment >= 1.0F ? second.sample(shading::flow_nearest, at) : joined(), id);
}
