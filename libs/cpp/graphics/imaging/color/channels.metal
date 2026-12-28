#include "channels.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[stitchable]] auto channels(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const auto [source, red, green, blue, alpha] = parameters_of<Channels_parameters>(step);
    const bool reads_source = metal::any(uint4(red, green, blue, alpha) >= uint(channel_source_code_source_red));
    const float4 secondary = reads_source && !metal::is_null_texture(source) && metal::all(position < texture_extent(source)) ? source.read(position) : float4(0.0F);
    const auto picked = [&](const Channel_source_code route) { return channel_routed(color, secondary, route); };
    return float4(picked(red), picked(green), picked(blue), picked(alpha));
}

[[stitchable]] auto opaque(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(color.rgb, 1.0F); }

[[stitchable]] auto reciprocal(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(float3(1.0F / color.r), 1.0F); }

[[stitchable]] auto difference(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Difference_parameters parameters = parameters_of<Difference_parameters>(step);
    const auto scaled = [&] {
        const float reach = metal::max(parameters.reach.read(uint2(1U, 0U)).x, parameters.floor);
        const float gain = reach > 0.0F ? metal::rint(parameters.gain / reach) : parameters.gain > 0.0F ? parameters.high : parameters.low;
        return metal::clamp(gain, parameters.low, parameters.high);
    };
    const float gain = parameters.scaled != 0U ? scaled() : parameters.gain;
    const float3 delta = gain != 0.0F ? gain * (unpremultiply(color).rgb - unpremultiply(parameters.reference.read(position)).rgb) : float3(0.0F);
    const float3 magnitude = metal::abs(delta);
    const float peak = metal::copysign(metal::max3(magnitude.r, magnitude.g, magnitude.b), gain);
    const float alpha = metal::clamp(metal::fma(peak, parameters.alpha_slope, parameters.alpha_base), 0.0F, parameters.alpha_limit);
    return premultiply(float4(metal::saturate(parameters.midpoint + delta), alpha));
}

[[stitchable]] auto matte(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    const auto table = parameters_of<Matte_parameters>(step).table;
    const float index = color.r;
    const auto material = [&] { return uint(index) < table_size(table) ? table_entry(table, uint(index)) : float4(0.0F); };
    return !metal::is_null_texture(table) && index >= 0.0F && index < 0x1p32F && index == metal::trunc(index) ? material() : float4(0.0F);
}

[[kernel]] void image_first_channel(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> input [[texture(1)]]) {
    const uint2 position = grid_position();
    output.write(float4(float3(input.read(position).r), 1.0F), position);
}
