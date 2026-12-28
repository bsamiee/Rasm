#include <metal_stdlib>

#include "graphics/shading/fields/ornament.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "ornament.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_ornament(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> colors [[texture(1)]],
    constant imaging_ornament_picture& stated [[buffer(0)]],
    const device uchar* rows [[buffer(1)]],
    const device imaging_ornament_pulse* pulses [[buffer(2)]]) {
    const uint2 position = grid_position();
    const imaging_ornament_picture picture = stated;
    const Ornament ornament = Ornament::in(rows);
    const Ornament_sample laid = ornament(picture.strap, ornament_place(transform(picture.frame), shading::sample_position(position)));
    const float light = ornament_light(picture, ornament, laid, pulses);
    output.write(ornament_painted(picture, laid, light, [&](const imaging_ornament_color entry) { return colors.read(uint2(uint(entry), 0U)); }), position);
}
