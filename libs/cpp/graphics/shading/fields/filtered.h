#pragma once

#ifdef __METAL_VERSION__
#include "data/parameters/parameter.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "repeats.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float unseen_energy = 0x1p-16F;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [FILTERS]

struct Spectrum {
    float mean;
    float variance;
    float width;
    float falloff;
};

struct Blur {
    float width;
    float shoulder;

    auto variance() const -> float { return width * width * (1.0F + 24.0F * shoulder) / 12.0F; }

    template <typename T>
    [[gnu::always_inline]] static auto of(const T x, const T y, const T variance) {
        struct Width {
            T width;
            T shoulder;
        };

        using metal::max;
        using metal::sqrt;
        constexpr float normal = 3.0F;
        constexpr float box = 1.8F;
        const T total = max(12.0F * variance, x * x + y * y);
        const T along = safe_div(x * x, total);
        const T down = safe_div(y * y, total);
        const T kurtosis = normal - (normal - box) * (along * along + down * down);
        const T reach = (5.0F * box + sqrt(box * (25.0F * box - 9.0F * kurtosis))) / kurtosis;
        return Width{sqrt(total / reach), (reach - 1.0F) / 24.0F};
    }

    static auto of(const float2 across, const float variance) -> Blur {
        const auto span = of(across.x, across.y, variance);
        return {span.width, span.shoulder};
    }

    template <typename T>
    auto averaged(const T near, const T far) const -> T {
        return (near * (1.0F - 3.0F * shoulder) + far * shoulder) * (1.0F / width);
    }

    MEANING("Reach to either side of its narrow and of its wide window") auto windows() const -> float2 { return width * float2(0.5F, 1.5F); }
};

template <typename T>
struct Response {
    T level;
    T rate;
    T bend;
    T variance;
    T slope_variance;
    float2 blur_rate = 0.0F;

    template <int N>
    [[gnu::always_inline]] auto applied(const Dual<N>& field, const metal::vec<float, N> widening = 0.0F) const -> Dual<N> {
        const auto hidden = field.scaled_covariance(rate, slope_variance) + Dual<N>::outer(field.slope, field.slope * slope_variance);
        return {level, field.slope * rate + widening, field.curvature * rate + Dual<N>::outer(field.slope, field.slope * bend), variance, hidden};
    }
};

// --- [SAMPLING_DOMAINS]

template <int Rank, int N, bool Filtered = false, bool Tiled = false>
struct Place {
    static constexpr constant int rank = Rank;
    static constexpr constant int lanes = (Rank > 1 ? Rank : 2);
    static constexpr constant int variables = N;
    static constexpr constant bool filtered = Filtered;
    static constexpr constant bool repeats = Tiled;
    Dual_vector<lanes, N> at;
    metal::matrix<float, 2, N> pixel;
    metal::vec<int, lanes> period;
    uint stream;
    uint phase;
    int slant MEANING("Cells the first axis has moved over each time the second comes round") = 0;

    // --- [DOMAINS]

    [[gnu::always_inline]] auto moved(const Dual_vector<lanes, N> next) const -> Place { return {next, pixel, period, stream, phase, slant}; }

    [[gnu::always_inline]] auto branched(const uint index) const -> Place { return {at, pixel, period, branch(stream, index), phase, slant}; }

    [[gnu::always_inline]] auto animated(const uint turns) const -> Place { return {at, pixel, period, stream, phase + turns, slant}; }

    [[gnu::always_inline]] auto tiled(const metal::vec<int, lanes> cells) const -> Place<Rank, N, Filtered, true> { return {at, pixel, cells, stream, phase}; }

    [[gnu::always_inline]] auto closed(const metal::float2x2 sides) const -> Place<Rank, N, Filtered, true> {
        return by_reference([&]() __attribute__((always_inline)) -> Place<Rank, N, Filtered, true> {
            const Lattice_tiling tiling = lattice_tiling(sides);
            const auto laid = Dual_vector<lanes, N>::made(
                [&](const int axis) __attribute__((always_inline)) -> Dual<N> { return axis < 2 ? at[0] * tiling.laid[0][axis] + at[1] * tiling.laid[1][axis] : at[axis]; });
            return {laid, pixel, lanes_of<lanes, int>([&](const int axis) { return axis < 2 ? tiling.period[axis] : period[axis]; }), stream, phase, tiling.slant};
        });
    }

    [[gnu::always_inline]] auto scaled(const metal::vec<float, lanes> frequency) const -> Place {
        if constexpr (Tiled) {
            constexpr float most = 0x1p30F;
            const metal::vec<float, lanes> times = metal::vec<float, lanes>(period) * metal::abs(frequency);
            const auto multiplied = [&]() __attribute__((always_inline)) -> Place {
                return {at * frequency, pixel, metal::vec<int, lanes>(metal::min(times, most)), stream, phase, int(metal::clamp(float(slant) * frequency[0] * metal::sign(frequency[1]), -most, most))};
            };
            const auto fitted = [&]() __attribute__((always_inline)) -> Place {
                const auto cells = lanes_of<lanes, float>([&](const int axis) { return shading_pattern_repeat_count(times[axis]); });
                const auto stretch = lanes_of<lanes, float>([&](const int axis) { return axis < 2 ? 1.0F : safe_div(cells[axis], times[axis], 1.0F); });
                const Place deep{at * (frequency * stretch), pixel, metal::vec<int, lanes>(cells), stream, phase};
                return deep.closed(metal::float2x2(float2(float(period[0]) * frequency[0], 0.0F), float2(float(slant) * frequency[0], float(period[1]) * frequency[1])));
            };
            return metal::all(frequency == metal::rint(frequency)) ? by_reference(multiplied) : by_reference(fitted);
        } else {
            return moved(at * frequency);
        }
    }

    [[gnu::always_inline]] auto repeating(const metal::float2x2 sides, const metal::vec<float, lanes> reach) const -> Place<Rank, N, Filtered, true> {
        const metal::vec<float, lanes> frequency = 1.0F / reach;
        return moved(at * frequency).closed(metal::float2x2(sides[0] * frequency.xy, sides[1] * frequency.xy));
    }

    [[gnu::always_inline]] auto repeating(const float2 span, const metal::vec<float, lanes> reach) const -> Place<Rank, N, Filtered, true> {
        return repeating(metal::float2x2(float2(span.x, 0.0F), float2(0.0F, span.y)), reach);
    }

    // --- [COMPOSITION]

    [[gnu::always_inline]] auto local_place() const -> Place<Rank, lanes, Filtered, Tiled> { return {Dual_vector<lanes, lanes>::variables(at.value()), footprint(), period, stream, phase, slant}; }

    template <typename Generator>
    [[gnu::always_inline]] auto local(const Generator generator) const -> Dual<N> {
        return composed<Rank>(generator(local_place()), at);
    }

    template <typename Lane>
    [[gnu::always_inline]] auto vector(const Lane lane) const -> Dual_vector<lanes, N> {
        return Dual_vector<lanes, N>::made([&](const int axis) __attribute__((always_inline)) { return axis < Rank ? lane(branched(uint(axis))) : Dual<N>(); });
    }

    // --- [FOOTPRINT_FILTERING]

    [[gnu::always_inline]] auto step(const Dual<N>& level, const int side) const -> Dual<N> {
        return Filtered ? Dual<N>(metal::dot(level.slope, pixel[side]), level.curvature * pixel[side]) : Dual<N>();
    }

    [[gnu::always_inline]] auto displacement(const int side) const -> Dual_vector<lanes, N> {
        return by_reference([&]() __attribute__((always_inline)) -> Dual_vector<lanes, N> {
            return Dual_vector<lanes, N>::made([&](const int axis) __attribute__((always_inline)) { return axis < Rank ? step(at[axis], side) : Dual<N>(); });
        });
    }

    auto footprint() const -> metal::matrix<float, 2, lanes> { return {displacement(0).value(), displacement(1).value()}; }

    [[gnu::always_inline]] auto spread(const float width) const {
        return by_reference([&]() __attribute__((always_inline)) {
            struct Attenuation {
                Dual<N> volume;
                Dual<N> frequency;
            };

            const float unit = metal::rsqrt(12.0F * width);
            const auto across = displacement(0) * unit;
            const auto down = displacement(1) * unit;
            const auto trace = length_squared(across) + length_squared(down);
            const auto spanned = [&]() __attribute__((always_inline)) -> Attenuation {
                const Dual<N> area = unrolled<0, Rank>(Dual<N>(), [&](const int first, const Dual<N>& held) __attribute__((always_inline)) {
                    return unrolled<0, Rank>(held, [&](const int second, const Dual<N>& sum) __attribute__((always_inline)) {
                        return first < second ? sum + squared(across[first] * down[second] - across[second] * down[first]) : sum;
                    });
                });
                const Dual<N> determinant = 1.0F + trace + area;
                return {1.0F / sqrt(determinant), (float(Rank) + float(Rank - 1) * trace + float(Rank - 2) * area) / (float(Rank) * determinant)};
            };
            return trace.value < 1.0F / (unseen_energy * unseen_energy) ? spanned() : Attenuation{Dual<N>(), Dual<N>(1.0F)};
        });
    }

    MEANING("What a pixel keeps of a pattern of that spectrum, and what it shows of one too fine for it") [[gnu::always_inline]] auto faded(const Spectrum spectrum) const {
        struct Faded {
            Dual<N> retained;
            Dual<N> mean;
        };

        return by_reference([&]() __attribute__((always_inline)) -> Faded {
            const auto attenuation = spread(spectrum.width);
            const auto kept = attenuation.volume * powr(attenuation.frequency, spectrum.falloff);
            const auto retained = sqrt(kept) * smoothstep(unseen_energy, 2.0F * unseen_energy, kept);
            const float lost = spectrum.variance * (1.0F - retained.value * retained.value);
            const auto shape = unrolled<0, Rank>(metal::matrix<float, N, N>(0.0F), [&](const int axis, const metal::matrix<float, N, N> sum) {
                const auto& coordinate = at[axis];
                return sum + Dual<N>::outer(coordinate.slope, coordinate.slope) + coordinate.slope_covariance;
            });
            return {retained, Dual<N>(spectrum.mean, 0.0F, metal::matrix<float, N, N>(0.0F), lost, shape * (lost * (0.5F + spectrum.falloff / float(Rank)) / spectrum.width))};
        });
    }

    template <typename Evaluate>
    [[gnu::always_inline]] auto resolved(const Spectrum spectrum, const Evaluate evaluate) const -> Dual<N> {
        if constexpr (Filtered) {
            const auto seen = faded(spectrum);
            return seen.retained.value > 0.0F ? seen.mean + seen.retained * (evaluate() - spectrum.mean) : seen.mean;
        } else {
            return evaluate();
        }
    }

    auto across(const Dual<N>& level) const -> float2 { return Filtered ? level.slope * pixel : float2(0.0F); }

    [[gnu::always_inline]] auto filter(const Dual<N>& level) const { return Blur::of(step(level, 0), step(level, 1), Dual<N>(level.variance)); }

    [[gnu::always_inline]] auto blur(const Dual<N>& level) const -> Dual<N> { return filter(level).width; }

    template <typename Profile>
    [[gnu::always_inline]] auto averaged(const Profile profile, const Dual<N>& level) const -> Dual<N> {
        return by_reference([&]() __attribute__((always_inline)) -> Dual<N> {
            const auto span = filter(level);
            const auto seen = profile.averaged(level.value, {span.width.value, span.shoulder.value});
            return seen.applied(level, seen.blur_rate.x * span.width.slope + seen.blur_rate.y * span.shoulder.slope);
        });
    }

    [[gnu::always_inline]] auto magnitude(const Dual<N>& level) const -> Dual<N> {
        return by_reference([&]() __attribute__((always_inline)) -> Dual<N> {
            const float variance = Filtered ? metal::max(level.variance, resolved_variance(across(level))) : 0.0F;
            const auto folded = [&]() __attribute__((always_inline)) {
                const Normal_excess above = Normal_excess::of(level.value, metal::sqrt(variance));
                const float side = 2.0F * above.share - 1.0F;
                const Dual<N> mean = level.mapped(2.0F * above.mean - level.value, side, 2.0F * above.bend);
                return Dual<N>{
                    mean.value,
                    mean.slope,
                    mean.curvature,
                    metal::max(level.value * level.value + variance - mean.value * mean.value, 0.0F),
                    level.slope_covariance + Dual<N>::outer(level.slope, level.slope * (1.0F - side * side))
                };
            };
            return variance > 0.0F ? folded() : abs(level);
        });
    }
};

// --- [DOMAIN_CONSTRUCTION]

template <int Rank, bool Filtered, int L, int N>
[[gnu::always_inline]] static inline auto placed_at(const Dual_vector<L, N>& point, const metal::matrix<float, 2, N> pixel, const uint stream = 0U) -> Place<Rank, N, Filtered> {
    return {point, pixel, metal::vec<int, L>(0), stream, 0U};
}

template <int Rank, bool Filtered, int L>
[[gnu::always_inline]] static inline auto placed_at(const metal::vec<float, L> point, const metal::matrix<float, 2, L> pixel, const uint stream = 0U) -> Place<Rank, L, Filtered> {
    return placed_at<Rank, Filtered>(Dual_vector<L, L>::variables(point), pixel, stream);
}

template <int L, int N>
[[gnu::always_inline]] static inline auto placed(const Dual_vector<L, N>& point, const metal::matrix<float, 2, N> pixel, const uint stream = 0U) -> Place<L, N, true> {
    return placed_at<L, true>(point, pixel, stream);
}

template <int L>
[[gnu::always_inline]] static inline auto placed(const Dual_vector<L, 2>& point, const uint stream = 0U) -> Place<L, 2, true> {
    return placed(point, metal::float2x2(1.0F), stream);
}

template <int N>
[[gnu::always_inline]] static inline auto placed(const Dual<N>& point, const metal::matrix<float, 2, N> pixel) -> Place<1, N, true> {
    return placed_at<1, true>(Dual_vector<2, N>{{{point, Dual<N>()}}}, pixel);
}

template <int L>
[[gnu::always_inline]] static inline auto placed(const metal::vec<float, L> point) -> Place<L, L> {
    return placed_at<L, false>(point, metal::matrix<float, 2, L>(0.0F));
}

[[gnu::always_inline]] static inline auto placed(const float point) -> Place<1, 2> { return placed_at<1, false>(float2(point, 0.0F), metal::float2x2(0.0F)); }

template <int L>
[[gnu::always_inline]] static inline auto placed(const metal::vec<float, L> point, const metal::matrix<float, 2, L> pixel) -> Place<L, L, true> {
    return placed_at<L, true>(point, pixel);
}

[[gnu::always_inline]] static inline auto placed(const float point, const float width) -> Place<1, 2, true> { return placed_at<1, true>(float2(point, 0.0F), metal::float2x2(width)); }

template <int L>
[[gnu::always_inline]] static inline auto placed(const metal::vec<float, L> point, const float width) -> Place<L, L, true> {
    return placed(point, metal::matrix<float, 2, L>(width));
}

template <typename Location>
static inline auto placed(const Location at) -> decltype(placed(at.point, {at.dx, at.dy})) {
    return placed(at.point, {at.dx, at.dy});
}

// --- [PROFILES]

struct Section_moments {
    float height = 0.0F;
    float square = 0.0F;
    float power MEANING("Of the squared slope") = 0.0F;
    float slope = 0.0F;
    float leaning MEANING("Of slope times height") = 0.0F;
    float bend = 0.0F;

    static auto at(const float level, const float rate, const float turning, const float lost) -> Section_moments {
#pragma METAL fp contract(off)
        return {level, level * level + lost * rate * rate, rate * rate + lost * turning * turning, rate, rate * (level + lost * turning), turning};
    }

    friend auto operator+(const Section_moments a, const Section_moments b) -> Section_moments {
        return {a.height + b.height, a.square + b.square, a.power + b.power, a.slope + b.slope, a.leaning + b.leaning, a.bend + b.bend};
    }

    friend auto operator*(const Section_moments a, const float share) -> Section_moments {
        return {a.height * share, a.square * share, a.power * share, a.slope * share, a.leaning * share, a.bend * share};
    }

    MEANING("Of the same section with its heights drawn out") auto stretched(const float factor) const -> Section_moments {
        return {height * factor, square * factor * factor, power * factor * factor, slope * factor, leaning * factor * factor, bend * factor};
    }

    auto response(const float2 blur_rate = 0.0F) const -> Response<float> {
#pragma METAL fp contract(off)
        return {height, slope, bend, metal::fdim(square, height * height), metal::fdim(power, slope * slope), blur_rate};
    }
};

struct Section_window {
    float x;
    float from;
    float to;

    static auto around(const float x, const float2 reach) -> metal::array<Section_window, 2> { return {{{x, -reach.x, reach.x}, {x, -reach.y, reach.y}}}; }
};

struct Section_span {
    float3 sum MEANING("Height, its square and the squared slope, each summed across the window");
    float3 left MEANING("Height, half its square and slope at the left end of the window");
    float3 right MEANING("The same at its right end");

    static auto end(const float height, const float slope) -> float3 { return float3(height, 0.5F * height * height, slope); }

    auto ends() const -> float { return left.x + right.x; }

    auto moments() const -> Section_moments {
        const float3 change = right - left;
        return {sum.x, sum.y, sum.z, change.x, change.y, change.z};
    }
};

struct Alternated_moments {
    Section_moments even MEANING("With every period alike");
    Section_moments turned MEANING("With every other period turned over, its products those of a period as it is and as it is turned");

    friend auto operator+(const Alternated_moments a, const Alternated_moments b) -> Alternated_moments { return {a.even + b.even, a.turned + b.turned}; }

    friend auto operator*(const Alternated_moments a, const float share) -> Alternated_moments { return {a.even * share, a.turned * share}; }

    auto stretched(const float factor) const -> Alternated_moments { return {even.stretched(factor), turned.stretched(factor)}; }
};

struct Alternated_span {
    Section_span even;
    Section_span turned;

    auto moments() const -> Alternated_moments { return {even.moments(), turned.moments()}; }
};

template <size_t Count, typename Read>
[[gnu::always_inline]] static inline auto each_window(const metal::array<Section_window, Count> windows, const Read read) -> metal::array<Section_span, Count> {
    return collected<Count>([&](const uint index) { return windows[index].to > windows[index].from ? read(windows[index]) : Section_span{}; });
}

template <typename Section>
static inline auto section_mean(const Section section, const float x, const Blur blur) -> Response<float> {
    const auto blurred = [&]() -> Response<float> {
        const auto seen = section.over(Section_window::around(x, blur.windows()));
        const Section_span near = seen[0];
        const Section_span far = seen[1];
        const Section_moments mean = blur.averaged(near.moments(), far.moments());
        const float width_rate = 0.5F * blur.averaged(near.ends(), 3.0F * far.ends()) - mean.height / blur.width;
        return mean.response(float2(width_rate, (far.sum.x - 3.0F * near.sum.x) / blur.width));
    };
    return blur.width > section.finest(x) ? blurred() : section.at(x, blur.variance()).response();
}

template <typename Shape>
struct Profile {
    Shape shape;

    auto finest(const float x) const -> float {
        constexpr float resolution = 0x1p-8F;
        return metal::max(resolution * shape.feature(), FLT_EPSILON / resolution * metal::abs(x));
    }

    auto at(const float x, const float lost = 0.0F) const -> Section_moments {
        const float4 met = shape.integral(x);
        return Section_moments::at(met.z, met.w, shape.bend(x), lost);
    }

    template <size_t Count>
    [[gnu::always_inline]] auto over(const metal::array<Section_window, Count> windows) const -> metal::array<Section_span, Count> {
        return each_window(windows, [&](const Section_window window) -> Section_span {
            const float2 reach = window.x + float2(window.from, window.to);
            const float4 left = shape.integral(reach.x);
            const float4 right = shape.integral(reach.y);
            return {float3(right.xy - left.xy, shape.steepness(reach.y) - shape.steepness(reach.x)), Section_span::end(left.z, left.w), Section_span::end(right.z, right.w)};
        });
    }

    auto averaged(const float x, const Blur blur) const -> Response<float> { return section_mean(*this, x, blur); }

    auto operator()(const Dual<2> x) const -> Dual<2> { return placed(0.0F, 1.0F).averaged(*this, x); }

    template <int N>
    [[gnu::always_inline]] auto averaged(const Dual<N>& level) const -> Dual<N> {
        return averaged(level.value, Blur::of(float2(0.0F), level.variance)).applied(level);
    }
};

template <typename Shape>
struct Sampled_section {
    Shape shape MEANING("Gives the height, slope and bend at a place, level beyond the ends it names");

    auto finest(const float) const -> float { return 0x1p-10F; }

    auto at(const float x, const float lost = 0.0F) const -> Section_moments {
        const float2 ends = shape.ends();
        const float3 met = shape(metal::clamp(x, ends.x, ends.y));
        return x < ends.x || x > ends.y ? Section_moments{.height = met.x, .square = met.x * met.x} : Section_moments::at(met.x, met.y, met.z, lost);
    }

    template <size_t Count>
    [[gnu::always_inline]] auto over(const metal::array<Section_window, Count> windows) const -> metal::array<Section_span, Count> {
        return each_window(windows, [&](const Section_window window) -> Section_span {
            constexpr float2 node(0.4305681558F, 0.1699905218F);
            constexpr float2 weight(0.1739274226F, 0.3260725774F);
            const float2 whole = window.x + float2(window.from, window.to);
            const float2 ends = shape.ends();
            const float2 inside = metal::clamp(whole, ends.x, ends.y);
            const float width = inside.y - inside.x;
            const float middle = 0.5F * (inside.x + inside.y);
            const Section_moments left = at(whole.x);
            const Section_moments right = at(whole.y);
            const auto tap = [&](const uint pair, const float side) { return at(middle + side * node[pair] * width) * (weight[pair] * width); };
            const Section_moments held = tap(0U, -1.0F) + tap(0U, 1.0F) + tap(1U, -1.0F) + tap(1U, 1.0F);
            const float2 level = metal::max(float2(metal::min(whole.y, ends.x) - whole.x, whole.y - metal::max(whole.x, ends.y)), 0.0F);
            return {
                float3(held.height + level.x * left.height + level.y * right.height, held.square + level.x * left.square + level.y * right.square, held.power),
                Section_span::end(left.height, left.slope),
                Section_span::end(right.height, right.slope)
            };
        });
    }

    auto averaged(const float x, const Blur blur) const -> Response<float> { return section_mean(*this, x, blur); }

    auto operator()(const Dual<2> x) const -> Dual<2> { return placed(0.0F, 1.0F).averaged(*this, x); }
};

template <typename Shape>
Sampled_section(Shape) -> Sampled_section<Shape>;

template <typename Section>
struct Repeated {
    Section section;
    float period = 1.0F;
    float start = 0.0F;

    static auto side(const float lap) -> float { return 1.0F - 4.0F * metal::fract(0.5F * lap); }

    auto lap(const float x) const -> float { return metal::floor(safe_div(x - start, period)); }

    auto finest(const float x) const -> float { return section.finest(x - lap(x) * period); }

    auto at(const float x, const float lost = 0.0F) const -> Section_moments { return section.at(x - lap(x) * period, lost); }

    auto over(const metal::array<Section_window, 2> windows) const -> metal::array<Section_span, 2> {
        const auto seen = alternated_over(windows);
        return {{seen[0].even, seen[1].even}};
    }

    [[gnu::always_inline]] auto alternated_over(const metal::array<Section_window, 2> windows) const -> metal::array<Alternated_span, 2> {
        struct Laps {
            Section_window opening;
            Section_window closing;
            float crossed;
            float facing;
        };

        const auto lapped = [&](const Section_window window) -> Laps {
            const float own = lap(window.x);
            const float place = window.x - own * period;
            const float first = lap(place + window.from);
            const float crossed = lap(place + window.to) - first;
            const float local = place - first * period;
            const float last = local - crossed * period;
            const bool within = crossed <= 0.0F;
            return {{local, window.from, within ? window.to : start + period - local}, {last, start - last, within ? start - last : window.to}, crossed, side(own + first)};
        };
        const Laps near = lapped(windows[0]);
        const Laps far = lapped(windows[1]);
        const auto parts = section.over(metal::array<Section_window, 4>{{near.opening, near.closing, far.opening, far.closing}});
        const float3 whole = metal::max(near.crossed, far.crossed) > 1.0F ? every() : float3(0.0F);
        const auto joined = [&](const Laps laps, const Section_span opening, const Section_span closing) -> Alternated_span {
            const float beyond = side(laps.crossed);
            const float3 right = laps.crossed > 0.0F ? closing.right : opening.right;
            return {
                {opening.sum + closing.sum + whole * metal::max(laps.crossed - 1.0F, 0.0F), opening.left, right},
                {laps.facing * (opening.sum + closing.sum * beyond - whole * (laps.crossed > 0.0F ? 0.5F * (1.0F + beyond) : 0.0F)), laps.facing * opening.left, laps.facing * beyond * right}
            };
        };
        return {{joined(near, parts[0], parts[1]), joined(far, parts[2], parts[3])}};
    }

    MEANING("Height, its square and the squared slope, each summed across one period") auto every() const -> float3 {
        return section.over(metal::array<Section_window, 1>{{{start, 0.0F, period}}})[0].sum;
    }

    auto alternated(const float x, const Blur blur) const -> Alternated_moments {
        const auto sharp = [&]() -> Alternated_moments {
            const Section_moments own = at(x, blur.variance());
            return {own, own * side(lap(x))};
        };
        const auto blurred = [&]() -> Alternated_moments {
            const auto seen = alternated_over(Section_window::around(x, blur.windows()));
            return blur.averaged(seen[0].moments(), seen[1].moments());
        };
        return blur.width > finest(x) ? blurred() : sharp();
    }

    auto averaged(const float x, const Blur blur) const -> Response<float> {
        constexpr float widest = 0x1p8F;
        return period > 0.0F && blur.width >= widest * period ? whole() : section_mean(*this, x, blur);
    }

    auto operator()(const Dual<2> x) const -> Dual<2> { return placed(0.0F, 1.0F).averaged(*this, x); }

    auto whole() const -> Response<float> {
        const float3 mean = every() / period;
        return {mean.x, 0.0F, 0.0F, metal::fdim(mean.y, mean.x * mean.x), mean.z};
    }
};

struct Step_shape {
    float low;
    float high;

    auto feature() const -> float { return metal::max(metal::abs(high - low), FLT_EPSILON); }

    auto integral(const float x) const -> float4 {
        const float span = metal::copysign(feature(), high - low);
        const float part = (x - low) / span;
        const float t = metal::saturate(part);
        const float squared = t * t;
        const float past = part > 1.0F ? x - low - span : 0.0F;
        return float4(span * squared * t * (1.0F - 0.5F * t) + past,
            span * squared * squared * t * (9.0F / 5.0F - 2.0F * t + 4.0F / 7.0F * squared) + past,
            squared * (3.0F - 2.0F * t),
            6.0F * t * (1.0F - t) / span);
    }

    auto steepness(const float x) const -> float {
        const float span = metal::copysign(feature(), high - low);
        const float t = metal::saturate((x - low) / span);
        return 36.0F / span * t * t * t * (1.0F / 3.0F - 0.5F * t + 0.2F * t * t);
    }

    auto bend(const float x) const -> float {
        const float span = metal::copysign(feature(), high - low);
        const float t = (x - low) / span;
        return t > 0.0F && t < 1.0F ? 6.0F * (1.0F - 2.0F * t) / (span * span) : 0.0F;
    }
};

struct Wave_shape {
    float rise;
    float hold;
    float fall;

    auto feature() const -> float { return metal::max(metal::min(rise, fall), 0x1p-6F); }

    auto integral(const float x) const -> float4 {
        const float2 ramp(rise, fall);
        const float2 inverse = 1.0F / metal::max(ramp, FLT_EPSILON);
        const float2 since = x - float2(0.0F, rise + hold);
        const float2 part = metal::saturate(since * inverse);
        const float2 past = metal::max(since - ramp, 0.0F);
        const float2 area = 0.5F * ramp * part * part + past;
        const float2 energy = ramp * part * part * part / 3.0F + past;
        const float2 active = float2(part > 0.0F && part < 1.0F) * inverse;
        return float4(area.x - area.y, energy.x - 2.0F * area.y + energy.y, part.x - part.y, active.x - active.y);
    }

    auto steepness(const float x) const -> float {
        const float2 inverse = safe_div(float2(1.0F), float2(rise, fall));
        return metal::dot(metal::saturate((x - float2(0.0F, rise + hold)) * inverse), inverse);
    }

    auto bend(const float) const -> float { return 0.0F; }
};

struct Sine_shape {
    auto feature() const -> float { return 1.0F; }

    auto integral(const float x) const -> float4 {
        const float sine = metal::sinpi(2.0F * x);
        const float cosine = metal::cospi(2.0F * x);
        const float turn = 0.5F * M_1_PI_F * sine;
        return float4(0.5F * (x - turn), 0.375F * x - 0.5F * turn + 0.125F * turn * cosine, 0.5F - 0.5F * cosine, M_PI_F * sine);
    }

    auto steepness(const float x) const -> float { return 0.5F * M_PI_F * M_PI_F * x - 0.25F * M_PI_F * metal::sinpi(2.0F * x) * metal::cospi(2.0F * x); }

    auto bend(const float x) const -> float { return 2.0F * M_PI_F * M_PI_F * metal::cospi(2.0F * x); }
};

struct Sigmoid_profile {
    float sharpness;

    auto averaged(const float3 x, const metal::float2x3 across) const -> Response<float3> {
        const float3 center = sharpness * x;
        const auto blur = Blur::of(across[0], across[1], float3(0.0F));
        const float3 width = sharpness * blur.width;
        const float3 variance = resolved_variance(across);
        const bool3 resolved = width > metal::max(0x1p8F * FLT_EPSILON * metal::abs(center), 0x1p-8F);
        const auto sharp = [&] {
            const float3 inverse = metal::rsqrt(1.0F + center * center);
            const float3 rate = sharpness * inverse * inverse * inverse;
            const float3 bend = -3.0F * sharpness * center * rate * inverse * inverse;
            return Response<float3>{center * inverse, rate, bend, variance * rate * rate, variance * bend * bend};
        };
        const auto average = [&](const float3 span) {
            const float3 low = center - 0.5F * span;
            const float3 high = center + 0.5F * span;
            const float3 left = metal::sqrt(1.0F + low * low);
            const float3 right = metal::sqrt(1.0F + high * high);
            const float3 product = left * right;
            const float3 inverse = 1.0F / product;
            const float3 sum = 1.0F / (left + right);
            const float3 difference = 1.0F - low * high;
            const float3 rate = metal::select(product + difference, (4.0F * center * center) / metal::max(product - difference, 1.0F), difference < 0.0F) * inverse * sum;
            const float3 square = inverse * inverse;
            const float3 ends = (left * left + right * right) * square;
            const float3 angle = metal::precise::atan2(span, 1.0F + low * high) / metal::select(float3(1.0F), span, resolved);
            const float3 rational = difference * square;
            const float3 power = 0.25F * (rational * ends - square) + 0.375F * (rational + angle);
            const float3 level = 2.0F * center * sum;
            return Response<float3>{level, rate, -level * inverse * (ends + inverse), metal::fdim(1.0F - level * level, angle), metal::fdim(power, rate * rate)};
        };
        const auto filtered = [&] {
            const float3 span = metal::select(float3(0.0F), width, resolved);
            const auto inner = average(span);
            const auto outer = average(3.0F * span);
            const float3 share = 3.0F * blur.shoulder;
            const auto spread = [&](const float3 a, const float3 b, const float3 delta) { return metal::mix(a, b, share) + share * (1.0F - share) * delta * delta; };
            const float3 rate = sharpness * metal::mix(inner.rate, outer.rate, share);
            const float3 bend = sharpness * sharpness * metal::mix(inner.bend, outer.bend, share);
            const float3 power = spread(inner.variance, outer.variance, outer.level - inner.level);
            const float3 steepness = sharpness * sharpness * spread(inner.slope_variance, outer.slope_variance, outer.rate - inner.rate);
            return Response<float3>{
                metal::mix(inner.level, outer.level, share), rate, bend, metal::select(variance * rate * rate, power, resolved), metal::select(variance * bend * bend, steepness, resolved)
            };
        };
        return metal::any(resolved) ? filtered() : sharp();
    }
};

// --- [FIELDS]

template <typename Body>
struct Field;

template <typename Body>
[[gnu::always_inline]] static inline auto field_of(const Body body) -> Field<Body> {
    return {body};
}

template <typename Body>
struct Field {
    Body body;

    template <int Rank, int N, bool Filtered, bool Tiled>
    [[gnu::always_inline]] auto operator()(const Place<Rank, N, Filtered, Tiled> at) const {
        return body(at);
    }

    template <typename Point, typename... Pixel>
    [[gnu::always_inline]] auto operator()(const Point at, const Pixel... pixel) const {
        return body(placed(at, pixel...));
    }

    template <typename Step>
    [[gnu::always_inline]] auto then(const Step step) const {
        return field_of([held = *this, step](const auto at) __attribute__((always_inline)) { return step(held(at), at); });
    }

    template <typename Move>
    [[gnu::always_inline]] auto over(const Move move) const {
        return field_of([held = *this, move](const auto at) __attribute__((always_inline)) { return held(move(at)); });
    }

    // --- [DOMAINS]

    template <typename Frequency>
    auto scaled(const Frequency frequency) const {
        return over([=](const auto& at) __attribute__((always_inline)) { return at.scaled(frequency); });
    }

    template <typename Offset>
    auto shifted(const Offset offset) const {
        return over([=](const auto& at) __attribute__((always_inline)) { return at.moved(at.at + offset); });
    }

    template <typename Axes>
    auto turned(const Axes axes) const {
        return over([=](const auto& at) __attribute__((always_inline)) { return at.moved(axes * at.at); });
    }

    template <typename Period>
    auto tiled(const Period period) const {
        return over([=](const auto& at) __attribute__((always_inline)) { return at.tiled(period); });
    }

    template <typename Tile, typename Reach>
    auto repeating(const Tile period, const Reach reach) const {
        return over([=](const auto& at) __attribute__((always_inline)) { return at.repeating(period, reach); });
    }

    auto animated(const float turns) const {
        return over([=](const auto& at) __attribute__((always_inline)) { return at.animated(uint(metal::fract(turns) * 0x1p32F)); });
    }

    auto branched(const uint stream) const {
        return over([=](const auto& at) __attribute__((always_inline)) { return at.branched(stream); });
    }

    template <typename Offset>
    auto warped(const Offset offset) const {
        return over([=](const auto& at) __attribute__((always_inline)) { return at.moved(at.at + offset(at)); });
    }

    // --- [PROFILE_MAPPING]

    template <typename Profile>
    auto shaped(const Profile profile) const {
        return then([=](const auto& level, const auto& at) { return at.averaged(profile, level); });
    }

    template <typename Other, typename Mask>
    auto blended(const Other& other, const Mask& mask, const float carried = 0.0F) const {
        const bool same_field = same_instance(*this, other);
        const bool mask_is_left = same_instance(*this, mask);
        const bool mask_is_right = same_instance(other, mask);
        return then([=](const auto& level, const auto& at) __attribute__((always_inline)) {
            const auto combined = [&]() __attribute__((always_inline)) {
                const auto next = other(at);
                const auto& shared_mask = mask_is_left ? level : next;
                return mask_is_left || mask_is_right ? mix(level, next, shared_mask) : mix(level, next, mask(at), carried);
            };
            return same_field ? level : combined();
        });
    }

    template <typename Law>
    [[gnu::always_inline]] auto octaves(const Law law) const {
        return field_of([held = *this, law](const auto at) __attribute__((always_inline)) { return at.local([&](const auto place) __attribute__((always_inline)) { return law(held, place); }); });
    }

    [[gnu::always_inline]] auto vector(const float amount) const {
        return field_of([held = *this, amount](const auto at) __attribute__((always_inline)) { return at.vector(held) * amount; });
    }

    template <typename Other>
    [[gnu::always_inline]] friend auto operator+(const Field& a, const Other& b) {
        return a.joined(b, [](const auto& x, const auto& y) __attribute__((always_inline)) { return x + y; });
    }

    template <typename Other>
    [[gnu::always_inline]] friend auto operator-(const Field& a, const Other& b) {
        return a.joined(b, [](const auto& x, const auto& y) __attribute__((always_inline)) { return x - y; });
    }

    [[gnu::always_inline]] friend auto operator-(const Field& a, const Field& b) {
        return field_of([a, b, same = &a == &b](const auto at) __attribute__((always_inline)) { return same ? decltype(a(at)){} : a(at) - b(at); });
    }

    template <typename Other>
    [[gnu::always_inline]] friend auto operator*(const Field& a, const Other& b) {
        return a.joined(b, [](const auto& x, const auto& y) __attribute__((always_inline)) { return x * y; });
    }

    template <typename Other>
    [[gnu::always_inline]] friend auto added(const Field& a, const Other& b, const float correlation) {
        return a.then([=](const auto& level, const auto& at) __attribute__((always_inline)) { return added(level, b(at), correlation); });
    }

    template <typename Other>
    [[gnu::always_inline]] friend auto multiplied(const Field& a, const Other& b, const float correlation) {
        return a.then([=](const auto& level, const auto& at) __attribute__((always_inline)) { return multiplied(level, b(at), correlation); });
    }

    template <typename Other>
    [[gnu::always_inline]] friend auto min(const Field& a, const Other& b) {
        return a.joined(b, [](const auto& x, const auto& y) __attribute__((always_inline)) { return min(x, y); });
    }

    template <typename Other>
    [[gnu::always_inline]] friend auto max(const Field& a, const Other& b) {
        return a.joined(b, [](const auto& x, const auto& y) __attribute__((always_inline)) { return max(x, y); });
    }

private:
    template <typename Left, typename Right>
    static auto same_instance(const Left& a, const Right& b) -> bool {
        if constexpr (metal::is_same_v<Left, Right>) {
            return &a == &b;
        } else {
            return false;
        }
    }

    template <typename Join>
    [[gnu::always_inline]] auto joined(const float level, const Join join) const {
        return then([=](const auto& held, const auto&) __attribute__((always_inline)) { return join(held, level); });
    }

    template <typename Other, typename Join>
    [[gnu::always_inline]] auto joined(const Field<Other>& other, const Join join) const {
        if constexpr (metal::is_same_v<Other, Body>) {
            return then([other, join, same = this == &other](const auto& held, const auto& at) __attribute__((always_inline)) { return same ? join(held, held) : join(held, other(at)); });
        } else {
            return then([=](const auto& held, const auto& at) __attribute__((always_inline)) { return join(held, other(at)); });
        }
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIELDS]

static inline auto smooth_step(const float low, const float high) -> Profile<Step_shape> { return {{low, high}}; }

static inline auto ramp_form() -> Profile<Wave_shape> { return {{1.0F, 0x1p60F, 1.0F}}; }

template <typename Section>
static inline auto repeated(const Section section, const float period = 1.0F, const float start = 0.0F) -> Repeated<Section> {
    return {section, period, start};
}

static inline auto wave_form(const float rise, const float hold, const float fall) -> Repeated<Profile<Wave_shape>> { return {{{rise, hold, fall}}}; }

static inline auto periodic_coverage(const Dual<2> across, const float pitch, const float width, const metal::float2x2 pixel = metal::float2x2(1.0F)) -> Dual<2> {
    const float share = metal::min(width / pitch, 1.0F);
    return placed_at<1, true>(float2(0.0F), pixel).averaged(wave_form(0.0F, share, 0.0F), across / pitch + 0.5F * share);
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

// --- [LEVELS_OF_A_NORMAL_FIELD]

static inline auto positive_share(const Dual<2> field, const float blend = 0.0F) -> Dual<2> {
    const float power = field.pixel_variance() + blend * blend / 12.0F + FLT_MIN;
    const Normal_excess above = Normal_excess::of(field.value, metal::sqrt(power));
    return above.bend > 0.0F ? field.mapped(above.share, above.bend, -field.value * above.bend / power) : Dual<2>(above.share);
}

static inline auto positive_part(const Dual<2> field) -> Dual<2> {
    const float resolved = resolved_variance(field.slope);
    const float power = field.variance + resolved;
    const auto averaged = [&]() -> Dual<2> {
        const auto [share, mean, bend] = Normal_excess::of(field.value, metal::sqrt(power));
        const float energy = field.value * mean + power * share;
        const Dual<2> kept = field.mapped(mean, share, bend);
        const auto slopes = field.slope_covariance * share + Dual<2>::outer(field.slope, field.slope * (share * (1.0F - share)));
        return {kept.value, kept.slope, kept.curvature, metal::fdim(energy, mean * mean + share * share * resolved), slopes};
    };
    return power > FLT_MIN ? averaged() : max(field, 0.0F);
}

static inline auto patches(const Dual<2> field, const Dual<2> share, const float blend = 0.0F) -> Dual<2> {
    const auto bordered = [&] {
        const Dual<2> quantile = normal_quantile(with<&Dual<2>::value>(share, metal::clamp(share.value, FLT_EPSILON, 1.0F - FLT_EPSILON)));
        return positive_share(field + quantile * metal::sqrt(1.0F + blend * blend / 12.0F), blend);
    };
    return share.value <= 0.0F ? Dual<2>() : share.value >= 1.0F ? Dual<2>(1.0F) : bordered();
}

static inline auto change_across(const float distance, const float wavelength, const float hurst) -> float {
    const float reach = safe_div(2.0F * metal::max(distance, 0.0F), wavelength);
    return reach > 0.0F ? metal::sqrt(2.0F * -expm1(-metal::powr(reach, 2.0F * hurst))) : 0.0F;
}

// --- [DISTRIBUTIONS]

template <int N>
[[gnu::always_inline]] static inline auto ranked(const Dual<N> field) -> Dual<N> {
    const float whole = 1.0F + field.variance;
    const float inverse = metal::rsqrt(whole);
    const float standard = field.value * inverse;
    const float rate = normal_density(standard) * inverse;
    const float hidden = metal::asin(field.variance / whole) / math_tau * metal::exp(-standard * standard * whole / (whole + field.variance));
    return with<&Dual<N>::variance>(field.mapped(normal_survival(-standard), rate, -standard * rate * inverse), hidden);
}

template <int N>
[[gnu::always_inline]] static inline auto uneven(const Dual<N> field, const float deviation) -> Dual<N> {
    const float seen = metal::saturate(1.0F - field.variance);
    const float level = metal::exp(deviation * (field.value - 0.5F * deviation * seen));
    const float hidden = expm1(deviation * deviation * field.variance);
    return with<&Dual<N>::variance>(field.mapped(level, deviation * level, deviation * deviation * level), hidden * level * level);
}

template <int N>
[[gnu::always_inline]] static inline auto skewed(const Dual<N> field, const float skew) -> Dual<N> {
    constexpr float least = 0.01F;
    const auto leaning = [&]() __attribute__((always_inline)) {
        const float side = 2.0F * metal::sinh(metal::asinh(0.5F * skew) / 3.0F);
        const float deviation = metal::copysign(metal::sqrt(log1p(side * side)), side);
        return (uneven(field, deviation) - 1.0F) * (1.0F / side);
    };
    return metal::abs(skew) > least ? leaning() : field;
}

MEANING("Draw from 0 to 1 that neighbors within reach share as far as coherence says, 1 for one draw to all of them") static inline auto correlated_draw(
    const float own, const float2 center, const float2 reach, const float coherence, const float2 period, const uint seed, const float opened = 0.0F) -> float {
    const auto grouped = [&] {
        const Lattice_repeat repeat = Lattice_repeat::fitted(period, reach);
        const Lattice<2> lattice = Lattice<2>::at(center / repeat.pitch, int2(repeat.count));
        const float2 between = metal::saturate((lattice.local - 0.5F) / metal::max(1.0F - opened, FLT_EPSILON) + 0.5F);
        const float2 share = metal::select(smootherstep(between), float2(0.0F), repeat.count == 1.0F);
        const float4 weights = float4(1.0F - share.y, 1.0F - share.y, share.y, share.y) * float4(1.0F - share.x, share.x, 1.0F - share.x, share.x);
        const float4 samples = lanes_of<4, float>([&](const int bit) { return normal_draws(lattice.neighbor<true>(int2(bit & 1, bit >> 1)), seed).x; });
        const float local = metal::dot(weights, samples) / metal::length(weights);
        const float independent = metal::sqrt(metal::max(1.0F - coherence * coherence, 0.0F)) * normal_quantile(own);
        return normal_survival(-(coherence * local + independent));
    };
    return metal::all(reach > 0.0F) && coherence > 0.0F ? grouped() : own;
}

#endif
