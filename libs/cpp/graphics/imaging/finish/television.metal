#include "graphics/imaging/finish/television.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] auto raster(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    return raster_applied(color, position, extent, parameters_of<Raster_parameters>(step));
}

[[stitchable]] auto snow(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    return snow_applied(color, position, extent, parameters_of<Snow_parameters>(step));
}

[[stitchable]] auto cross_color(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    return cross_color_applied(color, position, extent, parameters_of<Cross_color_parameters>(step));
}
