#pragma once

#include "graphics/materials/stage.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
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
    metal::array<float4, Most / lanes> orders;
    metal::array<uint4, Most / lanes> visits = {};

    Ranking() {
        each([&](const uint group) { orders[group] = INFINITY; }, metal::make_integer_sequence<uint, Most / lanes>{});
    }

    auto order(const uint rank) const -> float { return orders[rank / lanes][rank % lanes]; }

    auto visit(const uint rank) const -> uint { return visits[rank / lanes][rank % lanes]; }

    auto met(const float order, const uint visit) const -> Ranking {
        Ranking next;
        each(
            [&](const uint group) {
                const float4 before(group > 0U ? orders[group - 1U].w : -INFINITY, orders[group].xyz);
                const uint4 earlier(group > 0U ? visits[group - 1U].w : 0U, visits[group].xyz);
                const bool4 kept = orders[group] <= order;
                next.orders[group] = metal::select(metal::max(before, order), orders[group], kept);
                next.visits[group] = metal::select(metal::select(uint4(visit), earlier, before > order), visits[group], kept);
            },
            metal::make_integer_sequence<uint, Most / lanes>{});
        return next;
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
    const auto grouped = [&] {
        const Lattice_repeat repeat = Lattice_repeat::fitted(period, float2(reach));
        const Lattice<2> lattice = Lattice<2>::at(center / repeat.pitch, int2(repeat.count));
        const float2 fade(smootherstep(lattice.local.x), smootherstep(lattice.local.y));
        const float2 share = metal::select(fade, float2(0.0F), repeat.count == 1.0F);
        const float4 weights = float4(1.0F - share.y, 1.0F - share.y, share.y, share.y) * float4(1.0F - share.x, share.x, 1.0F - share.x, share.x);
        const float4 samples = lanes_of<4, float>([&](const int bit) { return normal_draws(lattice.neighbor<true>(int2(bit & 1, bit >> 1)), seed).x; });
        const float local = metal::dot(weights, samples) / metal::length(weights);
        const float independent = metal::sqrt(metal::max(1.0F - coherence * coherence, 0.0F)) * normal_quantile(own);
        return normal_survival(-(coherence * local + independent));
    };
    return reach > 0.0F && coherence > 0.0F ? grouped() : own;
}

// --- [FRACTURE_FACES]

template <uint Most = wander_octaves>
static inline auto broken_face(const material_fracture_walls walls, const Surface_location at, const uint seed, const float3 origin = 0.0F) -> Dual<3> {
    return wander<Most>(at.point, walls.reach, walls.hurst, walls.ductility, at.footprint(), seed, origin).relief(0) * walls.amplitude;
}

// --- [PROFILES]

template <typename Section>
static inline auto swept(const Section section, const Dual<2> across) -> Dual<2> {
    const auto width = length(length(gradient(across.without_unresolved_variance())), Dual<2>(metal::sqrt(metal::max(across.slope_variance(), 0.0F))));
    const auto low = section(across - 0.5F * width);
    const auto middle = section(across);
    const auto high = section(across + 0.5F * width);
    const auto mean = (low + 4.0F * middle + high) * (1.0F / 6.0F);
    const float change = safe_div(low.value - 2.0F * middle.value + high.value, width.value);
    return mean + hidden(across, 4.0F / 3.0F * change * change);
}

template <int Axes = 1>
static inline auto mound(const Dual<2> from, const Dual<2> breadth, const Dual<2> pixel) -> Dual<2> {
    constexpr float faded = 64.0F;
    const auto spread = [&] {
        const auto width = length(breadth, pixel);
        const auto ratio = breadth / width;
        const auto kept = powr(ratio, float(Axes));
        const auto level = exp(-min(squared(from / width), faded));
        const float lost = level.value * metal::powr(M_SQRT1_2_F, float(2 - Axes)) * kept.value * (1.0F - kept.value * ratio.value * ratio.value) / (breadth.value * breadth.value);
        return level * kept + hidden(from, lost);
    };
    return breadth.value > 0.0F ? spread() : Dual<2>();
}

static inline auto rounded(const float share, const float fullness) -> float { return 1.0F - metal::powr(metal::max(1.0F - metal::powr(share, fullness), 0.0F), 1.0F / fullness); }

static inline auto rounded(const Dual<2> share, const float fullness) -> Dual<2> { return 1.0F - powr(max(1.0F - powr(share, fullness), 0.0F), 1.0F / fullness); }

#endif
