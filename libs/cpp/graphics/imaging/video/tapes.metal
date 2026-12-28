#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"
#include "tapes.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto driving_level(const metal::texture2d<float, metal::access::read> drive, const uint2 at) -> float { return metal::is_null_texture(drive) ? 0.0F : drive.read(at).x; }

static inline auto driving_line(const metal::texture2d<float, metal::access::read> drive, const uint line, const video::Raster_clock clock) -> float {
    constexpr uint taps = 8U;
    const Video_raster raster = clock.signal.standard.raster;
    const auto read = [&](const uint tap, const float held) {
        const float time = raster.lead + (float(tap) + 0.5F) / float(taps) * raster.picture;
        return held + drive.read(uint2(uint(time * clock.rate), line)).x / float(taps);
    };
    return metal::is_null_texture(drive) || clock.row(line) < 0 ? 0.0F : fold(Steps<taps>(), 0.0F, read);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel, required_threads_per_threadgroup(video_lanes, 1, 1)]] void imaging_tape_record(metal::texture2d<float, metal::access::write> track [[texture(0)]],
    metal::texture2d<float, metal::access::read> component [[texture(1)]],
    metal::texture2d<float, metal::access::read> drive [[texture(2)]],
    constant Video_signal& sent [[buffer(0)]],
    constant Video_tape& tape [[buffer(1)]],
    const uint own [[thread_index_in_threadgroup]],
    const uint2 group [[threads_per_threadgroup]]) {
    threadgroup float4 weights[video_tap_limit];
    threadgroup float4 samples[video_window_limit];
    const uint2 at = grid_position();
    const auto clock = video::Raster_clock::of(sent, component.get_width());
    const float driving = clock.seen(int(at.x), at.y) ? driving_level(drive, at) : 0.0F;
    const video::Line_group stretch{weights, samples, own, group.x, int(at.x)};
    const float4 value = video::recorded(clock, tape, stretch, at.y, driving, video::Scanlines{component});
    metal::all(at < texture_extent(track)) ? track.write(value, at) : void();
}

[[kernel, required_threads_per_threadgroup(video_lanes, 1, 1)]] void imaging_tape_play(metal::texture2d<float, metal::access::write> component [[texture(0)]],
    metal::texture2d<float, metal::access::read> track [[texture(1)]],
    metal::texture2d<float, metal::access::read> drive [[texture(2)]],
    constant Video_signal& sent [[buffer(0)]],
    constant Video_tape& tape [[buffer(1)]],
    const uint own [[thread_index_in_threadgroup]],
    const uint2 group [[threads_per_threadgroup]]) {
    threadgroup float4 weights[video_tap_limit];
    threadgroup float4 samples[video_window_limit];
    const uint2 at = grid_position();
    const auto clock = video::Raster_clock::of(sent, track.get_width());
    const video::Line_group stretch{weights, samples, own, group.x, int(at.x)};
    const float4 value = video::played(clock, tape, stretch, at.y, driving_line(drive, at.y, clock), video::Scanlines{track});
    metal::all(at < texture_extent(component)) ? component.write(value, at) : void();
}
