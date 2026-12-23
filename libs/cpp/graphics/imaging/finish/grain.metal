#include "graphics/imaging/finish/grain.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto sensor_exposure(const float4 color, const uint2 position, const uint2 extent, const Photon_noise_parameters parameters) -> float4 {
    const float4 straight = unpremultiply_translucent(color);
    const float4 levels = float4(straight.rgb, metal::dot(float3(parameters.luminance), straight.rgb));
    const uint field = seeded(parameters.seed);
    const metal_noise_window window = noise_window(parameters.window, extent);
    const float pixel = 1.0F / window.short_side;
    const float2 start = window.start;
    const float2 offset = float2(position) + start + 0.5F;
    const float radius = parameters.size * window.short_side;
    const float4 variance = metal::fma(metal::max(levels, 0.0F), float4(parameters.shot), float4(parameters.read));
    const float4 deviations = float4(parameters.mix) * metal::sqrt(variance);
    const float4 noise = metal::any(deviations != 0.0F) ? deviations * emulsion(offset, radius, field) : float4(0.0F);
    const int row = int(metal::floor(offset.y / metal::max(radius, 1.0F)));
    const float band = parameters.row != 0.0F ? parameters.row * normal_draws(int4(0, row, 0, 1), field).x : 0.0F;
    const float4 authored = float4(parameters.defect_weights);
    const bool configured = metal::any(authored > 0.0F);
    const float4 frequencies = configured ? metal::max(authored, 0.0F) : float4(1.0F);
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
    return float4(metal::fma(change, float3(translucency(color.a)), color.rgb), color.a);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[stitchable]] auto photon_noise(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    const bool exposed = color.a > 0.0F || metal::any(color.rgb != 0.0F);
    return exposed ? sensor_exposure(color, position, extent, parameters_of<Photon_noise_parameters>(step)) : color;
}

[[stitchable]] auto grain(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    return film_grain(color, position, extent, parameters_of<Grain_parameters>(step));
}
