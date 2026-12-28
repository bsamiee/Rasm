#include <metal_stdlib>

#include "embers.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void embers(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Embers& embers [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(embers_from(float4(0.0F), shading::sample_position(position), embers, embers.glow), position);
}
