#pragma once

#ifdef __METAL_VERSION__
#include "dual.h"
#include "filtered_fields.h"
#include "hash.h"
#include "primitives.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
#define GRADIENT_CONSTANT constexpr constant
#else
#define GRADIENT_CONSTANT static const
#endif

GRADIENT_CONSTANT float metal_noise_peak_one = 1.06F;
GRADIENT_CONSTANT float metal_noise_peak_two = 1.36F;
GRADIENT_CONSTANT float metal_noise_peak_three = 1.92F;
GRADIENT_CONSTANT float metal_noise_peak_four = 2.16F;

#undef GRADIENT_CONSTANT

#ifdef __METAL_VERSION__

constexpr constant float noise_deviation = 0.28F;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [LATTICES]

template <bool Tiled, int L>
static inline auto wrapped_cell(const metal::vec<int, L> cell, const metal::vec<int, L> period) -> metal::vec<int, L> {
    if constexpr (Tiled) {
        const metal::vec<float, L> size = metal::vec<float, L>(metal::max(period, 1));
        return metal::select(cell, cell - metal::vec<int, L>(metal::floor((metal::vec<float, L>(cell) + 0.5F) / size) * size), period > 0);
    } else {
        return cell;
    }
}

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
        return wrapped_cell<Tiled>(near, period);
    }
};

struct Lattice_kernel {
    float gain;
    float width;
    float falloff;
};

constexpr constant metal::array<Lattice_kernel, 4> lattice_quadratures{
    {{2.688810F, 0.103949F, 1.570664F}, {2.812040F, 0.115659F, 1.264103F}, {2.772671F, 0.121110F, 1.159131F}, {2.797117F, 0.124183F, 1.105957F}}
};

// --- [IMPULSES]

struct Impulse_kernel {
    float energy;
    float width;
};

constexpr constant metal::array<Impulse_kernel, 4> impulse_quadratures{{{0.659249F, 0.124261F}, {0.418715F, 0.116750F}, {0.257357F, 0.110331F}, {0.153577F, 0.104736F}}};

template <int L>
struct Impulse {
    uint4 words;
    metal::vec<float, L> site;
    metal::vec<float, L> delta;
    Dual<L> window;

    static auto at(const uint4 words, const metal::vec<float, L> site, const metal::vec<float, L> delta) -> Impulse {
        const float reach = metal::length_squared(delta);
        const float decay = metal::exp(-M_PI_F * reach);
        const float cosine = metal::cospi(reach);
        const float sine = metal::sinpi(reach);
        const float rate = -M_PI_F * decay * (1.0F + cosine + sine);
        const float bend = 2.0F * M_PI_F * M_PI_F * decay * (1.0F + 2.0F * sine);
        return {words, site, delta, Dual<L>{0.5F * decay * (1.0F + cosine), rate * delta, Dual<L>::outer(delta, bend * delta) + metal::matrix<float, L, L>(rate)}};
    }

    auto along(const metal::vec<float, L> wave, const float phase = 0.0F) const -> Dual<L> { return {metal::dot(delta, wave) + phase, wave}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LATTICES]

template <int L>
static inline auto lattice_at(const metal::vec<float, L> point) -> Lattice<L> {
    return Lattice<L>::at(point);
}

static inline auto lattice_at(const float point) -> Lattice<1> { return Lattice<1>::at(float2(point, 0.0F)); }

template <int Rank>
static inline auto lattice_at(const Lattice<Rank> lattice) -> Lattice<Rank> {
    return lattice;
}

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

template <int Rank, int Axis = 0, int Corner = 0, typename Reached, int L>
[[gnu::always_inline]] static inline auto blended_corners(const Reached reached, const uint held, const metal::array<metal::vec<uint, L>, 2> cells, const Dual_vector<L, L> fade) -> Dual<L> {
    if constexpr (Axis == L) {
        return reached(cell_words(held), lanes_of<L, float>([](const int axis) { return Corner >> axis & 1; }));
    } else {
        const auto side = [&](const auto far) __attribute__((always_inline)) {
            constexpr int Far = decltype(far)::value;
            return blended_corners<Rank, Axis + 1, Corner | (Far << Axis)>(reached, mixed_word(held + cells[Far][Axis]), cells, fade);
        };
        if constexpr (Axis < Rank) {
            return mix(side(metal::integral_constant<int, 0>{}), side(metal::integral_constant<int, 1>{}), fade[Axis]);
        } else {
            return side(metal::integral_constant<int, 0>{});
        }
    }
}

template <int Rank, bool Tiled = false>
[[gnu::always_inline]] static inline auto lattice_gradient(const Lattice<Rank> lattice, const uint field, const uint phase = 0U) -> Dual<Lattice<Rank>::lanes> {
#pragma METAL fp math_mode(fast)
    constexpr int L = Lattice<Rank>::lanes;
    constexpr float fade_reach = 5.0F / 42.0F;
    constexpr float falloff = 1.0F / (float(Rank) * fade_reach);
    constexpr float gain = noise_deviation * lattice_quadratures[Rank - 1].gain;
    const auto reached = [&](const uint4 words, const metal::vec<float, L> offset) {
        const float low_bits = metal::fract(0x1p-20F * float(as_type<int>(Rank < 3 ? words.x : words.z)));
        const float level = noise_deviation * metal::sqrt(3.0F) * (2.0F * low_bits - 1.0F);
        const float bend = -2.0F * falloff * level;
        const metal::vec<float, L> slope = gain * unit_gradient<Rank>(words, phase);
        const metal::vec<float, L> x = lattice.local - offset;
        return Dual<L>{level + metal::dot(x, slope) + 0.5F * bend * metal::dot(x, x), slope + bend * x, metal::matrix<float, L, L>(bend)};
    };
    const auto fade = Dual_vector<L, L>::made([&](const int axis) { return smootherstep(Dual<L>::variable(lattice.local[axis], axis)); });
    const auto side = [&](const int far) { return as_type<metal::vec<uint, L>>(lattice.template neighbor<Tiled>(lanes_of<L, int>([&](const int axis) { return axis < Rank ? far : 0; }))); };
    return blended_corners<Rank>(reached, cell_root(field), {{side(0), side(1)}}, fade);
}

static inline auto gradient_noise(const uint seed) {
    return field_of([](const auto at) __attribute__((always_inline)) {
        constexpr int rank = decltype(at)::rank;
        const Spectrum spectrum{0.0F, noise_deviation * noise_deviation, lattice_quadratures[rank - 1].width, lattice_quadratures[rank - 1].falloff};
        return at.resolved(spectrum,
            [&] { return at.local([](const auto place) { return lattice_gradient<rank, decltype(place)::repeats>(Lattice<rank>::at(place.at.value(), place.period), place.stream, place.phase); }); });
    }).branched(seed);
}

template <typename Point>
[[gnu::always_inline]] static inline auto gradient_noise(const Point point, const uint field) -> float {
    return lattice_gradient(lattice_at(point), field).value;
}

template <typename Point>
[[gnu::always_inline]] static inline auto gradient_noise_slope(const Point point, const uint field) -> float4 {
    const auto lattice = lattice_at(point);
    const auto noise = lattice_gradient(lattice, field);
    return float4(lanes_of<3, float>([&](const int axis) { return axis < decltype(lattice)::lanes ? noise.slope[axis] : 0.0F; }), noise.value);
}

static inline auto noise_visibility(const float span) -> float { return 1.0F - metal::smoothstep(0.5F, 1.0F, span); }

// --- [IMPULSES]

template <int Rank, uint Most, typename T, typename At, typename Emit>
[[gnu::always_inline]] static inline auto splatted(const T initial, const At at, const Steps<Most> impulses, const Emit emit) -> T {
    constexpr int L = At::lanes;
    constexpr uint cells = uint(Rank > 1 ? 9 : 3) * uint(Rank > 2 ? 3 : 1) * uint(Rank > 3 ? 3 : 1);
    constexpr uint crowd = 20U;
    constexpr uint bits = uint(sizeof(uint) * CHAR_BIT);
    const auto lattice = Lattice<Rank>::at(at.at.value(), at.period);
    return fold(impulses, initial, [&](const uint impulse, const T held) {
        const uint stream = branch(at.stream, impulse);
        const auto offset = [](const uint index) {
            constexpr uint4 stride(1U, 3U, 9U, 27U);
            return lanes_of<L, int>([&](const int axis) { return axis < Rank ? int(index / stride[axis] % 3U) - 1 : 0; });
        };
        const auto words_at = [&](const metal::vec<int, L> cell) { return hashed(lattice.template neighbor<At::repeats>(cell), stream); };
        const auto delta = [&](const metal::vec<int, L> cell, const uint4 words) {
            const float4 draw = unit_draws(words);
            return lattice.local - metal::vec<float, L>(cell) - lanes_of<L, float>([&](const int axis) { return axis < Rank ? draw[axis] : 0.0F; });
        };
        const uint3 reached = fold(Steps<cells>(), uint3(0U), [&](const uint index, const uint3 found) {
            const auto cell = offset(index);
            const uint near = uint(metal::length_squared(delta(cell, words_at(cell))) < 1.0F);
            return found | metal::select(uint3(0U), uint3(near << index % bits), uint3(index / bits) == uint3(0U, 1U, 2U));
        });

        struct Splat {
            uint3 left;
            T sum;
        };

        const auto splat = [&](const uint, const Splat sofar) {
            const uint word = sofar.left.x != 0U ? 0U : sofar.left.y != 0U ? 1U : 2U;
            const auto cell = offset(word * bits + metal::ctz(sofar.left[word]));
            const uint4 words = words_at(cell);
            const auto away = delta(cell, words);
            const uint3 left = metal::select(sofar.left, sofar.left & (sofar.left - 1U), uint3(0U, 1U, 2U) == uint3(word));
            return Splat{left, emit(sofar.sum, Impulse<L>::at(words, lattice.origin + lattice.local - away, away))};
        };
        return fold(Steps<(cells < crowd ? cells : crowd)>(), Splat{reached, held}, splat, [](const Splat sofar) { return metal::any(sofar.left != 0U); }).sum;
    });
}
#endif
