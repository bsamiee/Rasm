#include "graphics/imaging/color/aces.h"
#include "graphics/imaging/color/gamuts.h"
#include "graphics/imaging/color/grading.h"
#include "graphics/imaging/color/luts.h"
#include "graphics/imaging/color/tone.h"
#include "graphics/imaging/color/transfers.h"
#include "graphics/shading/color.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/sampling.h"

#define INSTANTIATE_VISIBLE(name, form, ...) template [[host_name(name)]] [[visible]] decltype(form<__VA_ARGS__>) form<__VA_ARGS__>

constant bool cube3d_tetrahedral [[function_constant(0)]];
constant bool aces_inverted [[function_constant(1)]];

[[visible]] auto color_run(float4 color, uint2 position, uint2 extent, const device uchar* step) -> float4;

[[stitchable]] auto next_step(const device uchar* const step) -> const device uchar* { return next_record(step); }

template <typename... Parameters>
inline auto stepped(const float4 color, const device uchar* const step, float3 (&applied)(float3, Parameters...)) -> float4 {
    return float4(applied(color.rgb, parameters_of<Parameters>(step)...), color.a);
}

template <auto& Applied>
[[stitchable]] auto rgb_step(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return stepped(color, step, Applied);
}

template <auto& Applied>
[[visible]] auto rgb_visible(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return stepped(color, step, Applied);
}

inline auto affine_applied(const float3 color, const Affine_parameters parameters) -> float3 { return (transform(parameters.matrix) * float4(color, 1.0F)).rgb; }

inline auto aces_forward_applied(const float3 color, const Aces_parameters parameters) -> float3 { return aces_output<false>(parameters.rendering, parameters.tables, color); }

inline auto aces_inverse_applied(const float3 color, const Aces_parameters parameters) -> float3 { return aces_output<true>(parameters.rendering, parameters.tables, color); }

inline auto film_nonzero_applied(const float3 color, const Film_parameters parameters) -> float3 { return metal::all(color == 0.0F) ? color : film_applied(color, parameters); }

template <bool Premultiply>
[[visible]] auto alpha_visible(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 {
    return Premultiply ? premultiply_translucent(color) : unpremultiply_translucent(color);
}

[[stitchable]] auto unpremultiply(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return unpremultiply_translucent(color); }

[[stitchable]] auto premultiply(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return premultiply_translucent(color); }

INSTANTIATE_STITCHABLE("cube", rgb_step, cube_applied);
INSTANTIATE_STITCHABLE("cube3d", rgb_step, cube3d_applied);
INSTANTIATE_STITCHABLE("channel_curve", rgb_step, channel_curve_applied);
INSTANTIATE_STITCHABLE("range", rgb_step, range_applied);
INSTANTIATE_STITCHABLE("cdl", rgb_step, cdl_applied);

[[stitchable]] auto affine(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 { return stepped(color, step, affine_applied); }

INSTANTIATE_STITCHABLE("log", rgb_step, log_applied);
INSTANTIATE_STITCHABLE("exponent", rgb_step, exponent_applied);
INSTANTIATE_STITCHABLE("transfer_gamma", rgb_step, transfer_gamma_applied);
INSTANTIATE_STITCHABLE("transfer_pq", rgb_step, transfer_pq_applied);
INSTANTIATE_STITCHABLE("transfer_hlg", rgb_step, transfer_hlg_applied);
INSTANTIATE_STITCHABLE("transfer_aces_cc", rgb_step, transfer_aces_cc_applied);
INSTANTIATE_STITCHABLE("transfer_log", rgb_step, transfer_log_applied);

INSTANTIATE_STITCHABLE("gamut_compression", rgb_step, gamut_compression_applied);
INSTANTIATE_STITCHABLE("gamut_check", rgb_step, gamut_check_applied);

INSTANTIATE_STITCHABLE("primary", rgb_step, primary_applied);
INSTANTIATE_STITCHABLE("tone", rgb_step, tone_applied);
INSTANTIATE_STITCHABLE("rgb_curve", rgb_step, rgb_curve_applied);
INSTANTIATE_STITCHABLE("hue_curve", rgb_step, hue_curve_applied);
INSTANTIATE_STITCHABLE("hue_range", rgb_step, hue_range_applied);
INSTANTIATE_STITCHABLE("hue_weight", rgb_step, hue_weight_applied);
INSTANTIATE_STITCHABLE("wheels", rgb_step, wheels_applied);
INSTANTIATE_STITCHABLE("ramp", rgb_step, ramp_applied);

INSTANTIATE_STITCHABLE("tone_curve_sigmoid", rgb_step, tone_curve_sigmoid_applied);
INSTANTIATE_STITCHABLE("tone_curve_segmented", rgb_step, tone_curve_segmented_applied);
INSTANTIATE_STITCHABLE("tone_curve_drago", rgb_step, tone_curve_drago_applied);
INSTANTIATE_STITCHABLE("tone_curve_reinhard", rgb_step, tone_curve_reinhard_applied);
INSTANTIATE_STITCHABLE("tone_curve_reinhard_extended", rgb_step, tone_curve_reinhard_extended_applied);
INSTANTIATE_STITCHABLE("tone_curve_hable", rgb_step, tone_curve_hable_applied);
INSTANTIATE_STITCHABLE("eetf", rgb_step, eetf_applied);
INSTANTIATE_STITCHABLE("negative_desaturation", rgb_step, negative_desaturation_applied);
INSTANTIATE_STITCHABLE("pbr_neutral", rgb_step, pbr_neutral_applied);
INSTANTIATE_STITCHABLE("photoreceptor", rgb_step, photoreceptor_applied);

[[stitchable]] auto film(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 { return metal::all(color == 0.0F) ? color : stepped(color, step, film_applied); }

INSTANTIATE_STITCHABLE("aces_fitted", rgb_step, aces_fitted_applied);
INSTANTIATE_STITCHABLE("aces_forward", rgb_step, aces_forward_applied);
INSTANTIATE_STITCHABLE("aces_inverse", rgb_step, aces_inverse_applied);

[[stitchable]] auto aces(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    const auto [tables, rendering, inverted] = parameters_of<Aces_parameters>(step);
    const auto mapped = [&] {
        return is_function_constant_defined(aces_inverted) ? (aces_inverted ? aces_output<true>(rendering, tables, color.rgb) : aces_output<false>(rendering, tables, color.rgb))
                                                           : (inverted != 0U ? aces_output<true>(rendering, tables, color.rgb) : aces_output<false>(rendering, tables, color.rgb));
    };
    return float4(mapped(), color.a);
}

INSTANTIATE_VISIBLE("color_step_unpremultiply", alpha_visible, false);
INSTANTIATE_VISIBLE("color_step_premultiply", alpha_visible, true);
INSTANTIATE_VISIBLE("color_step_cube", rgb_visible, cube_applied);
INSTANTIATE_VISIBLE("color_step_cube3d", rgb_visible, cube3d_applied);
INSTANTIATE_VISIBLE("color_step_channel_curve", rgb_visible, channel_curve_applied);
INSTANTIATE_VISIBLE("color_step_range", rgb_visible, range_applied);
INSTANTIATE_VISIBLE("color_step_cdl", rgb_visible, cdl_applied);
INSTANTIATE_VISIBLE("color_step_affine", rgb_visible, affine_applied);
INSTANTIATE_VISIBLE("color_step_log", rgb_visible, log_applied);
INSTANTIATE_VISIBLE("color_step_exponent", rgb_visible, exponent_applied);
INSTANTIATE_VISIBLE("color_step_transfer_gamma", rgb_visible, transfer_gamma_applied);
INSTANTIATE_VISIBLE("color_step_transfer_pq", rgb_visible, transfer_pq_applied);
INSTANTIATE_VISIBLE("color_step_transfer_hlg", rgb_visible, transfer_hlg_applied);
INSTANTIATE_VISIBLE("color_step_transfer_aces_cc", rgb_visible, transfer_aces_cc_applied);
INSTANTIATE_VISIBLE("color_step_transfer_log", rgb_visible, transfer_log_applied);
INSTANTIATE_VISIBLE("color_step_gamut_compression", rgb_visible, gamut_compression_applied);
INSTANTIATE_VISIBLE("color_step_gamut_check", rgb_visible, gamut_check_applied);
INSTANTIATE_VISIBLE("color_step_primary", rgb_visible, primary_applied);
INSTANTIATE_VISIBLE("color_step_tone", rgb_visible, tone_applied);
INSTANTIATE_VISIBLE("color_step_rgb_curve", rgb_visible, rgb_curve_applied);
INSTANTIATE_VISIBLE("color_step_hue_curve", rgb_visible, hue_curve_applied);
INSTANTIATE_VISIBLE("color_step_hue_range", rgb_visible, hue_range_applied);
INSTANTIATE_VISIBLE("color_step_hue_weight", rgb_visible, hue_weight_applied);
INSTANTIATE_VISIBLE("color_step_wheels", rgb_visible, wheels_applied);
INSTANTIATE_VISIBLE("color_step_ramp", rgb_visible, ramp_applied);
INSTANTIATE_VISIBLE("color_step_tone_curve_sigmoid", rgb_visible, tone_curve_sigmoid_applied);
INSTANTIATE_VISIBLE("color_step_tone_curve_segmented", rgb_visible, tone_curve_segmented_applied);
INSTANTIATE_VISIBLE("color_step_tone_curve_drago", rgb_visible, tone_curve_drago_applied);
INSTANTIATE_VISIBLE("color_step_tone_curve_reinhard", rgb_visible, tone_curve_reinhard_applied);
INSTANTIATE_VISIBLE("color_step_tone_curve_reinhard_extended", rgb_visible, tone_curve_reinhard_extended_applied);
INSTANTIATE_VISIBLE("color_step_tone_curve_hable", rgb_visible, tone_curve_hable_applied);
INSTANTIATE_VISIBLE("color_step_eetf", rgb_visible, eetf_applied);
INSTANTIATE_VISIBLE("color_step_negative_desaturation", rgb_visible, negative_desaturation_applied);
INSTANTIATE_VISIBLE("color_step_pbr_neutral", rgb_visible, pbr_neutral_applied);
INSTANTIATE_VISIBLE("color_step_photoreceptor", rgb_visible, photoreceptor_applied);
INSTANTIATE_VISIBLE("color_step_film", rgb_visible, film_nonzero_applied);
INSTANTIATE_VISIBLE("color_step_aces_fitted", rgb_visible, aces_fitted_applied);
INSTANTIATE_VISIBLE("color_step_aces_forward", rgb_visible, aces_forward_applied);
INSTANTIATE_VISIBLE("color_step_aces_inverse", rgb_visible, aces_inverse_applied);

[[kernel]] void color_program(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    const device uchar* steps [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    output.write(color_run(input.read(position), position, texture_extent(output), steps), position);
}

[[kernel]] void color_program_table(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    const device uchar* steps [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    metal::visible_function_table<float4(float4, uint2, uint2, const device uchar*)> table [[buffer(2)]],
    constant uint& step_count [[buffer(3)]],
    constant uint* step_indices [[buffer(4)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const uint2 extent = texture_extent(output);
    const auto execute = [&](const auto& self, const float4 color, const device uchar* const record, const uint index) -> float4 {
        return index < step_count ? self(self, table[step_indices[index]](color, position, extent, record), next_record(record), index + 1U) : color;
    };
    output.write(execute(execute, input.read(position), steps, 0U), position);
}

[[kernel]] void color_cube3d(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Cube3d_parameters& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float4 color = input.read(position);
    const float3 mapped = is_function_constant_defined(cube3d_tetrahedral) ? (cube3d_tetrahedral ? cube3d_sampled<true>(color.rgb, parameters) : cube3d_sampled<false>(color.rgb, parameters))
                                                                           : cube3d_applied(color.rgb, parameters);
    output.write(float4(mapped, color.a), position);
}

[[kernel]] void color_aces(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Aces_parameters& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float4 color = input.read(position);
    const float3 mapped = is_function_constant_defined(aces_inverted)
                              ? (aces_inverted ? aces_output<true>(parameters.rendering, parameters.tables, color.rgb) : aces_output<false>(parameters.rendering, parameters.tables, color.rgb))
                              : (parameters.inverted != 0U ? aces_output<true>(parameters.rendering, parameters.tables, color.rgb) : aces_output<false>(parameters.rendering, parameters.tables, color.rgb));
    output.write(float4(mapped, color.a), position);
}

[[kernel]] void signal_color(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    constant Signal_color& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    output.write(float4(parameters.color), grid_position(within, origin));
}

[[kernel]] void aces_rendering(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Aces_rendering& rendering [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    output.write(aces_table_entry(rendering, position), position);
}
