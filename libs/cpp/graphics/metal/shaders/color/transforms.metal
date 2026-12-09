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

STITCH_RGB(cube, CubeParameters)
STITCH_RGB(channel_curve, ChannelCurveParameters)
STITCH_RGB(range, RangeParameters)
STITCH_RGB(cdl, CdlParameters)

[[stitchable]] auto affine(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4((transform(parameters_of<AffineParameters>(step).Matrix) * float4(color.rgb, 1.0F)).rgb, color.a);
}

// --- [TRANSFERS]

STITCH_RGB(log, LogParameters)
STITCH_RGB(exponent, ExponentParameters)
STITCH_RGB(transfer_gamma, TransferGammaParameters)
STITCH_RGB(transfer_pq, TransferPqParameters)
STITCH_RGB(transfer_hlg, TransferHlgParameters)
STITCH_RGB(transfer_aces_cc, TransferParameters)
STITCH_RGB(transfer_log, TransferLogParameters)

// --- [GAMUTS]

STITCH_RGB(gamut_compression, GamutCompressionParameters)

// --- [GRADING]

STITCH_RGB(primary, PrimaryParameters)
STITCH_RGB(tone, ToneParameters)
STITCH_RGB(rgb_curve, RgbCurveParameters)
STITCH_RGB(hue_curve, HueCurveParameters)
STITCH_RGB(hue_range, HueRangeParameters)
STITCH_RGB(wheels, WheelsParameters)
STITCH_RGB(ramp, RampParameters)

// --- [TONE]

STITCH_RGB(tone_curve_sigmoid, ToneCurveSigmoidParameters)
STITCH_RGB(tone_curve_segmented, ToneCurveSegmentedParameters)
STITCH_RGB(tone_curve_drago, ToneCurveDragoParameters)
STITCH_RGB(tone_curve_reinhard, ToneCurveParameters)
STITCH_RGB(tone_curve_reinhard_extended, ToneCurveReinhardExtendedParameters)
STITCH_RGB(tone_curve_hable, ToneCurveHableParameters)
STITCH_RGB(eetf, EetfParameters)
STITCH_RGB0(negative_desaturation)
STITCH_RGB0(pbr_neutral)
STITCH_RGB(photoreceptor, PhotoreceptorParameters)
STITCH_RGB(film, FilmParameters)

// --- [ACES]

[[stitchable]] auto aces(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    const device AcesParameters& parameters = parameters_of<AcesParameters>(step);
    const AcesOdtParameters odt = aces_odt_parameters(parameters.Rendering);
    return float4(parameters.Inverted != 0U ? aces_output_inverse(odt, parameters.Tables, color.rgb) : aces_output_forward(odt, parameters.Tables, color.rgb), color.a);
}

#undef STITCH_RGB
#undef STITCH_RGB0

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void color_program(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                              metal::texture2d<float, metal::access::read> input [[texture(1)]],
                              const device uchar* steps [[buffer(0)]],
                              constant GridOrigin& origin [[buffer(1)]],
                              const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    output.write(color_run(input.read(position), position, uint2(output.get_width(), output.get_height()), steps), position);
}

[[kernel]] void signal_color(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                             constant SignalColor& parameters [[buffer(0)]],
                             constant GridOrigin& origin [[buffer(1)]],
                             const uint2 within [[thread_position_in_grid]]) {
    output.write(float4(parameters.Color), grid_position(within, origin));
}

[[kernel]] void aces_tables(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device AcesTables& rendering [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    output.write(aces_table_entry(aces_odt_parameters(rendering), position), position);
}
