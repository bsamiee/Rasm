#include "graphics/imaging/color/matte.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] auto matte(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    const auto table = parameters_of<Matte_parameters>(step).table;
    const bool valid = color.r >= 0.0F && color.r < float(table_size(table)) && color.r == metal::floor(color.r);
    return valid ? table_entry(table, uint(color.r)) : float4(0.0F);
}
