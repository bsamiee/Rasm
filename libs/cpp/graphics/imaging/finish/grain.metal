#include "graphics/imaging/finish/grain.h"
#include "graphics/shading/color.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] auto photon_noise(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    const Photon_noise_parameters parameters = parameters_of<Photon_noise_parameters>(step);
    const float4 straight = unpremultiply_translucent(color);
    const float4 levels = float4(straight.rgb, metal::dot(float3(parameters.luminance), straight.rgb));
    const uint field = seeded(parameters.seed);
    const float pixel = 1.0F / float(metal::min(extent.x, extent.y));
    const float2 offset = pixel_offset(position, float2(extent));
    const float4 draws = float4(parameters.mix) * emulsion(offset, parameters.size / pixel, field);
    const float4 noise = draws * metal::fast::sqrt(parameters.shot * metal::max(levels, 0.0F) + parameters.read);
    const int row = int(metal::floor(offset.y * pixel / metal::max(parameters.size, pixel)));
    const float band = parameters.row != 0.0F ? parameters.row * normal_draws(int4(0, row, 0, 1), field).x : 0.0F;
    const auto hot_site = [&](const float3 held, const Scattered element, const float2 apart, const Scatter_lattice) {
        const float weight = scatter_disc(element, apart, 0.25F, pixel) * element.gain * element.share;
        const float3 sensel = element.draw.z < 0.25F ? float3(1.0F, 0.1F, 0.1F) : element.draw.z < 0.5F ? float3(0.1F, 1.0F, 0.1F) : element.draw.z < 0.75F ? float3(0.1F, 0.1F, 1.0F) : float3(1.0F);
        return held + sensel * weight;
    };
    const auto hot_reach = [](const float size, const float, const Scatter_lattice) { return size; };
    const float3 hot = parameters.hot.density.value > 0.0F ? scatter_fold(parameters.hot, offset * pixel, hot_reach, pixel, varied_across(float2(extent)), float3(0.0F), hot_site) : float3(0.0F);
    const float3 change = noise.xyz + (noise.w + band) + hot;
    return metal::all(change == 0.0F) ? color : premultiply_translucent(float4(straight.rgb + change, straight.a));
}

[[stitchable]] auto grain(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    return film_grain(color, position, extent, parameters_of<Grain_parameters>(step));
}
