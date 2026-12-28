#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"
#else
#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { structure_constant_source };

PRESET float imaging_structure_faint = 0.01F;

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Structure_source : uint32_t {
    structure_source_picture MEANING("Directions along which a picture or a normal map changes least"),
    structure_source_positions MEANING("Directions along which a surface bends least, from its positions with coverage in alpha"),
    structure_source_vectors MEANING("Directions of the vectors in red and green, as long as they are strong: drawn strokes, a velocity, a slope")
} Structure_source;

typedef enum __attribute__((enum_extensibility(closed))) imaging_guide : uint32_t {
    imaging_guide_strokes MEANING("Drawn directions in red and green, 0 where nothing is drawn. They lead, the farther the longer the vectors are"),
    imaging_guide_positions MEANING("Positions of a surface with coverage in alpha, whose bending leads where no stroke does"),
    imaging_guide_normals MEANING("Normal map that leads where neither says anything. The picture leads where none of these does"),
    imaging_guide_outlines MEANING("Red on the near side of an outline and green on its far side, as the outlines kernels write them, and both on a drawn line. No direction and no row crosses"),
    imaging_guide_motion MEANING("Motion that carries the rows of the frame before"),
    imaging_guide_form MEANING("Structure tensor of another form, in place of the directions these show")
} imaging_guide;

typedef enum __attribute__((enum_extensibility(closed))) imaging_structure_role : uint32_t {
    imaging_structure_role_strokes MEANING("Drawn directions, positions, normals and outlines, as imaging_guide lists them"),
    imaging_structure_role_positions,
    imaging_structure_role_normals,
    imaging_structure_role_outlines,
    imaging_structure_role_picture MEANING("Picture that leads where none of these does"),
    imaging_structure_role_form
    MEANING("Structure tensor of a trace of 1 in red, green and blue, as sharp as its direction is sure. Alpha is the share a place shows by itself, the rest came from around it")
} imaging_structure_role;

typedef struct SUBJECT(pattern) imaging_structure {
    float deviation PARAMETER(parameter_unit_pixel, 0.0F, __FLT_MAX__, "Pixels over which directions are averaged") USUAL(1.0F, 8.0F);
    float faint PARAMETER(parameter_unit_one,
        0.0F,
        __FLT_MAX__,
        "Change for each pixel below which a place shows no direction of its own and takes the one around it. A drawn stroke this many times stronger reaches as many times farther")
        USUAL(0.003F, 0.03F);
} imaging_structure;

typedef struct imaging_structure_level {
    imaging_structure structure;
    uint32_t level MEANING("Halvings of the picture the written level has");
    uint32_t width MEANING("Pixels of the picture itself");
    uint32_t height;
} imaging_structure_level;

static_assert(sizeof(imaging_structure) == 8U && alignof(imaging_structure) == 4U);
static_assert(sizeof(imaging_structure_level) == 20U && alignof(imaging_structure_level) == 4U);

#ifndef __METAL_VERSION__
// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] size_t imaging_structure_plan(
    const imaging_structure* _Nonnull structure, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#else

// --- [TYPES] ---------------------------------------------------------------------------

struct Outline_marks {
    metal::texture2d<float, metal::access::read> sides = metal::texture2d<float, metal::access::read>{};

    auto between(const float2 from, const float2 to) const -> bool {
        constexpr uint most = 1024U;
        const auto crossed = [&] {
            const float2 extent = float2(texture_extent(sides));
            const float2 start = from * extent;
            const float2 way = to * extent - start;
            const Steps<most> steps(metal::ceil(metal::max(metal::abs(way.x), metal::abs(way.y))) + 1.0F);
            const float2 stride = way / float(metal::max(steps.count - 1U, 1U));
            const auto met = [&](const uint index, const bool2 held) { return held || clamped(sides, int2(metal::floor(start + float(index) * stride))).xy > 0.5F; };
            return metal::all(fold(steps, bool2(false), met, [](const bool2 held) { return !metal::all(held); }));
        };
        return !metal::is_null_texture(sides) && crossed();
    }
};

struct Halved_grid {
    uint2 base;
    uint level;

    auto extent() const -> uint2 { return (base + (1U << level) - 1U) >> level; }

    auto center(const int2 cell) const -> float2 { return (float2(cell) + 0.5F) * float(1U << level); }

    auto holds(const int2 cell) const -> bool { return metal::all(cell >= 0 && cell < int2(extent())); }

    auto above() const -> Halved_grid { return {base, level + 1U}; }

    auto below() const -> Halved_grid { return {base, level - 1U}; }
};

struct Orientation {
    float2 along;
    float coherence;

    static auto doubled(const float3 tensor) -> float2 { return safe_div(float2(tensor.z - tensor.x, -2.0F * tensor.y), float2(tensor.x + tensor.z)); }

    static auto of(const float2 turn) -> Orientation {
        const float coherence = metal::fast::length(turn);
        const float major = coherence + metal::abs(turn.x);
        const float2 halved = turn.x < 0.0F ? float2(metal::abs(turn.y), metal::copysign(major, turn.y)) : float2(major, turn.y);
        return {coherence > 0.0F ? metal::fast::normalize(halved) : float2(1.0F, 0.0F), metal::min(coherence, 1.0F)};
    }

    static auto of(const float3 tensor) -> Orientation { return of(doubled(tensor)); }

    static auto trust(const float coherence) -> float { return metal::smoothstep(0.05F, 0.4F, coherence); }

    MEANING("Direction a tensor shows, taken in a share, and that of the hand where it shows none") static auto led(const float3 tensor, const float hand, const float following) -> Orientation {
        const float2 turn = doubled(tensor);
        const float shown = metal::length(turn);
        return of(metal::mix(bearing(2.0F * hand), safe_div(turn, float2(shown)), following * trust(shown)));
    }

    static auto tensor(const float2 turn) -> float3 { return 0.5F * float3(1.0F - turn.x, -turn.y, 1.0F + turn.x); }
};

struct Streamline {
    float2 at;
    float2 heading;

    auto ahead(const float reach) const -> float2 { return at + reach * heading; }

    auto turned(const float reach, const Orientation form) const -> Streamline {
        const float2 next = form.coherence > 0.0F ? metal::copysign(1.0F, metal::dot(form.along, heading)) * form.along : heading;
        return {ahead(reach) + 0.5F * reach * (next - heading), next};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto structure_along(const float2 direction) -> float3 { return float3(direction.y * direction.y, -direction.x * direction.y, direction.x * direction.x); }

static inline auto structure_tensor(const float3 across, const float3 down) -> float3 { return float3(metal::length_squared(across), metal::dot(across, down), metal::length_squared(down)); }

template <typename State, typename Step>
[[gnu::always_inline]] static inline auto fold_above(const int2 cell, const State start, const Step step) -> State {
    const int2 side = 2 * (cell & 1) - 1;
    return fold(Steps<4U>(), start, [&](const uint index, const State held) {
        const int2 far = int2(uint2(index, index >> 1U) & 1U);
        const float2 shares = metal::select(float2(0.75F), float2(0.25F), far == 1);
        return step(cell / 2 + far * side, shares.x * shares.y, held);
    });
}
#endif
