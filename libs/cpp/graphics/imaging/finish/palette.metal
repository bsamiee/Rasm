#include "graphics/imaging/finish/dither.h"
#include "graphics/shading/color.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Offset>
inline void palette_dither(metal::texture2d<float, metal::access::write> output,
                           metal::texture2d<float, metal::access::read> input,
                           metal::texture2d<float, metal::access::read> entries,
                           const Palette_parameters parameters,
                           const rasm_metal_grid_origin origin,
                           const uint2 within,
                           const Offset offset) {
    const uint2 position = grid_position(within, origin);
    const float4 color = unpremultiply(input.read(position), Alpha_association::stored);
    const float3 lift = color.a > 0.0F ? palette_spread(entries) * parameters.strength * offset(position) : float3(0.0F);
    output.write(premultiply(float4(nearest_entry(entries, color.rgb + lift), color.a), Alpha_association::stored), position);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void palette_ordered(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                metal::texture2d<float, metal::access::read> input [[texture(1)]],
                                metal::texture2d<float, metal::access::read> entries [[texture(2)]],
                                constant Palette_parameters& parameters [[buffer(0)]],
                                constant rasm_metal_grid_origin& origin [[buffer(1)]],
                                const uint2 within [[thread_position_in_grid]]) {
    palette_dither(output, input, entries, parameters, origin, within, [&](const uint2 p) { return float3(ordered_threshold(parameters.dither.thresholds, p)); });
}

[[kernel]] void palette_white_noise(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                    metal::texture2d<float, metal::access::read> input [[texture(1)]],
                                    metal::texture2d<float, metal::access::read> entries [[texture(2)]],
                                    constant Palette_parameters& parameters [[buffer(0)]],
                                    constant rasm_metal_grid_origin& origin [[buffer(1)]],
                                    const uint2 within [[thread_position_in_grid]]) {
    palette_dither(output, input, entries, parameters, origin, within, [](const uint2 p) { return white_draws(p) - 0.5F; });
}

[[kernel]] void palette_blue_noise(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                   metal::texture2d<float, metal::access::read> input [[texture(1)]],
                                   metal::texture2d<float, metal::access::read> entries [[texture(2)]],
                                   constant Palette_parameters& parameters [[buffer(0)]],
                                   constant rasm_metal_grid_origin& origin [[buffer(1)]],
                                   const uint2 within [[thread_position_in_grid]]) {
    palette_dither(output, input, entries, parameters, origin, within, [&](const uint2 p) { return blue_draws(parameters.dither.thresholds, p) - 0.5F; });
}

[[kernel]] void palette_diffusion_kernel(metal::texture2d<float, metal::access::read_write> output [[texture(0)]],
                                         metal::texture2d<float, metal::access::read> input [[texture(1)]],
                                         metal::texture2d<float, metal::access::read> entries [[texture(2)]],
                                         constant Palette_parameters& parameters [[buffer(0)]],
                                         constant rasm_metal_step_window& window [[buffer(1)]],
                                         const uint2 local [[thread_position_in_threadgroup]],
                                         const uint2 size [[threads_per_threadgroup]]) {
    diffused(output, input, parameters.dither, parameters.strength, [=](const float3 value) { return nearest_entry(entries, value); }, window, local, size);
}
