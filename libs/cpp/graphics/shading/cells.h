#pragma once

#ifdef __METAL_VERSION__
#include "gradient_noise.h"
#include "numerics/iteration.h"
#include "random/draws.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float cell_window = 3.0F;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [NORMS]

struct Euclidean_norm {
    static constexpr auto quadratic() -> bool { return true; }

    static constexpr auto spans_ball() -> bool { return true; }

    auto roundness() const -> float { return 1.0F; }

    auto limits(const int) const -> float2 { return float2(1.0F); }

    template <int L, typename Number, typename Read>
    auto measure(const Read read, const uint4) const -> Number {
        return sqrt(unrolled<1, L>(squared(read(0)), [&](const int axis, const Number sum) { return sum + squared(read(axis)); }));
    }

    auto volume(const int rank) const -> float;
};

struct Minkowski_norm {
    float exponent = 2.0F;

    auto quadratic() const -> bool { return exponent == 2.0F; }

    auto spans_ball() const -> bool { return exponent <= 2.0F; }

    auto roundness() const -> float { return 1.0F; }

    auto limits(const int rank) const -> float2 { return float2(1.0F, metal::max(metal::powr(float(rank), 1.0F / exponent - 0.5F), 1.0F)); }

    template <int L, typename Number, typename Read>
    auto measure(const Read read, const uint4) const -> Number {
        const auto summed = [&](const auto term) { return unrolled<1, L>(term(abs(read(0))), [&](const int axis, const Number sum) { return sum + term(abs(read(axis))); }); };
        const auto peak = [&] { return unrolled<1, L>(abs(read(0)), [&](const int axis, const Number held) { return max(held, abs(read(axis))); }); };
        const auto powered = [&] {
            const Number whole = powr(summed([this](const Number x) { return powr(x, exponent); }), 1.0F / exponent);
            const auto windowed = [&] {
                const Number kept = max(smootherstep(saturate(cell_window - peak())), FLT_EPSILON);
                return whole + (Number(1.0F) - kept) / kept * ((1.0F - exponent) * metal::powr(float(L), 1.0F / exponent));
            };
            return exponent < 1.0F ? windowed() : whole;
        };
        return exponent == 2.0F ? sqrt(summed([](const Number x) { return squared(x); })) : exponent == 1.0F ? summed([](const Number x) { return x; }) : exponent == INFINITY ? peak() : powered();
    }

    auto volume(const int rank) const -> float {
        const float n = float(rank);
        return metal::exp(n * (M_LN2_F + log_gamma(1.0F + 1.0F / exponent)) - log_gamma(1.0F + n / exponent));
    }
};

inline auto Euclidean_norm::volume(const int rank) const -> float { return Minkowski_norm{}.volume(rank); }

struct Polygon_norm {
    static constexpr constant uint most = 16U;
    float sides;
    float heading;

    auto count() const -> Steps<most> { return Steps<most>(sides); }

    auto normal(const uint side) const -> float2 { return bearing(heading + math_tau * float(side) / sides); }

    auto crossing(const float2 own, const float2 other) const -> float2 {
        struct Contact {
            float2 point;
            bool open;
        };

        return fold(count(), float2(INFINITY), [&](const uint side, const float2 nearest) {
            const float level = metal::dot(normal(side), own);
            const auto facing = [&](const uint against) { return float3(normal(against) - normal(side), metal::dot(normal(against), other) - level); };
            const Contact met = fold(count(), Contact{float2(0.0F), true}, [&](const uint against, const Contact held) {
                const float3 face = facing(against);
                const float width = metal::length_squared(face.xy);
                const auto slid = [&] {
                    const float2 foot = face.xy * (face.z / width);
                    const float2 along = float2(-face.y, face.x);
                    const float2 range = fold(Steps<most>(against), float2(-INFINITY, INFINITY), [&](const uint before, const float2 left) {
                        const float3 limit = facing(before);
                        const float rate = metal::dot(limit.xy, along);
                        const float missing = limit.z - metal::dot(limit.xy, foot);
                        const float place = missing / rate;
                        return metal::abs(rate) > FLT_EPSILON ? (rate > 0.0F ? float2(metal::max(left.x, place), left.y) : float2(left.x, metal::min(left.y, place)))
                               : missing > FLT_EPSILON        ? float2(INFINITY, -INFINITY)
                                                              : left;
                    });
                    return Contact{foot + metal::clamp(0.0F, range.x, range.y) * along, range.x <= range.y};
                };
                const bool kept = !held.open || metal::dot(face.xy, held.point) >= face.z;
                return kept ? held : width > FLT_EPSILON ? slid() : Contact{held.point, false};
            });
            return met.open && metal::length_squared(met.point) < metal::length_squared(nearest) ? met.point : nearest;
        });
    }

    auto quadratic() const -> bool { return false; }

    auto spans_ball() const -> bool { return true; }

    auto roundness() const -> float { return metal::sqrt(metal::sqrt(M_PI_F / volume(2))); }

    auto limits(const int) const -> float2 { return float2(metal::cospi(1.0F / sides), 1.0F); }

    template <int L, typename Number, typename Read>
    auto measure(const Read read, const uint4) const -> Number {
        const auto side = [&](const uint index) {
            const float2 outward = normal(index);
            return read(0) * outward.x + read(1) * outward.y;
        };
        return fold(Steps<most>(sides - 1.0F), side(0U), [&](const uint index, const Number peak) { return max(peak, side(index + 1U)); });
    }

    auto volume(const int) const -> float { return sides * metal::tanpi(1.0F / sides); }
};

template <typename Heading>
struct Elongated_norm {
    float aspect;
    float spread;
    Heading heading;

    auto quadratic() const -> bool { return false; }

    auto spans_ball() const -> bool { return true; }

    auto roundness() const -> float { return 1.0F; }

    auto limits(const int) const -> float2 { return metal::sqrt(float2(metal::min(aspect, 1.0F / aspect), metal::max(aspect, 1.0F / aspect))); }

    template <int L, typename Number, typename Read>
    auto measure(const Read read, const uint4 words) const -> Number {
        const float2 along = bearing(heading(float2(0.0F)) + spread * M_PI_F * (unit_draws(words.wz).x - 0.5F));
        const Number x = read(0) * along.x + read(1) * along.y;
        const Number y = read(1) * along.x - read(0) * along.y;
        return sqrt(unrolled<2, L>(squared(x) * (1.0F / aspect) + squared(y) * aspect, [&](const int axis, const Number sum) { return sum + squared(read(axis)); }));
    }

    auto volume(const int rank) const -> float { return Minkowski_norm{}.volume(rank); }
};

// --- [STATISTICS]

struct Cell_distances {
    float2 mean;
    float2 deviation;
    float width;
    float falloff;
};

constexpr constant metal::array<Cell_distances, 4> nearest_samples{
    {{{0.5014F, 0.0800F}, {0.2892F, 0.1117F}, 0.060F, 1.00F},
        {{0.6771F, 0.0844F}, {0.2528F, 0.0837F}, 0.062F, 1.05F},
        {{0.7740F, 0.0655F}, {0.2246F, 0.0528F}, 0.083F, 1.80F},
        {{0.8352F, 0.0454F}, {0.2031F, 0.0293F}, 0.081F, 1.80F}}
};

constexpr constant metal::array<Cell_distances, 4> second_samples{
    {{{1.4986F, 0.0007F}, {0.2892F, 0.2104F}, 0.062F, 0.50F},
        {{1.2409F, -0.0033F}, {0.1828F, 0.1295F}, 0.070F, 0.45F},
        {{1.1329F, 0.0213F}, {0.1277F, 0.1025F}, 0.051F, 0.35F},
        {{1.0823F, 0.0340F}, {0.1068F, 0.0761F}, 0.070F, 1.10F}}
};

constexpr constant metal::array<float2, 4> border_samples{{{0.031F, 1.00F}, {0.022F, 0.50F}, {0.030F, 1.10F}, {0.035F, 1.25F}}};

constexpr constant float2 level_samples{0.30F, 0.50F};

// --- [CELLS]

template <typename Norm, typename At, uint Ranked>
struct Cellular;

template <typename Norm = Euclidean_norm, uint Ranked = 2U>
struct Cells {
    Norm norm;
    float jitter;
    float weight;

    template <typename At>
    auto operator()(const At at) const -> Cellular<Norm, At, Ranked>;

    auto nearest() const { return Cells<Norm, 1U>{norm, jitter, weight}; }

    template <typename Read>
    auto read(const Read taken) const {
        return field_of([held = *this, taken](const auto at) { return taken(held(at)); });
    }

    auto distance() const {
        return nearest().read([](const auto found) { return found.distance(); });
    }

    auto second() const {
        return read([](const auto found) { return found.second_distance(); });
    }

    auto border() const {
        return nearest().read([](const auto found) { return found.border(); });
    }

    auto levels() const {
        return nearest().read([](const auto found) { return found.level(); });
    }

    auto softened(const float width) const {
        return nearest().read([width](const auto found) { return found.softened(width).distance; });
    }
};

template <int L>
struct Cell_site {
    uint4 words;
    metal::vec<int, L> cell;
    metal::vec<int, L> offset;
    metal::vec<float, L> from;
    float weight;
    float order;
};

template <typename Norm, typename At, uint Ranked>
struct Cellular {
    static constexpr constant int Rank = At::rank;
    static constexpr constant int L = At::lanes;
    static constexpr constant int N = At::variables;

    struct Wall {
        Dual<L> gap;
        Cell_site<L> beyond;
    };

    struct Section {
        Wall wall;
        float2 interval;
    };

    struct Softened {
        Dual<N> distance;
        metal::vec<float, L> from;
        float4 draw;
    };

    Cells<Norm, Ranked> cells;
    At at;
    Lattice<Rank> lattice;
    Cell_site<L> first;
    Cell_site<L> other;

    // --- [SEARCH]

    template <typename Read>
    auto measured(const Read read, const uint4 words) const -> Dual<L> {
        return cells.norm.template measure<Rank, Dual<L>>(read, words);
    }

    auto order(const metal::vec<float, L> from, const uint4 words) const -> float {
        return cells.norm.quadratic() ? metal::length_squared(from) : measured([&](const int axis) { return Dual<L>(from[axis]); }, words).value;
    }

    auto site(const metal::vec<int, L> offset) const -> Cell_site<L> {
        const auto cell = lattice.template neighbor<At::repeats>(offset);
        const uint4 words = hashed(cell, at.stream);
        const float4 draw = unit_draws(words);
        const metal::vec<float, L> placed = lanes_of<L, float>([&](const int axis) { return axis < Rank ? 0.5F + cells.jitter * (draw[axis] - 0.5F) : 0.0F; });
        const metal::vec<float, L> from = metal::vec<float, L>(offset) + placed - lattice.local;
        const float drawn = cells.weight > 0.0F ? cells.weight * unit_draws(pcg(words)).x : 0.0F;
        return {words, cell, offset, from, drawn, order(from, words) - drawn};
    }

    auto reach(const float level) const -> float {
        const float widest = metal::max(level + cells.weight, 0.0F);
        return (cells.norm.quadratic() ? metal::sqrt(widest) : widest) / cells.norm.limits(Rank).x;
    }

    template <uint Widest = 2U * uint(cell_window) + 2U, bool Ball = (Rank > 2), typename T, typename Step, typename Bound>
    auto searched(const metal::vec<float, L> around, const T start, const Step step, const Bound bound) const -> T {
        constexpr uint boxed = Widest * (Rank > 1 ? Widest : 1U) * (Rank > 2 ? Widest : 1U) * (Rank > 3 ? Widest : 1U);
        constexpr uint balled = Rank > 3 ? 1792U : 320U;
        const auto ranked = [](const metal::vec<int, L> lanes) { return lanes_of<L, int>([&](const int axis) { return axis < Rank ? lanes[axis] : 0; }); };
        const metal::vec<int, L> middle = metal::vec<int, L>(metal::floor(around));
        const T inner = neighborhood<Rank>(start, [&](const T held, const metal::vec<int, L> offset) { return step(held, middle + offset); });
        const float radius = metal::clamp(bound(inner), 0.0F, cell_window);
        const float margin = 0.5F * (1.0F - cells.jitter);
        const auto low = ranked(metal::vec<int, L>(metal::ceil(around - radius - 1.0F + margin)));
        const auto high = ranked(metal::vec<int, L>(metal::floor(around + radius - margin)));
        const auto window = Cell_window<L>::between(low, high, Widest);
        const auto outer = [&](const metal::vec<int, L> offset, const T held) { return metal::all(metal::abs(offset - middle) <= 1) ? held : step(held, offset); };
        const auto wider = [&] {
            if constexpr (Ball) {
                struct Row {
                    metal::vec<int, L> corner;
                    uint count;
                };

                constexpr float rounding = 1.0F + 0x1p-12F;
                const auto rows = lanes_of<L, uint>([&](const int axis) { return axis < L - 1 ? window.extent[axis] : 1U; });
                const auto opened = [&](const uint index) {
                    const metal::vec<int, L> corner = low + cell_at(index, rows);
                    const metal::vec<float, L> near = metal::vec<float, L>(corner) + margin - around;
                    const auto apart = metal::max(metal::max(near, -near - cells.jitter), 0.0F);
                    const float left = radius * radius * rounding - (cells.norm.spans_ball() ? metal::length_squared(apart) - apart[L - 1] * apart[L - 1] : 0.0F);
                    const float reached = metal::sqrt(metal::max(left, 0.0F));
                    const int start_at = metal::max(int(metal::ceil(around[L - 1] - reached - 1.0F + margin)), low[L - 1]);
                    const int end_at = metal::min(int(metal::floor(around[L - 1] + reached - margin)), high[L - 1]);
                    return Row{lanes_of<L, int>([&](const int axis) { return axis < L - 1 ? corner[axis] : start_at; }), left < 0.0F ? 0U : uint(metal::clamp(end_at - start_at + 1, 0, int(Widest)))};
                };
                return fold_groups(Steps<balled>(), window.count() / metal::max(window.extent[L - 1], 1U), inner, opened, [&](const Row row, const uint item, const T held) {
                    return outer(lanes_of<L, int>([&](const int axis) { return axis < L - 1 ? row.corner[axis] : row.corner[axis] + int(item); }), held);
                });
            } else {
                return fold(Steps<boxed>(window.count()), inner, [&](const uint index, const T held) { return outer(window[index], held); });
            }
        };
        return metal::any(low < middle - 1 || high > middle + 1) ? wider() : inner;
    }

    // --- [DISTANCES]

    auto lifted(const Dual<L> level) const -> Dual<N> { return composed<Rank>(level, at.at); }

    auto away(const Cell_site<L> found) const -> Dual<L> {
        return measured([&](const int axis) { return found.from[axis] - Dual<L>::variable(0.0F, axis); }, found.words);
    }

    auto spectrum(const Cell_distances sampled) const -> Spectrum {
        const float size = metal::powr(cells.norm.volume(Rank), -1.0F / float(Rank));
        const float deviation = size * (sampled.deviation.x + cells.jitter * sampled.deviation.y);
        return {size * (sampled.mean.x + cells.jitter * sampled.mean.y), deviation * deviation, sampled.width, sampled.falloff};
    }

    auto distance() const -> Dual<N> {
        return at.resolved(spectrum(nearest_samples[Rank - 1]), [&] { return lifted(away(first)); });
    }

    auto second_distance() const -> Dual<N> {
        return at.resolved(spectrum(second_samples[Rank - 1]), [&] { return lifted(away(other)); });
    }

    // --- [WALLS]

    auto wall(const Cell_site<L> beyond, const float nearest) const -> Dual<L> {
        const metal::vec<float, L> toward = beyond.from - first.from;
        const float apart = metal::length(toward);
        constexpr float tolerance = 0x1p-8F;
        const auto met_at = [&](const metal::vec<float, L> point) {
            const float gap = metal::length(point);
            return Dual<L>{gap, gap > tolerance * tolerance ? -point / gap : -toward / apart};
        };
        const auto traced = [&] {
            constexpr uint steps = 6U;

            struct Contact {
                metal::vec<float, L> point;
                Dual<L> gap;
                float stride;
            };

            const float ahead = order(toward, beyond.words);
            const float share = metal::saturate((ahead - beyond.weight + first.weight) / (ahead + order(-toward, first.words)));
            const auto gap_at = [&](const metal::vec<float, L> place) {
                const auto to = [&](const Cell_site<L> end) { return measured([&](const int axis) { return end.from[axis] - place[axis] - Dual<L>::variable(0.0F, axis); }, end.words) - end.weight; };
                return to(beyond) - to(first);
            };
            const metal::vec<float, L> crossing = first.from + share * toward;
            const Contact met = fold(Steps<steps>(), Contact{crossing, gap_at(crossing), 1.0F}, [&](const uint, const Contact held) {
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
        const auto cornered = [&] {
            if constexpr (metal::is_same_v<Norm, Polygon_norm>) {
                const float2 point = cells.norm.crossing(first.from.xy, beyond.from.xy);
                return met_at(lanes_of<L, float>([&](const int axis) { return axis < 2 ? point[axis] : 0.0F; }));
            } else {
                return traced();
            }
        };
        const float lead = beyond.order - first.order;
        return cells.norm.quadratic() ? Dual<L>{0.5F * lead / apart, -toward / apart} : lead < 2.0F * cells.norm.limits(Rank).y * nearest ? cornered() : Dual<L>{INFINITY};
    }

    auto nearest_wall() const -> Wall {
        const auto bound = [&](const Wall held) {
            const float gap = metal::max(held.gap.value, 0.0F);
            const float span = metal::length(first.from) + gap;
            return gap + reach(cells.norm.quadratic() ? span * span - first.weight : first.order + gap * cells.norm.limits(Rank).y);
        };
        return searched(
            lattice.local,
            Wall{INFINITY, first},
            [&](const Wall held, const metal::vec<int, L> offset) {
                const auto met = [&] {
                    const auto beyond = site(offset);
                    const Dual<L> gap = wall(beyond, held.gap.value);
                    return gap.value < held.gap.value ? Wall{gap, beyond} : held;
                };
                return metal::all(offset == first.offset) ? held : met();
            },
            bound);
    }

    auto border() const -> Dual<N> {
        const float mean = 0.5F * cells.norm.roundness() / float(Rank + 1);
        const float2 sampled = border_samples[Rank - 1];
        return at.resolved({mean, mean * mean * float(Rank) / float(Rank + 2), sampled.x, sampled.y}, [&] { return lifted(max(nearest_wall().gap, 0.0F)); });
    }

    auto radius() const -> float {
        const float squared = searched(
            lattice.local + first.from,
            INFINITY,
            [&](const float held, const metal::vec<int, L> offset) { return metal::all(offset == first.offset) ? held : metal::min(held, metal::length_squared(site(offset).from - first.from)); },
            [](const float held) { return metal::sqrt(held); });
        return 0.5F * metal::sqrt(squared);
    }

    auto section(const metal::vec<float, L> origin, const metal::vec<float, L> axis) const -> Section {
#pragma METAL fp math_mode(safe)
        const Section open{{INFINITY, first}, float2(-INFINITY, INFINITY)};
        const float widest = (1.0F + cells.jitter) * metal::sqrt(float(Rank));
        return searched<2U * uint(cell_window) + 2U, false>(
            lattice.local + first.from,
            open,
            [&](const Section held, const metal::vec<int, L> offset) {
                const auto clipped = [&] {
                    const auto beyond = site(offset);
                    const Dual<L> gap = wall(beyond, INFINITY);
                    const float slope = -metal::dot(gap.slope, axis);
                    const float margin = gap.value + metal::dot(gap.slope, first.from + origin);
                    const float2 interval = slope < 0.0F    ? float2(metal::max(held.interval.x, margin / slope), held.interval.y)
                                            : slope > 0.0F  ? float2(held.interval.x, metal::min(held.interval.y, margin / slope))
                                            : margin < 0.0F ? float2(INFINITY, -INFINITY)
                                                            : held.interval;
                    return Section{gap.value < held.wall.gap.value ? Wall{gap, beyond} : held.wall, interval};
                };
                return metal::all(offset == first.offset) ? held : clipped();
            },
            [&](const Section) { return widest; });
    }

    // --- [IDENTITIES]

    auto identity() const -> uint { return first.words.x; }

    auto draws(const uint stream) const -> float4 { return unit_draws(pcg(first.words + stream)); }

    auto level() const -> Dual<N> {
        const auto drawn = [](const Cell_site<L> found) { return unit_draws(pcg(found.words)).y; };
        if constexpr (At::filtered) {
            const Dual<N> seen = at.resolved({0.5F, 1.0F / 12.0F, level_samples.x, level_samples.y}, [&] {
                const auto found = nearest_wall();
                const Dual<N> gap = lifted(found.gap);
                const float inside = metal::saturate(0.5F + gap.value / metal::max(metal::length(at.across(gap)), FLT_MIN));
                const float jump = drawn(first) - drawn(found.beyond);
                return Dual<N>(drawn(found.beyond) + inside * jump, 0.0F, metal::matrix<float, N, N>(0.0F), inside * (1.0F - inside) * jump * jump);
            });
            return {seen.value, 0.0F, metal::matrix<float, N, N>(0.0F), seen.variance};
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

        const float nearest = away(first).value;
        const float rate = 1.0F / metal::max(width, FLT_EPSILON);
        const auto blended = searched<uint(2.0F * window) + 1U, false>(
            lattice.local,
            Blend{0.0F, 0.0F, 0.0F},
            [&](const Blend held, const metal::vec<int, L> offset) {
                const auto found = site(offset);
                const Dual<L> fade =
                    unrolled<0, Rank>(Dual<L>(1.0F), [&](const int axis, const Dual<L> left) { return left * smootherstep(saturate(window - abs(found.from[axis] - Dual<L>::variable(0.0F, axis)))); });
                const Dual<L> share = exp((nearest - away(found)) * rate) * fade;
                return Blend{held.mass + share, held.from + share.value * found.from, held.draw + share.value * unit_draws(pcg(found.words))};
            },
            [=](const Blend) { return window; });
        const float inverse = 1.0F / blended.mass.value;
        return {lifted(nearest - log(blended.mass) * width), blended.from * inverse, blended.draw * inverse};
    }
};

template <int N>
struct Crack {
    Dual<N> border;
    uint identity;
    uint generation;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Norm, uint Ranked>
template <typename At>
auto Cells<Norm, Ranked>::operator()(const At at) const -> Cellular<Norm, At, Ranked> {
    constexpr int L = At::lanes;

    struct Nearest {
        Cell_site<L> first;
        Cell_site<L> other;
    };

    const Cell_site<L> none{uint4(0U), metal::vec<int, L>(0), metal::vec<int, L>(0), metal::vec<float, L>(0.0F), 0.0F, INFINITY};
    const Cellular<Norm, At, Ranked> start{*this, at, Lattice<At::rank>::at(at.at.value(), at.period), none, none};
    const Nearest found = start.searched(
        start.lattice.local,
        Nearest{none, none},
        [&](const Nearest held, const metal::vec<int, L> offset) {
            const auto met = start.site(offset);
            return met.order < held.first.order ? Nearest{met, held.first} : Ranked > 1U && met.order < held.other.order ? Nearest{held.first, met} : held;
        },
        [&](const Nearest held) { return start.reach(Ranked > 1U ? held.other.order : held.first.order); });
    return {*this, at, start.lattice, found.first, found.other};
}

template <typename Norm, uint Ranked, typename At>
static inline auto cracked(const Cells<Norm, Ranked> cells, const At at, const uint generations, const float ratio) -> Crack<At::variables> {
    constexpr uint most = 8U;
    return fold(Steps<most>(generations), Crack<At::variables>{INFINITY, 0U, 0U}, [&](const uint generation, const Crack<At::variables> held) {
        const float frequency = metal::powr(ratio, -float(generation));
        const auto found = cells.nearest()(at.scaled(frequency).branched(held.identity));
        const auto gap = found.border() * (1.0F / frequency);
        const bool nearer = gap.value < held.border.value;
        return Crack<At::variables>{nearer ? gap : held.border, found.identity(), nearer ? generation : held.generation};
    });
}
#endif
