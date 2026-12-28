#include <metal_stdlib>

#include "flames.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void flame(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Flame& flame [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(flame_from(float4(0.0F), shading::sample_position(position), flame, flame.glow), position);
}

[[kernel]] void embers(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Embers& embers [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(embers_from(float4(0.0F), shading::sample_position(position), embers, embers.glow), position);
}
