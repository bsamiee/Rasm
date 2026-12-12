#include "graphics/imaging/color/channels.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] auto channels(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Channels_parameters parameters = parameters_of<Channels_parameters>(step);
    return selected_channels(color, parameters.source.read(position), uint4(parameters.red, parameters.green, parameters.blue, parameters.alpha));
}

[[stitchable]] auto opaque(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(color.rgb, 1.0F); }
