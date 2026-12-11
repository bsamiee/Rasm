#include "graphics/imaging/optics/sharpen.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] auto sharpen(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Sharpen_parameters parameters = parameters_of<Sharpen_parameters>(step);
    const float2 rise = parameters.rise.read(position).xy;
    const float strength = metal::max(1.0F - parameters.scale * metal::max(rise.x, rise.y), 0.0F);
    const float3 sharpened = color.rgb - parameters.laplacian.read(position).rgb * (strength * parameters.amount / 6.0F);
    return float4(metal::select(color.rgb, sharpened, bool3(color.a > 0.0F && parameters.amount != 0.0F && strength != 0.0F)), color.a);
}
