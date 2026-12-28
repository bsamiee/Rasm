#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "lens.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/sequences.h"
#else
#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum {
    imaging_reflection_limit = lens_face_limit * (lens_face_limit - 1) / 2,
    imaging_reflection_columns = 13,
    imaging_lamp_limit = 64,
    imaging_lamp_taps = 512,
    imaging_flare_element_limit = 64,
    imaging_flare_copy_limit = 64,
    imaging_ghost_limit = 64,
    imaging_shafts_sample_limit = 512
};

PRESET float imaging_shafts_level = 0.577F;

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Anchor_parameters {
    metal_camera_parameters camera;
    packed_float4 target;
    packed_float2 position;
    uint32_t projected;
} Anchor_parameters;

// --- [LAMP]

typedef struct imaging_lamp {
    Anchor_parameters anchor MEANING("Place on the picture, or a target the camera sees");
    packed_float3 light MEANING("Light of its disc, in the scale of the picture");
    float radius MEANING("Radius of its disc in short sides of the picture, which lights the ghosts, softens their edges and widens the spikes of a star");
    float measured PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its light read from the scene at its place, where its stated light is then a factor on what is read. 0 outside the frame");
} imaging_lamp;

// --- [DRAWN_FLARES]

typedef enum __attribute__((enum_extensibility(closed))) imaging_flare_shape : uint32_t {
    imaging_flare_shape_glow,
    imaging_flare_shape_star MEANING("Spikes from the edges of the opening, with rays from dust on the glass"),
    imaging_flare_shape_streak MEANING("Line of light, as a cylindrical lens draws"),
    imaging_flare_shape_ring,
    imaging_flare_shape_opening MEANING("Image of the opening, as a ghost is")
} imaging_flare_shape;

typedef enum __attribute__((enum_extensibility(closed))) imaging_flare_measure : uint32_t {
    imaging_flare_measure_none,
    imaging_flare_measure_border MEANING("Short sides from the lamp to the nearest border, below 0 outside the picture"),
    imaging_flare_measure_middle MEANING("Short sides from the lamp to the middle of the picture"),
    imaging_flare_measure_point MEANING("Short sides from the lamp to a stated point"),
    imaging_flare_measure_shown MEANING("Share of the lamp that shows")
} imaging_flare_measure;

typedef struct imaging_flare_answer {
    imaging_flare_measure measure MEANING("What the element answers as the lamp moves or hides");
    packed_float2 point MEANING("The stated point in short sides from the middle, right and down");
    packed_float2 range MEANING("Measures at which the answer starts and is whole, in either order");
    packed_float3 light MEANING("Factor on its red, green and blue light by then, 0 to fade it out");
    float size MEANING("Factor on its size by then");
    float turn PARAMETER(parameter_unit_radian, -6.2831853F, 6.2831853F, "Turn it has made by then");
} imaging_flare_answer;

typedef struct imaging_flare_ramp {
    uint32_t first;
    uint32_t count;
    float offset;
} imaging_flare_ramp;

typedef struct imaging_flare_element {
    imaging_flare_shape shape;
    uint32_t copies PARAMETER(
        parameter_unit_one, 1, imaging_flare_copy_limit, "Times it shows along the line from the lamp through the axis of the lens, the middle of the picture unless the lens is shifted or tilted");
    imaging_flare_ramp colors MEANING("Its colors among those of the flare, from the first copy to the last, or from its middle outward for one alone. None leaves the color of the lamp");
    packed_float3 light MEANING("Factor on the red, green and blue light of the lamp");
    float first MEANING("Place of the first copy on that line, 1 at the lamp, 0 at the axis, below 0 across from the lamp");
    float last MEANING("Place of the last copy");
    float spacing MEANING("Power that gathers copies at the first place, 1 for even steps");
    float variation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which copies differ in place, and in size, where a smaller one keeps its light");
    float size MEANING("Short sides within which a glow holds half of its light, that a star or a streak reaches, or of the radius of a ring or an opening");
    float width MEANING("Short sides across a streak where it has half its light, or across a ring");
    float softness MEANING("Short sides over which haze softens a glow, or an edge fades");
    float falloff MEANING("Power of the fade along a star or a streak");
    float turn PARAMETER(parameter_unit_radian, -6.2831853F, 6.2831853F, "Direction of a streak or of the first spike of a star, clockwise from the right");
    uint32_t spikes MEANING("Spikes of a star, 0 for those the opening gives");
    float rays MEANING("Rays of dust around a whole turn of a star");
    float sharpness MEANING("Power on spikes and rays, which thins them");
    float shimmer MEANING("Place in the noise of the rays, which moves them with time");
    float lean PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Light of an opening gathered at the limb toward the lamp, below 0 away from it, as a bent ghost shows");
    float rim PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light of an opening gathered all around its rim");
    metal_seed_parameters seed;
    imaging_flare_answer answer;
} imaging_flare_element;

typedef struct imaging_flare {
    Lens lens;
    metal_noise_source_parameters dust MEANING("Noise of the rays of a star");
    float reflected MEANING("Factor on the light the faces of the glass reflect, 1 as in nature");
    uint32_t elements MEANING("Rows of imaging_flare_element");
} imaging_flare;

// --- [GHOSTS_OF_A_PICTURE]

typedef struct imaging_ghost_copies {
    uint32_t count PARAMETER(parameter_unit_one, 1, imaging_ghost_limit, "Reflections between pairs of faces, each an image of the whole picture");
    packed_float2 sizes MEANING("Size of the first and the last image over that of the picture, below 0 upside down");
    packed_float2 softness MEANING("Short sides by which the first and the last image are out of focus, as a standard deviation");
    float modulation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its two other colors the coating of each pair takes");
    float shift MEANING("Growth of red against blue in the image, as a share");
} imaging_ghost_copies;

// --- [SHAFTS]

typedef struct imaging_shafts {
    imaging_lamp lamp MEANING("The lamp behind what casts the shafts. Its light is a factor on what the source holds, and its disc softens an edge the more the farther it stands from what cast it");
    float reach MEANING("Short sides over which light gathers toward the lamp");
    float density PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Share of the way to the lamp over which light gathers, above 1 for past it") USUAL(0.0F, 1.0F);
    float falloff MEANING("Power of the fade along a shaft");
    float jitter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a step by which samples stray, which trades bands for noise");
    uint32_t samples PARAMETER(parameter_unit_one, 1, imaging_shafts_sample_limit, "Most samples along a shaft");
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the picture held back where the lamp is hidden, which draws dark bands among the bright. 0 adds light alone") USUAL(0.0F, 0.5F);
    metal_seed_parameters seed;
} imaging_shafts;

static_assert(sizeof(Anchor_parameters) == 180U && alignof(Anchor_parameters) == 4U && sizeof(imaging_lamp) == 200U && alignof(imaging_lamp) == 4U);
static_assert(sizeof(imaging_flare_answer) == 40U && sizeof(imaging_flare_ramp) == 12U && sizeof(imaging_flare_element) == 144U && alignof(imaging_flare_element) == 4U);
static_assert(sizeof(imaging_flare) == 332U && alignof(imaging_flare) == 4U && sizeof(imaging_ghost_copies) == 28U && sizeof(imaging_shafts) == 236U && alignof(imaging_shafts) == 4U);
static_assert(__builtin_offsetof(Anchor_parameters, target) == 152U && __builtin_offsetof(Anchor_parameters, projected) == 176U);
static_assert(__builtin_offsetof(imaging_flare, dust) == 196U && __builtin_offsetof(imaging_flare, reflected) == 324U);
static_assert(__builtin_offsetof(imaging_flare_element, first) == 32U && __builtin_offsetof(imaging_flare_element, answer) == 104U);
static_assert(__builtin_offsetof(imaging_shafts, reach) == 200U && __builtin_offsetof(imaging_shafts, seed) == 224U);

// --- [PRESETS] -------------------------------------------------------------------------

PRESET metal_noise_source_parameters imaging_flare_dust = {
    .scale_x = 1.0F,
    .scale_y = 1.0F,
    .octaves = {.roughness = 0.5F, .lacunarity = 2.0F},
    .dimensions = 3,
    .basis = metal_noise_basis_code_perlin,
    .perlin = {.fractal = metal_fractal_code_fbm, .gain = 1.0F}
};

PRESET packed_float4 imaging_flare_classic_colors[] = {
    {1.0F, 0.96F, 0.88F, 1.0F},
    {1.0F, 0.72F, 0.38F, 1.0F},
    {1.0F, 0.94F, 0.84F, 1.0F},
    {0.78F, 0.88F, 1.0F, 1.0F},
    {0.58F, 0.86F, 1.0F, 1.0F},
    {0.14F, 0.42F, 1.0F, 1.0F},
    {0.82F, 0.9F, 1.0F, 1.0F},
    {0.26F, 0.82F, 0.78F, 1.0F},
    {0.74F, 0.32F, 0.92F, 1.0F},
    {1.0F, 0.58F, 0.22F, 1.0F}
};

PRESET imaging_flare_element imaging_flare_classic[] = {
    {.shape = imaging_flare_shape_glow,
        .copies = 1U,
        .colors = {.first = 0U, .count = 2U},
        .light = {2.639F, 2.639F, 2.639F},
        .first = 1.0F,
        .last = 1.0F,
        .spacing = 1.0F,
        .size = 0.0533F,
        .softness = 0.0178F},
    {.shape = imaging_flare_shape_star,
        .copies = 1U,
        .colors = {.first = 2U, .count = 2U},
        .light = {1.231F, 1.231F, 1.231F},
        .first = 1.0F,
        .last = 1.0F,
        .spacing = 1.0F,
        .size = 0.5F,
        .falloff = 2.0F,
        .rays = 30.0F,
        .sharpness = 3.0F},
    {.shape = imaging_flare_shape_streak,
        .copies = 1U,
        .colors = {.first = 4U, .count = 2U},
        .light = {0.812F, 0.812F, 0.812F},
        .first = 1.0F,
        .last = 1.0F,
        .spacing = 1.0F,
        .size = 0.864F,
        .width = 0.00711F,
        .falloff = 2.0F},
    {.shape = imaging_flare_shape_ring,
        .copies = 1U,
        .colors = {.first = 6U, .count = 1U},
        .light = {0.1015F, 0.1015F, 0.1015F},
        .spacing = 1.0F,
        .size = 0.476F,
        .width = 0.0356F,
        .softness = 0.0089F},
    {.shape = imaging_flare_shape_opening,
        .copies = 7U,
        .colors = {.first = 7U, .count = 3U},
        .light = {0.0981F, 0.0981F, 0.0981F},
        .first = 0.6F,
        .last = -1.4F,
        .spacing = 1.45F,
        .variation = 0.72F,
        .size = 0.0533F,
        .softness = 0.0293F}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ANSWERS]

static inline float imaging_flare_measured(const imaging_flare_answer answer, const packed_float2 lamp, const packed_float2 half_size, const float shown) {
    const float across = half_size.x - __builtin_fabsf(lamp.x);
    const float down = half_size.y - __builtin_fabsf(lamp.y);
    const float beside = across < 0.0F ? across : 0.0F;
    const float below = down < 0.0F ? down : 0.0F;
    const float right = lamp.x - answer.point.x;
    const float under = lamp.y - answer.point.y;
    switch (answer.measure) {
    case imaging_flare_measure_none:
        return answer.range.x;
    case imaging_flare_measure_border:
        return across < 0.0F || down < 0.0F ? -__builtin_sqrtf(beside * beside + below * below) : across < down ? across : down;
    case imaging_flare_measure_middle:
        return __builtin_sqrtf(lamp.x * lamp.x + lamp.y * lamp.y);
    case imaging_flare_measure_point:
        return __builtin_sqrtf(right * right + under * under);
    case imaging_flare_measure_shown:
        return shown;
    }
    return answer.range.x;
}

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

// --- [PLANS]

typedef enum __attribute__((enum_extensibility(closed))) imaging_flare_role : uint32_t {
    imaging_flare_role_scene MEANING("Linear picture a lamp is measured in"),
    imaging_flare_role_depth MEANING("Distance along the view to each surface, in red, which hides a lamp behind it"),
    imaging_flare_role_before MEANING("Light to add to, such as that of another flare or the spread of glare, linear"),
    imaging_flare_role_reflections MEANING("What each pair of faces reflects, kept while the glass stays"),
    imaging_flare_role_lamps MEANING("Light of each lamp that shows, with the share of it that shows in alpha, a texel to a lamp"),
    imaging_flare_role_light MEANING("Light of the flares, linear, which glare takes as its spread")
} imaging_flare_role;

typedef struct imaging_flare_scene {
    imaging_flare flare;
    const imaging_lamp* lamps;
    size_t lamp_count;
    const imaging_flare_element* _Nullable elements;
    const packed_float4* _Nullable colors MEANING("Linear colors the ramps of the elements read");
    size_t color_count;
    const Lens_prescription* _Nullable glass MEANING("Faces whose reflections are traced, none for drawn elements alone");
} imaging_flare_scene;

typedef enum __attribute__((enum_extensibility(closed))) imaging_ghost_role : uint32_t {
    imaging_ghost_role_source MEANING("Light the glass reflects, linear, as glare selects it"),
    imaging_ghost_role_light MEANING("Light of the images, linear, which glare takes as its spread")
} imaging_ghost_role;

typedef enum __attribute__((enum_extensibility(closed))) imaging_shafts_role : uint32_t {
    imaging_shafts_role_source MEANING("Light that casts shafts, linear, as glare selects it with an opacity of 1. Alpha holds the share of the lamp that shows there where no depth tells it"),
    imaging_shafts_role_depth MEANING("Distance along the view to each surface, in red. What stands before the lamp casts no light"),
    imaging_shafts_role_light MEANING("Light of the shafts, linear, which glare takes as its spread. Alpha holds the share of the picture they hold back")
} imaging_shafts_role;

[[gnu::nothrow]] MEANING("Passes that draw the ghosts, stars, streaks and glows of lamps") size_t
    imaging_flare_plan(const imaging_flare_scene* scene, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that draw a whole picture as the faces of the glass reflect it") size_t
    imaging_ghost_plan(const imaging_ghost_copies* ghosts, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that draw shafts of light around what stands before a lamp") size_t
    imaging_shafts_plan(const imaging_shafts* shafts, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
#endif

#ifdef __METAL_VERSION__

// --- [SOURCES]

[[gnu::always_inline]] static inline auto anchor_point(const Anchor_parameters anchor) -> float3 {
    const float4 target = float4(anchor.target);
    const Projected source = anchor.projected == 0U ? Projected{float2(anchor.position), INFINITY}
                             : target.w == 0.0F     ? distant(anchor.camera, target.xyz)
                                                    : camera_pixel(anchor.camera, float4(target.xyz, 1.0F));
    return present(float3(source.point, source.depth), present(source.point));
}

static inline auto falloff_power(const float share, const float power) -> float { return share <= 0.0F ? 0.0F : power == 0.0F ? 1.0F : metal::powr(share, power); }

// --- [REFLECTIONS]

struct Reflection_bend {
    float4 spherical;
    float4 coma;
    float4 coma_growth;
    float4 growth;
    float4 astigmatism;
    float4 distortion;
};

struct Reflection {
    metal::float2x4 straight;
    metal::float2x4 blades;
    metal::float2x4 rim;
    float4 light;
    Reflection_bend bend;

    [[gnu::always_inline]] static auto of(const metal_table_texture table, const uint row) -> Reflection {
        const auto column = [&](const uint index) { return table.read(uint2(index, row)); };
        return {{column(0U), column(1U)}, {column(2U), column(3U)}, {column(4U), column(5U)}, column(6U), {column(7U), column(8U), column(9U), column(10U), column(11U), column(12U)}};
    }

    auto operator[](const uint column) const -> float4 {
        const metal::array<float4, uint(imaging_reflection_columns)> columns{
            {straight[0], straight[1], blades[0], blades[1], rim[0], rim[1], light, bend.spherical, bend.coma, bend.coma_growth, bend.growth, bend.astigmatism, bend.distortion}
        };
        return columns[column];
    }
};

struct Reflection_step {
    uint index;
    float4 before;
    float4 after;
    float distance;
    bool mirrored;
};

struct Reflection_path {
    constant Lens_prescription& lens;
    Wavelengths at;
    uint near;
    uint far;

    auto behind(const uint face) const -> float4 { return face == 0U ? float4(1.0F) : refractive_index(lens.faces[face - 1U].index, lens.faces[face - 1U].dispersion)(at); }

    auto operator()(const uint step) const -> Reflection_step {
        const bool returning = step > far && step <= 2U * far - near;
        const bool mirrored = step == far || step == 2U * far - near;
        const uint index = step <= far ? step : returning ? 2U * far - step : step - 2U * (far - near);
        const float4 front = behind(index);
        const float4 back = behind(index + 1U);
        const float4 before = returning ? -back : front;
        const float distance = returning != mirrored ? -lens.faces[metal::max(index, 1U) - 1U].thickness : lens.faces[index].thickness;
        return {index, before, mirrored ? -before : returning ? -front : back, distance, mirrored};
    }

    auto straight(const Reflection_step step, const metal::float2x4 ray) const -> metal::float2x4 {
        const float4 slope = (step.before * ray[1] - (step.after - step.before) * lens.faces[step.index].curvature * ray[0]) / step.after;
        return metal::float2x4(ray[0] + step.distance * slope, slope);
    }

    auto bent(const Reflection_step step, const metal::float4x4 ray) const -> metal::float4x4 {
        const float curvature = lens.faces[step.index].curvature;
        const float4 facing = 1.0F - curvature * (ray[0] * ray[2] + ray[1] * ray[3]);
        const float4 squared = curvature * (ray[0] * ray[0] + ray[1] * ray[1]);
        const float4 leaning = 1.0F + ray[2] * ray[2] + ray[3] * ray[3];
        const float4 depth = squared / (facing + metal::sqrt(facing * facing - curvature * squared * leaning));
        const metal::float2x4 point(ray[0] + depth * ray[2], ray[1] + depth * ray[3]);
        const metal::float3x4 normal(-curvature * point[0], -curvature * point[1], 1.0F - curvature * depth);
        const float4 forward = metal::copysign(metal::rsqrt(leaning), step.before);
        const metal::float3x4 heading(forward * ray[2], forward * ray[3], forward);
        const float4 along = heading[0] * normal[0] + heading[1] * normal[1] + heading[2] * normal[2];
        const float4 ratio = step.mirrored ? float4(1.0F) : metal::abs(step.before / step.after);
        const float4 inside = metal::copysign(metal::sqrt(1.0F - ratio * ratio * (1.0F - along * along)), along);
        const float4 added = step.mirrored ? -2.0F * along : inside - ratio * along;
        const float4 onward = 1.0F / (ratio * heading[2] + added * normal[2]);
        const metal::float2x4 slope(onward * (ratio * heading[0] + added * normal[0]), onward * (ratio * heading[1] + added * normal[1]));
        const float4 left = step.distance - depth;
        return metal::float4x4(point[0] + left * slope[0], point[1] + left * slope[1], slope[0], slope[1]);
    }
};

struct Stop_height {
    metal::float2x4 ray;
    float4 height;
};

static inline auto reflection_light() -> Spectral_sample { return with<&metal_spectral_quadrature::count>(metal_spectral_quadrature(visible_light), 4U)(0U); }

[[gnu::always_inline]] static inline auto traced_reflection(constant Lens_prescription& lens, const uint row) -> Reflection {
    const Wavelengths at = reflection_light().at;
    const uint far = uint(metal::rint(metal::sqrt(float(2U * row + 2U))));
    const uint near = row - far * (far - 1U) / 2U;
    const uint count = metal::min(lens.count, uint(lens_face_limit));
    const Reflection_path path{lens, at, near, far};
    const Reflection_path through{lens, at, count, count};
    const Steps<3U * uint(lens_face_limit)> steps(far < count ? count + 2U * (far - near) : 0U);
    const float extent = lens.faces[0].extent;
    const float4 opened = fold(Steps<uint(lens_face_limit)>(count), Stop_height{metal::float2x4(float4(1.0F), float4(0.0F)), float4(0.0F)}, [&](const uint index, const Stop_height held) {
        return Stop_height{through.straight(through(index), held.ray), lens.faces[index].blades != 0U ? held.ray[0] : held.height};
    }).height;

    struct Crossed {
        metal::float2x4 height;
        metal::float2x4 angle;
        metal::float2x4 blades;
        metal::float2x4 rim;
        float4 light;
        float2 clipped;
    };

    const auto most = [](const float4 values) {
        const float2 pair = metal::max(metal::abs(values.xy), metal::abs(values.zw));
        return metal::max(pair.x, pair.y);
    };
    const auto crossed = [&](const uint index, const Crossed held) __attribute__((always_inline)) -> Crossed {
        const Reflection_step step = path(index);
        const Lens_face face = lens.faces[step.index];
        const auto tighter = [&](const metal::float2x4 clip, const float4 edge) {
            const float4 share = safe_div(float4(1.0F), edge);
            const metal::float2x4 here(held.height[0] * share, held.angle[0] * share);
            const bool4 closer = metal::abs(here[0]) > metal::abs(clip[0]);
            return metal::float2x4(metal::select(clip[0], here[0], closer), metal::select(clip[1], here[1], closer));
        };
        const bool stop = face.blades != 0U;
        const float ambient = 0.25F * metal::dot(path.behind(step.index), float4(1.0F));
        const float4 reflectance = stop ? float4(0.0F) : film_light(1.0F, at, face.coating, Phasor(path.behind(step.index + 1U)), ambient).reflected;
        return {
            path.straight(step, held.height),
            path.straight(step, held.angle),
            stop ? tighter(held.blades, opened) : held.blades,
            stop ? held.rim : tighter(held.rim, float4(face.extent)),
            held.light * (step.mirrored ? reflectance : 1.0F - reflectance),
            metal::max(held.clipped, float2(most(held.height[0]), most(held.angle[0])) * safe_div(1.0F, face.extent))
        };
    };
    const metal::float2x4 none(0.0F);
    const Crossed straight = fold(steps, Crossed{{float4(extent), float4(0.0F)}, {float4(0.0F), float4(1.0F)}, none, none, far < count ? extent * extent : 0.0F, float2(0.0F)}, crossed);
    const float edge = 0.7F / metal::max(straight.clipped.x, 1.0F);
    const float lean = metal::min(0.5F / metal::max(straight.clipped.y, FLT_MIN), 0.2F);
    const auto landed = [&](const float2 place, const float2 slope) {
        const metal::float4x4 start(float4(place.x * extent), float4(place.y * extent), float4(slope.x), float4(slope.y));
        const metal::float4x4 ended = fold(steps, start, [&](const uint index, const metal::float4x4 ray) { return path.bent(path(index), ray); });
        return metal::float2x4(ended[0] - place.x * straight.height[0] - slope.x * straight.angle[0], ended[1] - place.y * straight.height[0] - slope.y * straight.angle[0]);
    };
    const auto finite = [](const float4 value) { return metal::select(float4(0.0F), value, metal::isfinite(value)); };
    const float4 upright = landed(float2(edge, 0.0F), float2(0.0F))[0];
    const metal::float2x4 crossing = landed(float2(edge, 0.0F), float2(0.0F, lean));
    const float4 middle = landed(float2(0.0F), float2(0.0F, lean))[1];
    const float4 toward = landed(float2(edge, 0.0F), float2(lean, 0.0F))[0];
    const float4 away = landed(float2(-edge, 0.0F), float2(lean, 0.0F))[0];
    const float4 coma = (crossing[1] - middle) / (lean * edge * edge);
    const float4 growth = (crossing[0] - upright) / (edge * lean * lean);
    return {
        {straight.height[0], straight.angle[0]},
        straight.blades,
        straight.rim,
        straight.light,
        {finite(upright / (edge * edge * edge)),
            finite(coma),
            finite((0.5F * (toward + away) - middle) / (lean * edge * edge) - coma),
            finite(growth),
            finite((0.5F * (toward - away) - upright) / (edge * lean * lean) - growth),
            finite(middle / (lean * lean * lean))}
    };
}

struct Reflected_place {
    metal::float2x4 missed;
    metal::float4x4 slope;

    auto area() const -> float4 { return slope[0] * slope[3] - slope[1] * slope[2]; }

    auto toward(const metal::float2x4 held) const -> metal::float2x4 {
        const float4 step = safe_div(float4(1.0F), area());
        return {held[0] - step * (slope[3] * missed[0] - slope[1] * missed[1]), held[1] - step * (slope[0] * missed[1] - slope[2] * missed[0])};
    }
};

struct Reflected_field {
    float4 size;
    float4 shift;
    Reflection_bend bend;
    float2 angle;

    [[gnu::always_inline]] static auto of(const thread Reflection& traced, const float2 angle, const float least) -> Reflected_field {
        const float squared = metal::length_squared(angle);
        const float4 size = traced.straight[0] + traced.bend.growth * squared;
        return {metal::copysign(metal::max(metal::abs(size), least), size), traced.straight[1] + traced.bend.distortion * squared, traced.bend, angle};
    }

    auto operator()(const metal::float2x4 pupil, const metal::float2x4 wanted) const -> Reflected_place {
        const float4 squared = pupil[0] * pupil[0] + pupil[1] * pupil[1];
        const float4 along = pupil[0] * angle.x + pupil[1] * angle.y;
        const float4 scale = size + bend.spherical * squared + bend.coma_growth * along;
        const float4 drawn = bend.coma * squared + bend.astigmatism * along;
        const metal::float2x4 grows(2.0F * bend.spherical * pupil[0] + bend.coma_growth * angle.x, 2.0F * bend.spherical * pupil[1] + bend.coma_growth * angle.y);
        const metal::float2x4 draws(2.0F * bend.coma * pupil[0] + bend.astigmatism * angle.x, 2.0F * bend.coma * pupil[1] + bend.astigmatism * angle.y);
        return {
            {scale * pupil[0] + drawn * angle.x - wanted[0], scale * pupil[1] + drawn * angle.y - wanted[1]},
            {scale + pupil[0] * grows[0] + angle.x * draws[0], pupil[0] * grows[1] + angle.x * draws[1], pupil[1] * grows[0] + angle.y * draws[0], scale + pupil[1] * grows[1] + angle.y * draws[1]}
        };
    }

    auto reach(const float4 radius) const -> float4 {
        const float leaning = metal::length(angle);
        return radius
               * (metal::abs(size) + metal::abs(bend.astigmatism) * leaning * leaning
                   + radius * (radius * metal::abs(bend.spherical) + leaning * (metal::abs(bend.coma) + metal::abs(bend.coma_growth))));
    }
};

struct Lens_reflections {
    static constexpr constant uint word_bits = uint(sizeof(uint) * CHAR_BIT);
    static constexpr constant uint words = (uint(imaging_reflection_limit) + word_bits - 1U) / word_bits;

    metal_iris_parameters iris;
    metal_table_texture table;
    float2 axis;
    float2 angle;
    float pixel;
    float lamp;
    float spread;
    float entrance;

    static auto of(const thread Lens& lens, const metal_table_texture table, const float2 source, const float radius, const float2 extent) -> Lens_reflections {
        const float pixel = lens.focus.sensor_height / extent.y;
        const float2 axis = lens.axis(extent);
        const float lamp = pixel * radius * metal::min(extent.x, extent.y);
        return {lens.pupil.iris, table, axis, pixel * (source - axis) / lens.focus.focal_length, pixel, lamp, lamp / lens.focus.focal_length, 0.5F * lens.focus.focal_length / lens.focus.f_number};
    }

    auto near(const uint word, const float2 middle, const float2 half_size) const -> uint {
        const uint first = word * word_bits;
        const float2 point = pixel * (middle - axis);
        const float2 beside = pixel * half_size;
        const float leaning = metal::length(angle) + spread;
        const float opening = entrance * iris.circumradius / metal::min(iris.squeeze, 1.0F);
        return fold(Steps<word_bits>(metal::subsat(table.get_height(), first)), 0U, [&](const uint bit, const uint held) {
            const Reflection traced = Reflection::of(table, first + bit);
            const Reflected_field field = Reflected_field::of(traced, angle, pixel);
            const auto passed = [&](const metal::float2x4 clip, const float edge) { return safe_div(edge + leaning * metal::abs(clip[1]), metal::abs(clip[0]), float4(1.0F)); };
            const float4 radius = metal::min(metal::min(passed(traced.blades, opening), passed(traced.rim, 1.0F)), 1.0F);
            const float4 across = metal::max(metal::abs(point.x - field.shift * angle.x) - beside.x, 0.0F);
            const float4 down = metal::max(metal::abs(point.y - field.shift * angle.y) - beside.y, 0.0F);
            const float4 reach = field.reach(radius) + metal::abs(field.shift) * spread + 2.0F * pixel;
            return metal::insert_bits(held, uint(metal::any(traced.light > 0.0F && across * across + down * down < reach * reach)), bit, 1U);
        });
    }

    auto light(const float2 at, const uint (&rows)[words]) const -> float3 {
        const float2 point = pixel * (at - axis);
        const float arriving = M_PI_F * lamp * lamp / (iris_area(iris) * entrance * entrance);
        const float obstruction = metal::saturate(iris.obstruction);
        const auto outline = iris_outline(iris);
        const Seen_bundle colors = seen_bundle(reflection_light());
        const auto seen = [&](const uint row) {
            const Reflection traced = Reflection::of(table, row);
            const Reflected_field field = Reflected_field::of(traced, angle, pixel);
            const metal::float2x4 wanted(point.x - field.shift * angle.x, point.y - field.shift * angle.y);
            const auto bounded = [](const metal::float2x4 pupil) {
                const float4 shrunk = 1.25F * metal::rsqrt(metal::max(pupil[0] * pupil[0] + pupil[1] * pupil[1], 1.5625F));
                return metal::float2x4(shrunk * pupil[0], shrunk * pupil[1]);
            };
            const metal::float2x4 pupil =
                fold(Steps<4U>(), bounded({wanted[0] / field.size, wanted[1] / field.size}), [&](const uint, const metal::float2x4 held) { return bounded(field(held, wanted).toward(held)); });
            const Reflected_place found = field(pupil, wanted);
            const float4 narrow = pixel * (metal::abs(field.size) + pixel);
            const float4 blur = field.shift * spread;
            const float4 area = metal::max(metal::max(metal::abs(found.area()), narrow), blur * blur);
            const float4 grain = pixel * metal::rsqrt(area);
            const bool4 reached = found.missed[0] * found.missed[0] + found.missed[1] * found.missed[1] <= 4.0F * narrow;
            const auto inside = [&](const float edge, const float4 distance, const metal::float2x4 clip) {
                const float4 band = metal::abs(clip[0]) * grain + 2.0F * spread * metal::abs(clip[1] - clip[0] * field.shift / field.size);
                return metal::saturate(0.5F + safe_div(edge - distance, band, metal::copysign(float4(1.0F), edge - distance)));
            };
            const auto placed = [&](const metal::float2x4 clip) { return metal::float2x4(clip[0] * pupil[0] + clip[1] * angle.x, clip[0] * pupil[1] + clip[1] * angle.y); };
            const auto disc = [&](const metal::float2x4 clip) {
                const metal::float2x4 spot = placed(clip);
                return inside(1.0F, metal::sqrt(spot[0] * spot[0] + spot[1] * spot[1]), clip);
            };
            const auto passed = [&](const float4 entered) {
                const metal::float2x4 stop = traced.blades * (1.0F / entrance);
                const metal::float2x4 spot = placed(stop);
                const auto rim_at = [&](const int lane) { return outline(float2(spot[0][lane], spot[1][lane])).x; };
                const float4 rim(rim_at(0), rim_at(1), rim_at(2), rim_at(3));
                const float4 open = inside(1.0F, rim, stop) - metal::select(float4(0.0F), inside(obstruction, rim, stop), obstruction > 0.0F && stop[0] != 0.0F);
                return colors(traced.light * entered * disc(traced.rim) * open * arriving / area);
            };
            const float4 entered = metal::select(float4(0.0F), disc({float4(1.0F), float4(0.0F)}), reached);
            return metal::any(entered > 0.0F) ? passed(entered) : float3(0.0F);
        };

        struct Gathered {
            float3 light;
            uint rows;
        };

        const auto gathered = [&](const uint word, const float3 before) {
            return fold(Steps<word_bits>(metal::popcount(rows[word])), Gathered{before, rows[word]}, [&](const uint, const Gathered held) {
                return Gathered{held.light + seen(word * word_bits + metal::ctz(held.rows)), held.rows & (held.rows - 1U)};
            }).light;
        };
        return metal::max(fold(Steps<words>(), float3(0.0F), gathered), 0.0F);
    }
};

// --- [ELEMENTS]

struct Flare_view {
    Lens_pupil pupil;
    metal_noise_source_parameters dust;
    float2 half_size;
    float2 middle;
    float2 lamp;
    float2 at;
    float side;
    float radius;
    float shown;

    [[gnu::always_inline]] static auto of(const thread imaging_flare& flare, const float radius, const float2 source, const float shown, const float2 pixel, const float2 extent) -> Flare_view {
        const float side = metal::min(extent.x, extent.y);
        const float2 axis = flare.lens.axis(extent);
        return {flare.lens.pupil, flare.dust, 0.5F * extent / side, (0.5F * extent - axis) / side, (source - axis) / side, (pixel - axis) / side, side, radius, shown};
    }

    auto footprint(const float2 normal) const -> float { return (metal::abs(normal.x) + metal::abs(normal.y)) / side; }

    auto answered(const imaging_flare_answer answer) const -> float {
        const float measure = imaging_flare_measured(answer, packed_float2(lamp - middle), packed_float2(half_size), shown);
        const float share = metal::saturate(safe_div(measure - answer.range.x, answer.range.y - answer.range.x));
        return answer.measure == imaging_flare_measure_none ? 0.0F : share * share * (3.0F - 2.0F * share);
    }
};

struct Flare_shade {
    float3 light;
    float place;
};

struct Flare_copy {
    float2 offset;
    float2 middle;
    float size;
    float width;
    float softness;
    float scale;
    float sign;
};

static inline auto flare_glow(const thread Flare_view& view, const Flare_copy copy) -> Flare_shade {
    constexpr float half_of_light = 3.0F;
    const float distance = metal::length(copy.offset);
    const float spread = metal::max(copy.size, view.footprint(safe_normalize(copy.offset)));
    const float scatter = 1.0F + half_of_light * distance * distance / (spread * spread + copy.softness * copy.softness);
    return {float3(metal::powr(scatter, -1.5F)), metal::saturate(0.5F * distance / spread)};
}

static inline auto flare_star(const thread Flare_view& view, const thread imaging_flare_element& element, const Flare_copy copy, const float turn) -> Flare_shade {
    const float distance = metal::length(copy.offset);
    const float2 heading = distance > 0.0F ? copy.offset / distance : float2(1.0F, 0.0F);
    const float seen = metal::min(safe_div(view.footprint(float2(-heading.y, heading.x)), distance, M_PI_F), M_PI_F);
    const metal_iris_parameters iris = view.pupil.iris;
    const auto rays = [&] {
        constexpr float2 noise_range(0.26F, 0.83F);
        const float turns = element.rays / math_tau;
        const float resolved = metal::saturate(1.0F - seen * turns);
        const float grain = resolved > 0.0F ? metal::mix(0.5F, basis_sample(view.dust, float4(turns * heading, element.shimmer, 0.0F), seeded(element.seed)).value, resolved) : 0.5F;
        return element.rays > 0.0F ? metal::saturate((grain - noise_range.x) / (noise_range.y - noise_range.x)) : 0.0F;
    };
    const auto spikes = [&] {
        const bool stated = element.spikes > 0U;
        const float blades = float(metal::max(3, iris.blades));
        const float repeats = stated ? 0.5F * float(element.spikes) : iris.blades % 2 == 0 ? 0.5F * blades : blades;
        const float bent = stated ? 0.0F : repeats * metal::asin(metal::saturate(iris.roundness) * metal::sinpi(1.0F / blades));
        const float slit = repeats * (metal::min(safe_div(view.radius, distance, M_PI_F), M_PI_F) + 0.5F * seen);
        const float width = slit + metal::tan(metal::min(bent, M_PI_2_F * (1.0F - 0x1p-12F)));
        const float across = repeats * (metal::precise::atan2(heading.y, heading.x) - turn - (stated ? 0.0F : iris.rotation + M_PI_F / blades));
        const float ratio = metal::sin(across) / metal::sinh(metal::min(width, 0.5F * float(FLT_MAX_EXP)));
        return slit / (width * (1.0F + ratio * ratio));
    };
    const float3 left = metal::saturate(1.0F - safe_div(float3(distance), copy.size * view.pupil.channels().rgb, float3(1.0F)));
    const auto thinned = [&](const float shape) { return shape > 0.0F ? metal::powr(shape, element.sharpness) : 0.0F; };
    const auto lit = [&] {
        return float3(falloff_power(left.r, element.falloff), falloff_power(left.g, element.falloff), falloff_power(left.b, element.falloff)) * (thinned(rays()) + thinned(spikes()));
    };
    return {metal::any(left > 0.0F) ? lit() : float3(0.0F), distance / copy.size};
}

static inline auto flare_streak(const thread Flare_view& view, const thread imaging_flare_element& element, const Flare_copy copy, const float turn) -> Flare_shade {
    const float2 along = bearing(turn);
    const float2 across(-along.y, along.x);
    const float share = metal::abs(metal::dot(copy.offset, along)) / copy.size;
    const float width = metal::max(copy.width, view.footprint(across));
    const float apart = 2.0F * metal::dot(copy.offset, across) / width;
    return {float3(falloff_power(1.0F - share, element.falloff) * copy.width / (width * (1.0F + apart * apart))), share};
}

static inline auto flare_ring(const thread Flare_view& view, const Flare_copy copy) -> Flare_shade {
    const float3 apart = metal::length(copy.offset) - copy.size * view.pupil.channels().rgb;
    const float band = metal::max(copy.softness, view.footprint(safe_normalize(copy.offset)));
    const auto lit = [&](const float across) { return outline_coverage(across, copy.width, band); };
    return {float3(lit(apart.r), lit(apart.g), lit(apart.b)), apart.g / copy.width + 0.5F};
}

static inline auto flare_opening(const thread Flare_view& view, const thread imaging_flare_element& element, const Flare_copy copy) -> Flare_shade {
    const metal_iris_parameters iris = view.pupil.iris;
    const float radius = copy.size * view.side;
    const float whole = radius / copy.scale;
    const float2 delta = copy.offset * view.side;
    const float2 normal = safe_normalize(delta);
    const float softness = view.side * (copy.softness + view.footprint(metal::any(normal != 0.0F) ? normal : float2(1.0F, 0.0F))) - 1.0F;
    const float2 inside = delta / metal::max(radius * iris.circumradius, FLT_MIN);
    const auto lit = [&] {
        const auto opening = lens_opening(view.pupil, field_offset(copy.middle, 2.0F * view.half_size) * image_to_view_axis);
        const float gathered = metal::max(1.0F + element.lean * metal::dot(inside, safe_normalize(view.lamp)), 0.0F) * metal::mix(1.0F, 2.0F * metal::length_squared(inside), element.rim);
        return iris_area(iris) * whole * whole * gathered * opening(copy.sign * delta * image_to_view_axis, float4(radius), 1.0F, softness).rgb;
    };
    const bool near = radius > 0.0F && metal::length(delta) <= lens_reach(view.pupil) * radius + 0.5F * (softness + 1.0F);
    return {near ? lit() : float3(0.0F), metal::saturate(metal::length(inside))};
}

template <typename Colors>
[[gnu::always_inline]] static inline auto flare_drawn(const thread Flare_view& view, const thread imaging_flare_element& element, const Colors colors) -> float3 {
    const float share = view.answered(element.answer);
    const float3 gain = float3(element.light) * metal::mix(float3(1.0F), float3(element.answer.light), share);
    const float turn = element.turn + share * element.answer.turn;
    const float grown = metal::mix(1.0F, element.answer.size, share);
    const Steps<uint(imaging_flare_copy_limit)> copies(element.copies);
    const float variation = copies.count > 1U ? element.variation : 0.0F;
    const uint field = seeded(element.seed);
    const auto shaded = [&](const Flare_copy copy) {
        switch (element.shape) {
        case imaging_flare_shape_glow:
            return flare_glow(view, copy);
        case imaging_flare_shape_star:
            return flare_star(view, element, copy, turn);
        case imaging_flare_shape_streak:
            return flare_streak(view, element, copy, turn);
        case imaging_flare_shape_ring:
            return flare_ring(view, copy);
        case imaging_flare_shape_opening:
            return flare_opening(view, element, copy);
        }
    };
    const auto drawn = [&] {
        return fold(copies, float3(0.0F), [&](const uint index, const float3 held) {
            const float2 draw = unit_draws(int4(int(index), 0, 0, 0), field).xy;
            const float along = copies.count > 1U ? metal::saturate((float(index) + 0.5F + variation * (draw.y - 0.5F)) / float(copies.count)) : 0.0F;
            const float place = metal::mix(element.first, element.last, falloff_power(along, element.spacing));
            const float scale = 1.0F - variation * draw.x;
            const float size = scale * grown;
            const float2 middle = place * view.lamp;
            const Flare_shade shade = shaded({view.at - middle, middle, size * element.size, size * element.width, size * element.softness, scale, metal::copysign(1.0F, place)});
            const float4 color = metal::any(shade.light > 0.0F) ? colors(element.colors, copies.count > 1U ? along : shade.place) : float4(0.0F);
            return held + metal::max(shade.light, 0.0F) * color.rgb * color.a;
        });
    };
    return metal::any(gain > 0.0F) && grown * element.size > 0.0F ? gain * drawn() : float3(0.0F);
}

template <typename Elements, typename Colors>
[[gnu::always_inline]] static inline auto flare_elements(const thread Flare_view& view, const uint count, const Elements elements, const Colors colors) -> float3 {
    return fold(Steps<uint(imaging_flare_element_limit)>(count), float3(0.0F), [&](const uint index, const float3 held) {
        const imaging_flare_element element = elements(index);
        return held + flare_drawn(view, element, colors);
    });
}

// --- [GHOSTS_OF_A_PICTURE]

template <typename Tap>
[[gnu::always_inline]] static inline auto ghost_images(const imaging_ghost_copies ghosts, const float2 offset, const float2 extent, const Tap tap) -> float3 {
    constexpr float level_width = 0.866F;
    const float side = metal::min(extent.x, extent.y);
    const Steps<uint(imaging_ghost_limit)> steps(ghosts.count);
    return fold(steps, float3(0.0F), [&](const uint copy, const float3 held) {
        const float share = float(copy) / float(metal::max(steps.count, 2U) - 1U);
        const float size = metal::mix(ghosts.sizes.x, ghosts.sizes.y, share);
        const float2 edge = 0.5F * extent * metal::abs(size);
        const float2 low = metal::max(offset - 0.5F, -edge);
        const float2 high = metal::min(offset + 0.5F, edge);
        const float2 area = metal::max(high - low, 0.0F);
        const auto imaged = [&] {
            const float2 middle = 0.5F * (low + high) / (size * extent);
            const float level = metal::log2(metal::max(metal::max(side * metal::mix(ghosts.softness.x, ghosts.softness.y, share) / level_width, 1.0F) / metal::abs(size), 1.0F));
            const auto shifted = [&](const float shift) { return tap((1.0F + shift) * middle + 0.5F, level); };
            const float3 light = ghosts.shift == 0.0F ? shifted(0.0F) : float3(shifted(-ghosts.shift).r, shifted(0.0F).g, shifted(ghosts.shift).b);
            const float3 coating = metal::select(float3(1.0F - ghosts.modulation), float3(1.0F), copy % 3U == uint3(0U, 1U, 2U));
            return metal::max(1.0F - metal::length_squared(2.0F * middle), 0.0F) * area.x * area.y * coating * light;
        };
        return metal::all(area > 0.0F) ? held + imaged() : held;
    }) / float(metal::max(steps.count, 1U));
}

// --- [SHAFTS]

template <typename Tap>
[[gnu::always_inline]] static inline auto shaft_light(const thread imaging_shafts& shafts, const float2 point, const float side, const Tap tap) -> float4 {
    const float3 source = anchor_point(shafts.lamp.anchor);
    const float2 delta = shafts.density * (source.xy - point);
    const float distance = metal::length(delta);
    const float span = metal::min(side * shafts.reach, distance);
    const Steps<uint(imaging_shafts_sample_limit)> steps(metal::min(float(shafts.samples), metal::ceil(span)));
    const auto marched = [&] {
        const float interval = 1.0F / float(steps.count);
        const float2 strayed = sample_sequence(uint2(point), shafts.seed.draw, seeded({shafts.seed.seed, 0U, shafts.seed.stream}))(0U).square;
        const float place = 0.5F + (steps.count > 1U ? shafts.jitter * (strayed.x - 0.5F) : 0.0F);
        const float whole = shafts.density * span / distance;

        struct Marched {
            float4 light;
            float left;
        };

        return fold(steps, Marched{float4(0.0F), 1.0F}, [&](const uint index, const Marched held) {
            const float left = falloff_power(1.0F - float(index + 1U) * interval, shafts.falloff + 1.0F);
            const float share = (float(index) + place) * interval;
            const float radius = share * whole * side * shafts.lamp.radius;
            return Marched{held.light + (held.left - left) * tap(point + share * span / distance * delta, radius, fibonacci_point(index, steps.count, float2(strayed.y, 0.5F)).disc()), left};
        }).light;
    };
    const auto gathered = [&] {
        const float4 light = steps.count > 0U && span > 0.0F ? marched() : tap(point, 0.0F, float2(0.0F));
        return float4(float3(shafts.lamp.light) * light.rgb, shafts.shade * (1.0F - metal::saturate(light.a)));
    };
    return metal::isnan(source.z) ? float4(0.0F) : gathered();
}
#endif
