#include "graphics/imaging/film/frame.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void film_frame_probe(device packed_float4* output [[buffer(0)]],
    const device Film_frame* frames [[buffer(1)]],
    const device packed_float2* places [[buffer(2)]],
    constant float& period [[buffer(3)]],
    constant float& pace [[buffer(4)]],
    uint index [[thread_position_in_grid]]) {
    const Film_frame frame = frames[index];
    const Film_place on_strip = frame.strip(frame.gate(float2(places[index])), period);
    output[index] = packed_float4(on_strip.at.x, on_strip.at.y, float(on_strip.turn), frame.drift(7U, pace));
}
