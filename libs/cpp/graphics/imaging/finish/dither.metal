#include "graphics/imaging/color/tone.h"
#include "graphics/imaging/finish/dither.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto rounding_lift(const Uniform_parameters, const float3, const uint2) -> float3 { return float3(-0.0F); }

inline auto ordered_lift(const Uniform_parameters parameters, const float3, const uint2 position) -> float3 {
    return float3(parameters.amount * ordered_threshold(parameters.dither.thresholds, position));
}

inline auto white_noise_lift(const Uniform_parameters parameters, const float3 color, const uint2 position) -> float3 {
    return parameters.amount * triangular(white_draws(position), parameters.max_code * color, parameters.max_code);
}

inline auto blue_noise_lift(const Uniform_parameters parameters, const float3 color, const uint2 position) -> float3 {
    return parameters.amount * triangular(blue_draws(parameters.dither.thresholds, position), parameters.max_code * color, parameters.max_code);
}

template <auto& Lift>
[[stitchable]] auto uniform_step(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Uniform_parameters parameters = parameters_of<Uniform_parameters>(step);
    return uniform_coded(color, parameters.max_code, Lift(parameters, color.rgb, position));
}

template [[host_name("uniform_rounding")]] [[stitchable]] decltype(uniform_step<rounding_lift>) uniform_step<rounding_lift>;
template [[host_name("uniform_ordered")]] [[stitchable]] decltype(uniform_step<ordered_lift>) uniform_step<ordered_lift>;
template [[host_name("uniform_white_noise")]] [[stitchable]] decltype(uniform_step<white_noise_lift>) uniform_step<white_noise_lift>;
template [[host_name("uniform_blue_noise")]] [[stitchable]] decltype(uniform_step<blue_noise_lift>) uniform_step<blue_noise_lift>;

[[stitchable]] auto posterized(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Posterized_parameters parameters = parameters_of<Posterized_parameters>(step);
    const uint2 cell = uint2((float2(position) + 0.5F) / metal::max(parameters.cell, 1.0F));
    const float4 coded = uniform_coded(color, parameters.max_code, float3(parameters.amount * ordered_threshold(parameters.thresholds, cell)));
    return parameters.preserve_hue > 0.0F ? float4(preserve_hue(color.rgb, coded.rgb, parameters.preserve_hue), color.a) : coded;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void uniform_diffusion_kernel(metal::texture2d<float, metal::access::read_write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Uniform_parameters& parameters [[buffer(0)]],
    constant rasm_metal_step_window& window [[buffer(1)]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 weights[64];
    const float max_code = parameters.max_code;
    const auto weight = cached_table(weights, parameters.dither.weights, local.y * size.x + local.x, size.x * size.y);
    diffused(output, input, parameters.dither, weight, parameters.amount, [=](const float3 value) { return dither_round(max_code * value, max_code) / max_code; }, window, local, size);
}
