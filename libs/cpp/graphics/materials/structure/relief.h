#pragma once

#include "graphics/materials/stage.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/gathering.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "sections.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
constexpr constant float farthest_deviation = 3.0F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_fracture_walls {
    float amplitude PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance a wall strays from its plane over the reach");
    float reach PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Longest wavelength of the wall");
    float hurst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Self-affine exponent, 0.8 for broken stone and 0.45 for sandstone");
    float ductility PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Facets with sharp kinks at 0 and flowing bends at 1");
} material_fracture_walls;

typedef struct material_population {
    float reach PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between changes in the local population, 0 for independent pieces");
    float coherence PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Correlation of a piece's draw with the population at its position");
#ifdef __METAL_VERSION__
    auto rank(const float own, const float2 center, const float2 period, const uint seed) const -> float;
#endif
} material_population;

#ifdef __METAL_VERSION__

template <uint Most>
struct Ranking {
    static constexpr constant uint lanes = 4U;
    static constexpr constant uint groups = Most / lanes;
    metal::array<float4, groups> orders = collected<groups>([](const uint) { return float4(INFINITY); });
    metal::array<uint4, groups> visits = {};

    auto order(const uint rank) const -> float { return orders[rank / lanes][rank % lanes]; }

    auto visit(const uint rank) const -> uint { return visits[rank / lanes][rank % lanes]; }

    auto met(const float order, const uint visit) const -> Ranking {
        const auto before = [&](const uint group) { return float4(group > 0U ? orders[group - 1U].w : -INFINITY, orders[group].xyz); };
        const auto earlier = [&](const uint group) { return uint4(group > 0U ? visits[group - 1U].w : 0U, visits[group].xyz); };
        const auto ordered = collected<groups>([&](const uint group) { return metal::select(metal::max(before(group), order), orders[group], orders[group] <= order); });
        const auto visited = collected<groups>([&](const uint group) {
            const uint4 moved = metal::select(uint4(visit), earlier(group), before(group) > order);
            return metal::select(moved, visits[group], orders[group] <= order);
        });
        return {ordered, visited};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SAMPLING]

static inline auto keyed(const int4 key, const uint field) -> uint4 { return pcg(as_type<uint4>(key) + uint4(0U, 0U, 0U, field)); }

static inline auto drawn(const int4 key, const uint field) -> float4 { return unit_draws(keyed(key, field)); }

static inline auto planar_normal(const Surface_location at, const Dual<2> edge) -> float2 {
    const float2 across(edge.slope.x * at.dy.y - edge.slope.y * at.dx.y, edge.slope.y * at.dx.x - edge.slope.x * at.dy.x);
    const float determinant = at.dx.x * at.dy.y - at.dx.y * at.dy.x;
    return safe_normalize(across * metal::sign(determinant));
}

inline auto material_population::rank(const float own, const float2 center, const float2 period, const uint seed) const -> float {
    return gathered_draw(own, center, float2(reach), coherence, period, seed);
}

// --- [FRACTURE_FACES]

template <uint Most = wander_octaves>
static inline auto broken_face(const material_fracture_walls walls, const Surface_location at, const uint seed, const float3 origin = 0.0F) -> Dual<3> {
    return wander<Most>(at.point, walls.reach, walls.hurst, walls.ductility, at.footprint(), seed, origin).relief(0) * walls.amplitude;
}

#endif
