#include <metal_stdlib>

#include "graphics/imaging/media/video_signals.h"
#include "graphics/shading/color.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/sampling.h"
#include "graphics/shading/varying.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto scan_component_sample(const metal::texture2d<float, metal::access::read> picture, const uint2 at, const uint2 extent, const float gamma) -> float4 {
    const float2 step = float2(texture_extent(picture)) / float2(extent);
    const float4 color = area_average(picture, (float2(at) + 0.5F) * step, step);
    return float4(video::component_of(metal::powr(metal::max(unpremultiply(color).rgb, 0.0F), 1.0F / gamma)), 0.0F);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [SCANNING]

[[kernel]] void video_scan(
    metal::texture2d<float, metal::access::write> signal [[texture(0)]], metal::texture2d<float, metal::access::read> picture [[texture(1)]], constant Video_path& path [[buffer(0)]]) {
    const uint2 at = grid_position();
    signal.write(scan_component_sample(picture, at, texture_extent(signal), path.standard.gamma), at);
}

[[kernel]] void video_scan_fields(metal::texture2d<float, metal::access::write> signal [[texture(0)]],
    metal::texture2d<float, metal::access::read> first [[texture(1)]],
    metal::texture2d<float, metal::access::read> second [[texture(2)]],
    constant Video_path& path [[buffer(0)]]) {
    const uint2 at = grid_position();
    const uint2 extent = texture_extent(signal);
    const bool is_second_field = video::Raster_clock{path, 0.0F}.field(at.y) != 0U;
    signal.write(is_second_field ? scan_component_sample(second, at, extent, path.standard.gamma) : scan_component_sample(first, at, extent, path.standard.gamma), at);
}

// --- [SECAM_MODULATION]

[[kernel, required_threads_per_threadgroup(video_phase_lanes, 1, 1)]] void video_phase(metal::texture2d<float, metal::access::write> modulated [[texture(0)]],
    metal::texture2d<float, metal::access::read> signal [[texture(1)]],
    constant Video_path& path [[buffer(0)]],
    const uint lane [[thread_index_in_simdgroup]]) {
    const uint row = grid_position().y;
    const uint width = signal.get_width();
    const video::Raster_clock clock{path, float(width) / path.standard.raster.picture};
    const uint chroma_channel = uint(clock.order(row) & 1U);
    fold(Steps<video_sample_limit / video_phase_lanes>((width + video_phase_lanes - 1U) / video_phase_lanes), 0.0F, [&](const uint block, const float turns) {
        const uint2 at(block * video_phase_lanes + lane, row);
        const float4 held = at.x < width ? signal.read(at) : float4(0.0F);
        const float step = metal::clamp(held.yz[chroma_channel] * video::secam_deviation[chroma_channel], -video::secam_swing, video::secam_swing) / clock.rate;
        const float before = turns + metal::simd_prefix_exclusive_sum(step);
        at.x < width ? modulated.write(float4(held.x, before, 0.0F, 1.0F), at) : void();
        return turns + metal::simd_sum(step);
    });
}

// --- [SIGNAL_PROCESSING]

template <auto& Shape, auto& Stage>
[[gnu::always_inline]] static inline auto video_sample(
    const Video_path path, const metal_table_texture input, const uint2 at, const uint own, const uint2 group, threadgroup float4* const weights) -> float4 {
    const uint threads = group.x * group.y;
    const video::Raster_clock clock{path, float(input.get_width()) / path.standard.raster.picture};
    const auto filter = Shape(clock);
    each(Steps<video_tap_limit>((filter.taps().count + threads - 1U - own) / threads), [&](const uint round) {
        const uint tap = round * threads + own;
        weights[tap] = filter.weight(float(filter.first + int(tap)));
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const video::Filter<video::Stored_weights> stored{filter.first, filter.last, {weights, filter.first}};
    return Stage(clock, stored, float(at.x) + 0.5F, at.y, video::Video_scanlines{clock, input});
}

template <auto& Shape, auto& Stage>
[[kernel]] void video_stage(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Video_path& path [[buffer(0)]],
    const uint own [[thread_index_in_threadgroup]],
    const uint2 group [[threads_per_threadgroup]]) {
    threadgroup float4 weights[video_tap_limit];
    const uint2 at = grid_position();
    output.write(video_sample<Shape, Stage>(path, input, at, own, group, weights), at);
}

[[kernel]] void tape_record_covered(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> coverage [[texture(2)]],
    constant Video_path& path [[buffer(0)]],
    constant float& least [[buffer(1)]],
    const uint own [[thread_index_in_threadgroup]],
    const uint2 group [[threads_per_threadgroup]]) {
    threadgroup float4 weights[video_tap_limit];
    const uint2 at = grid_position();
    const float2 uv = shading::sample_position(at) / float2(texture_extent(input));
    const float dropouts = varied(path.tape.dropouts, least, coverage_read(coverage, uv));
    const Video_path local = with<&Video_path::tape>(path, with<&Video_tape::dropouts>(path.tape, dropouts));
    output.write(video_sample<video::recording_filter, video::recorded<video::Filter<video::Stored_weights>, video::Video_scanlines>>(local, input, at, own, group, weights), at);
}

#define INSTANTIATE_VIDEO_STAGE(name, shape, stage) INSTANTIATE_KERNEL(name, video_stage, video::shape, video::stage<video::Filter<video::Stored_weights>, video::Video_scanlines>)

INSTANTIATE_VIDEO_STAGE("tape_record", recording_filter, recorded);
INSTANTIATE_VIDEO_STAGE("tape_play", playback_filter, played);
INSTANTIATE_VIDEO_STAGE("video_encode", source_filter, encoded);
INSTANTIATE_VIDEO_STAGE("video_transmit", channel_filter, transmitted);
INSTANTIATE_VIDEO_STAGE("video_demodulate", color_filter, demodulated);
INSTANTIATE_VIDEO_STAGE("video_decode", luma_filter, decoded);
INSTANTIATE_VIDEO_STAGE("video_synchronize", no_filter, synchronized);
