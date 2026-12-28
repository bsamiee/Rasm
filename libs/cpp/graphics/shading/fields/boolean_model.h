#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "noise.h"
#include "repeats.h"
#include "shapes.h"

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
    bool overlaid MEANING("Each hides most of those it lies on, so a level fades while what shows between them still spans a pixel") = false;
    float kept MEANING("Share of its elements the caller keeps around the place, as where they gather, on which the stray of their number depends") = 1.0F;

    auto sizes() const -> Distribution { return Distribution({{}, law, location, deviation, least, 1.0F, 0U}); }

    auto moments() const -> float2 {
        const auto uniform = [&] { return (1.0F + least) * float2(1.0F, 1.0F + least * least) * float2(1.0F / 3.0F, 0.25F) + float2(least * least / 3.0F, 0.0F); };
        return law == metal_distribution_code_uniform ? uniform() : sizes().mean([](const float fraction) { return fraction * fraction * float2(1.0F, fraction); });
    }

    MEANING("Side of a square as large as the mean element, over its size, and the variance of the number kept for each that is laid") auto element() const -> float2 {
        const float2 moment = moments();
        return float2(metal::sqrt(M_PI_4_F * moment.x), metal::powr(moment.y * moment.y / (moment.x * moment.x * moment.x), 1.5F) / metal::max(kept, FLT_EPSILON) - float(staggered));
    }

    auto within(const uint visits, const Surface_location at) const -> Boolean_model {
        const float area = moments().x;
        const float3 margin = at.span();
        const float2 pitch = Lattice_repeat::fitted(float2(metal::length(float3(at.sides[0])), metal::length(float3(at.sides[1]))), float2(cell_width * size)).pitch;
        const uint side = 1U + Steps<boolean_visits>(metal::ceil((size * (1.0F + stray) + metal::max(margin.x, margin.y)) / metal::min3(pitch.x, pitch.y, cell_width * size))).count;
        const uint cells = side * side;
        const uint layers = metal::clamp(Steps<most_levels>(metal::ceil(share / area)).count, 1U, metal::max(visits / (2U * cells + 2U), 1U));
        const uint members = metal::min(boolean_members, (visits / layers - 2U) / cells);
        return with<&Boolean_model::share, &Boolean_model::ratio, &Boolean_model::levels>(*this, metal::min(share, float(members * layers) * disc * area), 1.0F, layers);
    }
};

struct Boolean_level {
    float share MEANING("Elements over a point as the pixel holds them, which strays from their mean until it holds many");
    float size;
    float seen;
    float radius;
    float spread;
    float crossing MEANING("Elements of a staggered lattice that can hold one point, 0 for independent places") = 0.0F;
    float strayed MEANING("Variance of that number over its mean") = 0.0F;

    auto hidden() const -> float { return 1.0F - seen * seen; }

    MEANING("Number to work out cover from, the mean of which then holds, area being the part of its disc each element covers") auto laid(const float area = 1.0F) const -> float {
        return area * share * (1.0F + 0.5F * area * strayed);
    }

    auto bare(const float area = 1.0F) const -> float { return crossing > 0.0F ? metal::powr(metal::fdim(1.0F, laid(area) / crossing), crossing) : metal::exp(-laid(area)); }

    auto covered(const float part = 1.0F) const -> Dual<2> {
        const float open = bare(part);
        return {(1.0F - open) * (1.0F - seen), float2(0.0F), metal::float2x2(0.0F), (1.0F - open) * open * hidden()};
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

// --- [MARKS]

struct Mark_law {
    static constexpr constant float widest MEANING("Deviations at which the largest and the smallest marks stand") = 2.5F;

    float size MEANING("Median length or diameter");
    float size_spread MEANING("Deviation of the logarithm of size") = 0.0F;
    float angle = 0.0F;
    float angle_spread MEANING("Deviation of the direction. Past 1 every direction up to it is as likely") = 0.0F;

    auto sized(const float draw) const -> float { return size * metal::exp(size_spread * metal::clamp(normal_quantile(draw), -widest, widest)); }

    auto turned(const float draw) const -> float { return angle + angle_spread * (angle_spread > 1.0F ? 2.0F * draw - 1.0F : metal::clamp(normal_quantile(draw), -widest, widest)); }

    MEANING("Mean of a power of the sizes they are drawn at") auto mean(const float power) const -> float {
        const float shift = power * size_spread;
        const float between = metal::exp(0.5F * shift * shift) * (normal_survival(shift - widest) - normal_survival(shift + widest));
        const float ends = normal_survival(widest) * (metal::exp(widest * shift) + metal::exp(-widest * shift));
        return metal::powr(size, power) * (between + ends);
    }

    MEANING("Size with half of the total of that power on either side") auto carrying(const float power) const -> float {
        return size * metal::exp(size_spread * metal::min(power * size_spread, widest));
    }

    auto longest() const -> float { return size * metal::exp(widest * size_spread); }

    auto leaning(const float bent = 0.0F) const -> float { return metal::sin(metal::min(metal::abs(angle) + widest * angle_spread + bent, M_PI_2_F)); }
};

struct Mark_bursts {
    float clear MEANING("Share of the area left clear between bursts, 0 for marks spread evenly");
    float size MEANING("Size of a burst");

    auto strongest() const -> float {
        constexpr float ramped = 0.875F;
        return clear > 0.0F ? 1.0F / (ramped * (1.0F - clear)) : 1.0F;
    }

    auto operator()(const float2 site, const uint field) const -> float {
        constexpr float ramp = 0.25F;
        const auto level = [&] { return normal_survival(-gradient_noise(site / size, field)); };
        return clear > 0.0F ? metal::saturate((level() - clear) / (ramp * (1.0F - clear))) * strongest() : 1.0F;
    }
};

// --- [POINTS]

template <int L>
struct Poisson_point {
    metal::vec<float, L> apart MEANING("Way from it to the place asked about");
    metal::vec<int, L> cell;
    uint4 words;
    float4 draw;
    uint slot;

    MEANING("Points its cell must want for this one to be there. A higher density adds points and moves none") auto rank() const -> float { return float(slot) + draw[L]; }
};

template <int L>
struct Poisson_points {
    Lattice<L> lattice;
    Cell_window<L> window;
    metal::vec<float, L> side MEANING("Size of a cell");
    metal::vec<float, L> margin MEANING("Farthest a point is felt along each axis");
    uint slots MEANING("Points a cell can hold");
    uint field;

    static auto cell_of(const metal::vec<float, L> reach, const float least) -> metal::vec<float, L> { return metal::exp2(metal::ceil(metal::log2(metal::max(2.0F * reach, least)))); }

    static auto around(const Lattice<L> lattice,
        const metal::vec<float, L> side,
        const metal::vec<float, L> margin,
        const float most,
        const uint crowd,
        const uint field,
        const metal::vec<float, L> aside = metal::vec<float, L>(0.0F)) -> Poisson_points {
        constexpr uint widest = 256U;
        const auto reach = margin / side;
        const auto window = Cell_window<L>::between(metal::vec<int, L>(metal::floor(lattice.local - reach - aside)), metal::vec<int, L>(metal::floor(lattice.local + reach)), widest);
        return {lattice, window, side, margin, uint(metal::clamp(metal::ceil(most), 0.0F, float(crowd))), field};
    }

    auto count() const -> uint { return window.count() * slots; }

    static auto mean_share(const float density, const float area, const float seen) -> float { return -expm1(-density * area) * (1.0F - seen); }

    auto wanted(const float density) const -> float {
        return unrolled<0, L>(density, [&](const int axis, const float held) { return held * side[axis]; });
    }

    auto site(const Poisson_point<L> found) const -> metal::vec<float, L> { return (metal::vec<float, L>(found.cell) + standing(found.draw)) * side; }

    auto near(const Poisson_point<L> found) const -> bool { return metal::all(metal::abs(found.apart) < margin); }

    template <typename Stand>
    auto operator()(const uint step, const Stand stand) const -> Poisson_point<L> {
        const uint place = step / slots;
        const uint slot = step - place * slots;
        const auto corner = window[place];
        const auto cell = lattice.template neighbor<true>(corner);
        const uint4 words = hashed(int4(cell[0], cell[1], L > 2 ? cell[L - 1] : 0, int(slot)), field);
        const float4 draw = unit_draws(words);
        return {(lattice.local - metal::vec<float, L>(corner) - stand(cell, draw)) * side, cell, words, draw, slot};
    }

    auto operator()(const uint step) const -> Poisson_point<L> {
        return (*this)(step, [](const metal::vec<int, L>, const float4 draw) { return standing(draw); });
    }

private:
    static auto standing(const float4 draw) -> metal::vec<float, L> {
        return lanes_of<L, float>([&](const int axis) { return draw[axis]; });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <int L>
static inline auto disc_moments(const Boolean_element<L> element) -> Disc_moments {
    return disc_moments(float2(element.local[0].value, element.local[1].value), float2(element.local[0].slope.x, element.local[1].slope.x), float2(element.local[0].slope.y, element.local[1].slope.y));
}

template <int L, uint Visits = boolean_visits, typename State, typename Paint, typename Merge>
static inline auto boolean_fold(const Boolean_model law,
    const metal::vec<float, L> point,
    const metal::matrix<float, 2, L> steps,
    const uint field,
    const State empty,
    const Paint paint,
    const Merge merged,
    const metal::matrix<float, 2, L> sides = metal::matrix<float, 2, L>(0.0F)) -> State {
    static_assert(Visits >= 2U * Boolean_model::most_levels, "Every level takes a visit to open and one to merge");
    const Steps<Boolean_model::most_levels> levels(law.levels);
    const bool spaced = law.spacing > 0.0F;
    const Distribution sizes = law.sizes();
    const auto [area, volume] = law.moments();
    const float filled = L > 2 ? Boolean_model::sphere * volume : Boolean_model::disc * area;
    const float2 finer = metal::log2(float2(law.ratio, law.falloff));
    const float widest = 0.5F * volume / area;
    const float2 one = law.element();
    const float whole = law.falloff == 1.0F ? float(levels.count) : (1.0F - metal::powr(law.falloff, float(levels.count))) / (1.0F - law.falloff);
    const float pixel = footprint_width(steps);
    const float widened = 1.0F + law.stray;
    const float spread = 0.5F * (metal::length_squared(steps[0]) + metal::length_squared(steps[1]));
    const auto axes = tile_axes(sides);
    const float2 lengths(metal::length(sides[0]), metal::length(sides[1]));
    const auto aside = lanes_of<L, float>([&](const int axis) { return law.staggered && axis + 1 < L ? 0.5F : 0.0F; });

    struct Opened {
        Boolean_level sieve;
        Poisson_points<L> points;
        float chance;
        uint count;
        uint below;
        uint left;

        auto pending() const -> bool { return below > 0U; }
    };

    struct Laid {
        State held;
        State drawn;
    };

    const auto margin = 0.5F * (metal::abs(steps[0] * axes) + metal::abs(steps[1] * axes));
    const auto opened = [&](const Opened above) {
        const uint level = levels.count - above.below;
        const uint below = above.below - 1U;
        const float2 shrunk = level > 0U ? metal::exp2(float(level) * finer) : float2(1.0F);
        const float size = law.size * shrunk.x;
        const float room = Boolean_model::cell_width * size;
        const float share = (spaced ? filled * unrolled<0, L>(1.0F, [&](const int, const float held) { return held * room / law.spacing; }) : law.share / whole) * shrunk.y;
        const float crowding = law.staggered ? share / filled : metal::max(share / (filled * float(boolean_members)), 1.0F);
        const float pitch = room * metal::powr(crowding, -1.0F / float(L));
        const Lattice_repeat repeat = Lattice_repeat::fitted(lengths, float2(pitch), float2(1.0F, law.staggered ? 2.0F : 1.0F));
        const auto side = lanes_of<L, float>([&](const int axis) { return axis < 2 ? repeat.pitch[axis] : pitch; });
        const float seen = frequency_clamp(pixel / (law.overlaid ? size * metal::rsqrt(metal::max(share, 1.0F)) : size));
        const float count = law.staggered ? 1.0F : unrolled<0, L>(share / filled, [&](const int axis, const float held) { return held * side[axis] / room; });
        const float radius = widest * size;
        const float crossing = law.staggered ? metal::max(unrolled<0, L>(1.0F, [&](const int axis, const float held) { return held * (law.scatter + 2.0F * radius / side[axis]); }), 1.0F) : 0.0F;
        const auto reach = seen > 0.0F ? 0.5F * size * widened + margin : metal::vec<float, L>(0.0F);
        const auto lattice = Lattice<L>::at(point * axes / side, lanes_of<L, int>([&](const int axis) { return axis < 2 ? repeat.count[axis] : 0.0F; }));
        const auto points = Poisson_points<L>::around(lattice, side, reach, count * (1.0F - 0x1p-20F), boolean_members, branch(field, level), aside);
        const uint most = Cell_window<L>{metal::vec<int, L>(0), metal::vec<uint, L>(metal::ceil(2.0F * reach / side + aside)) + 1U}.count() * points.slots + 2U;
        const bool drawn = seen > 0.0F && most + 2U * below <= above.left;
        const float left = drawn ? 1.0F - seen : 1.0F;
        const float variance = one.y / share * safe_div((1.0F - seen) * (1.0F + seen), left * left);
        const Shot_noise number = shot_noise(point, steps, metal::float2x2(sides[0].xy, sides[1].xy), metal::vec<float, L>(size * one.x), variance, branch(field, level + Boolean_model::most_levels));
        const Boolean_level sieve{share * number.share, size, drawn ? seen : 0.0F, radius, spread, crossing, share * law.kept * number.variance};
        return Opened{sieve, points, metal::saturate(safe_div(count, float(points.slots))), drawn ? points.count() + 1U : 1U, below, above.left - (drawn ? most : 2U)};
    };
    const auto visited = [&](const Opened open, const uint index, const Laid laid) {
        const auto placed = [&] {
            const Poisson_point<L> found = open.points(index, [&](const metal::vec<int, L> cell, const float4 draw) {
                const float odd = float(cell[L - 1] & 1);
                return lanes_of<L, float>([&](const int axis) { return law.staggered ? 0.5F + law.scatter * (draw[axis] - 0.5F) + odd * aside[axis] : draw[axis]; });
            });
            const float distance = metal::length_squared(metal::max(metal::abs(found.apart) - margin, 0.0F));
            const float reach = 0.5F * open.sieve.size * widened;
            const auto reached = [&] {
                const float4 own = unit_draws(pcg(found.words));
                const float radius = 0.5F * open.sieve.size * sizes(found.draw.w);
                const float edge = radius * widened;
                const auto painted = [&] {
                    const float inverse = 1.0F / radius;
                    const auto apart = axes * found.apart;
                    const auto local = Dual_vector<L, 2>::made([&](const int axis) { return Dual<2>(apart[axis] * inverse, float2(steps[0][axis], steps[1][axis]) * inverse); });
                    return Laid{laid.held, paint(laid.drawn, Boolean_element<L>{local, radius, float4(own.x / open.chance, own.yzw), found.words})};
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
    const auto pair = [&](const float3 first, const float3 second) { return metal::matrix<float, 2, L>(kept(first), kept(second)); };
    return boolean_fold<L, Visits>(law, kept(at.point), pair(at.dx, at.dy), field, empty, paint, merged, pair(at.sides[0], at.sides[1]));
}

#endif
