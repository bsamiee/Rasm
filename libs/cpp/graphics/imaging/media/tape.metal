#include <metal_stdlib>

#include "graphics/shading/grid.h"
#include "graphics/imaging/media/video_signals.h"
#include "graphics/shading/sampling.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void tape_record(metal::texture2d<float, metal::access::write> track [[texture(0)]],
    metal::texture2d<float, metal::access::read> signal [[texture(1)]],
    constant Video_path& path [[buffer(0)]]) {
    const uint2 at = grid_position();
    const float raised = video::Emphasis(path.tape, video::Clock(path, signal.get_width()).rate).raised([&](const int tap) { return clamped(signal, int2(at) + int2(tap, 0)).x; });
    track.write(float4(video::recorded(path.tape, raised), signal.read(at).yz, 1.0F), at);
}

[[kernel]] void tape_play(metal::texture2d<float, metal::access::write> signal [[texture(0)]],
    metal::texture2d<float, metal::access::read> track [[texture(1)]],
    constant Video_path& path [[buffer(0)]]) {
    const uint2 at = grid_position();
    const auto read = [&](const int column, const uint row) { return clamped(track, int2(column, int(row))).xyz; };
    signal.write(float4(video::played(video::Clock(path, track.get_width()), float(at.x) + 0.5F, at.y, read), 1.0F), at);
}
