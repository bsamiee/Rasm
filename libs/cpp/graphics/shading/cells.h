#pragma once

#ifdef __METAL_VERSION__
#include "procedural.h"
#include "random/draws.h"

// --- [TYPES] ---------------------------------------------------------------------------

// --- [NORMS]

struct Minkowski_norm {
    float exponent = 2.0F;

    auto quadratic() const -> bool { return exponent == 2.0F; }

    auto least() const -> float { return 1.0F; }

    template <int L, typename Number, typename Read>
    auto measure(const Read read, const uint4) const -> Number {
        const auto summed = [&](const auto term) { return unrolled<1, L>(term(abs(read(0))), [&](const int axis, const Number sum) { return sum + term(abs(read(axis))); }); };
        return exponent == 2.0F   ? sqrt(summed([](const Number x) { return x * x; }))
               : exponent == 1.0F ? summed([](const Number x) { return x; })
               : exponent == INFINITY
                   ? unrolled<1, L>(abs(read(0)), [&](const int axis, const Number peak) { return max(peak, abs(read(axis))); })
                   : powr(summed([this](const Number x) { return powr(x, exponent); }), 1.0F / exponent);
    }

    auto volume(const int rank) const -> float {
        const float n = float(rank);
        return exponent == INFINITY ? metal::exp2(n) : metal::exp(n * (M_LN2_F + log_gamma(1.0F + 1.0F / exponent)) - log_gamma(1.0F + n / exponent));
    }
};

struct Polygon_norm {
    float sides;
    float heading;

    auto quadratic() const -> bool { return false; }

    auto least() const -> float { return metal::cospi(1.0F / sides); }

    template <int L, typename Number, typename Read>
    auto measure(const Read read, const uint4) const -> Number {
        const auto side = [&](const uint index) {
            const float2 normal = bearing(heading + math_tau * float(index) / sides);
            return read(0) * normal.x + read(1) * normal.y;
        };
        return fold(1U, uint(sides), 1U, side(0U), [&](const uint index, const Number peak) { return max(peak, side(index)); });
    }

    auto volume(const int) const -> float { return sides * metal::tanpi(1.0F / sides); }
};

template <typename Heading>
struct Elongated_norm {
    float aspect;
    float spread;
    Heading heading;

    auto quadratic() const -> bool { return false; }

    auto least() const -> float { return 1.0F / metal::sqrt(aspect); }

    template <int L, typename Number, typename Read>
    auto measure(const Read read, const uint4 words) const -> Number {
        const float2 along = bearing(heading(float2(0.0F)) + spread * M_PI_F * (unit_draws(words.wz).x - 0.5F));
        const Number x = read(0) * along.x + read(1) * along.y;
        const Number y = read(1) * along.x - read(0) * along.y;
        const Number planar = x * x * (1.0F / aspect) + y * y * aspect;
        return sqrt(unrolled<2, L>(planar, [&](const int axis, const Number sum) { return sum + read(axis) * read(axis); }));
    }

    auto volume(const int rank) const -> float { return Minkowski_norm{}.volume(rank); }
};

// --- [SITES]

template <int L>
struct Cell_site {
    metal::vec<int, L> cell;
    metal::vec<int, L> offset;
    metal::vec<float, L> from;
    uint4 words;
    float weight;
    float order;
};

template <typename Norm = Minkowski_norm>
struct Cells {
    Norm norm;
    float jitter;
    float weight;

    template <typename At>
    auto operator()(const At at) const;

    // --- [FIELDS]

    template <typename Read>
    auto read(const Read taken) const { return field_of([held = *this, taken](const auto at) { return taken(held(at)); }); }

    auto distance() const { return read([](const auto found) { return found.distance(); }); }

    auto second() const { return read([](const auto found) { return found.second_distance(); }); }

    auto border() const { return read([](const auto found) { return found.border(); }); }

    auto levels() const { return read([](const auto found) { return found.level(); }); }

    auto softened(const float width) const { return read([width](const auto found) { return found.softened(width).distance; }); }
};

template <typename Norm, int Rank, int N, bool Filtered, bool Tiled>
struct Cellular {
    static constexpr constant int L = Rank > 1 ? Rank : 2;

    struct Softened {
        Dual<N> distance;
        metal::vec<float, L> from;
        float4 draw;
    };

    Cells<Norm> cells;
    Place<Rank, N, Filtered, Tiled> at;
    Lattice<L> lattice;
    Cell_site<L> first;
    Cell_site<L> other;

    // --- [SEARCH]

    struct Digits {
        uint rest;
        metal::vec<int, L> offset;
    };

    auto site(const metal::vec<int, L> offset) const -> Cell_site<L> {
        const auto cell = lattice.template neighbor<Tiled>(offset);
        const uint4 words = hashed(cell, at.stream);
        const float4 draw = unit_draws(words);
        const metal::vec<float, L> placed = lanes_of<L, float>([&](const int axis) { return axis < Rank ? 0.5F + cells.jitter * (draw[axis] - 0.5F) : 0.0F; });
        const metal::vec<float, L> from = metal::vec<float, L>(offset) + placed - lattice.local;
        const float drawn = cells.weight > 0.0F ? cells.weight * unit_draws(pcg(words)).x : 0.0F;
        return {cell, offset, from, words, drawn, order(from, words) - drawn};
    }

    auto order(const metal::vec<float, L> from, const uint4 words) const -> float {
        return cells.norm.quadratic() ? metal::length_squared(from) : measured([&](const int axis) { return Dual<L>(from[axis]); }, words).value;
    }

    template <typename Read>
    auto measured(const Read read, const uint4 words) const -> Dual<L> {
        return cells.norm.template measure<Rank, Dual<L>>(read, words);
    }

    auto reach(const float level) const -> float {
        const float widest = metal::max(level + cells.weight, 0.0F);
        return (cells.norm.quadratic() ? metal::sqrt(widest) : widest) / cells.norm.least();
    }

    template <typename T, typename Step, typename Bound>
    auto searched(const metal::vec<float, L> around, const T start, const Step step, const Bound bound) const -> T {
        constexpr float farthest = 3.0F;
        constexpr int widest = 2 * int(farthest) + 2;
        const metal::vec<int, L> middle = metal::vec<int, L>(metal::floor(around));
        const T inner = neighborhood<Rank>(start, [&](const T held, const metal::vec<int, L> offset) { return step(held, middle + offset); });
        const float radius = metal::min(bound(inner), farthest);
        const float margin = 0.5F * (1.0F - cells.jitter);
        const auto low = metal::vec<int, L>(metal::ceil(around - radius - 1.0F + margin));
        const auto high = metal::vec<int, L>(metal::floor(around + radius - margin));
        const auto count = lanes_of<L, uint>([&](const int axis) { return axis < Rank ? metal::clamp(high[axis] - low[axis] + 1, 0, widest) : 1; });
        const uint total = unrolled<0, Rank>(1U, [&](const int axis, const uint held) { return held * count[axis]; });
        const auto outer = [&](const uint index, const T held) {
            const auto offset = unrolled<0, Rank>(Digits{index, low}, [&](const int axis, const Digits digits) {
                Digits next{digits.rest / count[axis], digits.offset};
                next.offset[axis] = low[axis] + int(digits.rest % count[axis]);
                return next;
            }).offset;
            const bool visited = metal::all(metal::abs(offset - middle) <= 1);
            return visited ? held : step(held, offset);
        };
        const bool wider = unrolled<0, Rank>(false, [&](const int axis, const bool held) { return held || low[axis] < middle[axis] - 1 || high[axis] > middle[axis] + 1; });
        return wider ? fold(0U, total, 1U, inner, outer) : inner;
    }

    // --- [MEASURES]

    auto local() const -> Dual_vector<L, L> { return at.local_place().at; }

    auto lifted(const Dual<L> level) const -> Dual<N> { return composed(level, at.at); }

    auto away(const Cell_site<L> found) const -> Dual<N> {
        const auto read = [&](const int axis) {
            const Dual<L> moved = Dual<L>::variable(0.0F, axis);
            return found.from[axis] - moved;
        };
        return lifted(measured(read, found.words));
    }

    auto spread(const float mean, const float deviation) const -> Spectrum {
        const float size = metal::powr(cells.norm.volume(Rank), -1.0F / float(Rank));
        const float variance = deviation * deviation * size * size;
        return {mean * size, variance, 1.0F, 0.2F, 1.0F};
    }

    auto distance() const -> Dual<N> {
        constexpr metal::array<float4, 4> statistics{{{0.5014F, 0.0800F, 0.2892F, 0.1117F}, {0.6771F, 0.0844F, 0.2528F, 0.0837F}, {0.7740F, 0.0655F, 0.2246F, 0.0528F}, {0.8352F, 0.0454F, 0.2031F, 0.0293F}}};
        const float4 row = statistics[Rank - 1];
        return at.resolved(away(first), spread(row.x + cells.jitter * row.y, row.z + cells.jitter * row.w));
    }

    auto second_distance() const -> Dual<N> {
        constexpr metal::array<float4, 4> statistics{{{1.4986F, 0.0007F, 0.2892F, 0.2104F}, {1.2409F, -0.0033F, 0.1828F, 0.1295F}, {1.1329F, 0.0213F, 0.1277F, 0.1025F}, {1.0823F, 0.0340F, 0.1068F, 0.0761F}}};
        const float4 row = statistics[Rank - 1];
        return at.resolved(away(other), spread(row.x + cells.jitter * row.y, row.z + cells.jitter * row.w));
    }

    auto wall(const Cell_site<L> beyond) const -> Dual<L> {
#pragma METAL fp math_mode(fast)
        const metal::vec<float, L> toward = beyond.from - first.from;
        const float apart = metal::length(toward);
        const auto planar = [&] {
            const float gap = metal::length_squared(beyond.from) - metal::length_squared(first.from) - beyond.weight + first.weight;
            return Dual<L>{0.5F * gap / apart, -toward / apart};
        };
        const auto traced = [&] {
            constexpr uint steps = 4U;
            const auto gap_at = [&](const metal::vec<float, L> place) {
                const auto to = [&](const Cell_site<L> end) {
                    return measured([&](const int axis) { return end.from[axis] - place[axis] - Dual<L>::variable(0.0F, axis); }, end.words) - end.weight;
                };
                return to(beyond) - to(first);
            };
            const metal::vec<float, L> foot = fold(0U, steps, 1U, metal::vec<float, L>(0.0F), [&](const uint, const metal::vec<float, L> place) {
                const Dual<L> gap = gap_at(place);
                const float squared = metal::max(metal::length_squared(gap.slope), FLT_EPSILON);
                return ((metal::dot(gap.slope, place) - gap.value) / squared) * gap.slope;
            });
            const float distance = metal::length(foot);
            const metal::vec<float, L> normal = safe_normalize(gap_at(foot).slope);
            return Dual<L>{distance, normal};
        };
        return cells.norm.quadratic() ? planar() : traced();
    }

    struct Wall {
        Dual<L> gap;
        Cell_site<L> beyond;
        float squared;
    };

    auto nearest_wall() const -> Wall {
        const metal::vec<float, L> center = metal::vec<float, L>(first.offset) + 0.5F;
        const auto bound = [&](const Wall held) { return metal::length(first.from) + 2.0F * metal::max(held.gap.value, 0.0F) + metal::distance(center, lattice.local + first.from); };
        return searched(center, Wall{INFINITY, first, INFINITY}, [&](const Wall held, const metal::vec<int, L> offset) {
            const auto met = [&] {
                const auto beyond = site(offset);
                const Dual<L> gap = wall(beyond);
                const float squared = metal::min(held.squared, metal::length_squared(beyond.from - first.from));
                return gap.value < held.gap.value ? Wall{gap, beyond, squared} : Wall{held.gap, held.beyond, squared};
            };
            return metal::all(offset == first.offset) ? held : met();
        }, bound);
    }

    auto border(const Wall found) const -> Dual<N> {
        constexpr float4 means(0.25F, 0.155F, 0.110F, 0.085F);
        constexpr float4 deviations(0.150F, 0.113F, 0.087F, 0.070F);
        return at.resolved(lifted(max(found.gap, 0.0F)), {means[Rank - 1], deviations[Rank - 1] * deviations[Rank - 1], 1.0F, 0.05F, 1.0F});
    }

    auto border() const -> Dual<N> { return border(nearest_wall()); }

    auto radius() const -> float { return 0.5F * metal::sqrt(nearest_wall().squared); }

    // --- [IDENTITIES]

    auto identity() const -> uint { return first.words.x; }

    auto draws(const uint stream) const -> float4 { return unit_draws(pcg(first.words + stream)); }

    auto level() const -> Dual<N> {
        const auto drawn = [](const Cell_site<L> found) { return unit_draws(pcg(found.words)).y; };
        if constexpr (Filtered) {
            const auto found = nearest_wall();
            const Dual<N> gap = lifted(found.gap);
            const float inside = metal::saturate(0.5F + gap.value / metal::max(metal::length(gap.slope * at.pixel), FLT_MIN));
            const float jump = drawn(first) - drawn(found.beyond);
            const Dual<N> mixed(drawn(found.beyond) + inside * jump, 0.0F, metal::matrix<float, N, N>(0.0F), inside * (1.0F - inside) * jump * jump);
            return at.resolved(mixed, {0.5F, 1.0F / 12.0F, 0.0F, 0.15F, 1.0F});
        } else {
            return drawn(first);
        }
    }

    // --- [BLENDS]

    auto softened(const float width) const -> Softened {
        constexpr float window = 1.5F;

        struct Blend {
            Dual<L> mass;
            metal::vec<float, L> from;
            float4 draw;
        };

        const float nearest = measured([&](const int axis) { return Dual<L>(first.from[axis]); }, first.words).value;
        const auto blended = searched(lattice.local, Blend{0.0F, 0.0F, 0.0F}, [&](const Blend held, const metal::vec<int, L> offset) {
            const auto found = site(offset);
            const auto read = [&](const int axis) { return found.from[axis] - Dual<L>::variable(0.0F, axis); };
            const Dual<L> gap = measured(read, found.words);
            const Dual<L> fade = unrolled<0, Rank>(Dual<L>(1.0F), [&](const int axis, const Dual<L> left) { return left * smootherstep(saturate(window - abs(read(axis)))); });
            const Dual<L> share = exp((nearest - gap) * (1.0F / width)) * fade;
            return Blend{held.mass + share, held.from + share.value * found.from, held.draw + share.value * unit_draws(pcg(found.words))};
        }, [=](const Blend) { return window; });
        const float inverse = 1.0F / blended.mass.value;
        const Dual<N> distance = lifted(nearest - log(blended.mass) * width);
        return {distance, blended.from * inverse, blended.draw * inverse};
    }
};

template <int N>
struct Crack {
    Dual<N> border;
    uint identity;
    uint generation;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Norm>
template <typename At>
auto Cells<Norm>::operator()(const At at) const {
    return found_cell(*this, at);
}

template <typename Norm, int Rank, int N, bool Filtered, bool Tiled>
static inline auto found_cell(const Cells<Norm> cells, const Place<Rank, N, Filtered, Tiled> at) -> Cellular<Norm, Rank, N, Filtered, Tiled> {
    constexpr int L = Rank > 1 ? Rank : 2;
    const Cell_site<L> none{metal::vec<int, L>(0), metal::vec<int, L>(0), metal::vec<float, L>(0.0F), uint4(0U), 0.0F, INFINITY};
    const Cellular<Norm, Rank, N, Filtered, Tiled> start{cells, at, lattice_at(at.at.value(), at.period), none, none};
    return start.searched(start.lattice.local, start, [&](const auto held, const metal::vec<int, L> offset) {
        const auto found = start.site(offset);
        auto next = held;
        next.other = found.order < held.first.order ? held.first : found.order < held.other.order ? found : held.other;
        next.first = found.order < held.first.order ? found : held.first;
        return next;
    }, [&](const auto held) { return start.reach(held.other.order); });
}

template <typename Norm, int Rank, int N, bool Filtered, bool Tiled>
static inline auto cracked(const Cells<Norm> cells, const Place<Rank, N, Filtered, Tiled> at, const uint generations, const float ratio) -> Crack<N> {
    const auto opened = [&](const uint generation, const Crack<N> held) {
        const float frequency = metal::powr(ratio, -float(generation));
        const auto place = at.scaled(metal::vec<float, (Rank > 1 ? Rank : 2)>(frequency)).branched(held.identity);
        const auto found = found_cell(cells, place);
        const Dual<N> gap = found.border() * (1.0F / frequency);
        const bool nearer = gap.value < held.border.value;
        return Crack<N>{nearer ? gap : held.border, found.identity(), nearer ? generation : held.generation};
    };
    return fold(0U, generations, 1U, Crack<N>{INFINITY, 0U, 0U}, opened);
}

template <typename Body>
static inline auto curl(const Field<Body> potential) {
    return field_of([potential](const auto at) {
        constexpr int rank = decltype(at)::rank;
        if constexpr (rank == 2) {
            const auto slope = gradient(potential(at));
            return decltype(slope){{{slope[1], -slope[0]}}};
        } else {
            const auto x = gradient(potential(at.branched(0U)));
            const auto y = gradient(potential(at.branched(1U)));
            const auto z = gradient(potential(at.branched(2U)));
            return decltype(x){{{z[1] - y[2], x[2] - z[0], y[0] - x[1]}}};
        }
    });
}
#endif
