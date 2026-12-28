#include <metal_stdlib>

#include "domain.h"
#include "graphics/shading/kernel.h"
#include "sky_view.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void relief_sky_view(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(1)]],
    constant Relief_sky_view& settings [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    output.write(sky_view(heights, domain, settings, pixel), pixel);
}
