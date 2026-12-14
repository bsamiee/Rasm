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
    const uint2 within [[thread_position_in_grid]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 palette[256];
    const auto entry = cached_table(palette, entries, index, size.x * size.y);
    const uint colors = table_size(entries);
    const uint2 position = grid_position(within, origin);
    const float4 color = unpremultiply_translucent(input.read(position));
    const float3 lift = color.a > 0.0F ? palette_spread(colors) * parameters.strength * Offset(parameters, position) : float3(0.0F);
    output.write(premultiply_translucent(float4(nearest_color(entry, colors, color.rgb + lift), color.a)), position);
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
    threadgroup float4 weights[64];
    threadgroup float4 palette[256];
    const uint index = local.y * size.x + local.x;
    const uint lanes = size.x * size.y;
    const auto weight = cached_table(weights, parameters.dither.weights, index, lanes);
    const auto entry = cached_table(palette, entries, index, lanes);
    const uint colors = table_size(entries);
    diffused(output, input, parameters.dither, weight, parameters.strength, [=](const float3 value) { return nearest_color(entry, colors, value); }, window, local, size);
}
