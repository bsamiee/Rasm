#include "flames.h"
#include "graphics/shading/kernel.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void effect_flame_drawn(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant effect_flame_picture& picture [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(flame_drawn(float4(0.0F), shading::sample_position(position), picture, picture.glow), position);
}
