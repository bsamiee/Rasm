#include "graphics/imaging/color/aces.h"
#include "graphics/imaging/color/gamuts.h"
#include "graphics/imaging/color/grading.h"
#include "graphics/imaging/color/luts.h"
#include "graphics/imaging/color/tone.h"
#include "graphics/imaging/color/transfers.h"
#include "graphics/shading/color.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/sampling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PROGRAM]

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

// --- [ALPHA]

[[stitchable]] auto unpremultiply(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return unpremultiply_translucent(color); }

[[stitchable]] auto premultiply(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return premultiply_translucent(color); }

// --- [LUTS]

INSTANTIATE_STITCHABLE("cube", rgb_step, cube_applied);
INSTANTIATE_STITCHABLE("channel_curve", rgb_step, channel_curve_applied);
INSTANTIATE_STITCHABLE("range", rgb_step, range_applied);
INSTANTIATE_STITCHABLE("cdl", rgb_step, cdl_applied);

[[stitchable]] auto affine(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4((transform(parameters_of<Affine_parameters>(step).matrix) * float4(color.rgb, 1.0F)).rgb, color.a);
}

// --- [TRANSFERS]

INSTANTIATE_STITCHABLE("log", rgb_step, log_applied);
INSTANTIATE_STITCHABLE("exponent", rgb_step, exponent_applied);
INSTANTIATE_STITCHABLE("transfer_gamma", rgb_step, transfer_gamma_applied);
INSTANTIATE_STITCHABLE("transfer_pq", rgb_step, transfer_pq_applied);
INSTANTIATE_STITCHABLE("transfer_hlg", rgb_step, transfer_hlg_applied);
INSTANTIATE_STITCHABLE("transfer_aces_cc", rgb_step, transfer_aces_cc_applied);
INSTANTIATE_STITCHABLE("transfer_log", rgb_step, transfer_log_applied);

// --- [GAMUTS]

INSTANTIATE_STITCHABLE("gamut_compression", rgb_step, gamut_compression_applied);
INSTANTIATE_STITCHABLE("gamut_check", rgb_step, gamut_check_applied);

// --- [GRADING]

INSTANTIATE_STITCHABLE("primary", rgb_step, primary_applied);
INSTANTIATE_STITCHABLE("tone", rgb_step, tone_applied);
INSTANTIATE_STITCHABLE("rgb_curve", rgb_step, rgb_curve_applied);
INSTANTIATE_STITCHABLE("hue_curve", rgb_step, hue_curve_applied);
INSTANTIATE_STITCHABLE("hue_range", rgb_step, hue_range_applied);
INSTANTIATE_STITCHABLE("hue_weight", rgb_step, hue_weight_applied);
INSTANTIATE_STITCHABLE("wheels", rgb_step, wheels_applied);
INSTANTIATE_STITCHABLE("ramp", rgb_step, ramp_applied);

// --- [TONE]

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

// --- [ACES]

INSTANTIATE_STITCHABLE("aces_fitted", rgb_step, aces_fitted_applied);

[[stitchable]] auto aces(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    const auto [tables, rendering, inverted] = parameters_of<Aces_parameters>(step);
    return float4(inverted != 0U ? aces_output<true>(rendering, tables, color.rgb) : aces_output<false>(rendering, tables, color.rgb), color.a);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void color_program(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    const device uchar* steps [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    output.write(color_run(input.read(position), position, texture_extent(output), steps), position);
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
