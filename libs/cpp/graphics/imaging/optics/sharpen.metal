#include <metal_stdlib>

#include "graphics/imaging/optics/sharpen.h"
#include "graphics/shading/primitives.h"

#pragma METAL fp math_mode(relaxed)

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] auto sharpen(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Sharpen_parameters parameters = parameters_of<Sharpen_parameters>(step);
    const auto sharpened = [&] {
        const float2 rise = parameters.rise.read(position).xy;
        const float strength = metal::max(1.0F - parameters.scale * metal::max(rise.x, rise.y), 0.0F);
        const float gain = -strength * parameters.amount / 6.0F;
        return gain != 0.0F ? float4(metal::fma(parameters.laplacian.read(position).rgb, float3(gain), color.rgb), color.a) : color;
    };
    return color.a > 0.0F && parameters.amount != 0.0F ? sharpened() : color;
}
