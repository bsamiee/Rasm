#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/fields/strokes.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "view.h"
#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { viewport_most_marks = 64U, viewport_every_surface = 0xFFFFFFFFU };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) viewport_mark_role : uint32_t {
    viewport_mark_role_tone MEANING("Light or measure the ink follows. Left out, every mark is full") = viewport_surface_roles,
    viewport_mark_role_picture
} viewport_mark_role;

typedef enum __attribute__((enum_extensibility(closed))) viewport_paper : uint32_t {
    viewport_paper_model MEANING("The three planes of the frame, each on the surfaces that face it"),
    viewport_paper_plane MEANING("The plane alone, seen straight on through every surface"),
    viewport_paper_ground MEANING("The plane itself, endless and without an outline, behind the surfaces in front of it"),
    viewport_paper_screen MEANING("The picture, whose marks stay in place as the model turns"),
    viewport_paper_cut MEANING("The plane that opened each cut, bound beside the marks. Surfaces of the model take the planes of the frame")
} viewport_paper;

typedef struct viewport_mark {
    hatch_family family MEANING("Lines, dashes, dots or strokes, their lengths in units of the pattern and their pen in points");
    packed_float4 ink;
    uint32_t material MEANING("Material marked, viewport_every_surface for each");
    uint32_t cut MEANING("Cutting plane whose surfaces are marked, counted from 1, 0 for surfaces no plane opened, viewport_every_surface for all");
} viewport_mark;

typedef struct SUBJECT(form) viewport_marks {
    shading_camera_view camera;
    viewport_plane frame MEANING("Plane the marks lie on. A plan works it out from the first sheet");
    viewport_paper paper;
    float pixel PARAMETER(parameter_unit_drawing, 0x1p-10F, 1024.0F, "Points across a pixel of the picture, so a finer picture draws the same marks") USUAL(0.25F, 1.0F);
    float unit PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Length of one unit of the pattern, in points on the screen") USUAL(0.000001F, 1.0F);
    float least PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points below which a unit of the pattern grows by its next step. 0 keeps one size at every distance") USUAL(0.0F, 32.0F);
    float growth PARAMETER(parameter_unit_one, 2.0F, INFINITY, "Whole number a unit grows by at each step, so that lines stay where they are") USUAL(2.0F, 10.0F);
    float steps PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Steps a unit may grow by, infinity for as many as the view asks for");
    float aspect PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Least share of the wider step across a pixel the narrower one counts for, so marks stay apart at a glancing angle") USUAL(0.1F, 0.5F);
    float sharpness PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Power by which one plane of the frame gives way to the next on a turning surface. 0 changes at once") USUAL(0.0F, 16.0F);
    float softness PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Units of the pattern over which an edge of a mark fades") USUAL(0.0F, 0.5F);
    packed_float3 weights MEANING("What the bound tone counts of red, green and blue. Red alone reads a measure");
    packed_float2 tone MEANING("Tone that takes no ink and tone that takes all of it. Without a bound tone every mark is full");
    float gamma PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Power of the eye that spaces the tones between. 1 spaces them as light") USUAL(1.0F, 2.4F);
    packed_float4 ground MEANING("Color under the marks");
    packed_float4 outline MEANING("Color of a line along the edge of the marked surface");
    float outline_width PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points across that line, at least a pixel. 0 for none") USUAL(0.0F, 4.0F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance from the eye at which marks have faded, infinity for never");
    uint32_t count PARAMETER(parameter_unit_one, 0U, viewport_most_marks, "Marks bound, each laid over the ones before it");
    uint32_t seed;
} viewport_marks;

// --- [PRESETS] -------------------------------------------------------------------------

PRESET viewport_marks viewport_marks_drawn = {
    .frame = {.across = {1.0F, 0.0F, 0.0F}, .up = {0.0F, 1.0F, 0.0F}},
    .paper = viewport_paper_model,
    .pixel = 1.0F,
    .unit = 1e-6F,
    .least = 6.0F,
    .growth = 2.0F,
    .steps = INFINITY,
    .aspect = 0.2F,
    .weights = {0.2126F, 0.7152F, 0.0722F},
    .tone = {1.0F, 0.0F},
    .gamma = 1.0F,
    .ground = {0.96F, 0.94F, 0.9F, 1.0F},
    .reach = INFINITY
};

PRESET viewport_marks viewport_marks_hidden = {
    .frame = {.across = {1.0F, 0.0F, 0.0F}, .up = {0.0F, 1.0F, 0.0F}},
    .paper = viewport_paper_model,
    .pixel = 1.0F,
    .unit = 1e-6F,
    .least = 6.0F,
    .growth = 2.0F,
    .steps = INFINITY,
    .aspect = 0.2F,
    .weights = {0.2126F, 0.7152F, 0.0722F},
    .gamma = 1.0F,
    .outline_width = 2.0F,
    .reach = INFINITY
};

PRESET viewport_marks viewport_marks_grid = {
    .frame = {.across = {1.0F, 0.0F, 0.0F}, .up = {0.0F, 1.0F, 0.0F}},
    .paper = viewport_paper_ground,
    .pixel = 1.0F,
    .unit = 1.0F,
    .least = 4.0F,
    .growth = 10.0F,
    .steps = INFINITY,
    .aspect = 0.2F,
    .weights = {0.2126F, 0.7152F, 0.0722F},
    .tone = {1.0F, 0.0F},
    .gamma = 1.0F,
    .reach = 100.0F
};

#ifndef __METAL_VERSION__
typedef struct viewport_sheet {
    double origin MEANING("Place in the world the patterns on it start at, however far that lies from the view")[3];
    double across MEANING("Unit direction to the right on the sheet")[3];
    double up MEANING("Unit direction up the sheet, square to the one across")[3];
} viewport_sheet;

typedef struct SUBJECT(form) viewport_marking {
    viewport_marks marks;
    const viewport_mark* _Nonnull rows;
    const viewport_sheet* _Nullable sheets MEANING("The plane of the marks, then the plane of each cut. None for marks on the picture");
    double scene MEANING("Place in the world that positions and the camera are measured from, which has to lie beside the view")[3];
    double visible PARAMETER(parameter_unit_meter,
        0.0,
        INFINITY,
        "Height of the view at what it looks at, which bounds how far a pattern grows. 0 takes it from the lens, as far from the eye as the scene is measured from");
    uint32_t sheet_count;
    uint32_t reserved;
} viewport_marking;

static_assert(sizeof(viewport_sheet) == 72U && alignof(viewport_sheet) == 8U);
#endif

static_assert(sizeof(viewport_mark) == 140U && alignof(viewport_mark) == 4U);
static_assert(__builtin_offsetof(viewport_mark, ink) == 116U && __builtin_offsetof(viewport_mark, material) == 132U);
static_assert(sizeof(viewport_marks) == 304U && alignof(viewport_marks) == 4U);
static_assert(__builtin_offsetof(viewport_marks, paper) == 196U && __builtin_offsetof(viewport_marks, weights) == 232U && __builtin_offsetof(viewport_marks, ground) == 256U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
namespace viewport {

static inline auto whole_power(const uint base, const uint exponent) -> uint {
    constexpr uint bits = 7U;
    return fold(Steps<bits>(), uint2(1U, base), [&](const uint bit, const uint2 held) { return uint2((exponent >> bit & 1U) != 0U ? held.x * held.y : held.x, held.y * held.y); }).x;
}

template <typename Plate>
[[gnu::always_inline]] static inline auto held_apart(const float2 point, const metal::float2x2 step, const viewport_marks marks, const Plate plate) -> float4 {
    const float2 squares(metal::length_squared(step[0]) + metal::length_squared(step[1]), 2.0F * metal::abs(metal::determinant(step)));
    const float2 sides = metal::sqrt(metal::max(float2(squares.x + squares.y, squares.x - squares.y), 0.0F));
    const float wide = 0.5F * (sides.x + sides.y);
    const float pixel = metal::max(0.5F * (sides.x - sides.y), marks.aspect * wide);
    const float ratio = metal::max(marks.growth, 2.0F);
    const float level = metal::clamp(metal::log2(metal::max(marks.least / marks.pixel * pixel / marks.unit, FLT_MIN)) / metal::log2(ratio), 0.0F, metal::floor(marks.steps));
    const auto drawn = [&](const float held) {
        const float grown = metal::powr(ratio, held);
        const metal::float2x2 across = step * (1.0F / (marks.unit * grown));
        const float reach = metal::length(across[0]) + metal::length(across[1]);
        const float spread = metal::max(safe_div(marks.softness, reach, 1.0F), 1.0F);
        return plate(point / (marks.unit * grown), across * spread, grown, whole_power(uint(ratio), uint(marks.steps - held)));
    };
    const float finer = metal::floor(level);
    const float share = metal::smoothstep(0.0F, 1.0F, level - finer);
    const float4 fine = drawn(finer);
    return share > 0.0F ? metal::mix(fine, drawn(finer + 1.0F), share) : fine;
}

template <typename Mark>
[[gnu::always_inline]] static inline auto facing_planes(const float3 normal, const float sharpness, const Mark mark) -> float4 {
    const float3 facing = metal::abs(normal);
    const float peak = metal::max3(facing.x, facing.y, facing.z);
    const auto blended = [&] {
        const float3 ratio = facing / peak;
        const float3 weight = metal::max(metal::select(float3(0.0F), metal::powr(metal::max(ratio, FLT_MIN), float3(sharpness)), ratio > 0.0F) - FLT_EPSILON, 0.0F);
        const auto at = [&](const uint axis, const float share) { return share > 0.0F ? mark(axis) * share : float4(0.0F); };
        return (at(0U, weight.x) + at(1U, weight.y) + at(2U, weight.z)) / metal::dot(weight, float3(1.0F));
    };
    return sharpness > 0.0F && peak > FLT_MIN ? blended() : mark(facing.x == peak ? 0U : facing.y == peak ? 1U : 2U);
}

template <typename Records>
[[gnu::always_inline]] static inline auto marked(
    const viewport_marks marks, const Records rows, constant viewport_plane* const cuts, constant hatch_start* const starts, const Surface surface, const uint2 pixel, const float darkness) -> float4 {
    const bool cut = marks.paper == viewport_paper_cut && surface.identity.cut > 0U;
    const viewport_plane sheet = cut ? viewport_plane(cuts[surface.identity.cut - 1U]) : marks.frame;
    const metal::float3x3 frame(float3(sheet.across), float3(sheet.up), sheet.normal());
    const auto laid = [&](const uint side, const float2 point, const metal::float2x2 step) {
        return held_apart(point, step, marks, [&](const float2 at, const metal::float2x2 across, const float grown, const uint parts) {
            return fold(Steps<viewport_most_marks>(marks.count), premultiply(float4(marks.ground)), [&](const uint index, const float4 held) {
                const viewport_mark mark = rows[index];
                const bool chosen = (mark.material == viewport_every_surface || mark.material == surface.identity.material) && (mark.cut == viewport_every_surface || mark.cut == surface.identity.cut);
                const auto inked = [&] {
                    return source_over(held,
                        premultiply(float4(mark.ink),
                            hatch_coverage(with<&hatch_family::pen>(mark.family, mark.family.pen / marks.pixel),
                                at,
                                across,
                                darkness,
                                branch(marks.seed, index),
                                hatch_grown(starts[side * marks.count + index], grown, parts))));
                };
                return chosen ? inked() : held;
            });
        });
    };
    const auto placed = [&](const uint axis) {
        const auto project = [&](const float3 way) {
            const float3 held = way * frame;
            return axis == 0U ? held.yz : axis == 1U ? held.xz : held.xy;
        };
        return laid(cut ? 2U + surface.identity.cut : axis, project(surface.position - float3(sheet.origin)), metal::float2x2(project(surface.across), project(surface.down)));
    };
    const auto shown = [&] { return laid(2U, marks.pixel * shading::sample_position(pixel) * float2(1.0F, -1.0F), metal::float2x2(float2(marks.pixel, 0.0F), float2(0.0F, -marks.pixel))); };
    switch (marks.paper) {
    case viewport_paper_screen:
        return shown();
    case viewport_paper_plane:
    case viewport_paper_ground:
        return placed(2U);
    case viewport_paper_model:
    case viewport_paper_cut:
        return cut ? placed(2U) : facing_planes(surface.normal * frame, marks.sharpness, placed);
    }
}

static inline auto faded(const float reach, const float distance) -> float {
    constexpr float start = 0.4F;
    return metal::isfinite(reach) ? 1.0F - metal::smoothstep(start * reach, reach, distance) : 1.0F;
}

}
#endif
