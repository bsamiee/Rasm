#pragma once

#ifdef __METAL_VERSION__
#include "filtered.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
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
    static constexpr constant int rank = Rank;
    static constexpr constant int lanes = (Rank > 1 ? Rank : 2);
    metal::vec<int, lanes> cell;
    metal::vec<float, lanes> origin;
    metal::vec<float, lanes> local;
    metal::vec<int, lanes> period;

    static auto at(const metal::vec<float, lanes> point, const metal::vec<int, lanes> cells = metal::vec<int, lanes>(0)) -> Lattice {
#pragma METAL fp math_mode(safe)
        const auto finite = lanes_of<lanes, float>([&](const int axis) { return axis < Rank && metal::isfinite(point[axis]) ? point[axis] : 0.0F; });
        const metal::vec<float, lanes> whole = metal::floor(finite);
        const auto hash = [&] {
            return lanes_of<lanes, int>([&](const int axis) {
                const float prior = cells[axis] > 0 ? coordinate_remainder(whole[axis], float(cells[axis])) : whole[axis];
                return as_type<int>(wrap_hash_cell<uint>(prior));
            });
        };
        return {metal::all(metal::abs(whole) < 0x1p31F) ? metal::vec<int, lanes>(whole) : hash(), whole, finite - whole, cells};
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

    template <bool Tiled>
    auto row(const metal::vec<int, lanes> corner, const uint field) const -> uint4 {
        constexpr int last = Rank - 1;
        const auto base = neighbor(corner);
        const auto first = as_type<metal::vec<uint, lanes>>(wrapped_cell<Tiled>(base, period));
        const uint4 cells = as_type<uint>(base[last]) + uint4(0U, 1U, 2U, 3U);
        const uint4 across = as_type<uint4>(wrapped_cell<Tiled>(as_type<int4>(cells), int4(period[last])));
        const uint prefix = unrolled<0, last>(cell_root(field), [&](const int axis, const uint held) { return mixed_word(held + first[axis]); });
        return unrolled<Rank, lanes>(mixed_word(prefix + across), [&](const int axis, const uint4 held) { return mixed_word(held + first[axis]); });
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

template <typename T>
static inline auto impulse_window(const T reach) {
    struct Window {
        T level;
        T rate;
        T bend;
    };

    const T decay = metal::select(T(0.0F), metal::exp(-M_PI_F * reach), reach < 1.0F);
    const T shoulder = 1.0F + metal::cospi(reach);
    const T sine = metal::sinpi(reach);
    return Window{0.5F * decay * shoulder, -M_PI_F * decay * (shoulder + sine), 2.0F * M_PI_F * M_PI_F * decay * (1.0F + 2.0F * sine)};
}

template <int L>
struct Impulse {
    uint4 words;
    metal::vec<float, L> site;
    metal::vec<float, L> delta;
    Dual<L> window;

    static auto at(const uint4 words, const metal::vec<float, L> site, const metal::vec<float, L> delta) -> Impulse {
        const auto radial = impulse_window(metal::length_squared(delta));
        return {words, site, delta, Dual<L>{radial.level, radial.rate * delta, Dual<L>::outer(delta, radial.bend * delta) + metal::matrix<float, L, L>(radial.rate)}};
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
    constexpr metal::array<uint, 5> stride{{1U, 3U, 9U, 27U, 81U}};
    return fold(Steps<stride[Spread]>(), initial, [&](const uint index, const T held) {
        return step(held, lanes_of<Lattice<Rank>::lanes, int>([&](const int axis) { return axis < Spread ? int(index / stride[uint(axis)] % 3U) - 1 : 0; }));
    });
}

// --- [GRADIENT_NOISE]

static inline auto gradient_wave(const float4 cycle) -> float4 {
    constexpr float parabola_power = 1.0F / 30.0F;
    return metal::sqrt(1.0F / parabola_power) * cycle * (1.0F - metal::abs(cycle));
}

template <int Rank>
static inline auto unit_gradient(const uint4 words, const uint phase) -> metal::vec<float, Lattice<Rank>::lanes> {
    const float2 turn = 0x1p-31F * float2(as_type<int2>(words.xy + phase));
    const float4 wave = gradient_wave(float4(0.5F - metal::abs(turn), turn));
    if constexpr (Rank < 3) {
        return float2(wave.x, Rank == 2 ? wave.z : 0.0F);
    } else {
        const float share = 0.5F + 0x1p-32F * float(as_type<int>(words.z));
        const float4 heading = M_SQRT2_F * metal::fast::sqrt(float2(share, 1.0F - share)).xyxy * wave;
        return lanes_of<Rank, float>([&](const int axis) { return heading[axis]; });
    }
}

template <int Rank, int Axis = 0, int Corner = 0, typename Reached, int L, typename Blend>
[[gnu::always_inline]] static inline auto blended_corners(const Reached reached, const uint held, const metal::array<metal::vec<uint, L>, 2> cells, const Blend blend) {
    if constexpr (Axis == L) {
        return reached(cell_words(held), lanes_of<L, float>([](const int axis) { return Corner >> axis & 1; }));
    } else {
        const auto side = [&](const auto far) __attribute__((always_inline)) {
            constexpr int Far = decltype(far)::value;
            return blended_corners<Rank, Axis + 1, Corner | (Far << Axis)>(reached, mixed_word(held + cells[Far][Axis]), cells, blend);
        };
        const auto near = side(metal::integral_constant<int, 0>{});
        if constexpr (Axis < Rank) {
            return blend(Axis, near, side(metal::integral_constant<int, 1>{}));
        } else {
            return near;
        }
    }
}

template <int Rank, bool Tiled = false, typename Value = Dual<Lattice<Rank>::lanes>>
[[gnu::always_inline]] static inline auto lattice_gradient(const Lattice<Rank> lattice, const uint field, const uint phase = 0U) -> Value {
#pragma METAL fp math_mode(fast)
    constexpr int L = Lattice<Rank>::lanes;
    constexpr float fade_reach = 5.0F / 42.0F;
    constexpr float falloff = 1.0F / (float(Rank) * fade_reach);
    constexpr float gain = noise_deviation * lattice_quadratures[Rank - 1].gain;
    const auto height = [](const auto bits) { return noise_deviation * metal::sqrt(3.0F) * (2.0F * metal::fract(0x1p-20F * bits) - 1.0F); };
    const auto sampled = [](const Dual<L> sample) __attribute__((always_inline)) {
        if constexpr (metal::is_same_v<Value, float>) {
            return sample.value;
        } else if constexpr (metal::is_same_v<Value, float4>) {
            return float4(lanes_of<3, float>([&](const int axis) { return axis < Rank ? sample.slope[axis] : 0.0F; }), sample.value);
        } else {
            return sample;
        }
    };
    const auto reached = [&](const uint4 words, const metal::vec<float, L> offset) __attribute__((always_inline)) {
        const float level = height(float(as_type<int>(Rank < 3 ? words.x : words.z)));
        const float bend = -2.0F * falloff * level;
        const metal::vec<float, L> slope = gain * unit_gradient<Rank>(words, phase);
        const metal::vec<float, L> x = lattice.local - offset;
        return sampled({level + metal::dot(x, slope) + 0.5F * bend * metal::dot(x, x), slope + bend * x, metal::matrix<float, L, L>(bend)});
    };
    const auto blend = [&](const int axis, const Value low, const Value high) __attribute__((always_inline)) {
        const Value fade = sampled(smootherstep(Dual<L>::variable(lattice.local[axis], axis)));
        const Value step = high - low;
        if constexpr (metal::is_same_v<Value, float4>) {
            return low + fade.w * step + float4(fade.xyz * step.w, 0.0F);
        } else {
            return low + fade * step;
        }
    };
    const auto side = [&](const int far) { return as_type<metal::vec<uint, L>>(lattice.template neighbor<Tiled>(lanes_of<L, int>([&](const int axis) { return axis < Rank ? far : 0; }))); };
    const metal::array<metal::vec<uint, L>, 2> cells{{side(0), side(1)}};
    if constexpr (Rank == 2 && metal::is_same_v<Value, float>) {
        const uint2 columns = mixed_word(cell_root(field) + uint2(cells[0].x, cells[1].x));
        const uint4 words = cell_word(mixed_word(columns.xyxy + uint2(cells[0].y, cells[1].y).xxyy), 0);
        const float4 level = height(float4(as_type<int4>(words)));
        const float4 turn = 0x1p-31F * float4(as_type<int4>(words + phase));
        const float4 x = lattice.local.x - float4(0.0F, 1.0F, 0.0F, 1.0F);
        const float4 y = lattice.local.y - float4(0.0F, 0.0F, 1.0F, 1.0F);
        const float4 slope = x * (gain * gradient_wave(0.5F - metal::abs(turn))) + y * (gain * gradient_wave(turn));
        const float4 values = level + slope - falloff * level * (x * x + y * y);
        const float2 fade = smootherstep(lattice.local);
        const float2 rows = metal::mix(values.xy, values.zw, fade.y);
        return metal::mix(rows.x, rows.y, fade.x);
    } else {
        return blended_corners<Rank>(reached, cell_root(field), cells, blend);
    }
}

static inline auto gradient_noise(const uint seed) {
    return field_of([](const auto at) __attribute__((always_inline)) {
        constexpr int rank = decltype(at)::rank;
        const Spectrum spectrum{0.0F, noise_deviation * noise_deviation, lattice_quadratures[rank - 1].width, lattice_quadratures[rank - 1].falloff};
        const auto gradient = [](const auto& place) __attribute__((always_inline)) {
            return lattice_gradient<rank, decltype(at)::repeats>(Lattice<rank>::at(place.at.value(), place.period), place.stream, place.phase);
        };
        return at.resolved(spectrum, [&]() __attribute__((always_inline)) { return at.local(gradient); });
    }).branched(seed);
}

template <typename Point>
[[gnu::always_inline]] static inline auto gradient_noise(const Point point, const uint field) -> float {
    const auto lattice = lattice_at(point);
    return lattice_gradient<decltype(lattice)::rank, false, float>(lattice, field);
}

template <typename Point>
[[gnu::always_inline]] static inline auto gradient_noise_slope(const Point point, const uint field) -> float4 {
    const auto lattice = lattice_at(point);
    return lattice_gradient<decltype(lattice)::rank, false, float4>(lattice, field);
}

static inline auto noise_visibility(const float span) -> float { return 1.0F - metal::smoothstep(0.5F, 1.0F, span); }

template <int N>
static inline auto noise_visibility(const Dual<N> span) -> Dual<N> {
    return 1.0F - smoothstep(0.5F, 1.0F, span);
}

// --- [IMPULSES]

template <bool Tiled, int Rank, typename T, typename Step>
[[gnu::always_inline]] static inline auto impulse_rows(const Lattice<Rank> lattice, const uint field, const T initial, const Step step) -> T {
    constexpr int L = Lattice<Rank>::lanes;
    constexpr int last = Rank - 1;
    return neighborhood<Rank, last>(initial, [&](const T held, const auto row) {
        const auto corner = lanes_of<L, int>([&](const int axis) { return axis == last ? -1 : row[axis]; });
        const uint4 mixed = lattice.template row<Tiled>(corner, field);
        const auto delta = [&](const int axis) {
            const float3 along = axis == last ? float3(-1.0F, 0.0F, 1.0F) : float3(float(row[axis]));
            return axis < Rank ? lattice.local[axis] - along - unit_draws(cell_word(mixed, axis)).xyz : float3(0.0F);
        };
        const auto at_lane = [&](const int lane) { return lanes_of<L, float>([&](const int axis) { return delta(axis)[lane]; }); };
        const metal::matrix<float, 3, L> offset(at_lane(0), at_lane(1), at_lane(2));
        const float3 squared = lanes_of<3, float>([&](const int lane) { return metal::length_squared(offset[lane]); });
        return step(held, mixed, offset, squared);
    });
}

template <int Rank, uint Most, typename T, typename At, typename Emit>
[[gnu::always_inline]] static inline auto splatted(const T initial, const At at, const Steps<Most> impulses, const Emit emit) -> T {
    constexpr int L = At::lanes;
    constexpr uint4 stride(1U, 3U, 9U, 27U);
    constexpr uint rows = stride[Rank - 1];
    const auto lattice = Lattice<Rank>::at(at.at.value(), at.period);
    return fold(impulses, initial, [&](const uint impulse, const T& held) {
        const uint stream = branch(at.stream, impulse);
        const auto offset = [&](const uint index) { return lanes_of<L, int>([&](const int axis) { return axis < Rank ? int(index / stride[axis] % 3U) - 1 : 0; }); };
        const uint3 reached = impulse_rows<At::repeats>(lattice, stream, uint3(0U), [&](const uint3 found, const uint4, const auto, const float3 squared) {
            return (found >> 1U) | metal::select(uint3(0U), uint3(1U << (rows - 1U)), squared < 1.0F);
        });

        struct Splat {
            uint3 left;
            T sum;
        };

        const auto splat = [&](const uint, const Splat sofar) {
            const uint word = uint(sofar.left.x == 0U) + uint((sofar.left.x | sofar.left.y) == 0U);
            const auto cell = offset(word * rows + metal::ctz(sofar.left[word]));
            const uint4 words = hashed(lattice.template neighbor<At::repeats>(cell), stream);
            const float4 draw = unit_draws(words);
            const auto away = lattice.local - metal::vec<float, L>(cell) - lanes_of<L, float>([&](const int axis) { return axis < Rank ? draw[axis] : 0.0F; });
            const uint3 left = metal::select(sofar.left, sofar.left & (sofar.left - 1U), uint3(0U, 1U, 2U) == uint3(word));
            return Splat{left, emit(sofar.sum, Impulse<L>::at(words, lattice.origin + lattice.local - away, away))};
        };
        return fold(Steps<3U * rows>(), Splat{reached, held}, splat, [](const Splat& sofar) { return metal::any(sofar.left != 0U); }).sum;
    });
}
#endif
