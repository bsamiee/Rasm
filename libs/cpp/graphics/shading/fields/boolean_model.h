#pragma once

#ifdef __METAL_VERSION__
#include "coverage.h"
#include "gathering.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/surfaces/location.h"
#include "noise.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint boolean_visits = 512U;
constexpr constant uint boolean_members = 16U;
constexpr constant uint boolean_layer_visits = 3U * 3U * boolean_members + 2U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Boolean_model {
    static constexpr constant float cell_width = 1.25F;
    static constexpr constant uint most_levels = 16U;
    static constexpr constant float disc = M_PI_4_F / (cell_width * cell_width);
    static constexpr constant float sphere = M_PI_F / (6.0F * cell_width * cell_width * cell_width);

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
    float reach = 0.0F;
    float coherence = 0.0F;

    auto sizes() const -> Distribution { return Distribution({{}, law, location, deviation, least, 1.0F, 0U}); }

    auto moments() const -> float2 {
        const auto uniform = [&] { return (1.0F + least) * float2(1.0F, 1.0F + least * least) * float2(1.0F / 3.0F, 0.25F) + float2(least * least / 3.0F, 0.0F); };
        return law == metal_distribution_code_uniform ? uniform() : sizes().mean([](const float size) { return size * size * float2(1.0F, size); });
    }

    auto room() const -> float { return reach * coherence > 0.0F ? 2.0F : 1.0F; }

    auto within(const uint visits, const Surface_location at) const -> Boolean_model {
        const float area = moments().x;
        const float3 margin = at.span();
        const uint side = 1U + Steps<boolean_visits>(metal::ceil((1.0F + stray + metal::max(margin.x, margin.y) / size) / cell_width)).count;
        const uint cells = side * side;
        const uint layers = metal::clamp(Steps<most_levels>(metal::ceil(room() * share / area)).count, 1U, metal::max(visits / (2U * cells + 2U), 1U));
        const uint members = metal::min(boolean_members, (visits / layers - 2U) / cells);
        return with<&Boolean_model::share, &Boolean_model::ratio, &Boolean_model::levels>(*this, metal::min(share, float(members * layers) * disc * area / room()), 1.0F, layers);
    }
};

struct Boolean_level {
    float share;
    float size;
    float seen;
    float radius;
    float spread;

    auto hidden() const -> float { return 1.0F - seen * seen; }

    auto covered() const -> Dual<2> {
        const float area = -expm1(-share);
        return {area * (1.0F - seen), float2(0.0F), metal::float2x2(0.0F), area * (1.0F - area) * hidden()};
    }

    auto bowls(const float rise) const -> Dual<2> { return {0.5F * share * (1.0F - seen) * rise * radius, float2(0.0F), metal::float2x2(0.0F), 0.0F, 2.0F * share * hidden() * rise * rise * spread}; }
};

template <int L>
struct Boolean_element {
    Dual_vector<L, 2> local;
    float radius;
    float4 draw;
    uint4 words;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <int L>
static inline auto disc_moments(const Boolean_element<L> element) -> Disc_moments {
    return disc_moments(float2(element.local[0].value, element.local[1].value), float2(element.local[0].slope.x, element.local[1].slope.x), float2(element.local[0].slope.y, element.local[1].slope.y));
}

template <int L, uint Visits = boolean_visits, typename State, typename Paint, typename Merge>
static inline auto boolean_fold(const Boolean_model law, const Surface_location at, const uint field, const State empty, const Paint paint, const Merge merged) -> State {
    const Steps<Boolean_model::most_levels> levels(law.levels);
    const bool spaced = law.spacing > 0.0F;
    const Distribution sizes = law.sizes();
    const auto [area, volume] = law.moments();
    const float filled = L > 2 ? Boolean_model::sphere * volume : Boolean_model::disc * area;
    const float2 steps = metal::log2(float2(law.ratio, law.falloff));
    const float widest = 0.5F * volume / area;
    const float whole = law.falloff == 1.0F ? float(levels.count) : (1.0F - metal::powr(law.falloff, float(levels.count))) / (1.0F - law.falloff);
    const float pixel = at.footprint();
    const float widened = 1.0F + law.stray;
    const float spread = 0.5F * (metal::length_squared(at.dx) + metal::length_squared(at.dy));

    struct Opened {
        Boolean_level sieve;
        Lattice<L> lattice;
        Cell_window<L> window;
        float side;
        metal::vec<float, L> reach;
        float chance;
        uint stream;
        uint members;
        uint count;
    };

    struct Laid {
        State held;
        State drawn;
    };

    const auto margin = 0.5F * lanes_of<L, float>([&](const int axis) { return at.span()[axis]; });
    const auto opened = [&](const uint level) {
        const float2 shrunk = level > 0U ? metal::exp2(float(level) * steps) : float2(1.0F);
        const float size = law.size * shrunk.x;
        const float side = Boolean_model::cell_width * size;
        const float share = (spaced ? filled * unrolled<0, L>(1.0F, [&](const int, const float held) { return held * side / law.spacing; }) : law.share / whole) * shrunk.y;
        const Boolean_level sieve{share, size, noise_visibility(pixel / size), widest * size, spread};
        const float count = share / filled;
        const uint members = Steps<boolean_members>(metal::ceil(law.room() * count)).count;
        const auto reach = sieve.seen > 0.0F ? (0.5F * size * widened + margin) / side : metal::vec<float, L>(0.0F);
        const auto lattice = lattice_at(lanes_of<L, float>([&](const int axis) { return at.point[axis] / side; }) - reach);
        const Cell_window<L> window{metal::vec<int, L>(0), metal::vec<uint, L>(lattice.local + 2.0F * reach) + 1U};
        return Opened{sieve, lattice, window, side, reach, metal::saturate(safe_div(count, float(members))), branch(field, level), members, sieve.seen > 0.0F ? window.count() * members + 1U : 1U};
    };
    const auto visited = [&](const Opened open, const uint index, const Laid laid) {
        const auto placed = [&] {
            const uint place = index / open.members;
            const auto corner = open.window[place];
            const auto cell = open.lattice.neighbor(corner);
            const uint4 words = hashed(int4(cell[0], cell[1], L > 2 ? cell[L - 1] : 0, int(index - place * open.members)), open.stream);
            const float4 draw = unit_draws(words);
            const auto offset = (open.lattice.local + open.reach - metal::vec<float, L>(corner) - lanes_of<L, float>([&](const int axis) { return draw[axis]; })) * open.side;
            const float distance = metal::length_squared(metal::max(metal::abs(offset) - margin, 0.0F));
            const float reach = 0.5F * open.sieve.size * widened;
            const auto reached = [&] {
                const float4 own = unit_draws(pcg(words));
                const float radius = 0.5F * open.sieve.size * sizes(draw.w);
                const float edge = radius * widened;
                const auto gathered = [&] {
                    const float2 center = at.point.xy - float2(offset[0], offset[1]);
                    return law.coherence > 0.0F ? gathered_draw(own.x, center, float2(law.reach), law.coherence, float2(0.0F), branch(field, Boolean_model::most_levels)) : own.x;
                };
                const auto painted = [&](const float rank) {
                    const float inverse = 1.0F / radius;
                    const auto axes = Dual_vector<L, 2>::made([&](const int axis) { return Dual<2>(offset[axis] * inverse, float2(at.dx[axis], at.dy[axis]) * inverse); });
                    return Laid{laid.held, paint(laid.drawn, Boolean_element<L>{axes, radius, float4(rank / open.chance, own.yzw), words})};
                };
                const float rank = distance < edge * edge ? gathered() : 1.0F;
                return rank < open.chance ? painted(rank) : laid;
            };
            return distance < reach * reach ? reached() : laid;
        };
        return index + 1U < open.count ? placed() : Laid{merged(laid.held, laid.drawn, open.sieve), empty};
    };
    return fold_groups(Steps<Visits>(), spaced || law.share > 0.0F ? levels.count : 0U, Laid{empty, empty}, opened, visited).held;
}

#endif
