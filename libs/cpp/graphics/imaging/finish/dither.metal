#include "graphics/imaging/color/tone.h"
#include "graphics/imaging/finish/dither.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] auto uniform_rounding(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return uniform_coded(color, parameters_of<Uniform_parameters>(step).max_code, float3(0.0F));
}

inline auto ordered_lift(const Uniform_parameters parameters, const float3, const uint2 position) -> float3 {
    return float3(parameters.amount * ordered_threshold(parameters.dither.thresholds, position + dither_origin(parameters.dither.period)));
}

template <auto& Draw>
inline auto noise_lift(const Uniform_parameters parameters, const float3 color, const uint2 position) -> float3 {
    const float3 draw = Draw(parameters.dither.thresholds, position, parameters.dither.period);
    return parameters.amount * triangular(draw, parameters.max_code * color, parameters.max_code);
}

template <auto& Lift>
[[stitchable]] auto uniform_step(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Uniform_parameters parameters = parameters_of<Uniform_parameters>(step);
    const float3 lift = parameters.amount != 0.0F ? Lift(parameters, color.rgb, position) : float3(0.0F);
    return uniform_coded(color, parameters.max_code, lift);
}

INSTANTIATE_STITCHABLE("uniform_ordered", uniform_step, ordered_lift);
INSTANTIATE_STITCHABLE("uniform_white_noise", uniform_step, noise_lift<white_draws>);
INSTANTIATE_STITCHABLE("uniform_blue_noise", uniform_step, noise_lift<blue_draws>);

[[stitchable]] auto posterized(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Posterized_parameters parameters = parameters_of<Posterized_parameters>(step);
    const uint2 cell = uint2((float2(position) + 0.5F) / metal::max(parameters.cell, 1.0F));
    const float3 lift = parameters.amount != 0.0F && !metal::is_null_texture(parameters.thresholds) ? float3(parameters.amount * ordered_threshold(parameters.thresholds, cell)) : float3(0.0F);
    const float4 coded = uniform_coded(color, parameters.max_code, lift);
    return parameters.preserve_hue > 0.0F ? float4(preserve_hue(color.rgb, coded.rgb, parameters.preserve_hue), color.a) : coded;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel, max_total_threads_per_threadgroup(32)]] void uniform_diffusion_kernel(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Uniform_parameters& parameters [[buffer(0)]],
    threadgroup metal::packed_float3* const carry [[threadgroup(0)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 weights[64];
    const float max_code = parameters.max_code;
    const auto weight = cached_table(weights, parameters.dither.weights, lane, size.x * size.y);
    diffused(output, input, parameters.dither, weight, parameters.amount, [=](const float3 value) { return dither_round(max_code * value, max_code) / max_code; }, carry, group, lane, size.x * size.y);
}
