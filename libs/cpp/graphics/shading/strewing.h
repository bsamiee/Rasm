#pragma once

#ifdef __METAL_VERSION__
#include "gradient_noise.h"
#include "procedural.h"
#include "surface_location.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Strewing {
    float share;
    float size;
    float least = 1.0F;
    float ratio = 0.5F;
    float falloff = 1.0F;
    uint levels = 1U;
};

struct Strewn_level {
    float share;
    float size;
    float seen;
};

template <int L>
struct Strewn {
    Dual_vector<L, 2> local;
    float radius;
    float4 draw;
    uint4 words;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <int L, typename State, typename Paint, typename Merge>
static inline auto strewn(const Strewing law, const Surface_location at, const uint field, const State empty, const Paint paint, const Merge merged) -> State {
    constexpr uint most_levels = 16U;
    constexpr uint most_members = 16U;
    constexpr float cell_width = 1.25F;
    constexpr float ball = L > 2 ? M_PI_F / 6.0F : M_PI_F / 4.0F;
    const Steps<most_levels> levels(law.levels);
    const float order = float(L + 1);
    const float mean = law.least < 1.0F ? (1.0F - metal::powr(law.least, order)) / (order * (1.0F - law.least)) : 1.0F;
    const float filled = ball * mean / metal::powr(cell_width, float(L));
    const float whole = law.falloff == 1.0F ? float(levels.count) : (1.0F - metal::powr(law.falloff, float(levels.count))) / (1.0F - law.falloff);
    const float pixel = at.footprint();
    return fold(Steps<most_levels>(law.share > 0.0F ? levels.count : 0U), empty, [&](const uint level, const State held) {
        const float size = law.size * metal::powr(law.ratio, float(level));
        const Strewn_level sieve{law.share / whole * metal::powr(law.falloff, float(level)), size, noise_visibility(pixel / size)};
        const float side = cell_width * size;
        const uint stream = branch(field, level);
        const float count = sieve.share / filled;
        const Steps<most_members> members(metal::ceil(count));
        const float chance = metal::min(count / float(members.count), 1.0F);
        const auto lattice = lattice_at(lanes_of<L, float>([&](const int axis) { return at.point[axis] / side - 0.5F; }));
        const auto placed = [&](const uint index, const State state) {
            const auto corner = lanes_of<L, int>([&](const int axis) { return int(index >> uint(axis)) & 1; });
            const auto cell = lattice.neighbor(corner);
            const uint4 words = hashed(int4(cell[0], cell[1], L > 2 ? cell[L - 1] : 0, int(index >> uint(L))), stream);
            const float4 draw = unit_draws(words);
            const float4 own = unit_draws(pcg(words));
            const auto offset = (lattice.local + 0.5F - metal::vec<float, L>(corner) - lanes_of<L, float>([&](const int axis) { return draw[axis]; })) * side;
            const float radius = 0.5F * size * metal::mix(law.least, 1.0F, draw.w);
            const auto painted = [&] {
                const auto axes = Dual_vector<L, 2>::made([&](const int axis) { return Dual<2>(offset[axis], float2(at.dx[axis], at.dy[axis])) * (1.0F / radius); });
                return paint(state, Strewn<L>{axes, radius, float4(own.x / chance, own.yzw), words});
            };
            return own.x < chance && metal::length(offset) < radius + pixel ? painted() : state;
        };
        const State drawn = fold(Steps<(1U << uint(L)) * most_members>(sieve.seen > 0.0F ? members.count << uint(L) : 0U), empty, placed);
        return merged(held, drawn, sieve);
    });
}

#endif
