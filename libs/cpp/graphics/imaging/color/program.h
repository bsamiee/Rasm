#pragma once

#include "aces.h"
#include "data/parameters/parameter.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "step_arguments.h"

#ifdef __METAL_VERSION__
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
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"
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
    STEP(tone_curve_sigmoid, straight, Tone_curve::applied<imaging_tone_curve_sigmoid>) \
    STEP(tone_curve_rational, straight, Tone_curve::applied<imaging_tone_curve_rational>) \
    STEP(tone_curve_segmented, straight, Tone_curve::applied<imaging_tone_curve_segmented>) \
    STEP(tone_curve_logarithmic, straight, Tone_curve::applied<imaging_tone_curve_logarithmic>) \
    STEP(tone_curve_neutral, straight, Tone_curve::applied<imaging_tone_curve>) \
    STEP(color_fill, premultiplied, color_fill_applied) \
    STEP(screen_key, premultiplied, screen_key_applied) \
    STEP(threshold_matte, premultiplied, threshold_matte_applied) \
    STEP(quantized, straight, quantized_applied) \
    STEP(channels, straight, channels_applied) \
    STEP(film, straight, film_applied) \
    STEP(vignette, premultiplied, vignette_applied)

#define IMAGING_PICTURE_STEPS(STEP) \
    STEP(photoreceptor, straight, photoreceptor_applied) \
    STEP(halftone, straight, halftone_applied) \
    STEP(difference_shown, premultiplied, difference_applied) \
    STEP(matte, straight, matte_applied) \
    STEP(world_position, straight, world_position_applied) \
    STEP(depth, straight, depth_applied) \
    STEP(normals, straight, normals_applied) \
    STEP(reciprocal, straight, reciprocal_applied) \
    STEP(opaque, opaque, opaque_applied)

#define IMAGING_STITCHED_STEPS(STEP) \
    STEP(premultiplied, premultiplied) \
    STEP(unpremultiplied, straight) \
    STEP(edge_source, straight) \
    STEP(picture_grain, premultiplied) \
    STEP(density_step, premultiplied) \
    STEP(overlaid, premultiplied) \
    STEP(present_step, premultiplied)

#define IMAGING_STEP_NAME(step) "imaging_" #step

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_color_program_limit : uint32_t {
    imaging_color_program_limit_steps = 64U,
    imaging_color_program_limit_textures = 48U
} imaging_color_program_limit;

typedef enum __attribute__((enum_extensibility(closed))) imaging_working_space : uint32_t {
    imaging_working_space_stored MEANING("Numbers as the picture stores them. A program over a texture of light reads that light"),
    imaging_working_space_light MEANING("Light, by the curve and the primaries of the picture"),
    imaging_working_space_logarithm MEANING("Logarithm of that light"),
    imaging_working_space_scene MEANING("Light of a picture that stores it without a curve"),
    imaging_working_space_display MEANING("Codes of that light on the curve of sRGB, whatever the picture stores. The curve goes on above 1, and straight on below 0")
} imaging_working_space;

#define IMAGING_COLOR_STEP_CODE(code, ...) imaging_color_step_code_##code,

typedef enum __attribute__((enum_extensibility(closed))) imaging_color_step_code : uint32_t {
    IMAGING_COLOR_STEPS(IMAGING_COLOR_STEP_CODE) IMAGING_PICTURE_STEPS(IMAGING_COLOR_STEP_CODE) IMAGING_STITCHED_STEPS(IMAGING_COLOR_STEP_CODE)
} imaging_color_step_code;

#undef IMAGING_COLOR_STEP_CODE

typedef struct imaging_color_step {
    uint32_t stride MEANING("Bytes to the next step, over the record of this one, its tables and the steps of a shape it follows");
    imaging_color_step_code code MEANING("Operation. A function that runs any program knows those up to vignette, and lets the color through the others");
    imaging_working_space space MEANING("Numbers the step reads and writes");
    float kept PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the color before the step that stays, mixed outside the logarithm and the codes. 0 takes the whole step");
} imaging_color_step;

typedef struct imaging_color_part {
    shading_kernel_origin origin SUPPLIED("Pixel of the whole picture at the first pixel of this one, for a part of it");
    shading_kernel_origin whole SUPPLIED("Pixels of the whole picture, 0 where this one is all of it");
} imaging_color_part;

typedef enum __attribute__((enum_extensibility(open))) imaging_color_role : uint32_t {
    imaging_color_role_picture MEANING("Picture to work, in the form given states"),
    imaging_color_role_shown MEANING("The worked picture, in the form taken states"),
    imaging_color_role_textures
    MEANING("First of the textures the steps name, a role for each row of the list. One texture may fill several. A step reads its texture whole, or by the pixel at hand where it is as large as the "
            "part")
} imaging_color_role;

typedef struct imaging_color_area {
    uint32_t left;
    uint32_t top;
    uint32_t width;
    uint32_t height;
    uint32_t across MEANING("Pixels of the whole target");
    uint32_t down;
} imaging_color_area;

typedef enum __attribute__((enum_extensibility(closed))) imaging_aces_table_role : uint32_t {
    imaging_aces_table_role_table MEANING("Reach of chroma and cusps by hue, imaging_aces_table_width by imaging_aces_table_rows, for every step with one rendering")
} imaging_aces_table_role;

static_assert(sizeof(imaging_color_area) == 24U && alignof(imaging_color_area) == 4U);
static_assert(sizeof(imaging_color_part) == 16U && alignof(imaging_color_part) == 4U);
static_assert(sizeof(imaging_color_program_limit) == 4U && sizeof(imaging_working_space) == 4U && sizeof(imaging_color_step_code) == 4U);
static_assert(sizeof(imaging_color_step) == sizeof(parameter_step) && alignof(imaging_color_step) == alignof(parameter_step));

#ifndef __METAL_VERSION__

typedef struct imaging_color_function {
    const char* _Nullable name MEANING("Step of another library, by its stitchable function. Null for one of the codes");
    shading_color_alpha alpha MEANING("Form of the color that function takes and leaves");
    const scheduling_constant* _Nullable constants MEANING("Constants of the named step, independent of the program and its other steps");
    size_t constant_count;
} imaging_color_function;

typedef struct imaging_color_texture {
    uint32_t offset MEANING("Byte in the steps where the ID of the texture goes");
    uint32_t solid MEANING("1 for a volume, as that of a cube, 0 for a flat texture");
} imaging_color_texture;

typedef struct imaging_color_work {
    const void* _Nullable steps MEANING("Steps one after the other, each an imaging_color_step with its record behind it");
    size_t bytes;
    const imaging_color_function* _Nullable functions MEANING("A row for each step where one comes from another library, null where none does");
    const imaging_color_texture* _Nullable textures;
    uint32_t step_count PARAMETER(parameter_unit_one, 0, imaging_color_program_limit_steps, "Steps in the list. Changes of alpha the plan puts between them do not count. 0 copies the picture");
    uint32_t texture_count PARAMETER(parameter_unit_one, 0, imaging_color_program_limit_textures, "Textures in the list. A table of ACES the plan makes counts as one");
    shading_color_alpha given MEANING("Form of the picture. The plan changes it wherever a step takes the other one. An opaque picture covers every pixel, whatever it stores");
    shading_color_alpha taken MEANING("Form of the result. An opaque one lies over black. A last step that presents leaves the form of its destination whatever this says");
    uint32_t drawn MEANING("1 for a target that can only be drawn into, 0 for one a kernel writes");
    uint32_t slices PARAMETER(parameter_unit_one, 0, 2048, "Slices of the result, each worked alike. 0 for flat textures");
    uint32_t extent MEANING("Width, height and slices of the picture, 0 where it has those of the result. The first pixels of both lie on each other, and only what both cover is written")[3];
    uint32_t left MEANING("First pixel of the part to write, in the picture as in the result. What lies around it stays");
    uint32_t top;
    uint32_t width MEANING("Pixels of that part, 0 for all that both cover from its first one on");
    uint32_t height;
    imaging_color_part part;
} imaging_color_work;

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Name of the stitched function of a step") static inline const char* _Nonnull imaging_color_step_name(const imaging_color_step_code code) {
#define IMAGING_COLOR_STEP_NAME(step, ...) code == imaging_color_step_code_##step ? IMAGING_STEP_NAME(step):
    return IMAGING_COLOR_STEPS(IMAGING_COLOR_STEP_NAME) IMAGING_PICTURE_STEPS(IMAGING_COLOR_STEP_NAME) IMAGING_STITCHED_STEPS(IMAGING_COLOR_STEP_NAME) "";
#undef IMAGING_COLOR_STEP_NAME
}

MEANING("Form of the color that function takes and leaves. Unpremultiplied and premultiplied set it, so a color that has it stays as it is. Opaque takes either and keeps its red, green and blue, and "
        "present_step finds both forms in its record") static inline shading_color_alpha
imaging_color_step_alpha(const imaging_color_step_code code) {
#define IMAGING_COLOR_STEP_ALPHA(step, alpha, ...) code == imaging_color_step_code_##step ? shading_color_alpha_##alpha:
    return IMAGING_COLOR_STEPS(IMAGING_COLOR_STEP_ALPHA) IMAGING_PICTURE_STEPS(IMAGING_COLOR_STEP_ALPHA) IMAGING_STITCHED_STEPS(IMAGING_COLOR_STEP_ALPHA) shading_color_alpha_straight;
#undef IMAGING_COLOR_STEP_ALPHA
}

MEANING("Whether a function that runs any program knows a step. The others run stitched alone") static inline bool imaging_color_step_runs(const imaging_color_step_code code) {
    return code <= imaging_color_step_code_vignette;
}

#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]] MEANING("Pass that works a list of color steps on a picture, stitched into one function, and writes the last into its target") size_t imaging_color_plan(
    const imaging_color_work* _Nonnull work, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Pass that makes the table an ACES step reads. A list of steps makes its own where nobody names one") size_t imaging_aces_table_plan(
    const imaging_aces_rendering* _Nonnull rendering, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif

#else

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto film_applied(const float3 color, const imaging_film parameters, const Step_payload payload) -> float3 { return Film_table{payload.texels(parameters.table)}(color); }

// --- [STEPS]

template <auto& Applied, shading_color_alpha Alpha, shading_color_alpha Given = Alpha, typename Answers = Step_numbers>
inline auto color_worked(const float4 given, const Step_site site, const device uchar* const step, const thread Answers& answers = Answers{}, const uint place = 0U) -> float4 {
    constexpr bool premultiplied = Alpha == shading_color_alpha_premultiplied;
    const float4 color = Given != Alpha ? associated(given) : given;
    const imaging_color_step held = answers.stated(*reinterpret_cast<const device imaging_color_step*>(step), place);
    const auto mapped = [&](const float4 light, const auto logarithmic, const auto coded) __attribute__((always_inline)) {
        const auto map = [&](const float3 rgb) { return held.space == imaging_working_space_logarithm ? logarithmic(rgb) : coded(rgb); };
        const bool maps = held.space == imaging_working_space_logarithm || held.space == imaging_working_space_display;
        return !maps ? light : premultiplied ? map_unpremultiplied(light, map) : float4(map(light.rgb), light.a);
    };
    const auto worked = [&]() {
        const shading_log_curve curve = shading_log_curve_working_logarithm;
        const float4 entered =
            mapped(color, [&](const float3 light) { return curve(light, false); }, [](const float3 light) { return metal::select(srgb_encoded(light), 12.92F * light, light < 0.0F); });
        const float4 found = mapped(
            Step_call::run<Applied>(entered, site, step, answers, place),
            [&](const float3 logarithm) { return curve(logarithm, true); },
            [](const float3 code) { return metal::select(srgb_decoded(code), code / 12.92F, code < 0.0F); });
        const auto mixed = [&] { return premultiplied ? metal::mix(found, color, held.kept) : unpremultiply(metal::mix(associated(found), associated(color), held.kept)); };
        return held.kept > 0.0F ? mixed() : found;
    };
    const float4 shown = held.kept < 1.0F ? worked() : color;
    return Given != Alpha ? unpremultiply(shown) : shown;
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
    const auto stepped_by = [&](const imaging_color_step_code code, const float4 light, const device uchar* const step, const uint place) -> float4 {
#define IMAGING_COLOR_STEP_RUN(known, alpha, applied) \
    code == imaging_color_step_code_##known ? color_worked<applied, shading_color_alpha_##alpha, shading_color_alpha_straight>(light, site, step, answers, place):
        return IMAGING_COLOR_STEPS(IMAGING_COLOR_STEP_RUN) light;
#undef IMAGING_COLOR_STEP_RUN
    };
    const auto next = [&](const uint, const Worked held) __attribute__((always_inline)) {
        const device imaging_color_step& stated = *reinterpret_cast<const device imaging_color_step*>(held.step);
        const shading_color_encoding read = encoding_of(stated.space);
        const float3 rgb = held.encoding == read ? held.color.rgb : display_decoded(display_encoded(held.color.rgb, held.encoding), read);
        return Worked{stepped_by(stated.code, float4(rgb, held.color.a), held.step, uint(held.step - steps)), read, next_record(held.step)};
    };
    const Worked worked = fold(Steps<imaging_color_program_limit_steps>(count), Worked{unpremultiply(color), {}, steps}, next);
    return associated(float4(display_encoded(worked.color.rgb, worked.encoding), worked.color.a));
}
#endif
