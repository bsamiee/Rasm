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

[[kernel]] void video_phase(metal::texture2d<float, metal::access::write> modulated [[texture(0)]],
    metal::texture2d<float, metal::access::read> signal [[texture(1)]],
    constant Video_path& path [[buffer(0)]]) {
    const uint row = grid_position().y;
    const video::Clock clock{path, float(signal.get_width()) / path.standard.raster.picture};
    const uint kind = clock.order(row) & 1U;
    fold(Steps<video_sample_limit>(signal.get_width()), 0.0F, [&](const uint column, const float turns) {
        const float4 held = signal.read(uint2(column, row));
        modulated.write(float4(held.xyz, turns), uint2(column, row));
        return turns + metal::clamp(held.yz[kind] * video::secam_deviation[kind], -video::secam_swing, video::secam_swing) / clock.rate;
    });
}

template <auto& Stage>
[[kernel]] void video_stage(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Video_path& path [[buffer(0)]]) {
    const uint2 at = grid_position();
    const video::Clock clock{path, float(input.get_width()) / path.standard.raster.picture};
    output.write(Stage(clock, float(at.x) + 0.5F, at.y, video::Lines{clock, input}), at);
}

INSTANTIATE_KERNEL("tape_record", video_stage, video::recorded<video::Lines>);
INSTANTIATE_KERNEL("tape_play", video_stage, video::played<video::Lines>);
INSTANTIATE_KERNEL("video_encode", video_stage, video::encoded<video::Lines>);
INSTANTIATE_KERNEL("video_transmit", video_stage, video::transmitted<video::Lines>);
INSTANTIATE_KERNEL("video_demodulate", video_stage, video::demodulated<video::Lines>);
INSTANTIATE_KERNEL("video_decode", video_stage, video::decoded<video::Lines>);
INSTANTIATE_KERNEL("video_synchronize", video_stage, video::synchronized<video::Lines>);
