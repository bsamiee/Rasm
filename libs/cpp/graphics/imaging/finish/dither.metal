#include "graphics/imaging/color/tone.h"
#include "graphics/imaging/finish/dither.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/primitives.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[stitchable]] auto uniform_rounding(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    const Uniform_parameters parameters = parameters_of<Uniform_parameters>(step);
    return float4(quantized(color.rgb, parameters.max_code, float3(0.0F), parameters.curve), color.a);
}

template <auto& Offset>
[[stitchable]] auto uniform_step(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const auto [levels, amount, evenness, curve, dither] = parameters_of<Uniform_parameters>(step);
    const float3 lift = amount != 0.0F ? amount * shaped_offset(Offset(dither, position), evenness, levels * metal::saturate(color.rgb), levels) : float3(0.0F);
    return float4(quantized(color.rgb, levels, lift, curve), color.a);
}

INSTANTIATE_STITCHABLE("uniform_ordered", uniform_step, ordered_offset);
INSTANTIATE_STITCHABLE("uniform_white_noise", uniform_step, white_offset);
INSTANTIATE_STITCHABLE("uniform_blue_noise", uniform_step, blue_offset);

[[stitchable]] auto posterized(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Posterized_parameters parameters = parameters_of<Posterized_parameters>(step);
    const uint2 cell = uint2(shading::sample_position(position) / metal::max(parameters.cell, 1.0F));
    const float3 lift = parameters.amount != 0.0F && !metal::is_null_texture(parameters.thresholds) ? float3(parameters.amount * ordered_threshold(parameters.thresholds, cell)) : float3(0.0F);
    const float3 coded = quantized(color.rgb, parameters.max_code, lift, parameters.curve);
    return float4(parameters.preserve_hue > 0.0F ? preserve_hue(color.rgb, coded, parameters.preserve_hue) : coded, color.a);
}

[[kernel, required_threads_per_threadgroup(32, 1, 1)]] void uniform_diffusion_kernel(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Uniform_parameters& parameters [[buffer(0)]],
    threadgroup metal::packed_float3* const carry [[threadgroup(0)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 weights[64];
    const uint lanes = size.x * size.y;
    const float levels = parameters.max_code;
    const Code_curve curve = parameters.curve;
    const metal::float2x3 limits(curve(float3(0.0F)), curve(float3(1.0F)));
    const auto weight = cached_table(weights, parameters.dither.weights, lane, lanes, parameters.amount != 0.0F);
    const auto encoded = [=](const float3 code, const float3 incoming) {
        const float3 light = metal::clamp(curve(metal::saturate(code)) + incoming, limits[0], limits[1]);
        const float3 entry = quantized(curve.encoded(light), levels, float3(0.0F), curve);
        return metal::float2x3(entry, light - curve(entry));
    };
    diffused(output, input, parameters.dither, weight, parameters.amount, encoded, carry, group, lane, lanes);
}
