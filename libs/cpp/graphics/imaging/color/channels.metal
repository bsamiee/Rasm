#include "graphics/imaging/color/channels.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] auto channels(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Channels_parameters parameters = parameters_of<Channels_parameters>(step);
    const float4 source = parameters.source.read(position);
    const auto picked = [=](const Channel_source_code code) { return metal::select(color, source, bool4(code >= channel_source_code_source_red))[code % channel_source_code_source_red]; };
    return float4(picked(parameters.red), picked(parameters.green), picked(parameters.blue), picked(parameters.alpha));
}

[[stitchable]] auto opaque(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(color.rgb, 1.0F); }
