#include "aces.h"
#include "dither.h"
#include "gamuts.h"
#include "grading.h"
#include "graphics/imaging/masks/keying.h"
#include "graphics/imaging/print/separations.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "layers.h"
#include "luts.h"
#include "night_vision.h"
#include "program.h"
#include "tone.h"
#include "transfers.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[stitchable]] auto next_step(const device uchar* const step) -> const device uchar* { return next_record(step); }

template <auto& Applied>
[[stitchable]] auto color_step(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    return run<Applied>(color, {shading::sample_position(position), float2(extent)}, step);
}

#define INSTANTIATE_COLOR_STEP(name) INSTANTIATE(#name, stitchable, color_step, name##_applied)
#define INSTANTIATE_TONE_CURVE(name, parameters) INSTANTIATE(#name, stitchable, color_step, tone_curve_applied<name##_shown, name##_restored, parameters>)

INSTANTIATE_COLOR_STEP(cube);
INSTANTIATE_COLOR_STEP(channel_curve);
INSTANTIATE_COLOR_STEP(range);
INSTANTIATE_COLOR_STEP(cdl);
INSTANTIATE_COLOR_STEP(affine);
INSTANTIATE_COLOR_STEP(log);
INSTANTIATE_COLOR_STEP(exponent);
INSTANTIATE_COLOR_STEP(transfer_gamma);
INSTANTIATE_COLOR_STEP(transfer_pq);
INSTANTIATE_COLOR_STEP(transfer_hlg);
INSTANTIATE_COLOR_STEP(transfer_aces_cc);
INSTANTIATE_COLOR_STEP(transfer_log);
INSTANTIATE_COLOR_STEP(gamut_compression);
INSTANTIATE_COLOR_STEP(gamut_check);
INSTANTIATE_COLOR_STEP(primary);
INSTANTIATE_COLOR_STEP(tone);
INSTANTIATE_COLOR_STEP(rgb_curve);
INSTANTIATE_COLOR_STEP(hue_curve);
INSTANTIATE_COLOR_STEP(hue_range);
INSTANTIATE_COLOR_STEP(hue_weight);
INSTANTIATE_COLOR_STEP(selective_color);
INSTANTIATE_COLOR_STEP(wheels);
INSTANTIATE_COLOR_STEP(ramp);
INSTANTIATE_COLOR_STEP(eetf);
INSTANTIATE_COLOR_STEP(negative_desaturation);
INSTANTIATE_COLOR_STEP(photoreceptor);
INSTANTIATE_COLOR_STEP(aces);
INSTANTIATE_COLOR_STEP(chroma_key);
INSTANTIATE_COLOR_STEP(threshold_matte);
INSTANTIATE_COLOR_STEP(color_fill);
INSTANTIATE_COLOR_STEP(night_sight);
INSTANTIATE_COLOR_STEP(quantized);
INSTANTIATE_COLOR_STEP(halftone);
INSTANTIATE("imaging_selective_grade", stitchable, color_step, selective_grade_applied);
INSTANTIATE("imaging_color_moves", stitchable, color_step, color_moves_applied);
INSTANTIATE("imaging_gamut_fit", stitchable, color_step, gamut_fit_applied);
INSTANTIATE_TONE_CURVE(tone_curve_sigmoid, Tone_curve_sigmoid_parameters);
INSTANTIATE_TONE_CURVE(tone_curve_rational, Tone_curve_rational_parameters);
INSTANTIATE_TONE_CURVE(tone_curve_segmented, Tone_curve_segmented_parameters);
INSTANTIATE_TONE_CURVE(tone_curve_logarithmic, Tone_curve_logarithmic_parameters);
INSTANTIATE_TONE_CURVE(pbr_neutral, Tone_curve_parameters);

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
