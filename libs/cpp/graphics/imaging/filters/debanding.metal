#include "debanding.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler half_step(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_deband(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float> source [[texture(1)]], constant imaging_debanding& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const auto tap = [&](const float2 point) { return transfer_encoded(source.sample(half_step, point), settings.output); };
    output.write(transfer_decoded(debanded(tap, shading::sample_position(pixel), int2(pixel), settings.deband), settings.output), pixel);
}
