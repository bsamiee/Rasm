#include "graphics/imaging/color/tone.h"
#include "graphics/imaging/finish/dither.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <auto& Offset>
inline auto stepped(const float3 color, const uint2 position, const Uniform_parameters parameters) -> float3 {
    const auto [levels, amount, evenness, curve, dither] = parameters;
    const float3 lift = amount != 0.0F ? amount * shaped_offset(Offset(dither, position), evenness, levels * metal::saturate(color), levels) : float3(0.0F);
    return quantized(color, levels, lift, curve);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <auto& Offset>
[[stitchable]] auto uniform_step(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    return float4(stepped<Offset>(color.rgb, position, parameters_of<Uniform_parameters>(step)), color.a);
}

INSTANTIATE_STITCHABLE("uniform_rounding", uniform_step, zero_offset);
INSTANTIATE_STITCHABLE("uniform_ordered", uniform_step, ordered_offset);
INSTANTIATE_STITCHABLE("uniform_white_noise", uniform_step, white_offset);
INSTANTIATE_STITCHABLE("uniform_blue_noise", uniform_step, blue_offset);

[[stitchable]] auto posterized(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const auto [steps, preserved, cell] = parameters_of<Posterized_parameters>(step);
    const float3 coded = stepped<ordered_offset>(color.rgb, uint2(shading::sample_position(position) / metal::max(cell, 1.0F)), steps);
    return float4(preserved > 0.0F ? preserve_hue(color.rgb, coded, preserved) : coded, color.a);
}

[[kernel, required_threads_per_threadgroup(dither_tile_rows, 1, 1)]] void uniform_diffusion_kernel(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Uniform_parameters& parameters [[buffer(0)]],
    threadgroup metal::packed_float3* const carry [[threadgroup(0)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_threadgroup]]) {
    threadgroup float4 weights[64];
    const float levels = parameters.max_code;
    const Code_curve curve = parameters.curve;
    const metal::float2x3 limits(curve(float3(0.0F)), curve(float3(1.0F)));
    const auto encoded = [=](const float3 code, const float3 incoming) {
        const float3 light = metal::clamp(curve(metal::saturate(code)) + incoming, limits[0], limits[1]);
        const float3 entry = quantized(curve.encoded(light), levels, float3(0.0F), curve);
        return metal::float2x3(entry, light - curve(entry));
    };
    diffused(output, input, parameters.dither, parameters.amount, encoded, weights, carry, group, {lane, dither_tile_rows});
}
