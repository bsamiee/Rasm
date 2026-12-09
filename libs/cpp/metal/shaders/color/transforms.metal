#include "metal/shaders/color/aces.h"
#include "metal/shaders/color/gamuts.h"
#include "metal/shaders/color/grading.h"
#include "metal/shaders/color/luts.h"
#include "metal/shaders/color/tone.h"
#include "metal/shaders/color/transfers.h"
#include "metal/shaders/shared/shader_types.h"

#define STITCH_RGB(name, params) \
    [[stitchable]] auto name(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 { return float4(name##_applied(color.rgb, parameters_of<params>(step)), color.a); }

#define STITCH_RGB0(name) \
    [[stitchable]] auto name(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(name##_applied(color.rgb), color.a); }

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PROGRAM]

[[visible]] auto color_run(float4 color, uint2 position, uint2 extent, const device uchar* step) -> float4;

[[stitchable]] auto next_step(const device uchar* const step) -> const device uchar* { return next_record(step); }

// --- [ALPHA]

[[stitchable]] auto unpremultiply(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return unassociated(color); }

[[stitchable]] auto premultiply(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return associated(color); }

// --- [LUTS]

STITCH_RGB(cube, Cube_parameters)
STITCH_RGB(channel_curve, Channel_curve_parameters)
STITCH_RGB(range, Range_parameters)
STITCH_RGB(cdl, Cdl_parameters)

[[stitchable]] auto affine(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4((transform(parameters_of<Affine_parameters>(step).matrix) * float4(color.rgb, 1.0F)).rgb, color.a);
}

// --- [TRANSFERS]

STITCH_RGB(log, Log_parameters)
STITCH_RGB(exponent, Exponent_parameters)
STITCH_RGB(transfer_gamma, Transfer_gamma_parameters)
STITCH_RGB(transfer_pq, Transfer_pq_parameters)
STITCH_RGB(transfer_hlg, Transfer_hlg_parameters)
STITCH_RGB(transfer_aces_cc, Transfer_parameters)
STITCH_RGB(transfer_log, Transfer_log_parameters)

// --- [GAMUTS]

STITCH_RGB(gamut_compression, Gamut_compression_parameters)

// --- [GRADING]

STITCH_RGB(primary, Primary_parameters)
STITCH_RGB(tone, Tone_parameters)
STITCH_RGB(rgb_curve, Rgb_curve_parameters)
STITCH_RGB(hue_curve, Hue_curve_parameters)
STITCH_RGB(hue_range, Hue_range_parameters)
STITCH_RGB(wheels, Wheels_parameters)
STITCH_RGB(ramp, Ramp_parameters)

// --- [TONE]

STITCH_RGB(tone_curve_sigmoid, Tone_curve_sigmoid_parameters)
STITCH_RGB(tone_curve_segmented, Tone_curve_segmented_parameters)
STITCH_RGB(tone_curve_drago, Tone_curve_drago_parameters)
STITCH_RGB(tone_curve_reinhard, Tone_curve_parameters)
STITCH_RGB(tone_curve_reinhard_extended, Tone_curve_reinhard_extended_parameters)
STITCH_RGB(tone_curve_hable, Tone_curve_hable_parameters)
STITCH_RGB(eetf, Eetf_parameters)
STITCH_RGB0(negative_desaturation)
STITCH_RGB0(pbr_neutral)
STITCH_RGB(photoreceptor, Photoreceptor_parameters)
STITCH_RGB(film, Film_parameters)

// --- [ACES]

[[stitchable]] auto aces(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    const device Aces_parameters& parameters = parameters_of<Aces_parameters>(step);
    const Aces_odt_parameters odt = aces_odt_parameters(parameters.rendering);
    return float4(parameters.inverted != 0U ? aces_output_inverse(odt, parameters.tables, color.rgb) : aces_output_forward(odt, parameters.tables, color.rgb), color.a);
}

#undef STITCH_RGB
#undef STITCH_RGB0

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

[[kernel]] void aces_tables(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device Aces_tables& rendering [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    output.write(aces_table_entry(aces_odt_parameters(rendering), position), position);
}
