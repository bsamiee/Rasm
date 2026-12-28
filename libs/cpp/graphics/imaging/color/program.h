#pragma once

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "records.h"

#ifdef __METAL_VERSION__
#include "channels.h"
#include "dither.h"
#include "gamuts.h"
#include "grading.h"
#include "graphics/imaging/camera/vignetting.h"
#include "graphics/imaging/film/emulsions.h"
#include "graphics/imaging/masks/keying.h"
#include "graphics/shading/numerics/iteration.h"
#include "layers.h"
#include "luts.h"
#include "night_vision.h"
#include "tone.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

#define IMAGING_COLOR_STEPS(STEP) \
    STEP(affine, "affine", straight, affine_applied, affine_applied) \
    STEP(range, "range", straight, range_applied, range_applied) \
    STEP(exposure, "imaging_exposure", straight, exposure_applied, exposure_applied) \
    STEP(primary, "primary", straight, primary_applied, primary_applied) \
    STEP(cdl, "cdl", straight, cdl_applied, cdl_applied) \
    STEP(wheels, "wheels", straight, wheels_applied, wheels_applied) \
    STEP(tone_zones, "tone", straight, tone_applied, tone_zones_from<Table_texels>) \
    STEP(rgb_curve, "rgb_curve", straight, rgb_curve_applied, rgb_curve_from<Table_texels>) \
    STEP(hue_curve, "hue_curve", straight, hue_curve_applied, hue_curve_from<Table_texels>) \
    STEP(selective_grade, "imaging_selective_grade", straight, selective_grade_applied, selective_grade_applied) \
    STEP(moves, "imaging_color_moves", straight, color_moves_applied, color_moves_applied) \
    STEP(selective_color, "selective_color", straight, selective_color_applied, selective_color_from<Table_texels>) \
    STEP(ramp, "ramp", straight, ramp_applied, ramp_from<Table_texels>) \
    STEP(cube, "cube", straight, cube_applied, cube_from<Table_texels>) \
    STEP(channel_curve, "channel_curve", straight, channel_curve_applied, channel_curve_from<Table_texels>) \
    STEP(night_vision, "night_sight", straight, night_sight_applied, night_sight_applied) \
    STEP(gamut_compression, "gamut_compression", straight, gamut_compression_applied, gamut_compression_applied) \
    STEP(gamut_fit, "imaging_gamut_fit", straight, gamut_fit_applied, gamut_fit_applied) \
    STEP(gamut_check, "gamut_check", straight, gamut_check_applied, gamut_check_applied) \
    STEP(negative_desaturation, "negative_desaturation", straight, negative_desaturation_applied, negative_desaturation_applied) \
    STEP(eetf, "eetf", straight, eetf_applied, eetf_applied) \
    STEP(transfer, "imaging_transfer", straight, transferred, transferred) \
    STEP(tone_sigmoid, "tone_curve_sigmoid", straight, tone_curve_applied<Tone_curve_sigmoid_parameters>, tone_curve_applied<Tone_curve_sigmoid_parameters>) \
    STEP(tone_rational, "tone_curve_rational", straight, tone_curve_applied<Tone_curve_rational_parameters>, tone_curve_applied<Tone_curve_rational_parameters>) \
    STEP(tone_segmented, "tone_curve_segmented", straight, tone_curve_applied<Tone_curve_segmented_parameters>, tone_curve_applied<Tone_curve_segmented_parameters>) \
    STEP(tone_logarithmic, "tone_curve_logarithmic", straight, tone_curve_applied<Tone_curve_logarithmic_parameters>, tone_curve_applied<Tone_curve_logarithmic_parameters>) \
    STEP(tone_neutral, "pbr_neutral", straight, pbr_neutral_applied, pbr_neutral_applied) \
    STEP(fill, "color_fill", premultiplied, color_fill_applied, color_fill_applied) \
    STEP(chroma_key, "chroma_key", premultiplied, chroma_key_applied, chroma_key_applied) \
    STEP(screen_key, "imaging_screen_key", premultiplied, screen_key_applied, screen_key_applied) \
    STEP(threshold_matte, "threshold_matte", premultiplied, threshold_matte_applied, threshold_matte_applied) \
    STEP(quantized, "quantized", straight, quantized_applied, quantized_from<Table_texels>) \
    STEP(channels, "channels", straight, channels_applied, channels_applied) \
    STEP(film, "film", straight, film_applied, film_from) \
    STEP(lens_vignette, "lens_vignette", premultiplied, lens_vignette_applied, lens_vignette_from<Table_texels>)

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

static_assert(sizeof(Color_program_limit) == 4U && sizeof(imaging_working_space) == 4U && sizeof(imaging_color_step_code) == 4U);
static_assert(sizeof(imaging_color_step) == sizeof(metal_step_header) && alignof(imaging_color_step) == alignof(metal_step_header));

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
MEANING("Name of the stitched function of a step") static inline const char* _Nonnull imaging_color_step_name(const imaging_color_step_code code) {
#define IMAGING_COLOR_STEP_NAME(step, name, ...) code == imaging_color_step_code_##step ? name:
    return IMAGING_COLOR_STEPS(IMAGING_COLOR_STEP_NAME) "";
#undef IMAGING_COLOR_STEP_NAME
}

MEANING("Form of the color that function takes and returns") static inline metal_pixel_alpha imaging_color_step_alpha(const imaging_color_step_code code) {
#define IMAGING_COLOR_STEP_ALPHA(step, name, alpha, ...) code == imaging_color_step_code_##step ? metal_pixel_alpha_##alpha:
    return IMAGING_COLOR_STEPS(IMAGING_COLOR_STEP_ALPHA) metal_pixel_alpha_straight;
#undef IMAGING_COLOR_STEP_ALPHA
}

#else
inline auto film_from(const float3 color, const Film_parameters, const Table_texels table) -> float3 { return Film_table{table}(color); }

inline auto film_applied(const float3 color, const Film_parameters parameters) -> float3 { return Film_table{parameters.table}(color); }

inline auto lens_vignette_applied(const float4 color, const Step_site site, const Lens_vignette vignette) -> float4 { return lens_vignette_from(color, site, vignette, vignette.color); }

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
        const float4 entered =
            mapped(color, [](const float3 light) { return agx_log<false>(light); }, [](const float3 light) { return metal::select(srgb_encoded(light), 12.92F * light, light < 0.0F); });
        const float4 found = mapped(
            run<Applied>(entered, site, step, answers, place),
            [](const float3 logarithm) { return agx_log<true>(logarithm); },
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

template <typename Answers>
[[gnu::always_inline]] inline auto color_stepped(const float4 color, const Step_site site, const device uchar* const step, const thread Answers& answers, const uint place) -> float4 {
    switch (reinterpret_cast<const device imaging_color_step*>(step)->code) {
#define IMAGING_COLOR_STEP_RUN(code, name, alpha, texture, view) \
    case imaging_color_step_code_##code: \
        return straight_worked<view, metal_pixel_alpha_##alpha>(color, site, step, answers, place);
        IMAGING_COLOR_STEPS(IMAGING_COLOR_STEP_RUN)
#undef IMAGING_COLOR_STEP_RUN
    }
}

// --- [PROGRAMS]

static inline auto space_encoding(const imaging_working_space space, const shading_color_encoding stored) -> shading_color_encoding {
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
}

template <typename Answers = Step_numbers>
[[gnu::always_inline]] inline auto imaging_color_run(
    const float4 color, const Step_site site, const shading_color_encoding stored, const device uchar* const steps, const uint count, const thread Answers& answers = Answers{}) -> float4 {
    struct Worked {
        float4 color;
        shading_color_encoding encoding;
        const device uchar* step;
    };

    const auto next = [&](const uint, const Worked held) __attribute__((always_inline)) {
        const shading_color_encoding read = space_encoding(reinterpret_cast<const device imaging_color_step*>(held.step)->space, stored);
        const float3 rgb = held.encoding == read ? held.color.rgb : display_decoded(display_encoded(held.color.rgb, held.encoding), read);
        return Worked{color_stepped(float4(rgb, held.color.a), site, held.step, answers, uint(held.step - steps)), read, next_record(held.step)};
    };
    const Worked worked = fold(Steps<color_program_limit_steps>(count), Worked{unpremultiply(color), {}, steps}, next);
    return associated(float4(display_encoded(worked.color.rgb, worked.encoding), worked.color.a));
}
#endif
