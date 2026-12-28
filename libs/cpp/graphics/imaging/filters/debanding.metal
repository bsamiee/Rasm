#include "debanding.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler half_step(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void deband(const metal::texture2d<float, metal::access::write> output [[texture(0)]], const metal::texture2d<float> source [[texture(1)]], const constant Deband& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const auto tap = [&](const float2 point) { return source.sample(half_step, point); };
    output.write(debanded(tap, shading::sample_position(pixel), int2(pixel), settings), pixel);
}
