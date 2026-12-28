#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "light_leaks.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_light_leak(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    const device Light_leak* leaks [[buffer(0)]],
    constant uint& count [[buffer(1)]]) {
    const uint2 at = grid_position();
    const float2 place = shading::sample_position(at);
    const float4 layers = fold(Steps<light_leak_limit_leaks>(count), float4(0.0F), [&](const uint index, const float4 sum) {
        const Light_leak leak = leaks[index];
        return sum + leak(leak.frame.point(place));
    });
    output.write(metal::is_null_texture(picture) ? layers : leaked(picture.read(at), layers), at);
}
