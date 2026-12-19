#include "graphics/imaging/color/aces.h"
#include "graphics/imaging/color/gamuts.h"
#include "graphics/imaging/color/grading.h"
#include "graphics/imaging/color/luts.h"
#include "graphics/imaging/color/tone.h"
#include "graphics/imaging/color/transfers.h"
#include "graphics/imaging/grid.h"
#include "graphics/shading/color.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/sampling.h"

#define INSTANTIATE_VISIBLE(name, form, ...) template [[host_name(name)]] [[visible]] decltype(form<__VA_ARGS__>) form<__VA_ARGS__>

#define INSTANTIATE_COLOR_STEP(name, applied) \
    INSTANTIATE_STITCHABLE(name, rgb_step, applied); \
    INSTANTIATE_VISIBLE("color_step_" name, rgb_visible, applied)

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

inline auto aces_applied(const float3 color, const Aces_parameters parameters) -> float3 {
    const bool inverted = is_function_constant_defined(aces_inverted) ? aces_inverted : parameters.inverted != 0U;
    return inverted ? aces_inverse_applied(color, parameters) : aces_forward_applied(color, parameters);
}

inline auto film_transformed(const float4 color, const device uchar* const step) -> float4 { return metal::all(color == 0.0F) ? color : stepped(color, step, film_applied); }

template <bool Premultiply>
[[visible]] auto alpha_visible(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 {
    return Premultiply ? premultiply_translucent(color) : unpremultiply_translucent(color);
}

[[stitchable]] auto unpremultiply(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return unpremultiply_translucent(color); }

[[stitchable]] auto premultiply(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return premultiply_translucent(color); }

INSTANTIATE_COLOR_STEP("cube", cube_applied);
INSTANTIATE_COLOR_STEP("cube3d", cube3d_applied);
INSTANTIATE_COLOR_STEP("channel_curve", channel_curve_applied);
INSTANTIATE_COLOR_STEP("range", range_applied);
INSTANTIATE_COLOR_STEP("cdl", cdl_applied);

INSTANTIATE_COLOR_STEP("affine", affine_applied);

INSTANTIATE_COLOR_STEP("log", log_applied);
INSTANTIATE_COLOR_STEP("exponent", exponent_applied);
INSTANTIATE_COLOR_STEP("transfer_gamma", transfer_gamma_applied);
INSTANTIATE_COLOR_STEP("transfer_pq", transfer_pq_applied);
INSTANTIATE_COLOR_STEP("transfer_hlg", transfer_hlg_applied);
INSTANTIATE_COLOR_STEP("transfer_aces_cc", transfer_aces_cc_applied);
INSTANTIATE_COLOR_STEP("transfer_log", transfer_log_applied);

INSTANTIATE_COLOR_STEP("gamut_compression", gamut_compression_applied);
INSTANTIATE_COLOR_STEP("gamut_check", gamut_check_applied);

INSTANTIATE_COLOR_STEP("primary", primary_applied);
INSTANTIATE_COLOR_STEP("tone", tone_applied);
INSTANTIATE_COLOR_STEP("rgb_curve", rgb_curve_applied);
INSTANTIATE_COLOR_STEP("hue_curve", hue_curve_applied);
INSTANTIATE_COLOR_STEP("hue_range", hue_range_applied);
INSTANTIATE_COLOR_STEP("hue_weight", hue_weight_applied);
INSTANTIATE_COLOR_STEP("wheels", wheels_applied);
INSTANTIATE_COLOR_STEP("ramp", ramp_applied);

INSTANTIATE_COLOR_STEP("tone_curve_sigmoid", tone_curve_sigmoid_applied);
INSTANTIATE_COLOR_STEP("tone_curve_segmented", tone_curve_segmented_applied);
INSTANTIATE_COLOR_STEP("tone_curve_drago", tone_curve_drago_applied);
INSTANTIATE_COLOR_STEP("tone_curve_reinhard", tone_curve_reinhard_applied);
INSTANTIATE_COLOR_STEP("tone_curve_reinhard_extended", tone_curve_reinhard_extended_applied);
INSTANTIATE_COLOR_STEP("tone_curve_hable", tone_curve_hable_applied);
INSTANTIATE_COLOR_STEP("eetf", eetf_applied);
INSTANTIATE_COLOR_STEP("negative_desaturation", negative_desaturation_applied);
INSTANTIATE_COLOR_STEP("pbr_neutral", pbr_neutral_applied);
INSTANTIATE_COLOR_STEP("photoreceptor", photoreceptor_applied);

[[stitchable]] auto film(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 { return film_transformed(color, step); }

INSTANTIATE_COLOR_STEP("aces_fitted", aces_fitted_applied);
INSTANTIATE_COLOR_STEP("aces_forward", aces_forward_applied);
INSTANTIATE_COLOR_STEP("aces_inverse", aces_inverse_applied);

[[stitchable]] auto aces(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 { return stepped(color, step, aces_applied); }

INSTANTIATE_VISIBLE("color_step_unpremultiply", alpha_visible, false);
INSTANTIATE_VISIBLE("color_step_premultiply", alpha_visible, true);

[[visible]] auto color_step_film(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 { return film_transformed(color, step); }

[[kernel]] void color_program(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    const device uchar* steps [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    output.write(color_run(input.read(position), position, texture_extent(output), steps), position);
}

[[kernel]] void color_program_table(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    const device uchar* steps [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    metal::visible_function_table<float4(float4, uint2, uint2, const device uchar*)> table [[buffer(2)]],
    constant uint& step_count [[buffer(3)]],
    constant uint* step_indices [[buffer(4)]]) {
    const uint2 position = grid_position(origin);
    const uint2 extent = texture_extent(output);
    const auto execute = [&](const auto& self, const float4 color, const device uchar* const record, const uint index) -> float4 {
        return index < step_count ? self(self, table[step_indices[index]](color, position, extent, record), next_record(record), index + 1U) : color;
    };
    output.write(execute(execute, input.read(position), steps, 0U), position);
}

[[kernel]] void color_cube3d(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Cube3d_parameters& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const float4 color = input.read(position);
    const bool tetrahedral = is_function_constant_defined(cube3d_tetrahedral) ? cube3d_tetrahedral : parameters.interpolation == lut_interpolation_code_tetrahedral;
    const float3 mapped = tetrahedral ? cube3d_sampled<true>(color.rgb, parameters) : cube3d_sampled<false>(color.rgb, parameters);
    output.write(float4(mapped, color.a), position);
}

[[kernel]] void color_aces(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Aces_parameters& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const float4 color = input.read(position);
    output.write(float4(aces_applied(color.rgb, parameters), color.a), position);
}

[[kernel]] void signal_color(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Signal_color& parameters [[buffer(0)]], constant metal_grid_origin& origin [[buffer(1)]]) {
    output.write(float4(parameters.color), grid_position(origin));
}

[[kernel]] void aces_rendering(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Aces_rendering& rendering [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(aces_table_entry(rendering, position), position);
}
