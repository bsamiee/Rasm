#pragma once

#ifdef __METAL_VERSION__
#include "coverage.h"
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
    bool staggered MEANING("Stands one element in each cell of a lattice whose every other row lies half a cell aside, in place of independent places") = false;
    float scatter MEANING("Share of its cell the place of a staggered element wanders over, 0 to 1") = 0.5F;

    auto sizes() const -> Distribution { return Distribution({{}, law, location, deviation, least, 1.0F, 0U}); }

    auto moments() const -> float2 {
        const auto uniform = [&] { return (1.0F + least) * float2(1.0F, 1.0F + least * least) * float2(1.0F / 3.0F, 0.25F) + float2(least * least / 3.0F, 0.0F); };
        return law == metal_distribution_code_uniform ? uniform() : sizes().mean([](const float size) { return size * size * float2(1.0F, size); });
    }

    auto within(const uint visits, const Surface_location at) const -> Boolean_model {
        const float area = moments().x;
        const float3 margin = at.span();
        const uint side = 1U + Steps<boolean_visits>(metal::ceil((1.0F + stray + metal::max(margin.x, margin.y) / size) / cell_width)).count;
        const uint cells = side * side;
        const uint layers = metal::clamp(Steps<most_levels>(metal::ceil(share / area)).count, 1U, metal::max(visits / (2U * cells + 2U), 1U));
        const uint members = metal::min(boolean_members, (visits / layers - 2U) / cells);
        return with<&Boolean_model::share, &Boolean_model::ratio, &Boolean_model::levels>(*this, metal::min(share, float(members * layers) * disc * area), 1.0F, layers);
    }
};

struct Boolean_level {
    float share;
    float size;
    float seen;
    float radius;
    float spread;
    float crossing MEANING("Elements of a staggered lattice that can hold one point, 0 for independent places") = 0.0F;

    auto hidden() const -> float { return 1.0F - seen * seen; }

    auto covered() const -> Dual<2> {
        const float area = crossing > 0.0F ? 1.0F - metal::powr(metal::fdim(1.0F, share / crossing), crossing) : -expm1(-share);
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
static inline auto boolean_fold(
    const Boolean_model law, const metal::vec<float, L> point, const metal::matrix<float, 2, L> steps, const uint field, const State empty, const Paint paint, const Merge merged) -> State {
    static_assert(Visits >= 2U * Boolean_model::most_levels, "Every level takes a visit to open and one to merge");
    const Steps<Boolean_model::most_levels> levels(law.levels);
    const bool spaced = law.spacing > 0.0F;
    const Distribution sizes = law.sizes();
    const auto [area, volume] = law.moments();
    const float filled = L > 2 ? Boolean_model::sphere * volume : Boolean_model::disc * area;
    const float2 finer = metal::log2(float2(law.ratio, law.falloff));
    const float widest = 0.5F * volume / area;
    const float whole = law.falloff == 1.0F ? float(levels.count) : (1.0F - metal::powr(law.falloff, float(levels.count))) / (1.0F - law.falloff);
    const float pixel = noise_footprint(steps);
    const float widened = 1.0F + law.stray;
    const float spread = 0.5F * (metal::length_squared(steps[0]) + metal::length_squared(steps[1]));
    const auto aside = lanes_of<L, float>([&](const int axis) { return law.staggered && axis + 1 < L ? 0.5F : 0.0F; });

    struct Opened {
        Boolean_level sieve;
        Lattice<L> lattice;
        Cell_window<L> window;
        float side;
        metal::vec<float, L> lead;
        float chance;
        uint stream;
        uint members;
        uint count;
        uint below;
        uint left;

        auto pending() const -> bool { return below > 0U; }
    };

    struct Laid {
        State held;
        State drawn;
    };

    const auto margin = 0.5F * (metal::abs(steps[0]) + metal::abs(steps[1]));
    const auto opened = [&](const Opened above) {
        const uint level = levels.count - above.below;
        const uint below = above.below - 1U;
        const float2 shrunk = level > 0U ? metal::exp2(float(level) * finer) : float2(1.0F);
        const float size = law.size * shrunk.x;
        const float room = Boolean_model::cell_width * size;
        const float share = (spaced ? filled * unrolled<0, L>(1.0F, [&](const int, const float held) { return held * room / law.spacing; }) : law.share / whole) * shrunk.y;
        const float seen = frequency_clamp(pixel / size);
        const float side = law.staggered ? room * metal::powr(share / filled, -1.0F / float(L)) : room;
        const float count = law.staggered ? 1.0F : share / filled;
        const float radius = widest * size;
        const float crossing = law.staggered ? metal::max(unrolled<0, L>(1.0F, [&](const int, const float held) { return held * (law.scatter + 2.0F * radius / side); }), 1.0F) : 0.0F;
        const uint members = Steps<boolean_members>(metal::ceil(count * (1.0F - 0x1p-20F))).count;
        const auto reach = seen > 0.0F ? (0.5F * size * widened + margin) / side : metal::vec<float, L>(0.0F);
        const auto lead = reach + aside;
        const uint most = Cell_window<L>{metal::vec<int, L>(0), metal::vec<uint, L>(metal::ceil(lead + reach)) + 1U}.count() * members + 2U;
        const bool drawn = seen > 0.0F && most + 2U * below <= above.left;
        const Boolean_level sieve{share, size, drawn ? seen : 0.0F, radius, spread, crossing};
        const auto lattice = lattice_at(point / side - lead);
        const Cell_window<L> window{metal::vec<int, L>(0), metal::vec<uint, L>(lattice.local + lead + reach) + 1U};
        return Opened{
            sieve,
            lattice,
            window,
            side,
            lead,
            metal::saturate(safe_div(count, float(members))),
            branch(field, level),
            members,
            drawn ? window.count() * members + 1U : 1U,
            below,
            above.left - (drawn ? most : 2U)
        };
    };
    const auto visited = [&](const Opened open, const uint index, const Laid laid) {
        const auto placed = [&] {
            const uint place = index / open.members;
            const auto corner = open.window[place];
            const auto cell = open.lattice.neighbor(corner);
            const uint4 words = hashed(int4(cell[0], cell[1], L > 2 ? cell[L - 1] : 0, int(index - place * open.members)), open.stream);
            const float4 draw = unit_draws(words);
            const float odd = float(cell[L - 1] & 1);
            const auto stood = lanes_of<L, float>([&](const int axis) { return law.staggered ? 0.5F + law.scatter * (draw[axis] - 0.5F) + odd * aside[axis] : draw[axis]; });
            const auto offset = (open.lattice.local + open.lead - metal::vec<float, L>(corner) - stood) * open.side;
            const float distance = metal::length_squared(metal::max(metal::abs(offset) - margin, 0.0F));
            const float reach = 0.5F * open.sieve.size * widened;
            const auto reached = [&] {
                const float4 own = unit_draws(pcg(words));
                const float radius = 0.5F * open.sieve.size * sizes(draw.w);
                const float edge = radius * widened;
                const auto painted = [&] {
                    const float inverse = 1.0F / radius;
                    const auto axes = Dual_vector<L, 2>::made([&](const int axis) { return Dual<2>(offset[axis] * inverse, float2(steps[0][axis], steps[1][axis]) * inverse); });
                    return Laid{laid.held, paint(laid.drawn, Boolean_element<L>{axes, radius, float4(own.x / open.chance, own.yzw), words})};
                };
                return own.x < open.chance && distance < edge * edge ? painted() : laid;
            };
            return distance < reach * reach ? reached() : laid;
        };
        return index + 1U < open.count ? placed() : Laid{merged(laid.held, laid.drawn, open.sieve), empty};
    };
    return fold_sources(Steps<Visits>(), Opened{.below = spaced || law.share > 0.0F ? levels.count : 0U, .left = Visits}, Laid{empty, empty}, opened, visited).held;
}

template <int L, uint Visits = boolean_visits, typename State, typename Paint, typename Merge>
static inline auto boolean_fold(const Boolean_model law, const Surface_location at, const uint field, const State empty, const Paint paint, const Merge merged) -> State {
    const auto kept = [](const float3 held) { return lanes_of<L, float>([&](const int axis) { return held[axis]; }); };
    return boolean_fold<L, Visits>(law, kept(at.point), metal::matrix<float, 2, L>(kept(at.dx), kept(at.dy)), field, empty, paint, merged);
}

#endif
