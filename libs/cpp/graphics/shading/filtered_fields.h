#pragma once

#ifdef __METAL_VERSION__
#include "dual.h"
#include "hash.h"
#include "primitives.h"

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

    static auto of(const float2 across, const float variance) -> Blur {
        constexpr float normal = 3.0F;
        constexpr float box = 1.8F;
        const float2 squared = across * across;
        const float total = metal::max(12.0F * variance, squared.x + squared.y);
        const float kurtosis = normal - (normal - box) * safe_div(metal::dot(squared, squared), total * total);
        const float reach = (5.0F * box + metal::sqrt(box * (25.0F * box - 9.0F * kurtosis))) / kurtosis;
        return {metal::sqrt(total / reach), (reach - 1.0F) / 24.0F};
    }

    template <typename Integral>
    auto operator()(const Integral integral, const float x) const {
        const auto near = integral(x + 0.5F * width) - integral(x - 0.5F * width);
        const auto far = integral(x + 1.5F * width) - integral(x - 1.5F * width);
        return ((1.0F - 3.0F * shoulder) * near + shoulder * far) / width;
    }
};

struct Response {
    float level;
    float rate;
    float bend;
    float energy;
    float steepness;
};

// --- [PLACES]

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

    // --- [DOMAINS]

    [[gnu::always_inline]] auto moved(const Dual_vector<lanes, N> next) const -> Place { return {next, pixel, period, stream, phase}; }

    [[gnu::always_inline]] auto branched(const uint index) const -> Place { return {at, pixel, period, branch(stream, index), phase}; }

    [[gnu::always_inline]] auto animated(const uint turns) const -> Place { return {at, pixel, period, stream, phase + turns}; }

    [[gnu::always_inline]] auto tiled(const metal::vec<int, lanes> cells) const -> Place<Rank, N, Filtered, true> { return {at, pixel, cells, stream, phase}; }

    [[gnu::always_inline]] auto scaled(const metal::vec<float, lanes> frequency) const -> Place {
        if constexpr (Tiled) {
            constexpr float exact = 0x1p24F;
            const auto periodic = period > 0;
            const metal::vec<float, lanes> cells = metal::clamp(metal::rint(metal::vec<float, lanes>(period) * metal::abs(frequency)), 1.0F, exact);
            const metal::vec<float, lanes> whole = metal::copysign(cells / metal::vec<float, lanes>(metal::max(period, 1)), frequency);
            return {at * metal::select(frequency, whole, periodic), pixel, metal::select(period, metal::vec<int, lanes>(cells), periodic), stream, phase};
        } else {
            return moved(at * frequency);
        }
    }

    // --- [COMPOSITION]

    [[gnu::always_inline]] auto local_place() const -> Place<Rank, lanes, Filtered, Tiled> { return {Dual_vector<lanes, lanes>::variables(at.value()), footprint(), period, stream, phase}; }

    template <typename Generator>
    auto local(const Generator generator) const -> Dual<N> {
        return composed<Rank>(generator(local_place()), at);
    }

    template <typename Lane>
    [[gnu::always_inline]] auto vector(const Lane lane) const -> Dual_vector<lanes, N> {
        return Dual_vector<lanes, N>::made([&](const int axis) { return axis < Rank ? lane(branched(uint(axis))) : Dual<N>(); });
    }

    // --- [PIXELS]

    auto footprint() const -> metal::matrix<float, 2, lanes> {
        const auto step = [&](const int side) { return lanes_of<lanes, float>([&](const int axis) { return Filtered && axis < Rank ? metal::dot(at[axis].slope, pixel[side]) : 0.0F; }); };
        return {step(0), step(1)};
    }

    auto spread(const float width) const -> float4 {
        const auto steps = footprint();
        const float3 squared = float3(metal::length_squared(steps[0]), metal::length_squared(steps[1]), metal::dot(steps[0], steps[1])) / (12.0F * width);
        return float4(squared, (1.0F + squared.x) * (1.0F + squared.y) - squared.z * squared.z);
    }

    template <typename Evaluate>
    auto resolved(const Spectrum spectrum, const Evaluate evaluate) const -> Dual<N> {
        if constexpr (Filtered) {
            const float4 seen = spread(spectrum.width);
            const float share = metal::saturate(1.0F - (2.0F - (2.0F + seen.x + seen.y) / seen.w) / float(Rank));
            const float kept = metal::rsqrt(seen.w) * metal::powr(share, spectrum.falloff);
            const float lost = spectrum.variance * (1.0F - kept);
            const float steepness = unrolled<0, Rank>(0.0F, [&](const int axis, const float sum) { return sum + metal::length_squared(at[axis].slope) + at[axis].slope_variance; });
            const Dual<N> mean(spectrum.mean, 0.0F, metal::matrix<float, N, N>(0.0F), lost, lost * steepness * (0.5F + spectrum.falloff / float(Rank)) / spectrum.width);
            return kept > unseen_energy ? mean + metal::sqrt(kept) * (evaluate() - spectrum.mean) : mean;
        } else {
            return evaluate();
        }
    }

    auto across(const Dual<N> level) const -> float2 { return Filtered ? level.slope * pixel : float2(0.0F); }

    auto uncertainty(const Dual<N> level) const -> float { return Filtered ? metal::max(level.variance, metal::length_squared(across(level)) / 12.0F) : 0.0F; }

    template <typename Profile>
    auto averaged(const Profile profile, const Dual<N> level) const -> Dual<N> {
        const Response seen = profile.averaged(level.value, Blur::of(across(level), Filtered ? level.variance : 0.0F));
        const Dual<N> kept = level.mapped(seen.level, seen.rate, seen.bend);
        const float steep = metal::length_squared(level.slope);
        return {
            kept.value,
            kept.slope,
            kept.curvature,
            metal::max(seen.energy - seen.level * seen.level, 0.0F),
            metal::max(seen.steepness * (steep + level.slope_variance) - seen.rate * seen.rate * steep, 0.0F)
        };
    }

    auto magnitude(const Dual<N> level) const -> Dual<N> {
        const float variance = uncertainty(level);
        const auto folded = [&] {
            const float deviation = metal::sqrt(variance);
            const float standard = level.value / deviation;
            const float side = 1.0F - 2.0F * normal_survival(standard);
            const float density = M_SQRT1_2_F * M_2_SQRTPI_F * metal::exp(-0.5F * standard * standard);
            const Dual<N> mean = level.mapped(deviation * density + level.value * side, side, density / deviation);
            return Dual<N>{
                mean.value,
                mean.slope,
                mean.curvature,
                metal::max(level.value * level.value + variance - mean.value * mean.value, 0.0F),
                level.slope_variance + (1.0F - side * side) * metal::length_squared(level.slope)
            };
        };
        return variance > 0.0F ? folded() : abs(level);
    }
};

// --- [PLACEMENT]

template <int Rank, bool Filtered, int L>
static inline auto placed_at(const metal::vec<float, L> point, const metal::matrix<float, 2, L> pixel) -> Place<Rank, L, Filtered> {
    return {Dual_vector<L, L>::variables(point), pixel, metal::vec<int, L>(0), 0U, 0U};
}

template <int L>
static inline auto placed(const metal::vec<float, L> point) -> Place<L, L> {
    return placed_at<L, false>(point, metal::matrix<float, 2, L>(0.0F));
}

static inline auto placed(const float point) -> Place<1, 2> { return placed_at<1, false>(float2(point, 0.0F), metal::float2x2(0.0F)); }

template <int L>
static inline auto placed(const metal::vec<float, L> point, const metal::matrix<float, 2, L> pixel) -> Place<L, L, true> {
    return placed_at<L, true>(point, pixel);
}

static inline auto placed(const float point, const float width) -> Place<1, 2, true> { return placed_at<1, true>(float2(point, 0.0F), metal::float2x2(width)); }

template <int L>
static inline auto placed(const metal::vec<float, L> point, const float width) -> Place<L, L, true> {
    return placed(point, metal::matrix<float, 2, L>(width));
}

template <typename Location>
static inline auto placed(const Location at) -> decltype(placed(at.point, {at.dx, at.dy})) {
    return placed(at.point, {at.dx, at.dy});
}

template <int Rank>
static inline auto placed_within(const float4 point, const metal::float2x2 pixel) {
    const auto lanes = [](const float4 wide) { return lanes_of<Place<Rank, 2>::lanes, float>([&](const int axis) { return axis < Rank ? wide[axis] : 0.0F; }); };
    return placed_at<Rank, true>(lanes(point), {lanes(float4(pixel[0], 0.0F, 0.0F)), lanes(float4(pixel[1], 0.0F, 0.0F))});
}

template <typename Then>
[[gnu::always_inline]] static inline auto placed(const float4 point, const int rank, const metal::float2x2 pixel, const Then then) {
    return chosen<1, 2, 3, 4>(metal::max(rank, 1), [&](const auto known) { return then(placed_within<decltype(known)::value>(point, pixel)); });
}

// --- [PROFILES]

template <typename Shape>
struct Profile {
    Shape shape;

    auto averaged(const float x, const Blur blur) const -> Response {
        constexpr float resolution = 0x1p-8F;
        const float finest = metal::max(resolution * shape.feature(), FLT_EPSILON / resolution * metal::abs(x));
        const auto sharp = [&] {
            const float4 at = shape.integral(x);
            return Response{at.z, at.w, (shape.integral(x + finest).w - shape.integral(x - finest).w) / (2.0F * finest), at.z * at.z, at.w * at.w};
        };
        const auto blurred = [&] {
            const float4 mean = blur([&](const float at) { return shape.integral(at); }, x);
            return Response{mean.x, mean.z, mean.w, mean.y, blur([&](const float at) { return shape.steepness(at); }, x)};
        };
        return blur.width > finest ? blurred() : sharp();
    }
};

struct Ramp_shape {
    auto feature() const -> float { return 1.0F; }

    auto integral(const float x) const -> float4 {
        const float t = metal::saturate(x);
        const float past = metal::max(x - 1.0F, 0.0F);
        return float4(0.5F * t * t + past, t * t * t / 3.0F + past, t, float(x > 0.0F && x < 1.0F));
    }

    auto steepness(const float x) const -> float { return metal::saturate(x); }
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
};

struct Wave_shape {
    float rise;
    float hold;
    float fall;

    auto feature() const -> float { return metal::max(metal::min(rise, fall), 0x1p-6F); }

    auto integral(const float x) const -> float4 {
        const float2 ramp(rise, fall);
        const float2 inverse = 1.0F / metal::max(ramp, FLT_EPSILON);
        const float whole = metal::floor(x);
        const float2 since = x - whole - float2(0.0F, rise + hold);
        const float2 part = metal::saturate(since * inverse);
        const float2 past = metal::max(since - ramp, 0.0F);
        const float2 area = 0.5F * ramp * part * part + past;
        const float2 energy = ramp * part * part * part / 3.0F + past;
        const float2 active = float2(part > 0.0F && part < 1.0F) * inverse;
        return float4(area.x - area.y + whole * (0.5F * (rise + fall) + hold), energy.x - 2.0F * area.y + energy.y + whole * ((rise + fall) / 3.0F + hold), part.x - part.y, active.x - active.y);
    }

    auto steepness(const float x) const -> float {
        const float whole = metal::floor(x);
        const float2 inverse = 1.0F / metal::max(float2(rise, fall), feature());
        return metal::dot(metal::saturate((x - whole - float2(0.0F, rise + hold)) * inverse) + whole, inverse);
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
};

struct Sigmoid_shape {
    float sharpness;

    auto feature() const -> float { return 1.0F / sharpness; }

    auto integral(const float x) const -> float4 {
        const float ramp = sharpness * x;
        const float root = metal::sqrt(1.0F + ramp * ramp);
        return float4(root / sharpness, x - metal::atan(ramp) / sharpness, ramp / root, sharpness / (root * root * root));
    }

    auto steepness(const float x) const -> float {
        const float ramp = sharpness * x;
        const float inverse = 1.0F / (1.0F + ramp * ramp);
        return sharpness * (0.25F * ramp * inverse * inverse + 0.375F * (ramp * inverse + metal::atan(ramp)));
    }
};

// --- [FIELDS]

template <typename Body>
struct Field;

template <typename Body>
static inline auto field_of(const Body body) -> Field<Body>;

template <typename Body>
struct Field {
    Body body;

    template <int Rank, int N, bool Filtered, bool Tiled>
    [[gnu::always_inline]] auto operator()(const Place<Rank, N, Filtered, Tiled> at) const {
        return body(at);
    }

    template <typename Point>
    [[gnu::always_inline]] auto operator()(const Point at) const {
        return body(placed(at));
    }

    template <typename Point, typename Pixel>
    [[gnu::always_inline]] auto operator()(const Point at, const Pixel pixel) const {
        return body(placed(at, pixel));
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
        return over([=](const auto at) { return at.scaled(frequency); });
    }

    template <typename Offset>
    auto shifted(const Offset offset) const {
        return over([=](const auto at) { return at.moved(at.at + offset); });
    }

    template <typename Axes>
    auto turned(const Axes axes) const {
        return over([=](const auto at) { return at.moved(axes * at.at); });
    }

    template <typename Period>
    auto tiled(const Period period) const {
        return over([=](const auto at) { return at.tiled(period); });
    }

    auto animated(const float turns) const {
        return over([=](const auto at) { return at.animated(uint(metal::fract(turns) * 0x1p32F)); });
    }

    auto branched(const uint stream) const {
        return over([=](const auto at) { return at.branched(stream); });
    }

    template <typename Offset>
    auto warped(const Offset offset) const {
        return over([=](const auto at) { return at.moved(at.at + offset(at)); });
    }

    // --- [LEVELS]

    template <typename Profile>
    auto shaped(const Profile profile) const {
        return then([=](const auto level, const auto at) { return at.averaged(profile, level); });
    }

    template <typename Other, typename Mask>
    auto blended(const Other other, const Mask mask) const {
        return then([=](const auto level, const auto at) { return mix(level, other(at), mask(at)); });
    }

    template <typename Law>
    [[gnu::always_inline]] auto octaves(const Law law) const {
        return field_of([held = *this, law](const auto at) __attribute__((always_inline)) { return at.local([&](const auto place) __attribute__((always_inline)) { return law(held, place); }); });
    }

    [[gnu::always_inline]] auto vector(const float amount) const {
        return field_of([held = *this, amount](const auto at) __attribute__((always_inline)) { return at.vector(held) * amount; });
    }

    template <typename Other>
    friend auto operator+(const Field a, const Other b) {
        return a.then([=](const auto level, const auto at) { return level + valued(b, at); });
    }

    template <typename Other>
    friend auto operator-(const Field a, const Other b) {
        return a.then([=](const auto level, const auto at) { return level - valued(b, at); });
    }

    template <typename Other>
    friend auto operator*(const Field a, const Other b) {
        return a.then([=](const auto level, const auto at) { return level * valued(b, at); });
    }

    template <typename Other>
    friend auto min(const Field a, const Other b) {
        return a.then([=](const auto level, const auto at) { return min(level, valued(b, at)); });
    }

    template <typename Other>
    friend auto max(const Field a, const Other b) {
        return a.then([=](const auto level, const auto at) { return max(level, valued(b, at)); });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIELDS]

template <typename Body>
static inline auto field_of(const Body body) -> Field<Body> {
    return {body};
}

template <typename At>
static inline auto valued(const float level, const At) -> float {
    return level;
}

template <typename Body, typename At>
static inline auto valued(const Field<Body> field, const At at) {
    return field(at);
}

static inline auto smooth_step(const float low, const float high) -> Profile<Step_shape> { return {{low, high}}; }

static inline auto wave_form(const float rise, const float hold, const float fall) -> Profile<Wave_shape> { return {{rise, hold, fall}}; }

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
