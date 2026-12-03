#include <Aces.h>
#include <Blend.h>
#include <Gamuts.h>
#include <Grading.h>
#include <Luts.h>
#include <ShaderTypes.h>
#include <Tone.h>
#include <Transfers.h>

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PROGRAM]

[[visible]] auto color_run(float4 color, uint2 position, uint2 extent, const device uchar* step) -> float4;

[[stitchable]] auto next_step(const device uchar* const step) -> const device uchar* { return next_record(step); }

// --- [ALPHA]

[[stitchable]] auto unpremultiply(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return unassociated(color); }

[[stitchable]] auto premultiply(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return associated(color); }

// --- [LUTS]

[[stitchable]] auto cube(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(cube_applied(color.rgb, parameters_of<CubeParameters>(step)), color.a);
}

[[stitchable]] auto channel_curve(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(channel_curve_applied(color.rgb, parameters_of<ChannelCurveParameters>(step)), color.a);
}

[[stitchable]] auto affine(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4((transform(parameters_of<AffineParameters>(step).Matrix) * float4(color.rgb, 1.0F)).rgb, color.a);
}

[[stitchable]] auto range(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(range_applied(color.rgb, parameters_of<RangeParameters>(step)), color.a);
}

[[stitchable]] auto cdl(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 { return float4(cdl_applied(color.rgb, parameters_of<CdlParameters>(step)), color.a); }

// --- [TRANSFERS]

[[stitchable]] auto log(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 { return float4(log_applied(color.rgb, parameters_of<LogParameters>(step)), color.a); }

[[stitchable]] auto exponent(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(exponent_applied(color.rgb, parameters_of<ExponentParameters>(step)), color.a);
}

[[stitchable]] auto transfer_gamma(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(transfer_gamma_applied(color.rgb, parameters_of<TransferGammaParameters>(step)), color.a);
}

[[stitchable]] auto transfer_pq(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(transfer_pq_applied(color.rgb, parameters_of<TransferPqParameters>(step)), color.a);
}

[[stitchable]] auto transfer_hlg(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(transfer_hlg_applied(color.rgb, parameters_of<TransferHlgParameters>(step)), color.a);
}

[[stitchable]] auto transfer_aces_cc(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(transfer_aces_cc_applied(color.rgb, parameters_of<TransferParameters>(step)), color.a);
}

[[stitchable]] auto transfer_log(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(transfer_log_applied(color.rgb, parameters_of<TransferLogParameters>(step)), color.a);
}

// --- [GAMUTS]

[[stitchable]] auto gamut_compression(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(gamut_compression_applied(color.rgb, parameters_of<GamutCompressionParameters>(step)), color.a);
}

// --- [GRADING]

[[stitchable]] auto primary(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(primary_applied(color.rgb, parameters_of<PrimaryParameters>(step)), color.a);
}

[[stitchable]] auto tone(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(tone_applied(color.rgb, parameters_of<ToneParameters>(step)), color.a);
}

[[stitchable]] auto rgb_curve(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(rgb_curve_applied(color.rgb, parameters_of<RgbCurveParameters>(step)), color.a);
}

[[stitchable]] auto hue_curve(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(hue_curve_applied(color.rgb, parameters_of<HueCurveParameters>(step)), color.a);
}

[[stitchable]] auto hue_range(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(hue_range_applied(color.rgb, parameters_of<HueRangeParameters>(step)), color.a);
}

[[stitchable]] auto wheels(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(wheels_applied(color.rgb, parameters_of<WheelsParameters>(step)), color.a);
}

[[stitchable]] auto ramp(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(ramp_applied(color.rgb, parameters_of<RampParameters>(step)), color.a);
}

// --- [TONE]

[[stitchable]] auto tone_curve_sigmoid(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(tone_curve_sigmoid_applied(color.rgb, parameters_of<ToneCurveSigmoidParameters>(step)), color.a);
}

[[stitchable]] auto tone_curve_segmented(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(tone_curve_segmented_applied(color.rgb, parameters_of<ToneCurveSegmentedParameters>(step)), color.a);
}

[[stitchable]] auto tone_curve_drago(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(tone_curve_drago_applied(color.rgb, parameters_of<ToneCurveDragoParameters>(step)), color.a);
}

[[stitchable]] auto tone_curve_reinhard(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(tone_curve_reinhard_applied(color.rgb, parameters_of<ToneCurveParameters>(step)), color.a);
}

[[stitchable]] auto tone_curve_reinhard_extended(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(tone_curve_reinhard_extended_applied(color.rgb, parameters_of<ToneCurveReinhardExtendedParameters>(step)), color.a);
}

[[stitchable]] auto tone_curve_hable(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(tone_curve_hable_applied(color.rgb, parameters_of<ToneCurveHableParameters>(step)), color.a);
}

[[stitchable]] auto eetf(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(eetf_applied(color.rgb, parameters_of<EetfParameters>(step)), color.a);
}

[[stitchable]] auto negative_desaturation(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(negative_desaturation_applied(color.rgb), color.a); }

[[stitchable]] auto pbr_neutral(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(pbr_neutral_applied(color.rgb), color.a); }

[[stitchable]] auto photoreceptor(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(photoreceptor_applied(color.rgb, parameters_of<PhotoreceptorParameters>(step)), color.a);
}

[[stitchable]] auto film(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(film_applied(color.rgb, parameters_of<FilmParameters>(step)), color.a);
}

// --- [ACES]

[[stitchable]] auto aces(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    const device AcesParameters& parameters = parameters_of<AcesParameters>(step);
    const AcesOdtParameters odt = aces_odt_parameters(parameters.Rendering);
    return float4(parameters.Inverted != 0U ? aces_output_inverse(odt, parameters.Tables, color.rgb) : aces_output_forward(odt, parameters.Tables, color.rgb), color.a);
}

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
