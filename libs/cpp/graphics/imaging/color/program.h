#pragma once

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "step_arguments.h"

#ifdef __METAL_VERSION__
#include "aces.h"
#include "channels.h"
#include "dither.h"
#include "gamuts.h"
#include "grading.h"
#include "graphics/imaging/camera/vignetting.h"
#include "graphics/imaging/film/emulsions.h"
#include "graphics/imaging/masks/keying.h"
#include "graphics/shading/color/transfers.h"
#include "graphics/shading/numerics/iteration.h"
#include "layers.h"
#include "luts.h"
#include "tone.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

#define IMAGING_COLOR_STEPS(STEP) \
    STEP(affine, straight, affine_applied) \
    STEP(range, straight, range_applied) \
    STEP(exposure, straight, exposure_applied) \
    STEP(primary, straight, primary_applied) \
    STEP(cdl, straight, cdl_applied) \
    STEP(wheels, straight, wheels_applied) \
    STEP(tone, straight, tone_applied) \
    STEP(rgb_curve, straight, rgb_curve_applied) \
    STEP(hue_curve, straight, hue_curve_applied) \
    STEP(selective_grade, straight, selective_grade_applied) \
    STEP(color_moves, straight, color_moves_applied) \
    STEP(selective_color, straight, selective_color_applied) \
    STEP(ramp, straight, ramp_applied) \
    STEP(cube, straight, cube_applied) \
    STEP(channel_curve, straight, channel_curve_applied) \
    STEP(night_sight, straight, night_sight_applied) \
    STEP(gamut_compression, straight, gamut_compression_applied) \
    STEP(gamut_fit, straight, gamut_fit_applied) \
    STEP(gamut_check, straight, gamut_check_applied) \
    STEP(negative_desaturation, straight, negative_desaturation_applied) \
    STEP(eetf, straight, eetf_applied) \
    STEP(aces, straight, aces_applied) \
    STEP(transfer, straight, transferred) \
    STEP(tone_curve_sigmoid, straight, Tone_curve::applied<Tone_curve_sigmoid_parameters>) \
    STEP(tone_curve_rational, straight, Tone_curve::applied<Tone_curve_rational_parameters>) \
    STEP(tone_curve_segmented, straight, Tone_curve::applied<Tone_curve_segmented_parameters>) \
    STEP(tone_curve_logarithmic, straight, Tone_curve::applied<Tone_curve_logarithmic_parameters>) \
    STEP(tone_curve_neutral, straight, Tone_curve::applied<Tone_curve_parameters>) \
    STEP(color_fill, premultiplied, color_fill_applied) \
    STEP(screen_key, premultiplied, screen_key_applied) \
    STEP(threshold_matte, premultiplied, threshold_matte_applied) \
    STEP(quantized, straight, quantized_applied) \
    STEP(channels, straight, channels_applied) \
    STEP(film, straight, film_applied) \
    STEP(lens_vignette, premultiplied, lens_vignette_applied)

#define IMAGING_PICTURE_STEPS(STEP) \
    STEP(photoreceptor, straight, photoreceptor_applied) \
    STEP(halftone, straight, halftone_applied) \
    STEP(shape_vignette, premultiplied, shape_vignette_applied) \
    STEP(difference_shown, premultiplied, difference_applied) \
    STEP(matte, straight, matte_applied) \
    STEP(world_position, straight, world_position_applied) \
    STEP(depth, straight, depth_applied) \
    STEP(normals, straight, normals_applied) \
    STEP(reciprocal, straight, reciprocal_applied) \
    STEP(opaque, straight, opaque_applied)

#define IMAGING_STEP_NAME(step) "imaging_" #step

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Color_program_limit : uint32_t { color_program_limit_steps = 64U } Color_program_limit;

typedef enum __attribute__((enum_extensibility(closed))) imaging_working_space : uint32_t {
    imaging_working_space_stored MEANING("Numbers as the picture stores them. A program over a texture of light reads that light"),
    imaging_working_space_light MEANING("Light, by the curve and the primaries of the picture"),
    imaging_working_space_logarithm MEANING("Logarithm of that light"),
    imaging_working_space_scene MEANING("Light of a picture that stores it without a curve"),
    imaging_working_space_display MEANING("Codes of that light on the curve of sRGB, whatever the picture stores. The curve goes on above 1, and straight on below 0")
} imaging_working_space;

#define IMAGING_COLOR_STEP_CODE(code, ...) imaging_color_step_code_##code,

typedef enum __attribute__((enum_extensibility(closed))) imaging_color_step_code : uint32_t { IMAGING_COLOR_STEPS(IMAGING_COLOR_STEP_CODE) } imaging_color_step_code;

#undef IMAGING_COLOR_STEP_CODE

typedef struct imaging_color_step {
    uint32_t stride MEANING("Bytes to the next step, over the record and the tables of this one");
    imaging_color_step_code code MEANING("Operation, read where one function runs any program. A stitched step holds its own");
    imaging_working_space space MEANING("Numbers the step reads and writes");
    float kept PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the color before the step that stays, mixed outside the logarithm and the codes. 0 takes the whole step");
} imaging_color_step;

typedef struct imaging_color_part {
    metal_grid_origin origin SUPPLIED("Pixel of the whole picture at the first pixel of this one, for a part of it");
    metal_grid_origin whole SUPPLIED("Pixels of the whole picture, 0 where this one is all of it");
} imaging_color_part;

static_assert(sizeof(imaging_color_part) == 16U && alignof(imaging_color_part) == 4U);
static_assert(sizeof(Color_program_limit) == 4U && sizeof(imaging_working_space) == 4U && sizeof(imaging_color_step_code) == 4U);
static_assert(sizeof(imaging_color_step) == sizeof(metal_step_header) && alignof(imaging_color_step) == alignof(metal_step_header));

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
MEANING("Name of the stitched function of a step") static inline const char* _Nonnull imaging_color_step_name(const imaging_color_step_code code) {
#define IMAGING_COLOR_STEP_NAME(step, ...) code == imaging_color_step_code_##step ? IMAGING_STEP_NAME(step):
    return IMAGING_COLOR_STEPS(IMAGING_COLOR_STEP_NAME) "";
#undef IMAGING_COLOR_STEP_NAME
}

MEANING("Form of the color that function takes and returns") static inline metal_pixel_alpha imaging_color_step_alpha(const imaging_color_step_code code) {
#define IMAGING_COLOR_STEP_ALPHA(step, alpha, ...) code == imaging_color_step_code_##step ? metal_pixel_alpha_##alpha:
    return IMAGING_COLOR_STEPS(IMAGING_COLOR_STEP_ALPHA) metal_pixel_alpha_straight;
#undef IMAGING_COLOR_STEP_ALPHA
}

#else
inline auto film_applied(const float3 color, const Film_parameters parameters, const Step_payload payload) -> float3 { return Film_table{payload.texels(parameters.table)}(color); }

// --- [STEPS]

template <auto& Applied, metal_pixel_alpha Alpha, typename Answers = Step_numbers>
[[gnu::always_inline]] inline auto color_worked(const float4 color, const Step_site site, const device uchar* const step, const thread Answers& answers = Answers{}, const uint place = 0U) -> float4 {
    constexpr bool premultiplied = Alpha == metal_pixel_alpha_premultiplied;
    const imaging_color_step held = answers.stated(*reinterpret_cast<const device imaging_color_step*>(step), place);
    const auto mapped = [&](const float4 light, const auto logarithmic, const auto coded) __attribute__((always_inline)) {
        const auto map = [&](const float3 rgb) { return held.space == imaging_working_space_logarithm ? logarithmic(rgb) : coded(rgb); };
        const bool maps = held.space == imaging_working_space_logarithm || held.space == imaging_working_space_display;
        return !maps ? light : premultiplied ? map_unpremultiplied(light, map) : float4(map(light.rgb), light.a);
    };
    const auto worked = [&]() __attribute__((always_inline)) {
        const float below = 10.0F;
        const float above = 15.0F;
        const float slope = 1.0F / (below + above);
        const float black = 0.18F * metal::exp2(-below);
        const float offset = -slope * metal::log2(black);
        const float toe = slope / (black * 0x1.62E430p-1F);
        const Log_curve_parameters curve = {
            .log2_slope = {slope, slope, slope},
            .log_side_offset = {offset, offset, offset},
            .linear_side_slope = {1.0F, 1.0F, 1.0F},
            .linear_side_offset = {0.0F, 0.0F, 0.0F},
            .has_camera = 1U,
            .linear_side_break = {black, black, black},
            .linear_slope = {toe, toe, toe},
        };
        const float4 entered =
            mapped(color, [&](const float3 light) { return curve(light, false); }, [](const float3 light) { return metal::select(srgb_encoded(light), 12.92F * light, light < 0.0F); });
        const float4 found = mapped(
            Step_call::run<Applied>(entered, site, step, answers, place),
            [&](const float3 logarithm) { return curve(logarithm, true); },
            [](const float3 code) { return metal::select(srgb_decoded(code), code / 12.92F, code < 0.0F); });
        const auto mixed = [&] { return premultiplied ? metal::mix(found, color, held.kept) : unpremultiply(metal::mix(associated(found), associated(color), held.kept)); };
        return held.kept > 0.0F ? mixed() : found;
    };
    return held.kept < 1.0F ? worked() : color;
}

template <auto& Applied, metal_pixel_alpha Alpha, typename Answers>
[[gnu::always_inline]] inline auto straight_worked(const float4 color, const Step_site site, const device uchar* const step, const thread Answers& answers, const uint place) -> float4 {
    constexpr bool premultiplied = Alpha == metal_pixel_alpha_premultiplied;
    const float4 worked = color_worked<Applied, Alpha>(premultiplied ? associated(color) : color, site, step, answers, place);
    return premultiplied ? unpremultiply(worked) : worked;
}

// --- [PROGRAMS]

template <typename Answers = Step_numbers>
[[gnu::always_inline]] inline auto imaging_color_run(
    const float4 color, const Step_site site, const shading_color_encoding stored, const device uchar* const steps, const uint count, const thread Answers& answers = Answers{}) -> float4 {
    struct Worked {
        float4 color;
        shading_color_encoding encoding;
        const device uchar* step;
    };

    const auto encoding_of = [&](const imaging_working_space space) -> shading_color_encoding {
        switch (space) {
        case imaging_working_space_stored:
            return {};
        case imaging_working_space_light:
        case imaging_working_space_logarithm:
        case imaging_working_space_display:
            return stored;
        case imaging_working_space_scene:
            return {stored.primaries, shading_color_transfer_linear};
        }
    };
    const auto stepped_by = [&](const imaging_color_step_code code, const float4 light, const device uchar* const step, const uint place) __attribute__((always_inline)) -> float4 {
        switch (code) {
#define IMAGING_COLOR_STEP_RUN(code, alpha, applied) \
    case imaging_color_step_code_##code: \
        return straight_worked<applied, metal_pixel_alpha_##alpha>(light, site, step, answers, place);
            IMAGING_COLOR_STEPS(IMAGING_COLOR_STEP_RUN)
#undef IMAGING_COLOR_STEP_RUN
        }
    };
    const auto next = [&](const uint, const Worked held) __attribute__((always_inline)) {
        const device imaging_color_step& stated = *reinterpret_cast<const device imaging_color_step*>(held.step);
        const shading_color_encoding read = encoding_of(stated.space);
        const float3 rgb = held.encoding == read ? held.color.rgb : display_decoded(display_encoded(held.color.rgb, held.encoding), read);
        return Worked{stepped_by(stated.code, float4(rgb, held.color.a), held.step, uint(held.step - steps)), read, next_record(held.step)};
    };
    const Worked worked = fold(Steps<color_program_limit_steps>(count), Worked{unpremultiply(color), {}, steps}, next);
    return associated(float4(display_encoded(worked.color.rgb, worked.encoding), worked.color.a));
}
#endif
