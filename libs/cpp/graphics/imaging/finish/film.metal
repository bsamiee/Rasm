#include "graphics/imaging/finish/film.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] auto damage_marks(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    return film_damage(color, position, float2(extent), parameters_of<Damage_marks>(step), [&](const Spot_parameters spot, const uint index, const float2 offset) {
        return mark_fields(spot.mark, index).x != 0U ? spots(spot, spot.elements, offset, float2(extent), varied_across(float2(extent))) : float2(0.0F);
    });
}

[[stitchable]] auto flicker_gain(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 { return flicker(color, parameters_of<Flicker_gain>(step)); }
