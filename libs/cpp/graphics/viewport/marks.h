#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/fields/hatch.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "view.h"
#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/random/hash.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"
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
    viewport_paper_screen MEANING("The picture, whose marks stay in place as the model turns"),
    viewport_paper_cut MEANING("The plane that opened each cut, bound beside the marks. Surfaces of the model take the planes of the frame")
} viewport_paper;

typedef struct viewport_mark {
    hatch_family family MEANING("Lines, dashes, dots or strokes, their lengths in units of the pattern. Its line and repeat are those at the origin of the plane the marks lie on");
    packed_float4 ink;
    uint32_t material MEANING("Material marked, viewport_every_surface for each");
    uint32_t cut MEANING("Cutting plane whose surfaces are marked, counted from 1, 0 for surfaces no plane opened, viewport_every_surface for all");
    int32_t lines[2] MEANING("Numbers of the lines through the origin on the planes that face across and up of the frame, as the family holds that of the frame");
    int32_t repeats[2] MEANING("Numbers of the repeats that begin there. A new start of a pattern that grows moves by lines and repeats its largest step divides");
} viewport_mark;

typedef struct viewport_marks {
    shading_camera_view camera;
    viewport_plane frame MEANING("Plane the marks lie on. Their pattern starts at its origin");
    viewport_paper paper;
    float unit PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Length of one unit of the pattern, in pixels on the screen") USUAL(0.000001F, 1.0F);
    float least PARAMETER(parameter_unit_pixel, 0.0F, INFINITY, "Size below which a unit of the pattern grows by its next step. 0 keeps one size at every distance") USUAL(0.0F, 32.0F);
    float growth PARAMETER(parameter_unit_one, 2.0F, INFINITY, "Whole number a unit grows by at each step, so that lines stay where they are") USUAL(2.0F, 10.0F);
    float steps PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Steps a unit may grow by, infinity for any number. A pattern moved by a repeat of its last step looks the same at every one");
    float aspect PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Least share of the wider step across a pixel the narrower one counts for, so marks stay apart at a glancing angle") USUAL(0.1F, 0.5F);
    float sharpness PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Power by which one plane of the frame gives way to the next on a turning surface. 0 changes at once") USUAL(0.0F, 16.0F);
    float softness PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Units of the pattern over which an edge of a mark fades") USUAL(0.0F, 0.5F);
    packed_float3 weights MEANING("What the bound tone counts of red, green and blue. Red alone reads a measure");
    packed_float2 tone MEANING("Tone that takes no ink and tone that takes all of it. Without a bound tone every mark is full");
    float gamma PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Power of the eye that spaces the tones between. 1 spaces them as light") USUAL(1.0F, 2.4F);
    packed_float4 ground MEANING("Color under the marks");
    packed_float4 outline MEANING("Color of a line along the edge of the marked surface");
    uint32_t outline_width PARAMETER(parameter_unit_pixel, 0U, 64U, "Width of that line");
    float reach PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance from the eye at which marks have faded, infinity for never");
    uint32_t count PARAMETER(parameter_unit_one, 0U, viewport_most_marks, "Marks bound, each laid over the ones before it");
    uint32_t seed;
} viewport_marks;

#ifndef __METAL_VERSION__
typedef struct viewport_marking {
    viewport_marks marks;
    const viewport_mark* _Nonnull rows;
    const viewport_plane* _Nullable cuts MEANING("Planes of the section, for marks that lie in each cut");
    uint32_t cut_count;
    uint32_t reserved;
} viewport_marking;
#endif

static_assert(sizeof(viewport_mark) == 164U && alignof(viewport_mark) == 4U);
static_assert(__builtin_offsetof(viewport_mark, ink) == 124U && __builtin_offsetof(viewport_mark, material) == 140U);
static_assert(sizeof(viewport_marks) == 300U && alignof(viewport_marks) == 4U);
static_assert(__builtin_offsetof(viewport_marks, paper) == 196U && __builtin_offsetof(viewport_marks, weights) == 228U && __builtin_offsetof(viewport_marks, ground) == 252U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]] MEANING("Passes that lay hatches, dots and strokes on a surface") size_t
    viewport_mark_plan(const viewport_marking* _Nonnull marking, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that lay the same marks on the plane of their frame, behind the surfaces in front of it") size_t
    viewport_grid_plan(const viewport_marking* _Nonnull marking, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#else
namespace viewport {

template <typename Plate>
[[gnu::always_inline]] static inline auto held_apart(const float2 point, const metal::float2x2 step, const viewport_marks marks, const Plate plate) -> float4 {
    const float2 squares(metal::length_squared(step[0]) + metal::length_squared(step[1]), 2.0F * metal::abs(metal::determinant(step)));
    const float2 sides = metal::sqrt(metal::max(float2(squares.x + squares.y, squares.x - squares.y), 0.0F));
    const float wide = 0.5F * (sides.x + sides.y);
    const float pixel = metal::max(0.5F * (sides.x - sides.y), marks.aspect * wide);
    const float ratio = metal::max(marks.growth, 2.0F);
    const float level = metal::clamp(metal::log2(metal::max(marks.least * pixel / marks.unit, FLT_MIN)) / metal::log2(ratio), 0.0F, metal::floor(marks.steps));
    const auto drawn = [&](const float size) {
        const metal::float2x2 across = step * (1.0F / size);
        const float reach = metal::length(across[0]) + metal::length(across[1]);
        const float spread = metal::max(safe_div(marks.softness, reach, 1.0F), 1.0F);
        return plate(point / size, across * spread, int(metal::round(metal::min(size / marks.unit, 0x1p30F))));
    };
    const float size = marks.unit * metal::powr(ratio, metal::floor(level));
    const float share = metal::smoothstep(0.0F, 1.0F, metal::fract(level));
    const float4 fine = drawn(size);
    return share > 0.0F ? metal::mix(fine, drawn(size * ratio), share) : fine;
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

static inline auto started(const viewport_mark mark, const uint axis, const int grown) -> hatch_family {
    const int2 first = axis < 2U ? int2(mark.lines[axis], mark.repeats[axis]) : int2(mark.family.line, mark.family.repeat);
    return with<&hatch_family::line, &hatch_family::repeat>(mark.family, first.x / grown, first.y / grown);
}

template <typename Records>
[[gnu::always_inline]] static inline auto marked(const viewport_marks marks, const Records rows, constant viewport_plane* const cuts, const Surface surface, const uint2 pixel, const float darkness)
    -> float4 {
    const bool cut = marks.paper == viewport_paper_cut && surface.identity.cut > 0U;
    const viewport_plane sheet = cut ? viewport_plane(cuts[surface.identity.cut - 1U]) : marks.frame;
    const metal::float3x3 frame(float3(sheet.across), float3(sheet.up), sheet.normal());
    const auto laid = [&](const uint axis, const float2 point, const metal::float2x2 step) {
        return held_apart(point, step, marks, [&](const float2 at, const metal::float2x2 across, const int grown) {
            return fold(Steps<viewport_most_marks>(marks.count), premultiply(float4(marks.ground)), [&](const uint index, const float4 held) {
                const viewport_mark mark = rows[index];
                const bool chosen = (mark.material == viewport_every_surface || mark.material == surface.identity.material) && (mark.cut == viewport_every_surface || mark.cut == surface.identity.cut);
                const auto inked = [&] { return source_over(held, premultiply(float4(mark.ink), shading::hatch_coverage(started(mark, axis, grown), at, across, darkness, branch(marks.seed, index)))); };
                return chosen ? inked() : held;
            });
        });
    };
    const auto placed = [&](const uint axis) {
        const auto project = [&](const float3 way) {
            const float3 held = way * frame;
            return axis == 0U ? held.yz : axis == 1U ? held.xz : held.xy;
        };
        return laid(axis, project(surface.position - float3(sheet.origin)), metal::float2x2(project(surface.across), project(surface.down)));
    };
    const auto shown = [&] { return laid(2U, shading::sample_position(pixel) * float2(1.0F, -1.0F), metal::float2x2(float2(1.0F, 0.0F), float2(0.0F, -1.0F))); };
    return marks.paper == viewport_paper_screen ? shown() : cut || marks.paper == viewport_paper_plane ? placed(2U) : facing_planes(surface.normal * frame, marks.sharpness, placed);
}

static inline auto faded(const float reach, const float distance) -> float {
    constexpr float start = 0.4F;
    return metal::isfinite(reach) ? 1.0F - metal::smoothstep(start * reach, reach, distance) : 1.0F;
}

}
#endif
