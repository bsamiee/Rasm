#pragma once

#ifdef __METAL_VERSION__
#include "dual.h"
#include "hash.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float noise_deviation = 0.28F;
constexpr constant uint impulse_limit = 32U;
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

    auto moved(const Dual_vector<lanes, N> next) const -> Place { return {next, pixel, period, stream, phase}; }

    auto branched(const uint index) const -> Place { return {at, pixel, period, branch(stream, index), phase}; }

    auto animated(const uint turns) const -> Place { return {at, pixel, period, stream, phase + turns}; }

    auto tiled(const metal::vec<int, lanes> cells) const -> Place<Rank, N, Filtered, true> { return {at, pixel, cells, stream, phase}; }

    auto scaled(const metal::vec<float, lanes> frequency) const -> Place {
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

    auto local_place() const -> Place<Rank, lanes, Filtered, Tiled> { return {Dual_vector<lanes, lanes>::variables(at.value()), footprint(), period, stream, phase}; }

    template <typename Generator>
    auto local(const Generator generator) const -> Dual<N> { return composed<Rank>(generator(local_place()), at); }

    template <typename Lane>
    auto vector(const Lane lane) const -> Dual_vector<lanes, N> {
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
        return {kept.value, kept.slope, kept.curvature, metal::max(seen.energy - seen.level * seen.level, 0.0F), metal::max(seen.steepness * (steep + level.slope_variance) - seen.rate * seen.rate * steep, 0.0F)};
    }

    auto magnitude(const Dual<N> level) const -> Dual<N> {
        const float variance = uncertainty(level);
        const auto folded = [&] {
            const float deviation = metal::sqrt(variance);
            const float standard = level.value / deviation;
            const float side = 1.0F - 2.0F * normal_survival(standard);
            const float density = M_SQRT1_2_F * M_2_SQRTPI_F * metal::exp(-0.5F * standard * standard);
            const Dual<N> mean = level.mapped(deviation * density + level.value * side, side, density / deviation);
            return Dual<N>{mean.value, mean.slope, mean.curvature, metal::max(level.value * level.value + variance - mean.value * mean.value, 0.0F), level.slope_variance + (1.0F - side * side) * metal::length_squared(level.slope)};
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
static inline auto placed(const metal::vec<float, L> point) -> Place<L, L> { return placed_at<L, false>(point, metal::matrix<float, 2, L>(0.0F)); }

static inline auto placed(const float point) -> Place<1, 2> { return placed_at<1, false>(float2(point, 0.0F), metal::float2x2(0.0F)); }

template <int L>
static inline auto placed(const metal::vec<float, L> point, const metal::matrix<float, 2, L> pixel) -> Place<L, L, true> { return placed_at<L, true>(point, pixel); }

static inline auto placed(const float point, const float width) -> Place<1, 2, true> { return placed_at<1, true>(float2(point, 0.0F), metal::float2x2(width)); }

template <int L>
static inline auto placed(const metal::vec<float, L> point, const float width) -> Place<L, L, true> {
    return placed(point, metal::matrix<float, 2, L>(width));
}

template <typename Location>
static inline auto placed(const Location at) -> decltype(placed(at.point, {at.dx, at.dy})) { return placed(at.point, {at.dx, at.dy}); }

template <typename Then>
[[gnu::always_inline]] static inline auto placed(const float4 point, const int rank, const metal::float2x2 pixel, const Then then) {
    const auto within = [&](const auto known) {
        constexpr int Rank = decltype(known)::value;
        const auto lanes = [](const float4 wide) { return lanes_of<(Rank > 1 ? Rank : 2), float>([&](const int axis) { return axis < Rank ? wide[axis] : 0.0F; }); };
        return then(placed_at<Rank, true>(lanes(point), {lanes(float4(pixel[0], 0.0F, 0.0F)), lanes(float4(pixel[1], 0.0F, 0.0F))}));
    };
    return rank < 2 ? within(metal::integral_constant<int, 1>{}) : rank == 2 ? within(metal::integral_constant<int, 2>{}) : rank == 3 ? within(metal::integral_constant<int, 3>{}) : within(metal::integral_constant<int, 4>{});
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
        return float4(span * squared * t * (1.0F - 0.5F * t) + past, span * squared * squared * t * (9.0F / 5.0F - 2.0F * t + 4.0F / 7.0F * squared) + past, squared * (3.0F - 2.0F * t), 6.0F * t * (1.0F - t) / span);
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
    auto octaves(const Law law) const { return field_of([held = *this, law](const auto at) { return at.local([&](const auto place) { return law(held, place); }); }); }

    auto vector(const float amount) const { return field_of([held = *this, amount](const auto at) { return at.vector(held) * amount; }); }

    template <typename Other>
    friend auto operator+(const Field a, const Other b) { return a.then([=](const auto level, const auto at) { return level + valued(b, at); }); }

    template <typename Other>
    friend auto operator-(const Field a, const Other b) { return a.then([=](const auto level, const auto at) { return level - valued(b, at); }); }

    template <typename Other>
    friend auto operator*(const Field a, const Other b) { return a.then([=](const auto level, const auto at) { return level * valued(b, at); }); }

    template <typename Other>
    friend auto min(const Field a, const Other b) { return a.then([=](const auto level, const auto at) { return min(level, valued(b, at)); }); }

    template <typename Other>
    friend auto max(const Field a, const Other b) { return a.then([=](const auto level, const auto at) { return max(level, valued(b, at)); }); }
};

// --- [LATTICES]

template <int Rank>
struct Lattice {
    static constexpr constant int lanes = (Rank > 1 ? Rank : 2);
    metal::vec<int, lanes> cell;
    metal::vec<float, lanes> origin;
    metal::vec<float, lanes> local;
    metal::vec<int, lanes> period;

    static auto at(const metal::vec<float, lanes> point, const metal::vec<int, lanes> cells = metal::vec<int, lanes>(0)) -> Lattice {
#pragma METAL fp math_mode(safe)
        const auto finite = lanes_of<lanes, float>([&](const int axis) { return axis < Rank && metal::isfinite(point[axis]) ? point[axis] : 0.0F; });
        const metal::vec<float, lanes> whole = metal::floor(finite);
        return {metal::vec<int, lanes>(whole), whole, finite - whole, cells};
    }

    auto shifted(const metal::vec<float, lanes> travel) const -> Lattice {
#pragma METAL fp math_mode(safe)
        const Lattice step = at(travel);
        const metal::vec<float, lanes> sum = local + step.local;
        const metal::vec<float, lanes> carry = metal::floor(sum);
        return {neighbor(step.neighbor(metal::vec<int, lanes>(carry))), origin + step.origin + carry, sum - carry, period};
    }

    template <bool Tiled = false>
    auto neighbor(const metal::vec<int, lanes> offset) const -> metal::vec<int, lanes> {
        const metal::vec<int, lanes> near = as_type<metal::vec<int, lanes>>(as_type<metal::vec<uint, lanes>>(cell) + as_type<metal::vec<uint, lanes>>(offset));
        if constexpr (Tiled) {
            const metal::vec<float, lanes> size = metal::vec<float, lanes>(metal::max(period, 1));
            return metal::select(near, near - metal::vec<int, lanes>(metal::floor((metal::vec<float, lanes>(near) + 0.5F) / size) * size), period > 0);
        } else {
            return near;
        }
    }
};

struct Lattice_kernel {
    float gain;
    float width;
    float falloff;
};

constexpr constant metal::array<Lattice_kernel, 4> lattice_quadratures{{{2.688810F, 0.103949F, 1.570664F}, {2.812040F, 0.115659F, 1.264103F}, {2.772671F, 0.121110F, 1.159131F}, {2.797117F, 0.124183F, 1.105957F}}};

// --- [IMPULSES]

struct Impulse_kernel {
    float energy;
    float width;
};

constexpr constant metal::array<Impulse_kernel, 4> impulse_quadratures{{{0.659249F, 0.124261F}, {0.418715F, 0.116750F}, {0.257357F, 0.110331F}, {0.153577F, 0.104736F}}};

template <int L>
struct Impulse {
    Dual_vector<L, L> delta;
    Dual<L> window;
    uint4 words;
    metal::vec<float, L> site;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIELDS]

template <typename Body>
static inline auto field_of(const Body body) -> Field<Body> { return {body}; }

template <typename At>
static inline auto valued(const float level, const At) -> float { return level; }

template <typename Body, typename At>
static inline auto valued(const Field<Body> field, const At at) { return field(at); }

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

// --- [LATTICES]

template <int L>
static inline auto lattice_at(const metal::vec<float, L> point) -> Lattice<L> { return Lattice<L>::at(point); }

static inline auto lattice_at(const float point) -> Lattice<1> { return Lattice<1>::at(float2(point, 0.0F)); }

template <int Rank>
static inline auto lattice_at(const Lattice<Rank> lattice) -> Lattice<Rank> { return lattice; }

template <typename Point>
static inline auto lattice_at(const Point point, const float rate) {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const Point product = point * rate;
    return lattice_at(product).shifted(metal::fma(point, Point(rate), -product));
}

template <int Rank, int Spread = Rank, typename T, typename Step>
[[gnu::always_inline]] static inline auto neighborhood(const T initial, const Step step) -> T {
    constexpr uint4 stride(1U, 3U, 9U, 27U);
    return fold(Steps<3U * stride[Spread - 1]>(), initial, [&](const uint index, const T held) {
        return step(held, lanes_of<Lattice<Rank>::lanes, int>([&](const int axis) { return axis < Spread ? int(index / stride[axis] % 3U) - 1 : 0; }));
    });
}

// --- [GRADIENTS]

template <int Rank>
static inline auto unit_gradient(const uint4 words, const uint phase) -> metal::vec<float, Lattice<Rank>::lanes> {
    constexpr float parabola_power = 1.0F / 30.0F;
    const float2 turn = 0x1p-31F * float2(as_type<int2>(words.xy + phase));
    const float4 cycle(0.5F - metal::abs(turn), turn);
    const float4 wave = metal::sqrt(1.0F / parabola_power) * cycle * (1.0F - metal::abs(cycle));
    if constexpr (Rank < 3) {
        return float2(wave.x, Rank == 2 ? wave.z : 0.0F);
    } else {
        const float share = 0.5F + 0x1p-32F * float(as_type<int>(words.z));
        const float4 heading = M_SQRT2_F * metal::fast::sqrt(float2(share, 1.0F - share)).xyxy * wave;
        return lanes_of<Rank, float>([&](const int axis) { return heading[axis]; });
    }
}

template <int Axis, int Corner, typename Reached, int L>
[[gnu::always_inline]] static inline auto blended_corners(const Reached reached, const Dual_vector<L, L> fade) -> Dual<L> {
    if constexpr (Axis < 0) {
        return reached(lanes_of<L, int>([](const int axis) { return Corner >> axis & 1; }));
    } else {
        return mix(blended_corners<Axis - 1, Corner>(reached, fade), blended_corners<Axis - 1, Corner | (1 << Axis)>(reached, fade), fade[Axis]);
    }
}

template <int Rank, bool Tiled = false>
[[gnu::always_inline]] static inline auto lattice_gradient(const Lattice<Rank> lattice, const uint field, const uint phase = 0U) -> Dual<Lattice<Rank>::lanes> {
#pragma METAL fp math_mode(fast)
    constexpr int L = Lattice<Rank>::lanes;
    constexpr float fade_reach = 5.0F / 42.0F;
    constexpr float falloff = 1.0F / (float(Rank) * fade_reach);
    constexpr float gain = noise_deviation * lattice_quadratures[Rank - 1].gain;
    const auto reached = [&](const metal::vec<int, L> offset) {
        const uint4 words = hashed(lattice.template neighbor<Tiled>(offset), field);
        const float low_bits = metal::fract(0x1p-20F * float(as_type<int>(Rank < 3 ? words.x : words.z)));
        const float level = noise_deviation * metal::sqrt(3.0F) * (2.0F * low_bits - 1.0F);
        const float bend = -2.0F * falloff * level;
        const metal::vec<float, L> slope = gain * unit_gradient<Rank>(words, phase);
        const metal::vec<float, L> x = lattice.local - metal::vec<float, L>(offset);
        return Dual<L>{level + metal::dot(x, slope) + 0.5F * bend * metal::dot(x, x), slope + bend * x, metal::matrix<float, L, L>(bend)};
    };
    const auto fade = Dual_vector<L, L>::made([&](const int axis) { return smootherstep(Dual<L>::variable(lattice.local[axis], axis)); });
    return blended_corners<Rank - 1, 0>(reached, fade);
}

static inline auto gradient_noise(const uint seed) {
    return field_of([](const auto at) {
        constexpr int rank = decltype(at)::rank;
        const Spectrum spectrum{0.0F, noise_deviation * noise_deviation, lattice_quadratures[rank - 1].width, lattice_quadratures[rank - 1].falloff};
        return at.resolved(spectrum, [&] { return at.local([](const auto place) { return lattice_gradient<rank, decltype(place)::repeats>(Lattice<rank>::at(place.at.value(), place.period), place.stream, place.phase); }); });
    }).branched(seed);
}

template <typename Point>
[[gnu::always_inline]] static inline auto gradient_noise(const Point point, const uint field) -> float { return lattice_gradient(lattice_at(point), field).value; }

template <typename Point>
[[gnu::always_inline]] static inline auto gradient_noise_slope(const Point point, const uint field) -> float4 {
    const auto lattice = lattice_at(point);
    const auto noise = lattice_gradient(lattice, field);
    return float4(lanes_of<3, float>([&](const int axis) { return axis < decltype(lattice)::lanes ? noise.slope[axis] : 0.0F; }), noise.value);
}

static inline auto noise_visibility(const float span) -> float { return 1.0F - metal::smoothstep(0.5F, 1.0F, span); }

// --- [IMPULSES]

template <int Rank, typename T, typename At, typename Emit>
static inline auto splatted(const T initial, const At at, const uint impulses, const Emit emit) -> T {
    constexpr int L = At::lanes;
    const auto lattice = Lattice<Rank>::at(at.at.value(), at.period);
    return neighborhood<Rank>(initial, [&](const T held, const metal::vec<int, L> offset) {
        const auto cell = lattice.template neighbor<At::repeats>(offset);
        return fold(Steps<impulse_limit>(impulses), held, [&](const uint impulse, const T sum) {
#pragma METAL fp math_mode(fast)
            const uint4 words = hashed(cell, branch(at.stream, impulse));
            const float4 draw = unit_draws(words);
            const metal::vec<float, L> site = metal::vec<float, L>(offset) + lanes_of<L, float>([&](const int axis) { return axis < Rank ? draw[axis] : 0.0F; });
            const auto delta = Dual_vector<L, L>::variables(lattice.local - site);
            const auto emitted = [&] {
                const Dual<L> reach = length_squared(delta);
                return emit(sum, Impulse<L>{delta, exp(-M_PI_F * reach) * squared(cospi(0.5F * reach)), words, lattice.origin + site});
            };
            return metal::distance_squared(lattice.local, site) < 1.0F ? emitted() : sum;
        });
    });
}
#endif
