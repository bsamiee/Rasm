#include "graphics/imaging/finish/grain.h"
#include "graphics/shading/color.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] auto photon_noise(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    const Photon_noise_parameters parameters = parameters_of<Photon_noise_parameters>(step);
    const float4 straight = unpremultiply_translucent(color);
    const float4 levels = float4(straight.rgb, metal::dot(float3(parameters.luminance), straight.rgb));
    const uint field = seeded(parameters.seed);
    const metal_noise_window window = noise_window(parameters.window, extent);
    const float pixel = 1.0F / window.short_side;
    const float2 start = window.start;
    const float2 offset = float2(position) + 0.5F + start;
    const float4 mix = parameters.mix;
    const float4 draws = metal::any(mix != 0.0F) ? mix * emulsion(offset, parameters.size * window.short_side, field) : float4(0.0F);
    const float4 noise = draws * metal::fast::sqrt(parameters.shot * metal::max(levels, 0.0F) + parameters.read);
    const int row = int(metal::floor(offset.y * pixel / metal::max(parameters.size, pixel)));
    const float band = parameters.row != 0.0F ? parameters.row * normal_draws(int4(0, row, 0, 1), field).x : 0.0F;
    const float4 authored = float4(parameters.defect_weights);
    const bool configured = metal::any(authored > 0.0F);
    const float4 frequencies = configured ? authored : float4(1.0F);
    const float3 thresholds(frequencies.x, frequencies.x + frequencies.y, metal::dot(frequencies.xyz, float3(1.0F)));
    const float total = thresholds.z + frequencies.w;
    const float crosstalk = configured ? parameters.defect_crosstalk : 0.1F;
    const float softness = configured ? parameters.defect_softness : 0.25F;
    const auto hot_site = [&](const float3 held, const Scattered element, const float2 apart, const Scatter_lattice) {
        const float weight = scatter_disc(element, apart, softness, pixel) * element.gain * element.share;
        const float3 passed = metal::step(thresholds, float3(element.draw.z * total));
        const float3 response = float3(1.0F, passed.xy) - passed + passed.z;
        const float3 sensel = metal::mix(float3(crosstalk), float3(1.0F), response);
        return held + sensel * weight;
    };
    const auto hot_reach = [](const float size, const float, const Scatter_lattice) { return size; };
    const auto read = [&](const metal_varying_parameters number, const float2 site) __attribute__((always_inline)) { return varied(number, (site * window.short_side - start) / float2(extent)); };
    const float3 hot = scatter_fold(parameters.hot, offset * pixel, hot_reach, pixel, read, float3(0.0F), hot_site);
    const float3 change = noise.xyz + (noise.w + band) + hot;
    return metal::all(change == 0.0F) ? color : premultiply_translucent(float4(straight.rgb + change, straight.a));
}

[[stitchable]] auto grain(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    return film_grain(color, position, extent, parameters_of<Grain_parameters>(step));
}
