#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/textures.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#else
#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { imaging_distance_constant_antialiased MEANING("Places the edge within a texel, by the share of it that a shape covers"), imaging_distance_constant_covered };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct imaging_distance_transform {
    float threshold MEANING("Value at the edge. A texel is a site where a chosen channel lies above it, or reaches it where the channels hold shares of a texel");
    uint32_t first PARAMETER(parameter_unit_one, 1, 15, "Channels that make the first set of sites, bit 0 for red");
    uint32_t second PARAMETER(parameter_unit_one, 0, 15, "Channels that make the second set of sites, 0 for none");
    uint32_t complement MEANING("1 to make the second set of the texels that fail its test, so that the distance is that to the outline of a shape");
    shading_texture_wrap across MEANING("Periodic where the right edge continues at the left one. Every other mode ends at the edge");
    shading_texture_wrap down;
    packed_float2 texel_size PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Size of a texel in the unit of the distance") LANES("width", "height");
    uint32_t antialiased
        MEANING("1 where the channels hold the share of a texel that a shape covers, from 0 to 1, so that its edge runs through the texel. 0 where they hold any other number, and the "
                "edge lies halfway between a site and the texel beside it");
    uint32_t continuations MEANING("Rows of continuations, 0 for none");
} imaging_distance_transform;

typedef enum __attribute__((enum_extensibility(closed))) imaging_distance_role : uint32_t {
    imaging_distance_role_mask MEANING("Picture whose channels mark the sites"),
    imaging_distance_role_sites MEANING("Nearest site of the first set in red and green and of the second in blue and alpha, as (column + 1, row + 1) / 65,535, 0 for none"),
    imaging_distance_role_field
    MEANING("Distance to the edge between the sets in red, below 0 on the first, and the direction away from that edge in green and blue. 65,504 either way where a set is empty"),
    imaging_distance_role_coverage MEANING("Picture above 0 in alpha where a chart lies, the positions where absent. Past it the mask goes on by the closest texel, as a border is no edge"),
    imaging_distance_role_charts MEANING("Number of the chart each texel lies in or past. What another chart holds is no site of this one, and a chart ends at the edges of the tile"),
    imaging_distance_role_continuations MEANING("Rows of imaging_continuation, one for each texel past a chart. Sites across a seam count as far as the rows reach"),
    imaging_distance_role_positions MEANING("Point of a mesh in meters under each texel, above 0 in alpha where a chart lies. The distance is then in meters of the mesh, however wide a texel is")
} imaging_distance_role;

static_assert(sizeof(imaging_distance_transform) == 40U && alignof(imaging_distance_transform) == 4U);
static_assert(__builtin_offsetof(imaging_distance_transform, across) == 16U && __builtin_offsetof(imaging_distance_transform, texel_size) == 24U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline uint32_t imaging_distance_sets(const imaging_distance_transform transform) { return transform.second != 0U ? 2U : 1U; }

static inline uint32_t imaging_distance_laps(const shading_texture_wrap wrap) { return wrap == shading_texture_wrap_periodic ? 2U : 1U; }

#ifndef __METAL_VERSION__

[[gnu::nothrow]] MEANING("Passes that find the nearest site of each set, or how far each texel is from the edge between two, over a picture or the charts of a mesh") size_t imaging_distance_plan(
    const imaging_distance_transform* _Nonnull transform, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#else

// --- [TYPES] ---------------------------------------------------------------------------

struct Nearest_sites {
    const device packed_ushort2* sites;
    uint2 extent;
    uint sets;
    uint laps;

    Nearest_sites(const device packed_ushort2* const stored, const uint2 size, const imaging_distance_transform transform)
        : sites(stored), extent(size), sets(imaging_distance_sets(transform)), laps(imaging_distance_laps(transform.down)) {}

    auto place(const uint2 position, const uint set) const -> uint {
        const uint row = position.y + (position.y < (laps - 1U) * extent.y / 2U ? extent.y : 0U);
        return sets * (row * extent.x + position.x) + set;
    }

    auto operator()(const uint2 position, const uint set) const -> int2 {
        const auto stored = [&] { return ushort2(sites[place(position, set)]); };
        const ushort2 site = set < sets ? stored() : ushort2(USHRT_MAX);
        return site.x == USHRT_MAX ? int2(-1) : int2(site);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto labeled_sites(const float4 label) -> int4 { return int4(metal::rint(label * float(USHRT_MAX))) - 1; }

MEANING("Visits each run of texels under one name, with the name, the first texel and the length. A texel is named by its place and the name before it") template <typename Name, typename Visit>
static inline auto each_run(const uint length, const Name name, const Visit visit) -> void {
    constexpr uint longest = 1U << 15U;
    fold(Steps<longest>(length), uint2(0U, name(0U, 0U)), [&](const uint place, const uint2 run) {
        const uint end = place + 1U;
        const uint next = end < length ? name(end, run.y) : run.y;
        const bool ends = end == length || next != run.y;
        ends ? visit(run.y, run.x, end - run.x) : void();
        return ends ? uint2(end, next) : run;
    });
}

#endif
