#include "graphics/imaging/color/channels.h"
#include "graphics/shading/color.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] auto channels(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const auto [source, red, green, blue, alpha] = parameters_of<Channels_parameters>(step);
    const float4 secondary = source.read(position);
    const auto picked = [&](const Channel_source_code route) { return (route >= channel_source_code_source_red ? secondary : color)[uint(route) % uint(channel_source_code_source_red)]; };
    return float4(picked(red), picked(green), picked(blue), picked(alpha));
}

[[stitchable]] auto opaque(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(color.rgb, 1.0F); }

[[stitchable]] auto difference(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Difference_parameters parameters = parameters_of<Difference_parameters>(step);
    const auto scaled = [&] {
        const float quantile = parameters.reach.read(uint2(1U, 0U)).x;
        const float gain = metal::rint(parameters.gain / metal::max(quantile, 1.0F / 255.0F));
        return metal::clamp(gain, parameters.low, parameters.high);
    };
    const float gain = parameters.scaled != 0U ? scaled() : parameters.gain;
    const float3 delta = unpremultiply_translucent(color).rgb - unpremultiply_translucent(parameters.reference.read(position)).rgb;
    const float3 magnitude = metal::abs(delta);
    const float peak = metal::max3(magnitude.r, magnitude.g, magnitude.b);
    const float alpha = metal::clamp(parameters.alpha_base + peak * gain * parameters.alpha_slope, 0.0F, parameters.alpha_limit);
    return premultiply(float4(metal::saturate(parameters.midpoint + delta * gain), alpha));
}
