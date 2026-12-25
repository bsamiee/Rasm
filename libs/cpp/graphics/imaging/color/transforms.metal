#include "graphics/imaging/color/aces.h"
#include "graphics/imaging/color/composite.h"
#include "graphics/imaging/color/gamuts.h"
#include "graphics/imaging/color/grading.h"
#include "graphics/imaging/color/keying.h"
#include "graphics/imaging/color/luts.h"
#include "graphics/imaging/color/steps.h"
#include "graphics/imaging/color/tone.h"
#include "graphics/imaging/color/transfers.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/color.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/sampling.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef metal::visible_function_table<float4(float4, uint2, uint2, const device uchar*)> Color_steps;

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto tabled(
    const Color_steps table, const uint count, constant uint* const indices, const float4 color, const uint2 position, const uint2 extent, const device uchar* const steps) -> float4 {
    struct Stage {
        float4 color;
        const device uchar* record;
    };

    return fold(Steps<color_program_limit_steps>(count), Stage{color, steps}, [&](const uint index, const Stage prior) {
        return Stage{table[indices[index]](prior.color, position, extent, prior.record), next_record(prior.record)};
    }).color;
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[stitchable]] auto next_step(const device uchar* const step) -> const device uchar* { return next_record(step); }

template <auto& Applied>
[[stitchable]] auto color_step(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    return run<Applied>(color, shading::sample_position(position), step);
}

#define INSTANTIATE_STEP(name) INSTANTIATE_STITCHABLE(#name, color_step, name##_applied)
#define INSTANTIATE_TONE_CURVE(name, parameters) INSTANTIATE_STITCHABLE(#name, color_step, tone_curve_applied<name##_shown, name##_restored, parameters>)

INSTANTIATE_STEP(cube);
INSTANTIATE_STEP(channel_curve);
INSTANTIATE_STEP(range);
INSTANTIATE_STEP(cdl);
INSTANTIATE_STEP(affine);
INSTANTIATE_STEP(log);
INSTANTIATE_STEP(exponent);
INSTANTIATE_STEP(transfer_gamma);
INSTANTIATE_STEP(transfer_pq);
INSTANTIATE_STEP(transfer_hlg);
INSTANTIATE_STEP(transfer_aces_cc);
INSTANTIATE_STEP(transfer_log);
INSTANTIATE_STEP(gamut_compression);
INSTANTIATE_STEP(gamut_check);
INSTANTIATE_STEP(primary);
INSTANTIATE_STEP(tone);
INSTANTIATE_STEP(rgb_curve);
INSTANTIATE_STEP(hue_curve);
INSTANTIATE_STEP(hue_range);
INSTANTIATE_STEP(hue_weight);
INSTANTIATE_STEP(selective_color);
INSTANTIATE_STEP(wheels);
INSTANTIATE_STEP(ramp);
INSTANTIATE_STEP(tone_curve_segmented);
INSTANTIATE_STEP(tone_curve_drago);
INSTANTIATE_STEP(eetf);
INSTANTIATE_STEP(negative_desaturation);
INSTANTIATE_STEP(photoreceptor);
INSTANTIATE_STEP(aces);
INSTANTIATE_STEP(chroma_key);
INSTANTIATE_STEP(threshold_matte);
INSTANTIATE_STEP(color_fill);
INSTANTIATE_TONE_CURVE(tone_curve_peak, Tone_curve_peak_parameters);
INSTANTIATE_TONE_CURVE(tone_curve_sigmoid, Tone_curve_sigmoid_parameters);
INSTANTIATE_TONE_CURVE(tone_curve_reinhard, Tone_curve_parameters);
INSTANTIATE_TONE_CURVE(tone_curve_reinhard_extended, Tone_curve_reinhard_extended_parameters);
INSTANTIATE_TONE_CURVE(tone_curve_hable, Tone_curve_hable_parameters);
INSTANTIATE_TONE_CURVE(pbr_neutral, Tone_curve_parameters);
INSTANTIATE_TONE_CURVE(aces_fitted, Tone_curve_parameters);

[[stitchable]] auto unpremultiply(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return unpremultiply_translucent(color); }

[[stitchable]] auto premultiply(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return premultiply_translucent(color); }

[[visible]] auto color_run(float4 color, uint2 position, uint2 extent, const device uchar* step) -> float4;

[[kernel]] void color_program(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    const device uchar* steps [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(color_run(input.read(position), position, texture_extent(output), steps), position);
}

[[fragment]] auto color_program_fragment(
    const float4 at [[position]], metal::texture2d<float, metal::access::read> input [[texture(1)]], const device uchar* steps [[buffer(0)]], constant uint2& extent [[buffer(1)]]) -> float4 {
    const uint2 position = uint2(at.xy);
    return color_run(input.read(position), position, extent, steps);
}

[[kernel]] void color_program_table(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    const device uchar* steps [[buffer(0)]],
    Color_steps table [[buffer(2)]],
    constant uint& step_count [[buffer(3)]],
    constant uint* step_indices [[buffer(4)]]) {
    const uint2 position = grid_position();
    output.write(tabled(table, step_count, step_indices, input.read(position), position, texture_extent(output), steps), position);
}

[[kernel]] void signal_color(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Signal_color& parameters [[buffer(0)]]) {
    output.write(float4(parameters.color), grid_position());
}

[[kernel]] void aces_rendering(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Aces_rendering& rendering [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(aces_table_entry(rendering, position, output.get_width()), position);
}
