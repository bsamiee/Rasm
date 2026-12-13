#include "graphics/imaging/finish/dither.h"
#include "graphics/shading/color.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto ordered_offset(const Palette_parameters parameters, const uint2 position) -> float3 { return float3(ordered_threshold(parameters.dither.thresholds, position)); }

inline auto white_noise_offset(const Palette_parameters, const uint2 position) -> float3 { return white_draws(position) - 0.5F; }

inline auto blue_noise_offset(const Palette_parameters parameters, const uint2 position) -> float3 { return blue_draws(parameters.dither.thresholds, position) - 0.5F; }

// --- [COMPOSITION] ---------------------------------------------------------------------

template <auto& Offset>
[[kernel]] void palette_dithered(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> entries [[texture(2)]],
    constant Palette_parameters& parameters [[buffer(0)]],
    constant rasm_metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float4 color = unpremultiply_translucent(input.read(position));
    const float3 lift = color.a > 0.0F ? palette_spread(entries) * parameters.strength * Offset(parameters, position) : float3(0.0F);
    output.write(premultiply_translucent(float4(nearest_entry(entries, color.rgb + lift), color.a)), position);
}

template [[host_name("palette_ordered")]] [[kernel]] decltype(palette_dithered<ordered_offset>) palette_dithered<ordered_offset>;
template [[host_name("palette_white_noise")]] [[kernel]] decltype(palette_dithered<white_noise_offset>) palette_dithered<white_noise_offset>;
template [[host_name("palette_blue_noise")]] [[kernel]] decltype(palette_dithered<blue_noise_offset>) palette_dithered<blue_noise_offset>;

[[kernel]] void palette_diffusion_kernel(metal::texture2d<float, metal::access::read_write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> entries [[texture(2)]],
    constant Palette_parameters& parameters [[buffer(0)]],
    constant rasm_metal_step_window& window [[buffer(1)]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    diffused(output, input, parameters.dither, parameters.strength, [=](const float3 value) { return nearest_entry(entries, value); }, window, local, size);
}
