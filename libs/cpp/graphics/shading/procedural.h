#pragma once

#ifdef __METAL_VERSION__
#include "dual.h"
#include "hash.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float noise_deviation = 0.28F;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ITERATION]

template <int From, int To, typename T, typename Step>
[[gnu::always_inline]] static inline auto unrolled(const T held, const Step step) -> T {
    if constexpr (From < To) {
        return unrolled<From + 1, To>(step(From, held), step);
    } else {
        return held;
    }
}

template <typename T, typename Lane, int... Axis>
[[gnu::always_inline]] static inline auto lanes_of(const Lane lane, metal::integer_sequence<int, Axis...>) -> metal::vec<T, sizeof...(Axis)> { return {T(lane(Axis))...}; }

template <int L, typename T, typename Lane>
[[gnu::always_inline]] static inline auto lanes_of(const Lane lane) -> metal::vec<T, L> { return lanes_of<T>(lane, metal::make_integer_sequence<int, L>{}); }

// --- [NUMBERS]

template <int L, int N>
struct Dual_vector {
    metal::array<Dual<N>, L> lanes;

    auto operator[](const int axis) const -> Dual<N> { return lanes[uint(axis)]; }

    template <typename Lane, int... Axis>
    [[gnu::always_inline]] static auto made(const Lane lane, metal::integer_sequence<int, Axis...>) -> Dual_vector { return {{{lane(Axis)...}}}; }

    template <typename Lane>
    [[gnu::always_inline]] static auto made(const Lane lane) -> Dual_vector { return made(lane, metal::make_integer_sequence<int, L>{}); }

    auto value() const -> metal::vec<float, L> { return lanes_of<L, float>([&](const int axis) { return lanes[uint(axis)].value; }); }

    auto toward(const metal::vec<float, N> step) const -> metal::vec<float, L> { return lanes_of<L, float>([&](const int axis) { return metal::dot(lanes[uint(axis)].slope, step); }); }

    friend auto operator+(const Dual_vector a, const Dual_vector b) -> Dual_vector { return made([&](const int axis) { return a[axis] + b[axis]; }); }

    friend auto operator+(const Dual_vector a, const metal::vec<float, L> b) -> Dual_vector { return made([&](const int axis) { return a[axis] + b[axis]; }); }

    friend auto operator-(const Dual_vector a, const metal::vec<float, L> b) -> Dual_vector { return a + -b; }

    friend auto operator*(const Dual_vector a, const Dual<N> b) -> Dual_vector { return made([&](const int axis) { return a[axis] * b; }); }

    friend auto operator*(const Dual_vector a, const float b) -> Dual_vector { return made([&](const int axis) { return a[axis] * b; }); }

    friend auto operator*(const Dual_vector a, const metal::vec<float, L> b) -> Dual_vector { return made([&](const int axis) { return a[axis] * b[axis]; }); }

    friend auto operator*(const metal::matrix<float, L, L> turn, const Dual_vector a) -> Dual_vector { return made([&](const int row) { return dot(a, lanes_of<L, float>([&](const int axis) { return turn[axis][row]; })); }); }

    template <typename Other>
    friend auto dot(const Dual_vector a, const Other b) -> Dual<N> { return unrolled<0, L>(Dual<N>(), [&](const int axis, const Dual<N> sum) { return sum + a[axis] * b[axis]; }); }

    friend auto length(const Dual_vector a) -> Dual<N> { return sqrt(dot(a, a)); }
};

// --- [FILTERS]

struct Spectrum {
    float mean;
    float variance;
    float slope_energy;
    float width;
    float falloff;
};

struct Pixel_response {
    float value;
    float lost;
};

struct Blur {
    float width;
    float shoulder;

    static auto of(const float linear, const float variance) -> Blur {
        constexpr float normal_shoulder = 0.162381F;
        const float total = linear / 12.0F + variance;
        const float shoulder = normal_shoulder * safe_div(variance, total);
        return {metal::sqrt(12.0F * total / (1.0F + 24.0F * shoulder)), shoulder};
    }

    template <typename Integral>
    auto operator()(const Integral integral, const float x) const {
        const auto near = integral(x + 0.5F * width) - integral(x - 0.5F * width);
        const auto far = integral(x + 1.5F * width) - integral(x - 1.5F * width);
        return ((1.0F - 3.0F * shoulder) * near + shoulder * far) / width;
    }
};

// --- [PLACES]

template <int Rank, int N, bool Filtered = false, bool Tiled = false>
struct Place {
    static constexpr constant int rank = Rank;
    static constexpr constant int lanes = (Rank > 1 ? Rank : 2);
    static constexpr constant bool filtered = Filtered;
    static constexpr constant bool repeats = Tiled;
    Dual_vector<lanes, N> at;
    metal::matrix<float, 2, N> pixel;
    metal::vec<int, lanes> period;
    uint stream;
    uint phase;

    auto moved(const Dual_vector<lanes, N> next) const -> Place { return {next, pixel, period, stream, phase}; }

    auto branched(const uint index) const -> Place { return {at, pixel, period, branch(stream, index), phase}; }

    auto animated(const uint turns) const -> Place { return {at, pixel, period, stream, phase + turns}; }

    auto tiled(const metal::vec<int, lanes> cells) const -> Place<Rank, N, Filtered, true> { return {at, pixel, cells, stream, phase}; }

    auto scaled(const metal::vec<float, lanes> frequency) const -> Place {
        if constexpr (Tiled) {
            const metal::vec<float, lanes> cells = metal::max(metal::rint(metal::vec<float, lanes>(period) * frequency), 1.0F);
            const auto periodic = period > 0;
            return {at * metal::select(frequency, cells / metal::vec<float, lanes>(metal::max(period, 1)), periodic), pixel, metal::select(period, metal::vec<int, lanes>(cells), periodic), stream, phase};
        } else {
            return moved(at * frequency);
        }
    }

    auto footprint() const -> metal::matrix<float, 2, lanes> {
        if constexpr (Filtered) {
            return {at.toward(pixel[0]), at.toward(pixel[1])};
        } else {
            return metal::matrix<float, 2, lanes>(0.0F);
        }
    }

    auto response(const Spectrum spectrum) const -> Pixel_response {
        const auto steps = footprint();
        const float3 spread = float3(metal::length_squared(steps[0]), metal::length_squared(steps[1]), metal::dot(steps[0], steps[1])) / (12.0F * spectrum.width);
        const float area = (1.0F + spread.x) * (1.0F + spread.y) - spread.z * spread.z;
        const float share = 1.0F - (2.0F - (2.0F + spread.x + spread.y) / area) / float(Rank);
        const float kept = metal::rsqrt(area) * metal::powr(share, spectrum.falloff);
        return {metal::sqrt(kept), 1.0F - kept};
    }

    auto resolved(const Dual<N> level, const Spectrum spectrum) const -> Dual<N> {
        if constexpr (Filtered) {
            const Pixel_response seen = response(spectrum);
            const float stretch = unrolled<0, Rank>(0.0F, [&](const int axis, const float sum) { return sum + metal::length_squared(at[axis].slope); }) / float(Rank);
            return spectrum.mean + seen.value * (level - spectrum.mean) + Dual<N>(0.0F, 0.0F, metal::matrix<float, N, N>(0.0F), spectrum.variance * seen.lost, spectrum.slope_energy * stretch * seen.lost);
        } else {
            return level;
        }
    }

    auto ramp(const Dual<N> level) const -> float { return Filtered ? metal::length_squared(level.slope * pixel) : 0.0F; }

    template <typename Profile>
    auto averaged(const Profile profile, const Dual<N> level) const -> Dual<N> {
        const float4 seen = profile.averaged(level.value, Blur::of(ramp(level), Filtered ? level.variance : 0.0F));
        const Dual<N> kept = level.mapped(seen.x, seen.y, seen.z);
        return {kept.value, kept.slope, kept.curvature, metal::max(seen.w - seen.x * seen.x, 0.0F), kept.slope_variance};
    }

    auto magnitude(const Dual<N> level) const -> Dual<N> {
        const float spread = metal::sqrt(level.variance + ramp(level) / 12.0F);
        const auto folded = [&] {
            const float standard = level.value / spread;
            const float side = 1.0F - 2.0F * normal_survival(standard);
            const float density = M_SQRT1_2_F * M_2_SQRTPI_F * metal::exp(-0.5F * standard * standard);
            const Dual<N> mean = level.mapped(spread * density + level.value * side, side, density / spread);
            return Dual<N>{mean.value, mean.slope, mean.curvature, metal::max(level.value * level.value + level.variance - mean.value * mean.value, 0.0F), mean.slope_variance};
        };
        if constexpr (Filtered) {
            return spread > 0.0F ? folded() : abs(level);
        } else {
            return abs(level);
        }
    }

    auto local_place() const -> Place<Rank, lanes, Filtered, Tiled> {
        const auto free = Dual_vector<lanes, lanes>::made([&](const int axis) { return Dual<lanes>::variable(at[axis].value, axis); });
        return {free, footprint(), period, stream, phase};
    }

    template <typename Generator>
    auto local(const Generator generator) const -> Dual<N> { return composed(generator(local_place()), at); }

    template <typename Lane>
    auto vector(const Lane lane) const -> Dual_vector<lanes, N> { return Dual_vector<lanes, N>::made([&](const int axis) { return axis < Rank ? lane(branched(uint(axis))) : Dual<N>(); }); }
};

template <int Rank, int L, bool Filtered>
static inline auto placed_at(const metal::vec<float, L> point, const metal::matrix<float, 2, L> pixel) -> Place<Rank, L, Filtered> {
    return {Dual_vector<L, L>::made([&](const int axis) { return Dual<L>::variable(point[axis], axis); }), pixel, metal::vec<int, L>(0), 0U, 0U};
}

template <int L>
static inline auto placed(const metal::vec<float, L> point) -> Place<L, L> { return placed_at<L, L, false>(point, metal::matrix<float, 2, L>(0.0F)); }

static inline auto placed(const float point) -> Place<1, 2> { return placed_at<1, 2, false>(float2(point, 0.0F), metal::float2x2(0.0F)); }

template <int L>
static inline auto placed(const metal::vec<float, L> point, const metal::matrix<float, 2, L> pixel) -> Place<L, L, true> { return placed_at<L, L, true>(point, pixel); }

static inline auto placed(const float point, const float width) -> Place<1, 2, true> { return placed_at<1, 2, true>(float2(point, 0.0F), metal::float2x2(float2(width, 0.0F), float2(0.0F))); }

template <int L>
static inline auto placed(const metal::vec<float, L> point, const float width) -> Place<L, L, true> {
    const auto step = [&](const int side) { return lanes_of<L, float>([&](const int axis) { return axis == side ? width : 0.0F; }); };
    return placed_at<L, L, true>(point, metal::matrix<float, 2, L>(step(0), step(1)));
}

// --- [PROFILES]

template <typename Location>
static inline auto placed(const Location at) -> decltype(placed(at.point, {at.dx, at.dy})) { return placed(at.point, {at.dx, at.dy}); }

template <typename Shape>
struct Profile {
    Shape shape;

    auto averaged(const float x, const Blur blur) const -> float4 {
        const auto sharp = [&] {
            const float4 at = shape.integral(x);
            return float4(at.z, at.w, 0.0F, at.z * at.z);
        };
        return blur.width > shape.finest() ? blur([&](const float at) { return shape.integral(at).xzwy; }, x) : sharp();
    }
};

struct Step_shape {
    float low;
    float high;

    auto finest() const -> float { return 0x1p-8F * metal::max(metal::abs(high - low), FLT_EPSILON); }

    auto integral(const float x) const -> float4 {
        const float span = metal::copysign(metal::max(metal::abs(high - low), FLT_EPSILON), high - low);
        const float u = metal::clamp((x - low) / span, -0x1p16F, 0x1p16F);
        const float t = metal::saturate(u);
        const float beyond = metal::max(u - 1.0F, 0.0F);
        const float squared = t * t;
        return float4(span * (squared * t * (1.0F - 0.5F * t) + beyond), span * (squared * squared * t * (9.0F / 5.0F - 2.0F * t + 4.0F / 7.0F * squared) + beyond), squared * (3.0F - 2.0F * t), 6.0F * t * (1.0F - t) / span);
    }
};

struct Wave_shape {
    float rise;
    float hold;
    float fall;

    auto finest() const -> float { return 0x1p-8F * metal::max(metal::min(rise, fall), 0x1p-6F); }

    auto integral(const float x) const -> float4 {
        const float whole = metal::floor(x);
        const float t = x - whole;
        const float down = rise + hold;
        const float2 part = metal::saturate(float2(t, t - down) / metal::max(float2(rise, fall), FLT_EPSILON));
        const float2 past = metal::max(float2(t, t - down) - float2(rise, fall), 0.0F);
        const float2 area = 0.5F * float2(rise, fall) * part * part + past;
        const float2 energy = float2(rise, fall) * part * part * part / 3.0F + past;
        const float2 active = float2(part > 0.0F && part < 1.0F) / metal::max(float2(rise, fall), FLT_EPSILON);
        const float full = 0.5F * (rise + fall) + hold;
        const float squared = (rise + fall) / 3.0F + hold;
        return float4(area.x - area.y + whole * full, energy.x - 2.0F * area.y + energy.y + whole * squared, part.x - part.y, active.x - active.y);
    }
};

struct Sine_shape {
    auto finest() const -> float { return 0x1p-8F; }

    auto integral(const float x) const -> float4 {
        const float sine = metal::sinpi(2.0F * x);
        const float cosine = metal::cospi(2.0F * x);
        const float turn = 0.5F * M_1_PI_F * sine;
        return float4(0.5F * (x - turn), 0.375F * x - 0.5F * turn + 0.125F * turn * cosine, 0.5F - 0.5F * cosine, M_PI_F * sine);
    }
};

struct Sigmoid_shape {
    float sharpness;

    auto finest() const -> float { return 0x1p-8F / sharpness; }

    auto integral(const float x) const -> float4 {
        const float ramp = sharpness * x;
        const float root = metal::sqrt(1.0F + ramp * ramp);
        return float4(root / sharpness, x - metal::atan(ramp) / sharpness, ramp / root, sharpness / (root * root * root));
    }
};

static inline auto smooth_step(const float low, const float high) -> Profile<Step_shape> { return {{low, high}}; }

static inline auto wave_form(const float rise, const float hold, const float fall) -> Profile<Wave_shape> { return {{rise, hold, fall}}; }

// --- [FIELDS]

template <typename Body>
struct Field;

template <typename Body>
static inline auto field_of(const Body body) -> Field<Body>;

template <typename Body>
struct Field {
    Body body;

    template <int Rank, int N, bool Filtered, bool Tiled>
    [[gnu::always_inline]] auto operator()(const Place<Rank, N, Filtered, Tiled> at) const { return body(at); }

    template <typename Point>
    [[gnu::always_inline]] auto operator()(const Point at) const { return body(placed(at)); }

    template <typename Point, typename Pixel>
    [[gnu::always_inline]] auto operator()(const Point at, const Pixel pixel) const { return body(placed(at, pixel)); }

    template <typename Step>
    auto then(const Step step) const { return field_of([held = *this, step](const auto at) { return step(held(at), at); }); }

    template <typename Move>
    auto over(const Move move) const { return field_of([held = *this, move](const auto at) { return held(move(at)); }); }

    // --- [DOMAINS]

    template <typename Frequency>
    auto scaled(const Frequency frequency) const { return over([=](const auto at) { return at.scaled(frequency); }); }

    template <typename Offset>
    auto shifted(const Offset offset) const { return over([=](const auto at) { return at.moved(at.at + offset); }); }

    template <typename Axes>
    auto turned(const Axes axes) const { return over([=](const auto at) { return at.moved(axes * at.at); }); }

    template <typename Period>
    auto tiled(const Period period) const { return over([=](const auto at) { return at.tiled(period); }); }

    auto animated(const float turns) const { return over([=](const auto at) { return at.animated(uint(metal::fract(turns) * 0x1p32F)); }); }

    auto branched(const uint stream) const { return over([=](const auto at) { return at.branched(stream); }); }

    template <typename Offset>
    auto warped(const Offset offset) const { return over([=](const auto at) { return at.moved(at.at + offset(at)); }); }

    // --- [LEVELS]

    template <typename Profile>
    auto shaped(const Profile profile) const { return then([=](const auto level, const auto at) { return at.averaged(profile, level); }); }

    template <typename Other, typename Mask>
    auto blended(const Other other, const Mask mask) const { return then([=](const auto level, const auto at) { return mix(level, other(at), mask(at)); }); }

    template <typename Law>
    auto octaves(const Law cascade) const { return field_of([held = *this, cascade](const auto at) { return at.local([&](const auto place) { return cascaded(held, place, cascade); }); }); }

    auto vector(const float amount) const {
        return field_of([held = *this, amount](const auto at) {
            const auto drawn = at.vector(held);
            return drawn * amount;
        });
    }

    template <typename Other>
    friend auto operator+(const Field a, const Other b) { return field_of([=](const auto at) { return a(at) + valued(b, at); }); }

    template <typename Other>
    friend auto operator-(const Field a, const Other b) { return field_of([=](const auto at) { return a(at) - valued(b, at); }); }

    template <typename Other>
    friend auto operator*(const Field a, const Other b) { return field_of([=](const auto at) { return a(at) * valued(b, at); }); }

    template <typename Other>
    friend auto min(const Field a, const Other b) { return field_of([=](const auto at) { return min(a(at), decltype(a(at))(valued(b, at))); }); }

    template <typename Other>
    friend auto max(const Field a, const Other b) { return field_of([=](const auto at) { return max(a(at), decltype(a(at))(valued(b, at))); }); }
};
template <typename Body>
static inline auto field_of(const Body body) -> Field<Body> { return {body}; }

// --- [LATTICES]

struct Lattice_kernel {
    float level_falloff;
    float gradient_gain;
    float slope_energy;
    float width;
    float falloff;
};

constexpr constant metal::array<Lattice_kernel, 4> lattice_kernels{
    {{8.4F, 2.688810F, 19.920044F, 0.103949F, 1.570664F}, {4.2F, 2.812040F, 9.787802F, 0.115659F, 1.264103F}, {2.8F, 2.772671F, 7.318762F, 0.121110F, 1.159131F}, {2.1F, 2.797117F, 6.252787F, 0.124183F, 1.105957F}}
};

template <int L>
struct Lattice {
    metal::vec<int, L> cell;
    metal::vec<float, L> origin;
    metal::vec<float, L> local;
    metal::vec<int, L> period;

    template <bool Tiled = false>
    auto neighbor(const metal::vec<int, L> offset) const -> metal::vec<int, L> {
        const metal::vec<int, L> at = as_type<metal::vec<int, L>>(as_type<metal::vec<uint, L>>(cell) + as_type<metal::vec<uint, L>>(offset));
        if constexpr (Tiled) {
            const metal::vec<float, L> size = metal::vec<float, L>(metal::max(period, 1));
            const metal::vec<float, L> turns = metal::floor((metal::vec<float, L>(at) + 0.5F) / size);
            return metal::select(at, at - metal::vec<int, L>(turns * size), period > 0);
        } else {
            return at;
        }
    }
};

struct Gradient_noise {
    template <int Rank, int N, bool Filtered, bool Tiled>
    auto operator()(const Place<Rank, N, Filtered, Tiled> at) const -> Dual<N>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NUMBERS]

template <int N>
static inline auto log(const Dual<N> a) -> Dual<N> {
    const float inverse = 1.0F / a.value;
    return a.mapped(metal::log(a.value), inverse, -inverse * inverse);
}

template <int N>
static inline auto powr(const Dual<N> a, const float exponent) -> Dual<N> {
    const float level = metal::powr(a.value, exponent);
    const float rate = safe_div(exponent * level, a.value);
    return a.mapped(level, rate, safe_div((exponent - 1.0F) * rate, a.value));
}

template <int N>
static inline auto cospi(const Dual<N> a) -> Dual<N> {
    const float level = metal::cospi(a.value);
    return a.mapped(level, -M_PI_F * metal::sinpi(a.value), -M_PI_F * M_PI_F * level);
}

template <int N>
static inline auto squared(const Dual<N> a) -> Dual<N> {
    const Dual<N> level = a.mapped(a.value * a.value, 2.0F * a.value, 2.0F);
    return {level.value + a.variance, level.slope, level.curvature, level.variance + 2.0F * a.variance * a.variance, level.slope_variance};
}

template <int N>
static inline auto turn(const Dual<N> x, const Dual<N> y) -> Dual<N> {
    const float reach = metal::max(x.value * x.value + y.value * y.value, FLT_MIN);
    const float2 rate = float2(-y.value, x.value) / (math_tau * reach);
    const float2 bend = float2(2.0F * x.value * y.value, y.value * y.value - x.value * x.value) / (math_tau * reach * reach);
    const metal::vec<float, N> along = bend.x * x.slope + bend.y * y.slope;
    const metal::vec<float, N> across = bend.y * x.slope - bend.x * y.slope;
    return {metal::precise::atan2(y.value, x.value) / math_tau,
        rate.x * x.slope + rate.y * y.slope,
        rate.x * x.curvature + rate.y * y.curvature + Dual<N>::outer(x.slope, along) + Dual<N>::outer(y.slope, across),
        rate.x * rate.x * x.variance + rate.y * rate.y * y.variance,
        rate.x * rate.x * x.slope_variance + rate.y * rate.y * y.slope_variance};
}

template <int L, int N>
static inline auto composed(const Dual<L> outer, const Dual_vector<L, N> inner) -> Dual<N> {
#pragma METAL fp math_mode(fast)
    const auto pulled = [&](const metal::vec<float, L> rate) {
        return unrolled<0, L>(metal::vec<float, N>(0.0F), [&](const int axis, const metal::vec<float, N> held) { return held + rate[axis] * inner[axis].slope; });
    };
    const auto bent = unrolled<0, L>(metal::matrix<float, N, N>(0.0F), [&](const int axis, const metal::matrix<float, N, N> held) {
        return held + outer.slope[axis] * inner[axis].curvature + Dual<N>::outer(inner[axis].slope, pulled(outer.curvature[axis]));
    });
    const float2 squared = unrolled<0, L>(float2(0.0F), [&](const int axis, const float2 held) {
        return held + float2(metal::length_squared(inner[axis].slope) / float(L), outer.slope[axis] * outer.slope[axis] * inner[axis].variance);
    });
    return {outer.value, pulled(outer.slope), bent, outer.variance + squared.y, outer.slope_variance * squared.x};
}

template <int N>
static inline auto gradient(const Dual<N> level) -> Dual_vector<N, N> {
    return Dual_vector<N, N>::made([&](const int axis) { return Dual<N>(level.slope[axis], level.curvature[axis]); });
}

// --- [PLACES]

template <typename At>
static inline auto valued(const float level, const At) -> float { return level; }

template <typename Body, typename At>
static inline auto valued(const Field<Body> field, const At at) { return field(at); }

// --- [LATTICES]

template <int L>
static inline auto lattice_at(const metal::vec<float, L> point, const metal::vec<int, L> period = metal::vec<int, L>(0)) -> Lattice<L> {
#pragma METAL fp math_mode(safe)
    const metal::vec<float, L> finite = metal::select(metal::vec<float, L>(0.0F), point, metal::isfinite(point));
    const metal::vec<float, L> whole = metal::floor(finite);
    return {metal::vec<int, L>(whole), whole, finite - whole, period};
}

template <int Rank, typename T, typename Step>
[[gnu::always_inline]] static inline auto neighborhood(const T initial, const Step step) -> T {
    constexpr int lanes = (Rank > 1 ? Rank : 2);
    constexpr int4 stride(1, 3, 9, 27);
    return fold(0U, uint(stride[Rank - 1] * 3), 1U, initial, [&](const uint index, const T held) {
        return step(held, lanes_of<lanes, int>([&](const int axis) { return axis < Rank ? int(index) / stride[axis] % 3 - 1 : 0; }));
    });
}

// --- [GRADIENTS]

static inline auto turned_wave(const uint4 words) -> float4 {
    constexpr float unit_deviation = 10.9544512F * 0x1p-32F;
    const float4 phase = float4(as_type<int4>(words));
    return unit_deviation * phase * (1.0F - 0x1p-31F * metal::abs(phase));
}

template <int Rank>
static inline auto unit_gradient(const uint4 words, const uint phase) -> metal::vec<float, (Rank > 1 ? Rank : 2)> {
    constexpr uint quarter = 1U << 30U;
    const float4 wave = turned_wave(words.xyxy + phase + uint4(quarter, quarter, 0U, 0U));
    if constexpr (Rank < 3) {
        return wave.xz;
    } else {
        const float share = float(words.z) * 0x1p-32F;
        const float4 heading = M_SQRT2_F * metal::fast::sqrt(float2(share, 1.0F - share)).xyxy * wave;
        return lanes_of<Rank, float>([&](const int axis) { return heading[axis]; });
    }
}

template <int Axis, int L, typename Corner>
[[gnu::always_inline]] static inline auto blended_corners(const metal::vec<int, L> offset, const Corner corner, const Dual_vector<L, L> fade) -> Dual<L> {
    if constexpr (Axis < 0) {
        return corner(offset);
    } else {
        metal::vec<int, L> upper = offset;
        upper[Axis] = 1;
        return mix(blended_corners<Axis - 1>(offset, corner, fade), blended_corners<Axis - 1>(upper, corner, fade), fade[Axis]);
    }
}

template <int Rank, bool Tiled, int L>
[[gnu::always_inline]] static inline auto lattice_gradient(const Lattice<L> lattice, const uint field, const uint phase) -> Dual<L> {
#pragma METAL fp math_mode(fast)
    constexpr Lattice_kernel window = lattice_kernels[Rank - 1];
    const auto local = Dual_vector<L, L>::made([&](const int axis) { return Dual<L>::variable(lattice.local[axis], axis); });
    const auto corner = [&](const metal::vec<int, L> offset) {
        const uint4 words = hashed(lattice.template neighbor<Tiled>(offset), field);
        const auto heading = unit_gradient<Rank>(words, phase);
        const float level = (metal::sqrt(3.0F) * 0x1p-31F) * float(as_type<int>(words.w));
        return unrolled<0, Rank>(Dual<L>(level), [&](const int axis, const Dual<L> sum) {
            const Dual<L> x = local[axis] - float(offset[axis]);
            return sum + x * (window.gradient_gain * heading[axis] - window.level_falloff * level * x);
        });
    };
    const auto fade = Dual_vector<L, L>::made([&](const int axis) { return smootherstep(local[axis]); });
    return noise_deviation * blended_corners<Rank - 1>(metal::vec<int, L>(0), corner, fade);
}

template <int Rank, int N, bool Filtered, bool Tiled>
inline auto Gradient_noise::operator()(const Place<Rank, N, Filtered, Tiled> at) const -> Dual<N> {
    constexpr Lattice_kernel window = lattice_kernels[Rank - 1];
    constexpr float variance = noise_deviation * noise_deviation;
    return at.resolved(at.local([](const auto place) { return lattice_gradient<Rank, Tiled>(lattice_at(place.at.value(), place.period), place.stream, place.phase); }),
        {0.0F, variance, variance * window.slope_energy, window.width, window.falloff});
}

static inline auto gradient_noise(const uint seed) { return field_of(Gradient_noise{}).branched(seed); }
#endif
