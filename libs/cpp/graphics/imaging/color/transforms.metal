#include "graphics/imaging/color/aces.h"
#include "graphics/imaging/color/composite.h"
#include "graphics/imaging/color/dither.h"
#include "graphics/imaging/color/gamuts.h"
#include "graphics/imaging/color/grading.h"
#include "graphics/imaging/color/keying.h"
#include "graphics/imaging/color/luts.h"
#include "graphics/imaging/color/sight.h"
#include "graphics/imaging/color/steps.h"
#include "graphics/imaging/color/tone.h"
#include "graphics/imaging/color/transfers.h"
#include "graphics/imaging/print/spot_colors.h"
#include "graphics/shading/color.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/sampling.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[stitchable]] auto next_step(const device uchar* const step) -> const device uchar* { return next_record(step); }

template <auto& Applied>
[[stitchable]] auto color_step(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    return run<Applied>(color, shading::sample_position(position), step);
}

#define STEP(name) \
    [[stitchable]] auto name(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 { \
        return run<name##_applied>(color, shading::sample_position(position), step); \
    }
#define INSTANTIATE_TONE_CURVE(name, parameters) INSTANTIATE_STITCHABLE(#name, color_step, tone_curve_applied<name##_shown, name##_restored, parameters>)

STEP(cube)
STEP(channel_curve)
STEP(range)
STEP(cdl)
STEP(affine)
STEP(log)
STEP(exponent)
STEP(transfer_gamma)
STEP(transfer_pq)
STEP(transfer_hlg)
STEP(transfer_aces_cc)
STEP(transfer_log)
STEP(gamut_compression)
STEP(gamut_check)
STEP(primary)
STEP(tone)
STEP(rgb_curve)
STEP(hue_curve)
STEP(hue_range)
STEP(hue_weight)
STEP(selective_color)
STEP(wheels)
STEP(ramp)
STEP(eetf)
STEP(negative_desaturation)
STEP(photoreceptor)
STEP(aces)
STEP(chroma_key)
STEP(threshold_matte)
STEP(color_fill)
STEP(night_sight)
STEP(quantized)
STEP(halftone)
INSTANTIATE_TONE_CURVE(tone_curve_peak, Tone_curve_peak_parameters);
INSTANTIATE_TONE_CURVE(tone_curve_sigmoid, Tone_curve_sigmoid_parameters);
INSTANTIATE_TONE_CURVE(tone_curve_segmented, Tone_curve_segmented_parameters);
INSTANTIATE_TONE_CURVE(tone_curve_drago, Tone_curve_drago_parameters);
INSTANTIATE_TONE_CURVE(tone_curve_reinhard, Tone_curve_parameters);
INSTANTIATE_TONE_CURVE(tone_curve_reinhard_extended, Tone_curve_reinhard_extended_parameters);
INSTANTIATE_TONE_CURVE(tone_curve_hable, Tone_curve_hable_parameters);
INSTANTIATE_TONE_CURVE(pbr_neutral, Tone_curve_parameters);
INSTANTIATE_TONE_CURVE(aces_fitted, Tone_curve_parameters);

[[stitchable]] auto unpremultiply(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return unpremultiply_translucent(color); }

[[stitchable]] auto premultiply(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return premultiply_translucent(color); }

[[visible]] auto color_run(float4 color, uint2 position, uint2 extent, const device uchar* step) -> float4;

[[kernel]] void color_program(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> input [[texture(1)]], const device uchar* steps [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(color_run(input.read(position), position, texture_extent(output), steps), position);
}

[[fragment]] auto color_program_fragment(
    const float4 at [[position]], metal::texture2d<float, metal::access::read> input [[texture(1)]], const device uchar* steps [[buffer(0)]], constant uint2& extent [[buffer(1)]]) -> float4 {
    const uint2 position = uint2(at.xy);
    return color_run(input.read(position), position, extent, steps);
}

[[kernel]] void signal_color(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Signal_color& parameters [[buffer(0)]]) {
    output.write(float4(parameters.color), grid_position());
}

[[kernel]] void aces_rendering(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Aces_rendering& rendering [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(aces_table_entry(rendering, position, output.get_width()), position);
}
