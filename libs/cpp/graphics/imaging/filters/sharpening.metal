#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"
#include "sharpening.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_sharpen(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> input [[texture(1)]],
    constant Adaptive_sharpen_parameters& record [[buffer(0)]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 position = grid_position();
    output.write(sharpened_detail(input.read(position), record, [&](const float2 offset) { return input.sample(linear, shading::sample_position(position) + offset); }), position);
}
