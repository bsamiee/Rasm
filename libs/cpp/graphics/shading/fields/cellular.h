#pragma once

#ifdef __METAL_VERSION__
#include "data/parameters/vectors.h"
#include "filtered.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

// --- [TYPES] ---------------------------------------------------------------------------

// --- [NORMS]

template <typename Number, size_t L>
static inline auto squared_length(const metal::array<Number, L> at) -> Number {
    return unrolled<1, int(L)>(at[0] * at[0], [&](const int axis, const Number sum) { return sum + at[uint(axis)] * at[uint(axis)]; });
}

struct Euclidean_norm {
    static constexpr auto window(const int) -> int { return 2; }

    static constexpr auto quadratic() -> bool { return true; }

    static constexpr auto ball() -> float { return 2.0F; }

    auto roundness() const -> float { return 1.0F; }

    auto limits(const int) const -> float2 { return float2(1.0F); }

    template <typename Number, size_t L>
    auto operator()(const metal::array<Number, L> at, const Number) const -> Number {
        return metal::sqrt(squared_length(at));
    }

    template <int L>
    [[gnu::always_inline]] auto level(const metal::vec<float, L> at, const float) const -> Dual<L> {
        return Dual<L>::rooted(at, metal::matrix<float, L, L>(1.0F));
    }

    auto volume(const int rank) const -> float;
};

struct Minkowski_norm {
    static constexpr auto window(const int rank) -> int { return rank < 4 ? 3 : 2; }

    float exponent = 2.0F;

    auto quadratic() const -> bool { return exponent == 2.0F; }

    auto ball() const -> float { return exponent; }

    auto roundness() const -> float { return 1.0F; }

    auto limits(const int rank) const -> float2 { return float2(1.0F, metal::max(metal::powr(float(rank), 1.0F / exponent - 0.5F), 1.0F)); }

    template <int L, typename Number>
    [[gnu::always_inline]] auto windowed(const Number peak) const -> Number {
        using metal::max;
        using metal::saturate;
        const Number kept = max(smootherstep(saturate(float(window(L)) - peak)), FLT_EPSILON);
        return (1.0F - kept) / kept * ((1.0F - exponent) * metal::powr(float(L), 1.0F / exponent));
    }

    template <typename Number, size_t L>
    auto operator()(const metal::array<Number, L> at, const Number) const -> Number {
        constexpr int lanes = int(L);
        const auto summed = [&](const auto term) { return unrolled<1, lanes>(term(metal::abs(at[0])), [&](const int axis, const Number sum) { return sum + term(metal::abs(at[uint(axis)])); }); };
        const auto peak = [&] { return unrolled<1, lanes>(metal::abs(at[0]), [&](const int axis, const Number held) { return metal::max(held, metal::abs(at[uint(axis)])); }); };
        const auto powered = [&] { return metal::powr(summed([this](const Number x) { return metal::powr(x, exponent); }), Number(1.0F / exponent)); };
        return exponent == 2.0F       ? metal::sqrt(squared_length(at))
               : exponent == 1.0F     ? summed([](const Number x) { return x; })
               : exponent == INFINITY ? peak()
               : exponent < 1.0F      ? powered() + windowed<lanes>(peak())
                                      : powered();
    }

    template <int L>
    [[gnu::always_inline]] auto level(const metal::vec<float, L> at, const float) const -> Dual<L> {
        const auto sides = metal::abs(at);
        const int top = highest_lane(sides);
        const auto powered = [&]() __attribute__((always_inline)) {
            const float own = metal::powr(metal::dot(metal::powr(sides, exponent), metal::vec<float, L>(1.0F)), 1.0F / exponent);
            const auto share = metal::select(metal::powr(sides / own, exponent - 1.0F), metal::vec<float, L>(exponent == 1.0F), sides == 0.0F);
            const auto rate = metal::copysign(share, at);
            const float bend = safe_div(exponent - 1.0F, own);
            return Dual<L>{own, rate, bend * (Dual<L>::diagonal(safe_div(share * own, sides)) - Dual<L>::outer(rate, rate))};
        };
        const auto peak = [&]() __attribute__((always_inline)) { return Dual<L>::variable(at[top], top).mapped(sides[top], metal::copysign(1.0F, at[top])); };
        const auto faded = [&]() __attribute__((always_inline)) { return powered() + windowed<L>(peak()); };
        return exponent == 2.0F ? Dual<L>::rooted(at, metal::matrix<float, L, L>(1.0F)) : exponent == INFINITY ? peak() : exponent < 1.0F && sides[top] > float(window(L) - 1) ? faded() : powered();
    }

    auto volume(const int rank) const -> float {
        const float n = float(rank);
        return metal::exp(n * (M_LN2_F + log_gamma(1.0F + 1.0F / exponent)) - log_gamma(1.0F + n / exponent));
    }
};

inline auto Euclidean_norm::volume(const int rank) const -> float { return Minkowski_norm{}.volume(rank); }

struct Polygon_norm {
    static constexpr auto window(const int rank) -> int { return rank < 4 ? 3 : 2; }

    static constexpr constant uint most = 16U;
    float sides;
    float heading;

    auto count() const -> uint { return metal::max(Steps<most>(sides).count, 1U); }

    auto crossing(const float2 own, const float2 other, const float lead) const -> float2 {
        struct Contact {
            float2 offset;
            float squared;
        };

        const uint whole = count();
        const float turn = 1.0F / float(whole);
        const Contact met = fold(Steps<most*(most - 1U)>(whole * (whole - 1U)), Contact{float2(INFINITY), INFINITY}, [&](const uint index, const Contact held) {
            const uint side = index % whole;
            const float half_turn = float(index / whole + 1U) * turn;
            const float room = metal::dot(bearing(heading + math_tau * turn * float(side)), own - other) + lead;
            const float2 along = bearing(heading + M_PI_F * (2.0F * turn * float(side) + half_turn));
            const float2 outward(-along.y, along.x);
            const float reach = 0.5F * room / metal::sinpi(half_turn);
            const float2 ends = metal::cospi(half_turn + float2(turn, -turn)) / metal::max(metal::sinpi(half_turn + float2(turn, -turn)), FLT_EPSILON);
            const float2 offset = other - reach * outward - metal::clamp(metal::dot(other, along), reach * ends.x, reach * ends.y) * along;
            const float squared = metal::length_squared(offset);
            return room > 0.0F && squared < held.squared ? Contact{offset, squared} : held;
        });
        return met.offset;
    }

    auto quadratic() const -> bool { return false; }

    static constexpr auto ball() -> float { return 2.0F; }

    auto roundness() const -> float { return metal::sqrt(metal::sqrt(M_PI_F / volume(2))); }

    auto limits(const int) const -> float2 { return float2(metal::cospi(1.0F / float(count())), 1.0F); }

    template <typename Number>
    auto facing(const Number x, const Number y) const -> Number {
        const float turn = math_tau / float(count());
        return heading + turn * metal::rint((metal::precise::atan2(y, x) - heading) / turn);
    }

    template <typename Number, size_t L>
    auto operator()(const metal::array<Number, L> at, const Number) const -> Number {
        const Number angle = facing(at[0], at[1]);
        return at[0] * metal::cos(angle) + at[1] * metal::sin(angle);
    }

    template <int L>
    [[gnu::always_inline]] auto level(const metal::vec<float, L> at, const float) const -> Dual<L> {
        const float2 outward = bearing(facing(at.x, at.y));
        return {metal::dot(at.xy, outward), lanes_of<L, float>([&](const int axis) { return axis < 2 ? outward[axis] : 0.0F; })};
    }

    auto volume(const int) const -> float { return float(count()) * metal::tanpi(1.0F / float(count())); }
};

template <typename Heading>
struct Elongated_norm {
    static constexpr auto window(const int rank) -> int { return rank < 4 ? 3 : 2; }

    float aspect;
    float spread;
    Heading heading;

    auto quadratic() const -> bool { return false; }

    static constexpr auto ball() -> float { return 2.0F; }

    auto roundness() const -> float { return 1.0F; }

    auto limits(const int) const -> float2 { return metal::sqrt(float2(metal::min(aspect, 1.0F / aspect), metal::max(aspect, 1.0F / aspect))); }

    template <typename Number>
    auto facing(const Number spin) const -> Number {
        return heading(float2(0.0F)) + spread * M_PI_F * (spin - 0.5F);
    }

    template <typename Number, size_t L>
    auto operator()(const metal::array<Number, L> at, const Number spin) const -> Number {
        const Number angle = facing(spin);
        const Number along = at[0] * metal::cos(angle) + at[1] * metal::sin(angle);
        const Number flat = at[0] * at[0] + at[1] * at[1];
        return metal::sqrt(squared_length(at) - flat + aspect * flat + (1.0F / aspect - aspect) * along * along);
    }

    template <int L>
    [[gnu::always_inline]] auto level(const metal::vec<float, L> at, const float spin) const -> Dual<L> {
        const float2 along = bearing(facing(spin));
        const auto wide = lanes_of<L, float>([&](const int axis) { return axis < 2 ? along[axis] : 0.0F; });
        const auto across = lanes_of<L, float>([&](const int axis) { return axis < 2 ? aspect : 1.0F; });
        return Dual<L>::rooted(at, Dual<L>::diagonal(across) + (1.0F / aspect - aspect) * Dual<L>::outer(wide, wide));
    }

    auto volume(const int rank) const -> float { return Minkowski_norm{}.volume(rank); }
};

// --- [STATISTICS]

constexpr constant float2 level_samples{0.30F, 0.50F};
constexpr constant float cut_spacing MEANING("Distance between the cells a flat cut opens over that between the solid ones, which matches the area their walls cover in a model of 21 nets") = 0.86F;

// --- [WALLS]

struct Cell_walls {
    static constexpr constant float for_radius = 0.19328F;
    static constexpr constant float where_met MEANING("Area three walls add where they meet, over the square of their rounding") = 13.0F;
    static constexpr constant float crowding MEANING("Share of its walls a net loses where its cells are as unequal as they get") = 0.075F;

    float width MEANING("Mean width of a wall over the spacing");
    float spread MEANING("Farthest a wall departs from it, over it. Past 1 some walls are missing");
    float corner MEANING("Radius of the corners of a cell over the spacing, which thickens walls where they meet");

    auto rounding() const -> float { return metal::max(for_radius * corner, 0x1p-10F); }

    MEANING("Share of the way across a cell that walls take, over their stated width, then what that gains with the width") auto drawn() const -> float2 {
        return {spread > 1.0F ? (1.0F + spread) * (1.0F + spread) / (4.0F * spread) : 1.0F, spread * (0.11F * spread + 0.08F) - 0.12F};
    }

    MEANING("Share the rounded corners cover") auto meeting() const -> float {
        const float square = rounding() * rounding();
        return where_met * square * (1.0F + 10.0F * square);
    }

    MEANING("Share of the area the walls cover") auto share(const float sizes) const -> float {
        const float across = metal::min(width * metal::dot(drawn(), float2(1.0F, width)) * (1.0F - crowding * sizes * sizes), 1.0F);
        return metal::saturate(across * (2.0F - across) + meeting() * (1.0F - across * across));
    }

    MEANING("Walls as wide as it takes to cover a share of the area, their corners no rounder than it has room for") auto covering(const float area, const float sizes) const -> Cell_walls {
        const Cell_walls rounded{width, spread, metal::min(corner, metal::sqrt(area / (2.0F * where_met)) / for_radius)};
        const float corners = rounded.meeting();
        const float left = metal::sqrt(metal::fdim(1.0F, (1.0F + corners) * (area - corners)));
        const float across = (1.0F - left) / ((1.0F + corners) * (1.0F - crowding * sizes * sizes));
        const float2 gain = drawn();
        return {2.0F * across / (gain.x + metal::sqrt(gain.x * gain.x + 4.0F * gain.y * across)), spread, rounded.corner};
    }
};

template <int N>
struct Rounded_least {
    Dual<N> mass = 0.0F;
    float least = INFINITY;

    [[gnu::always_inline]] auto joined(const Dual<N> face, const float rounding) const -> Rounded_least {
        const float next = metal::min(least, face.value);
        const float kept = mass.value > 0.0F ? metal::exp((next - least) / rounding) : 0.0F;
        return {mass * kept + exp((next - face) * (1.0F / rounding)), next};
    }

    [[gnu::always_inline]] auto level(const float rounding) const -> Dual<N> { return least - log(mass) * rounding; }
};

// --- [CELLS]

template <typename Norm, typename At, uint Ranked>
struct Cellular;

template <typename Norm = Euclidean_norm, uint Ranked = 2U>
struct Cells {
    Norm norm;
    float jitter;
    float weight;

    template <typename At>
    [[gnu::always_inline]] auto operator()(const At at, const Lattice<At::rank>& lattice) const -> Cellular<Norm, At, Ranked> {
        return {*this, at, lattice};
    }

    template <typename At>
    [[gnu::always_inline]] auto operator()(const At at) const -> Cellular<Norm, At, Ranked> {
        return (*this)(at, Lattice<At::rank>::at(at.at.value(), at.period, at.slant));
    }

    auto nearest() const { return Cells<Norm, 1U>{norm, jitter, weight}; }

    template <typename Read>
    auto read(const Read taken) const {
        return field_of([held = *this, taken](const auto& at) __attribute__((always_inline)) { return by_reference([&]() __attribute__((always_inline)) { return taken(held(at)); }); });
    }

    auto distance() const {
        return nearest().read([](const auto& found) __attribute__((always_inline)) { return found.distance(); });
    }

    auto second() const {
        return read([](const auto& found) __attribute__((always_inline)) { return found.second_distance(); });
    }

    auto difference() const {
        return read([](const auto& found) __attribute__((always_inline)) { return found.second_distance() - found.distance(); });
    }

    auto border() const {
        return nearest().read([](const auto& found) __attribute__((always_inline)) { return found.border(); });
    }

    auto radius() const {
        return nearest().read([](const auto& found) __attribute__((always_inline)) { return found.radius(); });
    }

    auto levels() const {
        return nearest().read([](const auto& found) __attribute__((always_inline)) { return found.level(); });
    }

    auto softened(const float width) const {
        return nearest().read([width](const auto& found) __attribute__((always_inline)) { return found.soft_distance(width); });
    }
};

template <typename Norm, typename At, uint Ranked>
struct Cellular {
    static constexpr constant int Rank = At::rank;
    static constexpr constant int L = At::lanes;
    static constexpr constant int N = At::variables;

    struct Site {
        uint4 words;
        metal::vec<int, L> cell;
        metal::vec<int, L> offset;
        metal::vec<float, L> from;
        float weight;
        float order;
    };

    struct Distances {
        float2 mean;
        float2 deviation;
        float width;
        float falloff;
    };

    struct Wall {
        Dual<L> gap;
        Site beyond;
    };

    struct Section {
        Wall wall;
        float2 interval;
        metal::vec<float, L> leaving MEANING("Slope of the distance to the wall it leaves through, 0 where none is near");
    };

    struct Softened {
        float distance;
        metal::vec<float, L> from;
        float4 draw;
    };

    struct Reach {
        float radius;
        float ball;
    };

    struct Row {
        metal::vec<int, L> corner;
        uint count;
    };

    struct Rows {
        metal::vec<float, L> around;
        Reach reach;
        float jitter;
        metal::vec<int, L> low;
        metal::vec<int, L> high;
        metal::vec<uint, L> extent;

        static auto about(const metal::vec<float, L> around, const Reach reach, const float jitter) -> Rows {
            const float radius = metal::clamp(reach.radius, 0.0F, float(Norm::window(Rank)));
            const float margin = 0.5F * (1.0F - jitter);
            const auto ranked = [](const metal::vec<float, L> lanes) { return lanes_of<L, int>([&](const int axis) { return axis < Rank ? int(lanes[axis]) : 0; }); };
            const auto low = ranked(metal::ceil(around - radius - 1.0F + margin));
            const auto high = metal::min(ranked(metal::floor(around + radius - margin)), low + int(widest) - 1);
            return {around, reach, jitter, low, high, lanes_of<L, uint>([&](const int axis) { return axis < Tail ? uint(metal::max(high[axis] - low[axis] + 1, 0)) : 1U; })};
        }

        auto count() const -> uint {
            return unrolled<0, Tail>(1U, [&](const int axis, const uint held) { return held * extent[axis]; });
        }

        auto wider(const metal::vec<int, L> middle) const -> bool { return metal::any(low < middle - 1 || high > middle + 1); }

        auto operator[](const uint index) const -> Row {
            constexpr float rounding = 1.0F + 0x1p-12F;
            const float margin = 0.5F * (1.0F - jitter);
            const metal::vec<int, L> corner = low + cell_at(index, extent);
            const metal::vec<float, L> near = metal::vec<float, L>(corner) + margin - around;
            const metal::vec<float, L> apart = metal::max(metal::max(near, -near - jitter), 0.0F) / reach.radius;
            const auto spent = [&] { return unrolled<0, Tail>(0.0F, [&](const int axis, const float sum) { return sum + metal::powr(apart[axis], reach.ball); }); };
            const float left = rounding - (reach.ball == INFINITY ? 0.0F : spent());
            const float reached = metal::min(reach.radius * metal::powr(metal::max(left, 0.0F), 1.0F / reach.ball), float(Norm::window(Rank)));
            const int nearest = metal::max(int(metal::ceil(around[Tail] - reached - 1.0F + margin)), low[Tail]);
            const int farthest = metal::min(int(metal::floor(around[Tail] + reached - margin)), high[Tail]);
            return {lanes_of<L, int>([&](const int axis) { return axis == Tail ? nearest : corner[axis]; }), left < 0.0F ? 0U : uint(metal::max(farthest - nearest + 1, 0))};
        }
    };

    struct Batch {
        metal::array<float4, L> from;
        float4 weight;
        float4 spin;
        uint4 mixed;
    };

    struct Ranking {
        float2 level;
        metal::vec<int, L> first;
        metal::vec<int, L> other;
    };

    static constexpr constant float blend_window = 1.5F;
    static constexpr constant int Tail = Rank - 1;
    static constexpr constant uint widest = 2U * uint(Norm::window(Rank)) + 1U;
    static constexpr constant uint row_limit = (Rank > 1 ? widest : 1U) * (Rank > 2 ? widest : 1U) * (Rank > 3 ? widest : 1U);
    static constexpr constant uint near_rows = (Rank > 1 ? 3U : 1U) * (Rank > 2 ? 3U : 1U) * (Rank > 3 ? 3U : 1U);

    Cells<Norm, Ranked> cells;
    At at;
    Lattice<Rank> lattice;
    Site first;
    Site other;

    Cellular(const Cells<Norm, Ranked>& field, const At& place, const Lattice<Rank>& origin)
        : cells(field), at(place), lattice(origin) {
        const auto distance = [&](const Batch& sites) { return level(sites) - sites.weight; };
        const auto found = ranked<Ranked>(lattice.local, metal::vec<int, L>(INT_MIN), distance, [&](const float order) { return extent(order); });
        first = site(found.first);
        other = site(found.other);
    }

    // --- [SEARCH]

    auto site(const metal::vec<int, L> offset) const -> Site {
        const auto cell = lattice.template neighbor<At::repeats>(offset);
        const uint4 words = hashed(cell, at.stream);
        const float4 draw = unit_draws(words);
        const metal::vec<float, L> placed = lanes_of<L, float>([&](const int axis) { return axis < Rank ? 0.5F + cells.jitter * (draw[axis] - 0.5F) : 0.0F; });
        const metal::vec<float, L> from = metal::vec<float, L>(offset) + placed - lattice.local;
        const float drawn = cells.weight * unit_draws(shading_mixed_word(words.xy)).x;
        return {words, cell, offset, from, drawn, order(from, draw.w) - drawn};
    }

    auto batch(const metal::vec<int, L> corner) const -> Batch {
        const int4 along = corner[Tail] + int4(0, 1, 2, 3);
        const uint4 mixed = lattice.template row<At::repeats>(corner, at.stream);
        const auto placed = [&](const int axis) {
            const float4 whole = axis == Tail ? float4(along) : float4(float(corner[axis]));
            return whole + (0.5F + cells.jitter * (unit_draws(cell_word(mixed, axis)) - 0.5F)) - lattice.local[axis];
        };
        return {
            collected<uint(L)>([&](const uint axis) { return int(axis) < Rank ? placed(int(axis)) : float4(0.0F); }),
            cells.weight * unit_draws(shading_mixed_word(cell_word(mixed, 0))),
            unit_draws(cell_word(mixed, 3)),
            mixed
        };
    }

    auto level(const Batch sites) const -> float4 { return cells.norm.quadratic() ? squared_length(sites.from) : cells.norm(sites.from, sites.spin); }

    auto order(const metal::vec<float, L> from, const float spin) const -> float {
        return cells.norm.quadratic() ? metal::length_squared(from) : cells.norm(collected<uint(L)>([&](const uint axis) { return from[int(axis)]; }), spin);
    }

    auto reach(const float level) const -> float {
        const float highest = metal::max(level + cells.weight, 0.0F);
        return (cells.norm.quadratic() ? metal::sqrt(highest) : highest) / cells.norm.limits(Rank).x;
    }

    auto extent(const float level) const -> Reach { return {reach(level), cells.norm.ball()}; }

    template <uint Best, typename Level, typename Bound>
    [[gnu::always_inline]] auto ranked(const metal::vec<float, L> around, const metal::vec<int, L> own, const Level level, const Bound bound) const -> Ranking {
        const metal::vec<int, L> middle = metal::vec<int, L>(metal::floor(around));
        const auto taken = [&](const Ranking held, const metal::vec<int, L> corner, const bool again) __attribute__((noinline)) {
            const int4 along = corner[Tail] + int4(0, 1, 2, 3);
            const auto beside = lanes_of<L, int>([&](const int axis) { return axis == Tail ? 0 : corner[axis]; });
            const auto apart = [&](const metal::vec<int, L> center)
                                   __attribute__((always_inline)) { return metal::abs(beside - lanes_of<L, int>([&](const int axis) { return axis == Tail ? 0 : center[axis]; })); };
            const auto itself = along == own[Tail] && metal::all(apart(own) == 0);
            const auto seen = along >= middle[Tail] - 1 && along <= middle[Tail] + 2 && (again && metal::all(apart(middle) <= 1));
            const float4 levels = metal::select(level(batch(corner)), float4(INFINITY), itself || seen);
            const auto offset = [&](const int lane) { return lanes_of<L, int>([&](const int axis) { return axis == Tail ? along[lane] : corner[axis]; }); };
            if constexpr (Best > 1U) {
                return unrolled<0, 4>(held, [&](const int lane, const Ranking best) {
                    const bool nearest = levels[lane] < best.level.x;
                    const auto found = offset(lane);
                    return Ranking{
                        nearest                       ? float2(levels[lane], best.level.x)
                        : levels[lane] < best.level.y ? float2(best.level.x, levels[lane])
                                                      : best.level,
                        nearest ? found : best.first,
                        nearest                       ? best.first
                        : levels[lane] < best.level.y ? found
                                                      : best.other
                    };
                });
            } else {
                const float2 sides = metal::min(levels.xy, levels.zw);
                const int2 lanes = metal::select(int2(0, 1), int2(2, 3), levels.zw < levels.xy);
                const bool second = sides.y < sides.x;
                const float least = second ? sides.y : sides.x;
                return least < held.level.x ? Ranking{float2(least, held.level.x), offset(second ? lanes.y : lanes.x), held.first} : held;
            }
        };
        const Ranking inner = fold(Steps<near_rows>(), Ranking{float2(INFINITY), own, own}, [&](const uint index, const Ranking held) {
            constexpr uint4 stride(1U, 3U, 9U, 27U);
            return taken(held, middle + lanes_of<L, int>([&](const int axis) { return axis < Tail ? int(index / stride[axis] % 3U) - 1 : axis == Tail ? -1 : 0; }), false);
        });
        const auto rows = Rows::about(around, bound(inner.level[Best - 1U]), cells.jitter);
        const auto wider = [&] {
            return fold(Steps<row_limit>(rows.count()), inner, [&](const uint index, const Ranking held) {
                const Row row = rows[index];
                const auto further = lanes_of<L, int>([&](const int axis) { return row.corner[axis] + (axis == Tail ? 4 : 0); });
                const Ranking near = row.count > 0U ? taken(held, row.corner, true) : held;
                return row.count > 4U ? taken(near, further, true) : near;
            });
        };
        return rows.wider(middle) ? wider() : inner;
    }

    template <typename T, typename Step, typename Bound>
    [[gnu::always_inline]] auto searched(const metal::vec<float, L> around, const T start, const Step step, const Bound bound) const -> T {
        const metal::vec<int, L> middle = metal::vec<int, L>(metal::floor(around));
        const T inner = neighborhood<Rank>(start, [&](const T& held, const metal::vec<int, L> offset) __attribute__((always_inline)) { return step(held, middle + offset); });
        const auto rows = Rows::about(around, bound(inner), cells.jitter);
        const auto wider = [&]() __attribute__((always_inline)) {
            return fold_groups(
                Steps<row_limit*(widest + 1U)>(),
                rows.count(),
                inner,
                [&](const uint index) { return rows[index]; },
                [&](const Row row, const uint item, const T& held) __attribute__((always_inline)) {
                    const auto offset = lanes_of<L, int>([&](const int axis) { return row.corner[axis] + (axis == Tail ? int(item) : 0); });
                    return metal::all(metal::abs(offset - middle) <= 1) ? held : step(held, offset);
                });
        };
        return rows.wider(middle) ? wider() : inner;
    }

    // --- [DISTANCES]

    [[gnu::always_inline]] auto lifted(const Dual<L>& level) const -> Dual<N> { return composed<Rank>(level, at.at); }

    [[gnu::always_inline]] auto away(const Site found, const metal::vec<float, L> place = 0.0F) const -> Dual<L> {
        const Dual<L> level = cells.norm.level(found.from - place, unit_draws(found.words).w);
        return {level.value, -level.slope, level.curvature};
    }

    static constexpr auto nearest_samples() -> Distances {
        constexpr metal::array<Distances, 4> samples{
            {{{0.5014F, 0.0800F}, {0.2892F, 0.1117F}, 0.060F, 1.00F},
                {{0.6771F, 0.0844F}, {0.2528F, 0.0837F}, 0.062F, 1.05F},
                {{0.7740F, 0.0655F}, {0.2246F, 0.0528F}, 0.083F, 1.80F},
                {{0.8352F, 0.0454F}, {0.2031F, 0.0293F}, 0.081F, 1.80F}}
        };
        return samples[Rank - 1];
    }

    auto spectrum(const Distances sampled, const float smoothing = 0.0F) const -> Spectrum {
        constexpr float4 smoothed(0.50F, 1.35F, 2.48F, 3.76F);
        const float size = metal::powr(cells.norm.volume(Rank), -1.0F / float(Rank));
        const float deviation = size * (sampled.deviation.x + cells.jitter * sampled.deviation.y);
        const float mean = size * (sampled.mean.x + cells.jitter * sampled.mean.y) - smoothed[Rank - 1] * smoothing * smoothing / size;
        return {mean, deviation * deviation, sampled.width, sampled.falloff};
    }

    [[gnu::always_inline]] auto distance() const -> Dual<N> {
        return at.resolved(spectrum(nearest_samples()), [&]() __attribute__((always_inline)) { return lifted(away(first)); });
    }

    [[gnu::always_inline]] auto second_distance() const -> Dual<N> {
        constexpr metal::array<Distances, 4> samples{
            {{{1.4986F, 0.0007F}, {0.2892F, 0.2104F}, 0.062F, 0.50F},
                {{1.2409F, -0.0033F}, {0.1828F, 0.1295F}, 0.070F, 0.45F},
                {{1.1329F, 0.0213F}, {0.1277F, 0.1025F}, 0.051F, 0.35F},
                {{1.0823F, 0.0340F}, {0.1068F, 0.0761F}, 0.070F, 1.10F}}
        };
        return at.resolved(spectrum(samples[Rank - 1]), [&]() __attribute__((always_inline)) { return lifted(away(other)); });
    }

    // --- [WALLS]

    MEANING("Way out of a cut through solid cells, in whose plane their walls are measured, 0 for cells that lie in a plane") auto outward() const -> metal::vec<float, L> {
        if constexpr (Rank == 3 && At::filtered) {
            return safe_normalize(metal::cross(at.displacement(0).value(), at.displacement(1).value()));
        } else {
            return 0.0F;
        }
    }

    [[gnu::always_inline]] auto wall(const Site beyond, const float nearest, const metal::vec<float, L> normal = 0.0F) const -> Dual<L> {
        constexpr float tolerance = 0x1p-8F;
        const metal::vec<float, L> toward = beyond.from - first.from;
        const float apart = metal::max(metal::length(toward - metal::dot(toward, normal) * normal), tolerance * tolerance);
        const auto met_at = [&](const metal::vec<float, L> point) __attribute__((always_inline)) {
            const float gap = metal::length(point);
            return Dual<L>{gap, gap > tolerance * tolerance ? -point / gap : -toward / apart};
        };
        const auto traced = [&]() __attribute__((always_inline)) {
            constexpr uint steps = 6U;

            struct Contact {
                metal::vec<float, L> point;
                Dual<L> gap;
                float stride;
            };

            const float ahead = order(toward, unit_draws(beyond.words).w);
            const float share = metal::saturate((ahead - beyond.weight + first.weight) / (ahead + order(-toward, unit_draws(first.words).w)));
            const auto gap_at = [&](const metal::vec<float, L> place) __attribute__((always_inline)) { return away(beyond, place) - beyond.weight - (away(first, place) - first.weight); };
            const metal::vec<float, L> crossing = first.from + share * toward;
            const Contact met = fold(Steps<steps>(), Contact{crossing, gap_at(crossing), 1.0F}, [&](const uint, const Contact held) __attribute__((always_inline)) {
                const metal::vec<float, L> outward = safe_normalize(held.gap.slope);
                const metal::vec<float, L> tried = metal::mix(held.point, metal::dot(outward, held.point) * outward, held.stride);
                const Dual<L> missed = gap_at(tried);
                const metal::vec<float, L> point = tried - safe_div(missed.value, metal::length_squared(missed.slope)) * missed.slope;
                const Dual<L> gap = gap_at(point);
                return metal::abs(gap.value) < tolerance && metal::length_squared(point) < metal::length_squared(held.point) ? Contact{point, gap, held.stride}
                                                                                                                             : Contact{held.point, held.gap, 0.5F * held.stride};
            });
            return met_at(met.point);
        };
        const auto cornered = [&]() __attribute__((always_inline)) {
            if constexpr (metal::is_same_v<Norm, Polygon_norm>) {
                const float2 point = cells.norm.crossing(first.from.xy, beyond.from.xy, beyond.weight - first.weight);
                return met_at(lanes_of<L, float>([&](const int axis) { return axis < 2 ? point[axis] : 0.0F; }));
            } else {
                return traced();
            }
        };
        const float lead = beyond.order - first.order;
        return cells.norm.quadratic() ? Dual<L>{0.5F * lead / apart, -toward / apart} : lead < 2.0F * cells.norm.limits(Rank).y * nearest ? by_reference(cornered) : Dual<L>{INFINITY};
    }

    auto within(const float gap) const -> Reach {
        const float span = metal::length(first.from) + gap;
        return {gap + reach(cells.norm.quadratic() ? span * span - first.weight : first.order + gap * cells.norm.limits(Rank).y), metal::max(cells.norm.ball(), 2.0F)};
    }

    [[gnu::always_inline]] auto nearest_wall() const -> Wall {
        return by_reference([&]() __attribute__((always_inline)) -> Wall {
            struct Nearest {
                float gap;
                metal::vec<int, L> beyond;
            };

            const auto bound = [&](const Nearest held) { return within(metal::max(held.gap, 0.0F)); };
            const auto level = [&](const Batch sites) {
                const auto toward = collected<uint(L)>([&](const uint axis) { return sites.from[axis] - first.from[int(axis)]; });
                return 0.5F * (squared_length(sites.from) - sites.weight - first.order) * metal::rsqrt(squared_length(toward));
            };
            const auto halved = [&] { return ranked<1U>(lattice.local, first.offset, level, [&](const float gap) { return bound(Nearest{gap, first.offset}); }).first; };
            const auto walked = [&] {
                return searched(
                    lattice.local,
                    Nearest{INFINITY, first.offset},
                    [&](const Nearest held, const metal::vec<int, L> offset) {
                        const auto met = [&] {
                            const float gap = wall(site(offset), held.gap).value;
                            return gap < held.gap ? Nearest{gap, offset} : held;
                        };
                        return metal::all(offset == first.offset) ? held : met();
                    },
                    bound)
                    .beyond;
            };
            const auto found = cells.norm.quadratic() ? halved() : walked();
            const auto beyond = site(found);
            return {metal::all(found == first.offset) ? Dual<L>(INFINITY) : wall(beyond, INFINITY), beyond};
        });
    }

    auto border_spectrum(const float mean, const float variance) const -> Spectrum {
        constexpr metal::array<float2, 4> samples{{{0.031F, 1.00F}, {0.022F, 0.50F}, {0.030F, 1.10F}, {0.035F, 1.25F}}};
        return {mean, variance, samples[Rank - 1].x, samples[Rank - 1].y};
    }

    auto border_mean() const -> float { return 0.5F * cells.norm.roundness() / float(Rank + 1); }

    [[gnu::always_inline]] auto border() const -> Dual<N> {
        const float mean = border_mean();
        return at.resolved(border_spectrum(mean, mean * mean * float(Rank) / float(Rank + 2)), [&]() __attribute__((always_inline)) { return lifted(max(nearest_wall().gap, 0.0F)); });
    }

    [[gnu::always_inline]] auto face(const Cell_walls walls) const -> Dual<N> {
        constexpr float negligible = 8.0F;
        const auto normal = outward();
        const float spacing = metal::any(normal != 0.0F) ? cut_spacing : 1.0F;
        const float rounding = walls.rounding();
        const float further = 0.5F * walls.width * (1.0F + walls.spread) + negligible * rounding;
        const auto met = searched(
            lattice.local,
            Rounded_least<L>{},
            [&](const Rounded_least<L> held, const metal::vec<int, L> offset) __attribute__((always_inline)) {
                const auto faced = [&]() __attribute__((always_inline)) {
                    const Site beyond = site(offset);
                    const float drawn = unit_draws(pcg(first.words + beyond.words)).x;
                    return held.joined(wall(beyond, INFINITY, normal) * (1.0F / spacing) - 0.5F * walls.width * (1.0F + walls.spread * (2.0F * drawn - 1.0F)), rounding);
                };
                return metal::all(offset == first.offset) ? held : by_reference(faced);
            },
            [&](const Rounded_least<L>& held) { return within((held.least + further) * spacing); });
        return lifted(met.level(rounding));
    }

    [[gnu::always_inline]] auto section(const metal::vec<float, L> origin, const metal::vec<float, L> axis) const -> Section {
#pragma METAL fp math_mode(safe)

        struct Clipped {
            float gap;
            metal::vec<int, L> beyond;
            float2 interval;
            metal::vec<float, L> leaving;
        };

        const Clipped held = searched(
            lattice.local + first.from,
            Clipped{INFINITY, first.offset, float2(-INFINITY, INFINITY), metal::vec<float, L>(0.0F)},
            [&](const Clipped kept, const metal::vec<int, L> offset) {
                const auto clipped = [&] {
                    const Dual<L> gap = wall(site(offset), INFINITY);
                    const float slope = -metal::dot(gap.slope, axis);
                    const float margin = gap.value + metal::dot(gap.slope, first.from + origin);
                    const float2 interval = slope < 0.0F    ? float2(metal::max(kept.interval.x, margin / slope), kept.interval.y)
                                            : slope > 0.0F  ? float2(kept.interval.x, metal::min(kept.interval.y, margin / slope))
                                            : margin < 0.0F ? float2(INFINITY, -INFINITY)
                                                            : kept.interval;
                    const metal::vec<float, L> leaving = interval.y < kept.interval.y ? gap.slope : kept.leaving;
                    return gap.value < kept.gap ? Clipped{gap.value, offset, interval, leaving} : Clipped{kept.gap, kept.beyond, interval, leaving};
                };
                return metal::all(offset == first.offset) ? kept : clipped();
            },
            [&](const Clipped) { return Reach{(1.0F + cells.jitter) * metal::sqrt(float(Rank)), 2.0F}; });
        const auto beyond = site(held.beyond);
        return {{metal::all(held.beyond == first.offset) ? Dual<L>(INFINITY) : wall(beyond, INFINITY), beyond}, held.interval, held.leaving};
    }

    // --- [IDENTITIES]

    auto identity() const -> uint { return first.words.x; }

    auto draws(const uint stream) const -> float4 { return unit_draws(pcg(first.words + stream)); }

    template <typename Read>
    [[gnu::always_inline]] auto per_cell(const float mean, const float variance, const Read read) const -> Dual<N> {
        if constexpr (At::filtered) {
            const Dual<N> seen = at.resolved({mean, variance, level_samples.x, level_samples.y}, [&]() __attribute__((always_inline)) {
                const auto found = nearest_wall();
                const Dual<N> gap = lifted(found.gap);
                const float inside = metal::saturate(0.5F + gap.value / metal::max(metal::length(at.across(gap)), FLT_MIN));
                const float own = read(first);
                const float jump = inside < 1.0F ? own - read(found.beyond) : 0.0F;
                return Dual<N>(own - (1.0F - inside) * jump, 0.0F, metal::matrix<float, N, N>(0.0F), inside * (1.0F - inside) * jump * jump);
            });
            return {seen.value, 0.0F, metal::matrix<float, N, N>(0.0F), seen.variance};
        } else {
            return read(first);
        }
    }

    [[gnu::always_inline]] auto level() const -> Dual<N> {
        return per_cell(0.5F, 1.0F / 12.0F, [](const Site found) { return unit_draws(pcg(found.words)).y; });
    }

    [[gnu::always_inline]] auto radius() const -> Dual<N> {
        constexpr metal::array<float2, 4> samples{{{0.1255F, 0.1431F}, {0.1680F, 0.1066F}, {0.1686F, 0.0878F}, {0.1582F, 0.0764F}}};
        const float2 sampled = cells.jitter * samples[Rank - 1];
        return per_cell(0.5F - sampled.x, sampled.y * sampled.y, [&](const Site middle) {
            const auto apart = [&](const Batch sites) { return squared_length(collected<uint(L)>([&](const uint axis) { return sites.from[axis] - middle.from[int(axis)]; })); };
            return 0.5F * metal::sqrt(ranked<1U>(lattice.local + middle.from, middle.offset, apart, [](const float held) { return Reach{metal::sqrt(held), 2.0F}; }).level.x);
        });
    }

    // --- [BLENDS]

    template <typename T, typename Add>
    [[gnu::always_inline]] auto blended(const float width, const T start, const Add add) const -> T {
        constexpr uint4 rows(1U, 4U, 16U, 64U);
        const float nearest = away(first).value;
        const metal::vec<int, L> low = lanes_of<L, int>([&](const int axis) { return axis < Rank ? int(metal::ceil(lattice.local[axis] - blend_window - 1.0F)) : 0; });
        return fold(Steps<rows[Tail]>(), start, [&](const uint index, const T held) __attribute__((always_inline)) {
            const Batch sites = batch(low + lanes_of<L, int>([&](const int axis) { return axis < Tail ? int(index >> (2U * uint(axis)) & 3U) : 0; }));
            const float4 fade =
                unrolled<0, Rank>(float4(1.0F), [&](const int axis, const float4 product) { return product * smootherstep(metal::saturate(blend_window - metal::abs(sites.from[uint(axis)]))); });
            return add(held, sites, fade * metal::exp((nearest - cells.norm(sites.from, sites.spin)) / metal::max(width, FLT_EPSILON)));
        });
    }

    auto softened(const float width) const -> Softened {
        struct Blend {
            float mass;
            metal::vec<float, L> from;
            float4 draw;
        };

        const Blend sum = blended(width, Blend{0.0F, 0.0F, 0.0F}, [](const Blend held, const Batch& sites, const float4 shares) {
            return Blend{
                held.mass + metal::dot(shares, float4(1.0F)),
                held.from + lanes_of<L, float>([&](const int axis) { return metal::dot(shares, sites.from[uint(axis)]); }),
                unrolled<0, 4>(held.draw, [&](const int lane, const float4 draw) { return draw + shares[lane] * unit_draws(pcg(cell_words(sites.mixed[lane]))); })
            };
        });
        return {away(first).value - metal::log(sum.mass) * width, sum.from / sum.mass, sum.draw / sum.mass};
    }

    [[gnu::always_inline]] auto soft_distance(const float width) const -> Dual<N> {
        return at.resolved(spectrum(nearest_samples(), width), [&]() __attribute__((always_inline)) { return lifted(away(first).value - log(softened_mass(width)) * width); });
    }

    [[gnu::always_inline]] auto softened_mass(const float width) const -> Dual<L> {
        const float rate = 1.0F / metal::max(width, FLT_EPSILON);
        return blended(width, Dual<L>(), [&](const Dual<L> held, const Batch sites, const float4 shares) __attribute__((always_inline)) {
            return unrolled<0, 4>(held, [&](const int lane, const Dual<L> sum) __attribute__((always_inline)) {
                const auto from = lanes_of<L, float>([&](const int axis) { return sites.from[uint(axis)][lane]; });
                const metal::vec<float, L> ramp = metal::saturate(blend_window - metal::abs(from));
                const metal::vec<float, L> bump = ramp * (1.0F - ramp);
                const metal::vec<float, L> inverse = safe_div(metal::vec<float, L>(1.0F), smootherstep(ramp));
                const Dual<L> distance = cells.norm.level(from, sites.spin[lane]);
                const metal::vec<float, L> climb = metal::copysign(30.0F * bump * bump * inverse, from);
                const metal::vec<float, L> steep = climb + rate * distance.slope;
                const auto bend = Dual<L>::diagonal(60.0F * bump * (1.0F - 2.0F * ramp) * inverse - climb * climb) - rate * distance.curvature + Dual<L>::outer(steep, steep);
                return sum + Dual<L>{shares[lane], shares[lane] * steep, shares[lane] * bend};
            });
        });
    }
};

template <int N>
struct Walled_cell {
    Dual<N> face MEANING("Distance to the face of the nearest wall over the spacing, below 0 inside it. Past half the width of the wall it can step");
    Dual<N> covered MEANING("Share of the pixel in walls");
    Dual<N> draw MEANING("Number of the cell, from 0 to 1");
    Dual<N> depth MEANING("Distance to the far wall along the cut axis, in units of its step") = 0.0F;
};

struct Voronoi_section {
    static constexpr constant uint interior = 2U * uint(Euclidean_norm::window(3));
    static constexpr constant uint capacity = interior * interior * interior + 3U * interior * (interior - 1U);

    struct Site {
        packed_float3 from;
        uint draw;
    };

    metal::array<Site, capacity> sites;
    uint count;

    [[gnu::always_inline]] auto added(const float3 from, const uint draw) const -> Voronoi_section {
        Voronoi_section next = *this;
        next.sites[count] = {packed_float3(from), draw};
        next.count = count + 1U;
        return next;
    }

    struct Faces {
        metal::array<uchar, capacity> order;
        metal::array<uchar, capacity> entrance;
        uint count;

        [[gnu::always_inline]] auto added(const uint site, const uint side) const -> Faces {
            Faces next = *this;
            next.order[count] = uchar(site);
            next.entrance[site] = uchar(side + 1U);
            next.count = count + 1U;
            return next;
        }
    };

    template <typename State, typename Accumulate>
    [[gnu::always_inline]] auto integrated(const Place<3, 2, true>& at, const Dual<2>& scale, const State center, const Accumulate add) const -> State {
        const auto steps = at.footprint();
        constexpr uint rows = (capacity + 3U) / 4U;
        metal::array<metal::float3x4, rows> projected{};
        const float3 center_site = sites[0].from;
        each(Steps<capacity>(count), [&](const uint index) {
            const float3 other = sites[index].from;
            const float3 toward = other - center_site;
            const float2 slope = (toward * steps) * scale.value;
            auto& row = projected[index / 4U];
            const uint lane = index % 4U;
            row[0][lane] = slope.x;
            row[1][lane] = slope.y;
            row[2][lane] = 0.5F * metal::dot(toward, center_site + other);
        });
        const auto equation = [&](const uint index) {
            const auto& row = projected[index / 4U];
            const uint lane = index % 4U;
            return float3(row[0][lane], row[1][lane], row[2][lane]);
        };
        const auto plane = [&](const uint site, const uint side) {
            constexpr metal::array<float2, 4> normals{{float2(-1.0F, 0.0F), float2(0.0F, -1.0F), float2(1.0F, 0.0F), float2(0.0F, 1.0F)}};
            return side < count ? equation(side) - equation(site) : float3(normals[side - count], 0.5F);
        };

        struct Exit {
            float4 distance;
            uint4 side;
        };

        const auto following = [&](const uint site, const uint side, const float3 line) __attribute__((always_inline)) {
            const float2 cross(-line.y, line.x);
            const float2 origin = line.xy * (line.z / metal::length_squared(line.xy));
            const float2 room = safe_div(0.5F - origin * metal::sign(cross), metal::abs(cross), float2(INFINITY));
            const uint rim = count + (room.x < room.y ? (cross.x > 0.0F ? 2U : 0U) : (cross.y > 0.0F ? 3U : 1U));
            const float3 base = equation(site);
            const auto clipped = [&](const uint index, const Exit held) {
                const auto& row = projected[index];
                const uint4 candidates = 4U * index + uint4(0U, 1U, 2U, 3U);
                const float4 x = row[0] - base.x;
                const float4 y = row[1] - base.y;
                const float4 speed = x * cross.x + y * cross.y;
                const float4 gap = row[2] - base.z - x * origin.x - y * origin.y;
                const float4 distance = gap / metal::select(float4(1.0F), speed, speed > 0.0F);
                const bool4 closer = (candidates < count) & (candidates != side) & (speed > 0.0F) & (distance < held.distance);
                return Exit{metal::select(held.distance, distance, closer), metal::select(held.side, candidates, closer)};
            };
            const Exit hit = fold(Steps<rows>((count + 3U) / 4U), Exit{float4(metal::min(room.x, room.y)), uint4(rim)}, clipped);
            const float2 pair = metal::min(hit.distance.xy, hit.distance.zw);
            const uint lane = pair.x < pair.y ? 0U : 1U;
            return hit.side[lane + (hit.distance[lane] <= hit.distance[lane + 2U] ? 0U : 2U)];
        };
        const auto segment = [&](const uint site, const uint side, const float2 first, const float2 last) {
            const auto movement = [&]() __attribute__((always_inline)) {
                const float3 toward = float3(sites[side].from) - float3(sites[site].from);
                const float2 normal = toward * steps;
                const float2 middle = 0.5F * (first + last);
                const auto bend = at.at[0].curvature * toward.x + at.at[1].curvature * toward.y + at.at[2].curvature * toward.z;
                const float span = safe_div(wedge(normal, last - first), scale.value * metal::length_squared(normal));
                return -span * (normal + (bend * middle) * scale.value + scale.slope * metal::dot(normal, middle));
            };
            return float3(0.5F * wedge(first, last), side < count ? movement() : float2(0.0F));
        };

        struct Walk {
            State sum;
            Faces faces;
            uint index;
            uint side;
            float2 first;
            float2 last;
            float3 integral;
        };

        const uint outside = count + 4U;
        const auto around = [&](const uint, const Walk& held) __attribute__((always_inline)) {
            const uint site = held.faces.order[held.index];
            const uint entrance = uint(held.faces.entrance[site]) - 1U;
            const bool begin = held.side == outside;
            const uint side = begin ? entrance : held.side;
            const float3 wall = plane(site, side);
            const uint next = following(site, side, wall);
            const float3 corner = metal::cross(wall, plane(site, next));
            const float2 point = -corner.xy / corner.z;
            const Faces faces = side < count && held.faces.entrance[side] == 0U ? held.faces.added(side, site) : held.faces;
            const float3 partial = begin || site == 0U ? float3(0.0F) : held.integral + segment(site, side, held.last, point);
            const auto closed = [&]() __attribute__((always_inline)) {
                const float3 area = partial + segment(site, entrance, point, held.first);
                const State sum = site > 0U && area.x > 0.0F ? add(held.sum, sites[site], Dual<2>(area.x, area.yz)) : held.sum;
                return Walk{sum, faces, held.index + 1U, outside, {}, {}, {}};
            };
            return next == entrance ? closed() : Walk{held.sum, faces, held.index, next, begin ? point : held.first, point, partial};
        };
        const uint entry = following(0U, outside, float3(0.0F, -1.0F, 0.0F));
        const Walk start{center, Faces{}.added(0U, entry), 0U, outside, {}, {}, {}};
        return fold(Steps<6U * capacity - 2U>(6U * count - 2U), start, around, [](const Walk& held) { return held.index < held.faces.count; }).sum;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PROJECTED_CELLS]

template <typename State, typename Accumulate, typename Finish>
static inline auto integrate_cells(const Cellular<Euclidean_norm, Place<3, 2, true>, 2U>& cells, const uint stream, const State center, const Accumulate add, const Finish finish) {
    const auto& at = cells.at;
    const auto x = at.displacement(0);
    const auto y = at.displacement(1);
    const Dual<2> diameter = max(length(x + y), length(x - y));
    const float radius = metal::length(cells.first.from);
    const auto filtered = [&] {
        constexpr float reach = float(Euclidean_norm::window(3));
        const Dual<2> scale = radius + diameter.value > reach ? (reach - cells.lifted(cells.away(cells.first)).without_unresolved_variance()) / diameter : Dual<2>(1.0F);
        const auto steps = at.footprint();
        const auto nearby = [&](const Voronoi_section& held, const int3 offset) __attribute__((always_inline)) {
            const auto found = [&]() __attribute__((always_inline)) {
                const auto site = metal::all(offset == cells.other.offset) ? cells.other : cells.site(offset);
                const float3 toward = site.from - cells.first.from;
                const float2 extent = metal::abs(toward * steps);
                const bool overlaps = metal::dot(toward, cells.first.from + site.from) < scale.value * (extent.x + extent.y);
                return overlaps ? held.added(site.from, mixed_cell(cell_root(stream), as_type<uint3>(site.cell))) : held;
            };
            return metal::all(offset == cells.first.offset) ? held : found();
        };
        const float extent = radius + diameter.value * scale.value;
        const auto section = cells.searched(cells.lattice.local, Voronoi_section{}.added(cells.first.from, 0U), nearby, [&](const Voronoi_section&) { return cells.extent(extent * extent); });
        const auto joined = [&] {
            const float3 other = section.sites[1].from;
            const float3 toward = other - cells.first.from;
            const Dual<2> gap = cells.lifted(Dual<3>(0.5F * metal::dot(toward, cells.first.from + other), -toward));
            const Dual<2> across = abs(at.step(gap, 0)) * scale;
            const Dual<2> down = abs(at.step(gap, 1)) * scale;
            const Dual<2> wide = max(across, down);
            const Dual<2> narrow = min(across, down);
            const Dual<2> tail = max(0.0F, 0.5F * (wide + narrow) - gap);
            const Dual<2> face = tail.value < narrow.value ? tail / narrow : Dual<2>(1.0F);
            const Dual<2> area = tail.value < narrow.value ? 0.5F * face * (tail / wide) : 0.5F - gap / wide;
            const float2 normal = gap.slope / wide.value;
            const auto scatter = Dual<2>::outer(normal, normal) * (face.value * (1.0F - face.value));
            return Dual<2>(area.value, area.slope, area.curvature, area.value * (1.0F - area.value), scatter);
        };
        const auto pair = [&] {
            const Dual<2> area = joined();
            return area.value > 0.0F ? add(center, section.sites[1], area) : center;
        };
        const auto mean = section.count > 2U ? section.integrated(at, scale, center, add) : section.count == 2U ? pair() : center;
        return finish(mean, scale);
    };
    return metal::length(cells.other.from) < radius + diameter.value ? filtered() : finish(center, Dual<2>(1.0F));
}

MEANING("Cells with walls that have a body, which close where they cover all. Each further set stands in the walls of the one before, its cells smaller by the ratio. Solid ones show what the cut "
        "through them opens, whose spacing is then the unit") template <uint Ranked, typename At>
[[gnu::always_inline]] static inline auto walled(
    const Cells<Euclidean_norm, Ranked> cells, const Cell_walls walls, const At at, const uint sets = 0U, const float ratio = 0.5F, const metal::vec<float, At::lanes> axis = 0.0F)
    -> Walled_cell<At::variables> {
    constexpr uint most = 3U;
    constexpr int N = At::variables;
    const float share = walls.share(cells.weight);
    const float closed = metal::smoothstep(0.95F, 1.0F, share);
    const auto standing = [&](const uint index, const Walled_cell<N> held) __attribute__((always_inline)) -> Walled_cell<N> {
        const float size = index > 0U ? metal::powr(ratio, float(index)) : 1.0F;
        const auto place = at.scaled(1.0F / size).branched(index);
        const auto found = cells.nearest()(place);
        const Dual<N> own = found.face(walls);
        const Dual<N> face = index > 0U ? Rounded_least<N>{}.joined(own, walls.rounding()).joined(held.face * (-1.0F / size) - walls.width, walls.rounding()).level(walls.rounding()) : own;
        const float mean = found.border_mean();
        const float middle = mean - 0.5F * walls.width;
        const auto beneath = [&]() __attribute__((always_inline)) {
            const float across = metal::max(metal::length(place.across(face)), FLT_MIN);
            const float inside = 0.5F - face.value / across;
            return face.mapped(metal::saturate(inside), inside > 0.0F && inside < 1.0F ? -1.0F / across : 0.0F);
        };
        const Dual<N> shown = place.resolved(found.border_spectrum(middle, 0.5F * mean * mean), [&]() __attribute__((always_inline)) { return face; }) * size;
        const Dual<N> covered = place.resolved(found.border_spectrum(share, share * (1.0F - share)), beneath) * (1.0F - closed) + closed;
        const Dual<N> draw = place.resolved({0.5F, 1.0F / 12.0F, level_samples.x, level_samples.y}, [&]() __attribute__((always_inline)) { return Dual<N>(unit_draws(pcg(found.first.words)).y); });
        const auto depth = [&] {
            const auto cut = found.section(-found.first.from, axis);
            const auto slope = cut.leaving * safe_div(-1.0F, metal::dot(cut.leaving, axis));
            return metal::isfinite(cut.interval.y) ? max(found.lifted(Dual<At::lanes>(cut.interval.y, slope)) - 0.5F * walls.width, 0.0F) * size : Dual<N>();
        };
        const bool open = index == 0U || shown.value > held.face.value;
        const Dual<N> floor = open && shown.value > 0.0F && metal::any(axis != 0.0F) ? depth() : held.depth;
        const auto nested = [&]() __attribute__((always_inline)) {
            const Dual<N> seen = place.resolved(found.border_spectrum(0.0F, 0.0F), []() __attribute__((always_inline)) { return Dual<N>(1.0F); });
            return Walled_cell<N>{mix(held.face, max(held.face, shown), seen), held.covered * covered, open ? mix(held.draw, draw, seen) : held.draw, mix(held.depth, floor, seen)};
        };
        return index > 0U ? nested() : Walled_cell<N>{shown, covered, draw, floor};
    };
    return fold(Steps<most + 1U>(1U + (ratio > 0.0F ? metal::min(sets, most) : 0U)), Walled_cell<N>{0.0F, 1.0F, 0.0F}, [&](const uint index, const Walled_cell<N> held) __attribute__((always_inline)) {
        return held.covered.value > 0.0F ? standing(index, held) : held;
    });
}
#endif
