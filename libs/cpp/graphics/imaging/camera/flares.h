#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

#include "lens.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/surfaces/location.h"

#include "aperture.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum {
    imaging_reflection_limit = imaging_lens_face_limit * (imaging_lens_face_limit - 1) / 2,
    imaging_reflection_columns = 15,
    imaging_lamp_limit = 64,
    imaging_lamp_taps = 512,
    imaging_flare_element_limit = 64,
    imaging_flare_copy_limit = 64,
    imaging_flare_color_limit = 16,
    imaging_ghost_limit = 64,
    imaging_shafts_sample_limit = 512
};

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((flag_enum)) imaging_anchor_flags : uint32_t {
    imaging_anchor_flags_none = 0U,
    imaging_anchor_flags_target MEANING("Where the camera sees the target, in place of the position") = 1U << 0U,
    imaging_anchor_flags_foremost MEANING("In front of the scene, so that nothing hides it") = 1U << 1U
} imaging_anchor_flags;

typedef struct imaging_anchor {
    shading_camera_pose camera;
    packed_float4 target;
    packed_float2 position;
    imaging_anchor_flags flags;
} imaging_anchor;

typedef enum __attribute__((enum_extensibility(closed))) imaging_flare_constant : uint32_t {
    imaging_flare_constant_cylindrical MEANING("1 for glass with a cylinder, which bends light by another measure along the width than along the height"),
    imaging_flare_constant_reflections MEANING("True when the lens contributes reflected light"),
    imaging_flare_constant_shapes MEANING("One bit for each imaging_flare_shape among the elements")
} imaging_flare_constant;

typedef struct imaging_flare_part {
    packed_float2 origin MEANING("First pixel drawn in the whole picture");
    packed_float2 whole MEANING("Pixels of the whole picture");

#ifdef __METAL_VERSION__
    auto side() const -> float { return metal::min(whole.x, whole.y); }

    auto placed(const float2 pixel) const -> float2 { return float2(origin) + pixel; }
#endif
} imaging_flare_part;

// --- [LAMPS]

typedef struct SUBJECT(light) imaging_lamp {
    imaging_anchor anchor SUPPLIED("Place on the picture, or a target the camera sees");
    packed_float3 light PARAMETER(parameter_unit_one, 0.0F, 1.0e+9F, "Light of its disc, in the scale of the picture") USUAL(0.0F, 1000.0F);
    float radius PARAMETER(
        parameter_unit_short_side, 0.0F, __FLT_MAX__, "Radius of its disc in short sides of the picture, which lights the ghosts, softens their edges and widens the spikes of a star")
        USUAL(0.0F, 0.1F);
    float measured PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its light read from the scene at its place, where its stated light is then a factor on what is read. 0 outside the frame");
} imaging_lamp;

// --- [FLARES]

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

typedef struct SUBJECT(light) imaging_flare_answer {
    imaging_flare_measure measure MEANING("What the element answers as the lamp moves or hides");
    packed_float2 point LANES("right", "down") PARAMETER(parameter_unit_short_side, -16.0F, 16.0F, "The stated point in short sides from the middle, right and down") USUAL(-1.0F, 1.0F);
    packed_float2 range LANES("start", "whole") PARAMETER(parameter_unit_one, -16.0F, 16.0F, "Measures at which the answer starts and is whole, in either order") USUAL(-1.0F, 1.0F);
    packed_float3 light PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Factor on its red, green and blue light by then, 0 to fade it out") USUAL(0.0F, 2.0F);
    float size PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Factor on its size by then") USUAL(0.0F, 4.0F);
    float turn PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn it has made by then") USUAL(-3.1415927F, 3.1415927F);
} imaging_flare_answer;

typedef struct SUBJECT(light) imaging_flare_element {
    imaging_flare_shape shape;
    uint32_t copies PARAMETER(
        parameter_unit_one, 1, imaging_flare_copy_limit, "Times it shows along the line from the lamp through the axis of the lens, the middle of the picture unless the lens is shifted or tilted");
    packed_float3 light PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Factor on the red, green and blue light of the lamp") USUAL(0.0F, 4.0F);
    float first PARAMETER(parameter_unit_one, -16.0F, 16.0F, "Place of the first copy on that line, 1 at the lamp, 0 at the axis, below 0 across from the lamp") USUAL(-2.0F, 2.0F);
    float last PARAMETER(parameter_unit_one, -16.0F, 16.0F, "Place of the last copy") USUAL(-2.0F, 2.0F);
    float spacing PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Power that gathers copies at the first place, 1 for even steps") USUAL(0.5F, 3.0F);
    packed_float2 offset LANES("right", "down")
        PARAMETER(parameter_unit_short_side, -16.0F, 16.0F, "Short sides right and down from that line, which places a piece of a streak or a second row by hand") USUAL(-1.0F, 1.0F);
    float pitch PARAMETER(parameter_unit_short_side,
        0.0F,
        16.0F,
        "Short sides between copies on a square grid about the first place, as the small lenses of a sensor send a lamp back. The square of an odd number fills it. 0 for copies on the line")
        USUAL(0.0F, 0.5F);
    float growth PARAMETER(
        parameter_unit_one, -1.0F, 100.0F, "Share by which the last copy is larger than the first. On a grid, share of its distance from the lamp by which a copy is drawn out along it")
        USUAL(-0.5F, 2.0F);
    float variation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which copies differ in place, and in size, where a smaller one keeps its light");
    float size PARAMETER(parameter_unit_short_side, 0.0F, 16.0F, "Short sides within which a glow holds half of its light, that a star or a streak reaches, or of the radius of a ring or an opening")
        USUAL(0.0F, 1.0F);
    float width PARAMETER(parameter_unit_short_side, 0.0F, 16.0F, "Short sides across a streak where it has half its light, or across a ring") USUAL(0.0F, 0.1F);
    float softness PARAMETER(parameter_unit_short_side, 0.0F, 16.0F, "Short sides over which haze softens a glow, or an edge fades") USUAL(0.0F, 0.1F);
    float falloff PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Power of the fade along a star or a streak") USUAL(0.0F, 4.0F);
    float fullness PARAMETER(
        parameter_unit_one, 0.0F, 100.0F, "Power beyond 1 on the distance along a streak, which keeps it bright toward its ends. 1 with a falloff of 0.5 is a round opening drawn out to a line")
        USUAL(0.0F, 8.0F);
    float taper PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which a streak narrows to a point at its ends");
    float lamps PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Widths of the lamp a streak is wider by, 1 as a cylinder draws it") USUAL(0.0F, 2.0F);
    float turn PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction of a streak or of the first spike of a star, clockwise from the right") USUAL(-3.1415927F, 3.1415927F);
    uint32_t spikes MEANING("Spikes of a star, 0 for those the opening gives");
    float rays PARAMETER(parameter_unit_one, 0.0F, 10000.0F, "Rays of dust around a whole turn of a star") USUAL(0.0F, 100.0F);
    float sharpness PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Power on spikes and rays, which thins them") USUAL(0.5F, 20.0F);
    float shimmer PARAMETER(parameter_unit_per_second, -1000.0F, 1000.0F, "Lengths of the noise its rays pass each second, 0 for rays that stand still") USUAL(0.0F, 2.0F);
    float lean PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Light of an opening gathered at the limb toward the lamp, below 0 away from it, as a bent ghost shows");
    float rim PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light of an opening gathered all around its rim");
    uint32_t seed SEED("Which places and sizes its copies draw, and which rays of a star are long. It stays with the lens, so every lamp shows the same copies");
    imaging_flare_answer answer;
    packed_float3 colors TINT("Factors on its light from the first copy to the last, or from its middle outward for one alone. None leaves the color of the lamp")[imaging_flare_color_limit];
    uint32_t color_count COUNTS("colors");
    float color_offset PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Colors the ramp runs past its first and its last, 0 to start and end on them, 0.5 to give each an equal band");
} imaging_flare_element;

typedef struct SUBJECT(light) imaging_flare {
    imaging_lens lens;
    field_noise dust MEANING("Noise of the rays of a star, one length to a ray");
    float reflected PARAMETER(parameter_unit_one, 0.0F, 1.0e+6F, "Factor on the light the faces of the glass reflect, 1 as in nature") USUAL(0.0F, 4.0F);
    float seconds SUPPLIED("Time that moves the rays of a star");
    uint32_t elements SUPPLIED("Rows of imaging_flare_element");
} imaging_flare;

// --- [GHOSTS]

typedef struct SUBJECT(light) imaging_ghost_copies {
    uint32_t count PARAMETER(parameter_unit_one, 0, imaging_ghost_limit, "Reflections between pairs of faces, each an image of the whole picture. 0 for none") USUAL(0, 8);
    packed_float2 sizes LANES("first", "last") PARAMETER(parameter_unit_one, -16.0F, 16.0F, "Size of the first and the last image over that of the picture, below 0 upside down") USUAL(-2.0F, 2.0F);
    packed_float2 softness LANES("first", "last") PARAMETER(parameter_unit_short_side, 0.0F, 1.0F, "Short sides by which the first and the last image are out of focus, as a standard deviation")
        USUAL(0.0F, 0.05F);
    float modulation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its two other colors the coating of each pair takes");
    float shift PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Growth of red against blue in the image, as a share") USUAL(-0.05F, 0.05F);
} imaging_ghost_copies;

// --- [SHAFTS]

typedef struct SUBJECT(light) imaging_shafts {
    imaging_lamp lamp SUPPLIED("The lamp behind what casts the shafts, where no list gives each lamp its own. Its disc softens an edge the more the farther it stands from what cast it");
    packed_float3 light PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Factor on the red, green and blue light the source holds. 0 with no shade for none") USUAL(0.0F, 4.0F);
    float reach PARAMETER(parameter_unit_short_side, 0.0F, 16.0F, "Short sides over which light gathers toward the lamp") USUAL(0.0F, 2.0F);
    float density PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Share of the way to the lamp over which light gathers, above 1 for past it") USUAL(0.0F, 1.0F);
    float falloff PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Power of the fade along a shaft") USUAL(0.0F, 4.0F);
    float jitter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a step by which samples stray, which trades bands for noise");
    uint32_t samples PARAMETER(parameter_unit_one, 1, imaging_shafts_sample_limit, "Most samples along a shaft");
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the picture held back where the lamp is hidden, which draws dark bands among the bright. 0 adds light alone") USUAL(0.0F, 0.5F);
    shading_random_seed seed;
} imaging_shafts;

static_assert(sizeof(imaging_flare_part) == 16U && alignof(imaging_flare_part) == 4U);
static_assert(sizeof(imaging_anchor) == 164U && alignof(imaging_anchor) == 4U && sizeof(imaging_lamp) == 184U && alignof(imaging_lamp) == 4U);
static_assert(sizeof(imaging_flare_answer) == 40U && sizeof(imaging_flare_element) == 352U && alignof(imaging_flare_element) == 4U);
static_assert(sizeof(imaging_flare) == sizeof(field_noise) + sizeof(imaging_lens) + 12U && alignof(imaging_flare) == 4U && sizeof(imaging_ghost_copies) == 28U && sizeof(imaging_shafts) == 232U
              && alignof(imaging_shafts) == 4U);
static_assert(__builtin_offsetof(imaging_anchor, target) == 136U && __builtin_offsetof(imaging_anchor, flags) == 160U);
static_assert(__builtin_offsetof(imaging_flare, dust) == sizeof(imaging_lens) && __builtin_offsetof(imaging_flare, reflected) == sizeof(field_noise) + sizeof(imaging_lens));
static_assert(__builtin_offsetof(imaging_flare_element, first) == 20U && __builtin_offsetof(imaging_flare_element, answer) == 112U && __builtin_offsetof(imaging_flare_element, colors) == 152U);
static_assert(__builtin_offsetof(imaging_shafts, reach) == 196U && __builtin_offsetof(imaging_shafts, seed) == 220U);

#ifndef __METAL_VERSION__

// --- [PLANS]

#pragma clang assume_nonnull begin

typedef enum __attribute__((enum_extensibility(closed))) imaging_flare_role : uint32_t {
    imaging_flare_role_scene MEANING("The whole picture, linear, in which lamps are measured and whose bright light casts shafts and shows in the glass"),
    imaging_flare_role_source
    MEANING("That bright light where the caller has selected it, as a glare does with an opacity of 1. Alpha holds the share of a lamp that shows there where no depth tells it"),
    imaging_flare_role_depth MEANING("Meters along the view to each surface, in red, which hides a lamp behind it"),
    imaging_flare_role_before MEANING("Light to add to, linear, such as that of another flare, the spread of glare or a finished picture. A picture keeps its coverage where shafts have no shade"),
    imaging_flare_role_reflections MEANING("What each pair of faces reflects, kept while the glass stays"),
    imaging_flare_role_aperture MEANING("Picture hung in the opening, by whose mean light passes, which ghosts then show"),
    imaging_flare_role_opening MEANING("Light each point of the opening passes, 1 on average, prepared from the glass or that picture"),
    imaging_flare_role_lamps MEANING("Light of each lamp that shows, with the share of it that shows in alpha, a texel to a lamp. One the caller holds is taken as it is"),
    imaging_flare_role_light MEANING("Light of all parts, linear, which glare takes as its spread. Alpha holds the share of the picture the shafts hold back"),
    imaging_flare_role_coverage MEANING("Share of its light each place of the scene may give, in red")
} imaging_flare_role;

ROWS(imaging_lamp);
ROWS(imaging_flare_element);

typedef struct SUBJECT(light) imaging_flare_scene {
    imaging_flare flare;
    imaging_lamp_rows lamps SUPPLIED("Lamps seen through the lens");
    imaging_flare_element_rows elements MEANING("Elements drawn about each lamp");
    imaging_lens_prescription glass
        MEANING("Faces whose reflections of the lamps are traced, with a focal length of their own. None traces nothing. A lamp as white as the picture leaves no ghost one could see, the sun does");
    imaging_ghost_copies ghosts MEANING("Images of the whole picture in the glass");
    imaging_shafts shafts MEANING("Shafts around what stands before each lamp");
    float size PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Factor on the size of all that is drawn by hand") USUAL(0.25F, 4.0F);
    float threshold PARAMETER(parameter_unit_one, 0.0F, 65504.0F, "Light at which the scene starts to cast shafts and to show in the glass, 0 for all of it") USUAL(0.0F, 4.0F);
    float knee PARAMETER(parameter_unit_one, 0.0F, 65504.0F, "Light around that threshold over which it eases in") USUAL(0.0F, 1.0F);
    uint32_t halvings SUPPLIED("Times the whole picture was halved to the scene, its light, its depth and its coverage, which a part of a large picture reads so");
    shading_kernel_origin origin SUPPLIED("First pixel drawn in the whole picture, for a part of it. A lamp stands where it does in the part");
    shading_kernel_origin whole SUPPLIED("Pixels of the whole picture. 0 where all of it is drawn");
} imaging_flare_scene;

#pragma clang assume_nonnull end

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ELEMENTS]

MEMBER(imaging_flare_element, scaled(self:by:)) static inline imaging_flare_element imaging_flare_element_scaled(imaging_flare_element element, const float size) {
    element.size *= size;
    element.width *= size;
    element.softness *= size;
    element.pitch *= size;
    element.offset.x *= size;
    element.offset.y *= size;
    return element;
}

// --- [PLANS]

#pragma clang assume_nonnull begin

[[gnu::nothrow]]
MEANING("Passes that draw the light a lens and the air add to a picture. Each part left out costs nothing") size_t imaging_flare_plan(const imaging_flare_scene* scene, SCHEDULING_OUTPUT);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
#endif

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Flare_view {
    imaging_lens_pupil pupil;
    field_noise dust;
    float seconds;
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
        return {flare.lens.pupil, flare.dust, flare.seconds, 0.5F * extent / side, (0.5F * extent - axis) / side, (source - axis) / side, (pixel - axis) / side, side, radius, shown};
    }

    auto footprint(const float2 normal) const -> float { return (metal::abs(normal.x) + metal::abs(normal.y)) / side; }

    auto answered(const imaging_flare_answer answer) const -> float {
        const float2 from = lamp - middle;
        const float2 inside = half_size - metal::abs(from);
        const auto measured = [&] {
            switch (answer.measure) {
            case imaging_flare_measure_none:
                return answer.range.x;
            case imaging_flare_measure_border:
                return metal::any(inside < 0.0F) ? -metal::length(metal::min(inside, 0.0F)) : metal::min(inside.x, inside.y);
            case imaging_flare_measure_middle:
                return metal::length(from);
            case imaging_flare_measure_point:
                return metal::distance(from, float2(answer.point));
            case imaging_flare_measure_shown:
                return shown;
            }
        };
        return metal::smoothstep(0.0F, 1.0F, linearstep(answer.range.x, answer.range.y, measured()));
    }
};

template <typename Colors>
struct Flare_colors {
    Colors colors;

    auto read(const uint2 at) const -> float4 { return float4(float3(colors[at.x]), 1.0F); }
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

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SOURCES]

[[gnu::always_inline]] static inline auto anchor_point(const imaging_anchor anchor) -> float3 {
    const float4 target = float4(anchor.target);
    const auto stated = [&](const imaging_anchor_flags flag) { return (uint(anchor.flags) & uint(flag)) != 0U; };
    const Projected source = stated(imaging_anchor_flags_target) ? camera_pixel(anchor.camera, float4(target.xyz, target.w == 0.0F ? 0.0F : 1.0F)) : Projected{float2(anchor.position), INFINITY};
    return present(float3(source.point, stated(imaging_anchor_flags_foremost) ? 0.0F : source.depth), present(source.point));
}

template <typename T>
static inline auto falloff_power(const T share, const float power) -> T {
    return metal::select(T(0.0F), power == 0.0F ? T(1.0F) : metal::powr(metal::max(share, T(0.0F)), T(power)), share > 0.0F);
}

// --- [ELEMENTS]

static inline auto flare_glow(const thread Flare_view& view, const Flare_copy copy) -> Flare_shade {
    constexpr float half_of_light = 3.0F;
    const float distance = metal::length(copy.offset);
    const float spread = metal::max(copy.size, view.footprint(safe_normalize(copy.offset)));
    const float scatter = 1.0F + half_of_light * distance * distance / (spread * spread + copy.softness * copy.softness);
    return {float3(metal::powr(scatter, -1.5F)), metal::saturate(0.5F * distance / spread)};
}

static inline auto flare_star(const thread Flare_view& view, const thread imaging_flare_element& element, const Flare_copy copy, const float turn, const uint field) -> Flare_shade {
    const float distance = metal::length(copy.offset);
    const float2 heading = distance > 0.0F ? copy.offset / distance : float2(1.0F, 0.0F);
    const float seen = metal::min(safe_div(view.footprint(float2(-heading.y, heading.x)), distance, M_PI_F), M_PI_F);
    const imaging_iris iris = view.pupil.iris;
    const auto rays = [&] {
        const float turns = element.rays / math_tau;
        const float resolved = metal::saturate(1.0F - seen * turns);
        const auto drawn = [&] {
            const Field_site place(Surface_location{float3(turns * heading, view.seconds * element.shimmer), float3(0.0F), float3(0.0F)});
            return with<&field_noise::seed>(view.dust, branch(view.dust.seed, field)).share(place).value;
        };
        const float grain = resolved > 0.0F ? metal::mix(0.5F, drawn(), resolved) : 0.5F;
        return element.rays > 0.0F ? linearstep(0.26F, 0.83F, grain) : 0.0F;
    };
    const auto spikes = [&] {
        const bool stated = element.spikes > 0U;
        const float blades = float(imaging_iris_blades(iris));
        const float repeats = stated ? 0.5F * float(element.spikes) : iris.blades % 2 == 0 ? 0.5F * blades : blades;
        const float bent = stated ? 0.0F : repeats * metal::asin(metal::saturate(metal::abs(iris.roundness)) * metal::sinpi(1.0F / blades));
        const float slit = repeats * (metal::min(safe_div(view.radius, distance, M_PI_F), M_PI_F) + 0.5F * seen);
        const float width = slit + metal::tan(metal::min(bent, M_PI_2_F * (1.0F - 0x1p-12F)));
        const float across = repeats * (metal::precise::atan2(heading.y, heading.x) - turn - (stated ? 0.0F : M_PI_F / blades - iris.rotation));
        const float ratio = metal::sin(across) / metal::sinh(metal::min(width, 0.5F * float(FLT_MAX_EXP)));
        return slit / (width * (1.0F + ratio * ratio));
    };
    const float3 left = metal::saturate(1.0F - safe_div(float3(distance), copy.size * view.pupil.channels().rgb, float3(1.0F)));
    const auto thinned = [&](const float shape) { return shape > 0.0F ? metal::powr(shape, element.sharpness) : 0.0F; };
    const auto lit = [&] { return falloff_power(left, element.falloff) * (thinned(rays()) + thinned(spikes())); };
    return {metal::any(left > 0.0F) ? lit() : float3(0.0F), distance / copy.size};
}

static inline auto flare_streak(const thread Flare_view& view, const thread imaging_flare_element& element, const Flare_copy copy, const float turn) -> Flare_shade {
    const float2 along = bearing(turn);
    const float2 across(-along.y, along.x);
    const float share = metal::saturate(metal::abs(metal::dot(copy.offset, along)) / copy.size);
    const float left = 1.0F - metal::powr(share, 1.0F + element.fullness);
    const float stated = (copy.width + 2.0F * element.lamps * view.radius) * metal::mix(1.0F, metal::sqrt(left), element.taper);
    const float width = metal::max(stated, view.footprint(across));
    const float apart = 2.0F * metal::dot(copy.offset, across) / width;
    return {float3(falloff_power(left, element.falloff) * stated / (width * (1.0F + apart * apart))), share};
}

static inline auto flare_ring(const thread Flare_view& view, const Flare_copy copy) -> Flare_shade {
    const float3 apart = metal::length(copy.offset) - copy.size * view.pupil.channels().rgb;
    const float band = metal::max(copy.softness, view.footprint(safe_normalize(copy.offset)));
    const auto lit = [&](const float across) { return outline_coverage(across, copy.width, band); };
    return {float3(lit(apart.r), lit(apart.g), lit(apart.b)), apart.g / copy.width + 0.5F};
}

template <typename Glass>
static inline auto flare_opening(const thread Flare_view& view, const thread imaging_flare_element& element, const Flare_copy copy, const Glass glass) -> Flare_shade {
    const imaging_iris iris = view.pupil.iris;
    const float radius = copy.size * view.side;
    const float whole = radius / copy.scale;
    const float2 delta = copy.offset * view.side;
    const float2 normal = safe_normalize(delta);
    const float softness = view.side * (copy.softness + view.footprint(metal::any(normal != 0.0F) ? normal : float2(1.0F, 0.0F))) - 1.0F;
    const float2 inside = delta / metal::max(radius * iris.circumradius, FLT_MIN);
    const auto lit = [&] {
        const auto opening = lens_opening(view.pupil, field_offset(copy.middle, 2.0F * view.half_size), glass);
        const float gathered = metal::max(1.0F + element.lean * metal::dot(inside, safe_normalize(view.lamp)), 0.0F) * metal::mix(1.0F, 2.0F * metal::length_squared(inside), element.rim);
        return iris_area(iris) * whole * whole * gathered * opening(copy.sign * delta, float4(radius), 1.0F, softness).rgb;
    };
    const bool near = radius > 0.0F && metal::length(delta) <= imaging_lens_reach(view.pupil) * radius + 0.5F * (softness + 1.0F);
    return {near ? lit() : float3(0.0F), metal::saturate(metal::length(inside))};
}

template <typename Glass, typename Colors, typename... Includes>
[[gnu::always_inline]] static inline auto flare_drawn(
    const thread Flare_view& view, const thread imaging_flare_element& element, const uint field, const Glass glass, const Colors colors, const Includes... includes) -> float3 {
    const float share = view.answered(element.answer);
    const float3 gain = float3(element.light) * metal::mix(float3(1.0F), float3(element.answer.light), share);
    const float turn = element.turn + share * element.answer.turn;
    const float grown = metal::mix(1.0F, element.answer.size, share);
    const Steps<uint(imaging_flare_copy_limit)> copies(element.copies);
    const float variation = copies.count > 1U ? element.variation : 0.0F;
    const uint across = uint(metal::ceil(metal::sqrt(float(copies.count)))) | 1U;
    const auto shaded = [&](const Flare_copy copy) {
        const auto uses = [&](const imaging_flare_shape shape) __attribute__((always_inline)) { return (... && includes(shape)) && element.shape == shape; };
        return uses(imaging_flare_shape_glow)      ? flare_glow(view, copy)
               : uses(imaging_flare_shape_star)    ? flare_star(view, element, copy, turn, field)
               : uses(imaging_flare_shape_streak)  ? flare_streak(view, element, copy, turn)
               : uses(imaging_flare_shape_ring)    ? flare_ring(view, copy)
               : uses(imaging_flare_shape_opening) ? flare_opening(view, element, copy, glass)
                                                   : Flare_shade{};
    };
    const bool grid = element.pitch > 0.0F;
    const auto drawn = [&] {
        return fold(copies, float3(0.0F), [&](const uint index, const float3 held) {
            const float2 draw = unit_draws(int4(int(index), 0, 0, 0), field).xy;
            const float2 cell = grid ? float2(uint2(index % across, index / across)) - float(across / 2U) : float2(0.0F);
            const float even = grid ? metal::length(cell) * M_SQRT2_F / float(across) : (float(index) + 0.5F + variation * (draw.y - 0.5F)) / float(copies.count);
            const float along = copies.count > 1U ? metal::saturate(even) : 0.0F;
            const float place = grid ? element.first : metal::mix(element.first, element.last, falloff_power(along, element.spacing));
            const float scale = 1.0F - variation * draw.x;
            const float2 step = element.pitch * (rotation(turn) * cell);
            const float2 drawn_out = 0.5F * element.growth * step;
            const float size = scale * grown * (grid ? 1.0F : 1.0F + element.growth * along);
            const float2 middle = place * view.lamp + float2(element.offset) + step;
            const Flare_shade shade =
                shaded({segment_offset(view.at - middle, -drawn_out, drawn_out), middle, size * element.size, size * element.width, size * element.softness, scale, metal::copysign(1.0F, place)});
            return held + (metal::any(shade.light > 0.0F) ? metal::max(shade.light, 0.0F) * colors(copies.count > 1U ? along : shade.place) : float3(0.0F));
        });
    };
    return metal::any(gain > 0.0F) && grown * element.size > 0.0F ? gain * drawn() : float3(0.0F);
}

template <typename Glass, typename Elements, typename... Includes>
[[gnu::always_inline]] static inline auto flare_elements(const thread Flare_view& view, const uint count, const Glass glass, const Elements elements, const Includes... includes) -> float3 {
    return fold(Steps<uint(imaging_flare_element_limit)>(count), float3(0.0F), [&](const uint index, const float3 held) {
        const imaging_flare_element element = elements[index];
        const Flare_colors<decltype(&elements[index].colors[0])> table{&elements[index].colors[0]};
        const auto color = [&](const float share) { return element.color_count > 0U ? ramp_sample(table, 0U, element.color_count, element.color_offset, share).rgb : float3(1.0F); };
        return held + flare_drawn(view, element, branch(element.seed, index), glass, color, includes...);
    });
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
        return float4(float3(shafts.light) * light.rgb, shafts.shade * (1.0F - metal::saturate(light.a)));
    };
    return metal::isnan(source.z) ? float4(0.0F) : gathered();
}

#endif
