#include "graphics/imaging/color/aces.h"
#include "graphics/imaging/color/gamuts.h"
#include "graphics/imaging/color/grading.h"
#include "graphics/imaging/color/luts.h"
#include "graphics/imaging/color/tone.h"
#include "graphics/imaging/color/transfers.h"
#include "graphics/shading/color.h"
#include "graphics/shading/primitives.h"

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

template [[host_name("cube")]] [[stitchable]] decltype(rgb_step<cube_applied>) rgb_step<cube_applied>;
template [[host_name("channel_curve")]] [[stitchable]] decltype(rgb_step<channel_curve_applied>) rgb_step<channel_curve_applied>;
template [[host_name("range")]] [[stitchable]] decltype(rgb_step<range_applied>) rgb_step<range_applied>;
template [[host_name("cdl")]] [[stitchable]] decltype(rgb_step<cdl_applied>) rgb_step<cdl_applied>;

[[stitchable]] auto affine(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4((transform(parameters_of<Affine_parameters>(step).matrix) * float4(color.rgb, 1.0F)).rgb, color.a);
}

// --- [TRANSFERS]

template [[host_name("log")]] [[stitchable]] decltype(rgb_step<log_applied>) rgb_step<log_applied>;
template [[host_name("exponent")]] [[stitchable]] decltype(rgb_step<exponent_applied>) rgb_step<exponent_applied>;
template [[host_name("transfer_gamma")]] [[stitchable]] decltype(rgb_step<transfer_gamma_applied>) rgb_step<transfer_gamma_applied>;
template [[host_name("transfer_pq")]] [[stitchable]] decltype(rgb_step<transfer_pq_applied>) rgb_step<transfer_pq_applied>;
template [[host_name("transfer_hlg")]] [[stitchable]] decltype(rgb_step<transfer_hlg_applied>) rgb_step<transfer_hlg_applied>;
template [[host_name("transfer_aces_cc")]] [[stitchable]] decltype(rgb_step<transfer_aces_cc_applied>) rgb_step<transfer_aces_cc_applied>;
template [[host_name("transfer_log")]] [[stitchable]] decltype(rgb_step<transfer_log_applied>) rgb_step<transfer_log_applied>;

// --- [GAMUTS]

template [[host_name("gamut_compression")]] [[stitchable]] decltype(rgb_step<gamut_compression_applied>) rgb_step<gamut_compression_applied>;

// --- [GRADING]

template [[host_name("primary")]] [[stitchable]] decltype(rgb_step<primary_applied>) rgb_step<primary_applied>;
template [[host_name("tone")]] [[stitchable]] decltype(rgb_step<tone_applied>) rgb_step<tone_applied>;
template [[host_name("rgb_curve")]] [[stitchable]] decltype(rgb_step<rgb_curve_applied>) rgb_step<rgb_curve_applied>;
template [[host_name("hue_curve")]] [[stitchable]] decltype(rgb_step<hue_curve_applied>) rgb_step<hue_curve_applied>;
template [[host_name("hue_range")]] [[stitchable]] decltype(rgb_step<hue_range_applied>) rgb_step<hue_range_applied>;
template [[host_name("hue_weight")]] [[stitchable]] decltype(rgb_step<hue_weight_applied>) rgb_step<hue_weight_applied>;
template [[host_name("wheels")]] [[stitchable]] decltype(rgb_step<wheels_applied>) rgb_step<wheels_applied>;
template [[host_name("ramp")]] [[stitchable]] decltype(rgb_step<ramp_applied>) rgb_step<ramp_applied>;

// --- [TONE]

template [[host_name("tone_curve_sigmoid")]] [[stitchable]] decltype(rgb_step<tone_curve_sigmoid_applied>) rgb_step<tone_curve_sigmoid_applied>;
template [[host_name("tone_curve_segmented")]] [[stitchable]] decltype(rgb_step<tone_curve_segmented_applied>) rgb_step<tone_curve_segmented_applied>;
template [[host_name("tone_curve_drago")]] [[stitchable]] decltype(rgb_step<tone_curve_drago_applied>) rgb_step<tone_curve_drago_applied>;
template [[host_name("tone_curve_reinhard")]] [[stitchable]] decltype(rgb_step<tone_curve_reinhard_applied>) rgb_step<tone_curve_reinhard_applied>;
template [[host_name("tone_curve_reinhard_extended")]] [[stitchable]] decltype(rgb_step<tone_curve_reinhard_extended_applied>) rgb_step<tone_curve_reinhard_extended_applied>;
template [[host_name("tone_curve_hable")]] [[stitchable]] decltype(rgb_step<tone_curve_hable_applied>) rgb_step<tone_curve_hable_applied>;
template [[host_name("eetf")]] [[stitchable]] decltype(rgb_step<eetf_applied>) rgb_step<eetf_applied>;
template [[host_name("negative_desaturation")]] [[stitchable]] decltype(rgb_step<negative_desaturation_applied>) rgb_step<negative_desaturation_applied>;
template [[host_name("pbr_neutral")]] [[stitchable]] decltype(rgb_step<pbr_neutral_applied>) rgb_step<pbr_neutral_applied>;
template [[host_name("photoreceptor")]] [[stitchable]] decltype(rgb_step<photoreceptor_applied>) rgb_step<photoreceptor_applied>;
template [[host_name("film")]] [[stitchable]] decltype(rgb_step<film_applied>) rgb_step<film_applied>;

// --- [ACES]

template [[host_name("aces_fitted")]] [[stitchable]] decltype(rgb_step<aces_fitted_applied>) rgb_step<aces_fitted_applied>;

[[stitchable]] auto aces(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    const auto [tables, rendering, inverted] = parameters_of<Aces_parameters>(step);
    return float4(inverted != 0U ? aces_output_inverse(rendering, tables, color.rgb) : aces_output_forward(rendering, tables, color.rgb), color.a);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void color_program(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    const device uchar* steps [[buffer(0)]],
    constant rasm_metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    output.write(color_run(input.read(position), position, uint2(output.get_width(), output.get_height()), steps), position);
}

[[kernel]] void signal_color(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    constant Signal_color& parameters [[buffer(0)]],
    constant rasm_metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    output.write(float4(parameters.color), grid_position(within, origin));
}

[[kernel]] void aces_rendering(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Aces_rendering& rendering [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    output.write(aces_table_entry(rendering, position), position);
}
