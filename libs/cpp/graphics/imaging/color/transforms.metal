#include "graphics/imaging/color/aces.h"
#include "graphics/imaging/color/gamuts.h"
#include "graphics/imaging/color/grading.h"
#include "graphics/imaging/color/luts.h"
#include "graphics/imaging/color/tone.h"
#include "graphics/imaging/color/transfers.h"
#include "graphics/shading/color.h"
#include "graphics/shading/primitives.h"

#define STITCH_RGB(name) \
    [[stitchable]] auto name(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 { return stepped(color, step, name##_applied); }

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PROGRAM]

[[visible]] auto color_run(float4 color, uint2 position, uint2 extent, const device uchar* step) -> float4;

[[stitchable]] auto next_step(const device uchar* const step) -> const device uchar* { return next_record(step); }

template <typename... Parameters>
inline auto stepped(const float4 color, const device uchar* const step, float3 (&applied)(float3, Parameters...)) -> float4 {
    return float4(applied(color.rgb, parameters_of<Parameters>(step)...), color.a);
}

// --- [ALPHA]

[[stitchable]] auto unpremultiply(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return unpremultiply(color, Alpha_association::stored); }

[[stitchable]] auto premultiply(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return premultiply(color, Alpha_association::stored); }

// --- [LUTS]

STITCH_RGB(cube)
STITCH_RGB(channel_curve)
STITCH_RGB(range)
STITCH_RGB(cdl)

[[stitchable]] auto affine(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4((transform(parameters_of<Affine_parameters>(step).matrix) * float4(color.rgb, 1.0F)).rgb, color.a);
}

// --- [TRANSFERS]

STITCH_RGB(log)
STITCH_RGB(exponent)
STITCH_RGB(transfer_gamma)
STITCH_RGB(transfer_pq)
STITCH_RGB(transfer_hlg)
STITCH_RGB(transfer_aces_cc)
STITCH_RGB(transfer_log)

// --- [GAMUTS]

STITCH_RGB(gamut_compression)

// --- [GRADING]

STITCH_RGB(primary)
STITCH_RGB(tone)
STITCH_RGB(rgb_curve)
STITCH_RGB(hue_curve)
STITCH_RGB(hue_range)
STITCH_RGB(wheels)
STITCH_RGB(ramp)

// --- [TONE]

STITCH_RGB(tone_curve_sigmoid)
STITCH_RGB(tone_curve_segmented)
STITCH_RGB(tone_curve_drago)
STITCH_RGB(tone_curve_reinhard)
STITCH_RGB(tone_curve_reinhard_extended)
STITCH_RGB(tone_curve_hable)
STITCH_RGB(eetf)
STITCH_RGB(negative_desaturation)
STITCH_RGB(pbr_neutral)
STITCH_RGB(photoreceptor)
STITCH_RGB(film)

// --- [ACES]

[[stitchable]] auto aces(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    const auto [tables, rendering, inverted] = parameters_of<Aces_parameters>(step);
    return float4(inverted != 0U ? aces_output_inverse(rendering, tables, color.rgb) : aces_output_forward(rendering, tables, color.rgb), color.a);
}

#undef STITCH_RGB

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

[[kernel]] void
aces_rendering(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Aces_rendering& rendering [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    output.write(aces_table_entry(rendering, position), position);
}
