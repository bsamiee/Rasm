#include <metal_stdlib>

#include "graphics/shading/fields/ornament.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "ornament.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_ornament(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> colors [[texture(1)]],
    constant imaging_ornament_picture& picture [[buffer(0)]],
    const device uchar* rows [[buffer(1)]]) {
    const uint2 position = grid_position();
    output.write(ornament_painted(picture, Ornament::in(rows), shading::sample_position(position), [&](const uint entry) { return colors.read(uint2(entry, 0U)); }), position);
}
