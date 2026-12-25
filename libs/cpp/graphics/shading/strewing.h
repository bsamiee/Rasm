#pragma once

#ifdef __METAL_VERSION__
#include "discs.h"
#include "gradient_noise.h"
#include "numerics/iteration.h"
#include "procedural.h"
#include "random/draws.h"
#include "surface_location.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Strewing {
    float share;
    float size;
    float least = 1.0F;
    float ratio = 0.5F;
    float falloff = 1.0F;
    uint levels = 1U;
    float spacing = 0.0F;
    metal_distribution_code law = metal_distribution_code_uniform;
    float location = 0.0F;
    float deviation = 0.0F;
    float stray = 0.0F;

    auto sizes() const -> Distribution { return Distribution({{}, law, location, deviation, least, 1.0F, 0U}); }
};

struct Strewn_level {
    float share;
    float size;
    float seen;
    float radius;
    float spread;

    auto hidden() const -> float { return 1.0F - seen * seen; }

    auto covered() const -> Dual<2> {
        const float area = 1.0F - metal::exp(-share);
        return {area * (1.0F - seen), float2(0.0F), metal::float2x2(0.0F), area * (1.0F - area) * hidden()};
    }

    auto bowls(const float rise) const -> Dual<2> {
        return {0.5F * share * (1.0F - seen) * rise * radius, float2(0.0F), metal::float2x2(0.0F), 0.0F, 2.0F * share * hidden() * rise * rise * spread};
    }
};

template <int L>
struct Strewn {
    Dual_vector<L, 2> local;
    float radius;
    float4 draw;
    uint4 words;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <int L>
static inline auto disc_moments(const Strewn<L> element) -> Disc_moments {
    return disc_moments(float2(element.local[0].value, element.local[1].value), float2(element.local[0].slope.x, element.local[1].slope.x), float2(element.local[0].slope.y, element.local[1].slope.y));
}

template <int L, typename State, typename Paint, typename Merge>
static inline auto strewn(const Strewing law, const Surface_location at, const uint field, const State empty, const Paint paint, const Merge merged) -> State {
    constexpr uint most_levels = 16U;
    constexpr uint most_members = 16U;
    constexpr uint most_cells = 4U;
    constexpr float cell_width = 1.25F;
    constexpr float ball = L > 2 ? M_PI_F / 6.0F : M_PI_F / 4.0F;
    const Steps<most_levels> levels(law.levels);
    const bool spaced = law.spacing > 0.0F;
    const Distribution sizes = law.sizes();
    const float filled = ball * sizes.moment(L) / metal::powr(cell_width, float(L));
    const float widest = 0.5F * sizes.moment(3) / sizes.moment(2);
    const float whole = law.falloff == 1.0F ? float(levels.count) : (1.0F - metal::powr(law.falloff, float(levels.count))) / (1.0F - law.falloff);
    const float pixel = at.footprint();
    const float widened = 1.0F + metal::saturate(law.stray);
    const float spread = 0.5F * (metal::length_squared(at.dx) + metal::length_squared(at.dy));
    return fold(Steps<most_levels>(spaced || law.share > 0.0F ? levels.count : 0U), empty, [&](const uint level, const State held) {
        const float size = law.size * metal::powr(law.ratio, float(level));
        const float side = cell_width * size;
        const float share = (spaced ? filled * metal::powr(side / law.spacing, float(L)) : law.share / whole) * metal::powr(law.falloff, float(level));
        const Strewn_level sieve{share, size, noise_visibility(pixel / size), widest * size, spread};
        const float margin = M_SQRT1_2_F * pixel;
        const uint stream = branch(field, level);
        const float count = sieve.share / filled;
        const Steps<most_members> members(metal::ceil(count));
        const float chance = metal::min(count / float(members.count), 1.0F);
        const float reach = metal::min((0.5F * size * widened + margin) / side, 0.5F * float(most_cells - 1U));
        const auto point = lanes_of<L, float>([&](const int axis) { return at.point[axis] / side; });
        const auto lattice = lattice_at(point - reach);
        const auto last = metal::vec<int, L>(lattice.local + 2.0F * reach);
        const auto visited = [&](const State before, const metal::vec<int, L> corner) {
            const auto cell = lattice.neighbor(corner);
            return fold(members, before, [&](const uint member, const State state) {
                const uint4 words = hashed(int4(cell[0], cell[1], L > 2 ? cell[L - 1] : 0, int(member)), stream);
                const float4 draw = unit_draws(words);
                const float4 own = unit_draws(pcg(words));
                const auto offset = (lattice.local + reach - metal::vec<float, L>(corner) - lanes_of<L, float>([&](const int axis) { return draw[axis]; })) * side;
                const float radius = 0.5F * size * sizes(draw.w);
                const auto painted = [&] {
                    const auto axes = Dual_vector<L, 2>::made([&](const int axis) { return Dual<2>(offset[axis], float2(at.dx[axis], at.dy[axis])) * (1.0F / radius); });
                    return paint(state, Strewn<L>{axes, radius, float4(own.x / chance, own.yzw), words});
                };
                return own.x < chance && metal::length(offset) < radius * widened + margin ? painted() : state;
            });
        };
        const State drawn = walked_cells<most_cells>(metal::vec<int, L>(0), sieve.seen > 0.0F ? last : metal::vec<int, L>(-1), empty, [](const metal::vec<int, L>, const int2 span) { return span; }, visited);
        return merged(held, drawn, sieve);
    });
}

#endif
