#include "metal/shaders/compute/color/tone.h"
#include "metal/shaders/compute/finish/dither.h"
#include "metal/shaders/shared/shader_types.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] auto uniform_rounding(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return uniform_coded(color, parameters_of<Uniform_parameters>(step).max_code, float3(0.0F));
}

[[stitchable]] auto uniform_ordered(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Uniform_parameters parameters = parameters_of<Uniform_parameters>(step);
    return uniform_coded(color, parameters.max_code, float3(parameters.amount * ordered_threshold(parameters.dither.thresholds, position)));
}

[[stitchable]] auto uniform_white_noise(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Uniform_parameters parameters = parameters_of<Uniform_parameters>(step);
    return uniform_coded(color, parameters.max_code, parameters.amount * triangular(white_draws(position), parameters.max_code * color.rgb, parameters.max_code));
}

[[stitchable]] auto uniform_blue_noise(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Uniform_parameters parameters = parameters_of<Uniform_parameters>(step);
    return uniform_coded(color, parameters.max_code, parameters.amount * triangular(blue_draws(parameters.dither.thresholds, position), parameters.max_code * color.rgb, parameters.max_code));
}

[[stitchable]] auto posterized(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Posterized_parameters parameters = parameters_of<Posterized_parameters>(step);
    const uint2 cell = uint2(metal::floor((float2(position) + 0.5F) / metal::max(parameters.cell, 1.0F)));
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
    const float max_code = parameters.max_code;
    diffused(output, input, parameters.dither, parameters.amount, [=](const float3 value) { return dither_round(max_code * value, max_code) / max_code; }, window, local, size);
}
