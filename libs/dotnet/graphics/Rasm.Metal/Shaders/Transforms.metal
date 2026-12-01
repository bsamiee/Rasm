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

[[stitchable]] auto cube(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 { return float4(cube_applied(color.rgb, terms_of<CubeTerms>(step)), color.a); }

[[stitchable]] auto channel_curve(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(channel_curve_applied(color.rgb, terms_of<ChannelCurveTerms>(step)), color.a);
}

[[stitchable]] auto affine(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4((transform(terms_of<AffineTerms>(step).Matrix) * float4(color.rgb, 1.0f)).rgb, color.a);
}

[[stitchable]] auto range(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 { return float4(range_applied(color.rgb, terms_of<RangeTerms>(step)), color.a); }

[[stitchable]] auto cdl(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 { return float4(cdl_applied(color.rgb, terms_of<CdlTerms>(step)), color.a); }

// --- [TRANSFERS]

[[stitchable]] auto log(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 { return float4(log_applied(color.rgb, terms_of<LogTerms>(step)), color.a); }

[[stitchable]] auto exponent(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(exponent_applied(color.rgb, terms_of<ExponentTerms>(step)), color.a);
}

[[stitchable]] auto transfer_linear(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return color; }

[[stitchable]] auto transfer_gamma(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(transfer_gamma_applied(color.rgb, terms_of<TransferGammaTerms>(step)), color.a);
}

[[stitchable]] auto transfer_pq(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(transfer_pq_applied(color.rgb, terms_of<TransferPqTerms>(step)), color.a);
}

[[stitchable]] auto transfer_hlg(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(transfer_hlg_applied(color.rgb, terms_of<TransferHlgTerms>(step)), color.a);
}

[[stitchable]] auto transfer_aces_cc(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(transfer_aces_cc_applied(color.rgb, terms_of<TransferTerms>(step)), color.a);
}

[[stitchable]] auto transfer_log(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(transfer_log_applied(color.rgb, terms_of<TransferLogTerms>(step)), color.a);
}

// --- [GAMUTS]

[[stitchable]] auto gamut_compression(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(gamut_compression_applied(color.rgb, terms_of<GamutCompressionTerms>(step)), color.a);
}

// --- [GRADING]

[[stitchable]] auto primary(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(primary_applied(color.rgb, terms_of<PrimaryTerms>(step)), color.a);
}

[[stitchable]] auto tone(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 { return float4(tone_applied(color.rgb, terms_of<ToneTerms>(step)), color.a); }

[[stitchable]] auto rgb_curve(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(rgb_curve_applied(color.rgb, terms_of<RgbCurveTerms>(step)), color.a);
}

[[stitchable]] auto hue_curve(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(hue_curve_applied(color.rgb, terms_of<HueCurveTerms>(step)), color.a);
}

[[stitchable]] auto hue_range(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(hue_range_applied(color.rgb, terms_of<HueRangeTerms>(step)), color.a);
}

[[stitchable]] auto wheels(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 { return float4(wheels_applied(color.rgb, terms_of<WheelsTerms>(step)), color.a); }

[[stitchable]] auto ramp(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 { return float4(ramp_applied(color.rgb, terms_of<RampTerms>(step)), color.a); }

// --- [TONE]

[[stitchable]] auto tone_curve_sigmoid(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(tone_curve_sigmoid_applied(color.rgb, terms_of<ToneCurveSigmoidTerms>(step)), color.a);
}

[[stitchable]] auto tone_curve_segmented(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(tone_curve_segmented_applied(color.rgb, terms_of<ToneCurveSegmentedTerms>(step)), color.a);
}

[[stitchable]] auto tone_curve_drago(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(tone_curve_drago_applied(color.rgb, terms_of<ToneCurveDragoTerms>(step)), color.a);
}

[[stitchable]] auto tone_curve_reinhard(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(tone_curve_reinhard_applied(color.rgb, terms_of<ToneCurveTerms>(step)), color.a);
}

[[stitchable]] auto tone_curve_reinhard_extended(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(tone_curve_reinhard_extended_applied(color.rgb, terms_of<ToneCurveReinhardExtendedTerms>(step)), color.a);
}

[[stitchable]] auto tone_curve_hable(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(tone_curve_hable_applied(color.rgb, terms_of<ToneCurveHableTerms>(step)), color.a);
}

[[stitchable]] auto eetf(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 { return float4(eetf_applied(color.rgb, terms_of<EetfTerms>(step)), color.a); }

[[stitchable]] auto negative_desaturation(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(negative_desaturation_applied(color.rgb), color.a); }

[[stitchable]] auto pbr_neutral(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(pbr_neutral_applied(color.rgb), color.a); }

[[stitchable]] auto photoreceptor(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(photoreceptor_applied(color.rgb, terms_of<PhotoreceptorTerms>(step)), color.a);
}

[[stitchable]] auto film(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 { return float4(film_applied(color.rgb, terms_of<FilmTerms>(step)), color.a); }

// --- [ACES]

[[stitchable]] auto aces(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    const device AcesTerms& terms = terms_of<AcesTerms>(step);
    const AcesParameters parameters = aces_parameters(terms.Rendering);
    return float4(terms.Inverted != 0u ? aces_output_inverse(parameters, terms.Tables, color.rgb) : aces_output_forward(parameters, terms.Tables, color.rgb), color.a);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void color_program(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                              metal::texture2d<float, metal::access::read> input [[texture(1)]],
                              const device uchar* steps [[buffer(0)]],
                              const uint2 position [[thread_position_in_grid]]) {
    output.write(color_run(input.read(position), position, uint2(output.get_width(), output.get_height()), steps), position);
}

[[kernel]] void signal_color(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant SignalColor& terms [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    output.write(float4(terms.Color), position);
}

[[kernel]] void aces_tables(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device AcesTables& rendering [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    output.write(aces_table_entry(aces_parameters(rendering), position), position);
}
