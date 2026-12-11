#include "graphics/imaging/color/matte.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] auto matte(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    const Matte_parameters parameters = parameters_of<Matte_parameters>(step);
    const uint entry = uint(metal::clamp(color.r, 0.0F, float(table_size(parameters.table) - 1U)));
    return metal::select(float4(0.0F), table_entry(parameters.table, entry), bool4(float(entry) == color.r));
}
