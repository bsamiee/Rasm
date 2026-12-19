#include "graphics/imaging/color/channels.h"
#include "graphics/imaging/grid.h"
#include "graphics/shading/color.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] auto channels(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const auto [source, red, green, blue, alpha] = parameters_of<Channels_parameters>(step);
    const bool reads_source = metal::any(uint4(red, green, blue, alpha) >= uint(channel_source_code_source_red));
    const float4 secondary = reads_source && !metal::is_null_texture(source) ? source.read(position) : float4(0.0F);
    const auto picked = [&](const Channel_source_code route) { return (route >= channel_source_code_source_red ? secondary : color)[uint(route) % uint(channel_source_code_source_red)]; };
    return float4(picked(red), picked(green), picked(blue), picked(alpha));
}

[[stitchable]] auto opaque(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(color.rgb, 1.0F); }

[[stitchable]] auto difference(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Difference_parameters parameters = parameters_of<Difference_parameters>(step);
    const auto scaled = [&] { return metal::clamp(metal::rint(parameters.gain / metal::max(parameters.reach.read(uint2(1U, 0U)).x, parameters.floor)), parameters.low, parameters.high); };
    const float gain = parameters.scaled != 0U ? scaled() : parameters.gain;
    const float3 delta = unpremultiply_translucent(color).rgb - unpremultiply_translucent(parameters.reference.read(position)).rgb;
    const float3 magnitude = metal::abs(delta);
    const float peak = metal::max3(magnitude.r, magnitude.g, magnitude.b);
    const float alpha = metal::clamp(parameters.alpha_base + peak * gain * parameters.alpha_slope, 0.0F, parameters.alpha_limit);
    return premultiply(float4(metal::saturate(parameters.midpoint + delta * gain), alpha));
}

[[stitchable]] auto matte(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    const auto table = parameters_of<Matte_parameters>(step).table;
    const auto indexed = [&](const uint index) { return index < table_size(table) ? table_entry(table, index) : float4(0.0F); };
    const float end = float(ulong(metal::numeric_limits<uint>::max()) + 1UL);
    return color.r >= 0.0F && color.r < end && color.r == metal::floor(color.r) ? indexed(uint(color.r)) : float4(0.0F);
}

[[kernel]] void image_first_channel(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> input [[texture(1)]]) {
    const uint2 position = grid_position();
    output.write(float4(float3(input.read(position).r), 1.0F), position);
}
