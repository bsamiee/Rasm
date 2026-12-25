#include <metal_stdlib>

#include "graphics/imaging/media/video_signals.h"
#include "graphics/shading/color.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/sampling.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void video_scan(metal::texture2d<float, metal::access::write> signal [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    constant Video_path& path [[buffer(0)]]) {
    const uint2 at = grid_position();
    const float2 step = float2(texture_extent(picture)) / float2(texture_extent(signal));
    const float4 seen = area_average(picture, (float2(at) + 0.5F) * step, step);
    signal.write(float4(video::component_of(metal::powr(metal::max(unpremultiply(seen).rgb, 0.0F), 1.0F / path.standard.gamma)), 0.0F), at);
}

[[kernel, required_threads_per_threadgroup(video_phase_lanes, 1, 1)]] void video_phase(metal::texture2d<float, metal::access::write> modulated [[texture(0)]],
    metal::texture2d<float, metal::access::read> signal [[texture(1)]],
    constant Video_path& path [[buffer(0)]],
    const uint lane [[thread_index_in_simdgroup]]) {
    const uint row = grid_position().y;
    const uint width = signal.get_width();
    const video::Clock clock{path, float(width) / path.standard.raster.picture};
    const uint kind = clock.order(row) & 1U;
    fold(Steps<video_sample_limit / video_phase_lanes>((width + video_phase_lanes - 1U) / video_phase_lanes), 0.0F, [&](const uint block, const float turns) {
        const uint2 at(block * video_phase_lanes + lane, row);
        const float4 held = at.x < width ? signal.read(at) : float4(0.0F);
        const float step = metal::clamp(held.yz[kind] * video::secam_deviation[kind], -video::secam_swing, video::secam_swing) / clock.rate;
        const float before = turns + metal::simd_prefix_exclusive_sum(step);
        at.x < width ? modulated.write(float4(held.x, before, 0.0F, 1.0F), at) : void();
        return turns + metal::simd_sum(step);
    });
}

template <auto& Shape, auto& Stage>
[[kernel]] void video_stage(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Video_path& path [[buffer(0)]],
    const uint own [[thread_index_in_threadgroup]],
    const uint2 group [[threads_per_threadgroup]]) {
    threadgroup float4 weights[video_tap_limit];
    const uint2 at = grid_position();
    const uint threads = group.x * group.y;
    const video::Clock clock{path, float(input.get_width()) / path.standard.raster.picture};
    const auto filter = Shape(clock);
    each(Steps<video_tap_limit>((filter.taps().count + threads - 1U - own) / threads), [&](const uint round) {
        const uint tap = round * threads + own;
        weights[tap] = filter.weight(float(filter.first + int(tap)));
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const video::Filter<video::Stored_weights> stored{filter.first, filter.last, {weights, filter.first}};
    output.write(Stage(clock, stored, float(at.x) + 0.5F, at.y, video::Lines{clock, input}), at);
}

#define INSTANTIATE_VIDEO_STAGE(name, shape, stage) INSTANTIATE_KERNEL(name, video_stage, video::shape, video::stage<video::Filter<video::Stored_weights>, video::Lines>)

INSTANTIATE_VIDEO_STAGE("tape_record", recording_filter, recorded);
INSTANTIATE_VIDEO_STAGE("tape_play", playback_filter, played);
INSTANTIATE_VIDEO_STAGE("video_encode", source_filter, encoded);
INSTANTIATE_VIDEO_STAGE("video_transmit", channel_filter, transmitted);
INSTANTIATE_VIDEO_STAGE("video_demodulate", color_filter, demodulated);
INSTANTIATE_VIDEO_STAGE("video_decode", luma_filter, decoded);
INSTANTIATE_VIDEO_STAGE("video_synchronize", unstored_filter, synchronized);
