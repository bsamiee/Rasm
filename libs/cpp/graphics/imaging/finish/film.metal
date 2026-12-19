#include "graphics/imaging/finish/film.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] auto damage_marks(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    const Damage_marks marks = parameters_of<Damage_marks>(step);
    const float4 window = float4(marks.window);
    const float2 canvas = window.z > 0.0F ? window.zw : float2(extent);
    const float2 origin = window.xy - 0.5F * canvas;
    const float2 pixel = float2(position) + 0.5F + origin;
    const float short_side = metal::min(canvas.x, canvas.y);
    const float2 texel = 1.0F / float2(extent);
    const auto read = [&](const metal_varying_parameters value, const float2 site) { return varied(value, (site * short_side - origin) * texel); };
    return film_damage(color, pixel, canvas, marks, [&](const Spot_parameters spot, const uint index, const float2 offset) {
        return mark_fields(spot.mark, index).x != 0U ? spots(spot, spot.elements, offset, canvas, read) : float2(0.0F);
    });
}

[[stitchable]] auto flicker_gain(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 { return flicker(color, parameters_of<Flicker_gain>(step)); }
