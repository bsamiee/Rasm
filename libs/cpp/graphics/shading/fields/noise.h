#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#ifdef __METAL_VERSION__
#include "cellular.h"
#include "filtered.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

PRESET float metal_noise_peak_one = 1.06F;
PRESET float metal_noise_peak_two = 1.36F;
PRESET float metal_noise_peak_three = 1.92F;
PRESET float metal_noise_peak_four = 2.16F;

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum metal_noise_basis_code {
    metal_noise_basis_code_perlin,
    metal_noise_basis_code_voronoi,
    metal_noise_basis_code_gabor,
    metal_noise_basis_code_magic,
    metal_noise_basis_code_wave,
    metal_noise_basis_code_white,
    metal_noise_basis_code_shard
} metal_noise_basis_code;

typedef enum metal_fractal_code {
    metal_fractal_code_fbm,
    metal_fractal_code_multifractal,
    metal_fractal_code_hetero_terrain,
    metal_fractal_code_hybrid_multifractal,
    metal_fractal_code_ridged_multifractal
} metal_fractal_code;

typedef enum metal_voronoi_feature_code {
    metal_voronoi_feature_code_f1,
    metal_voronoi_feature_code_f2,
    metal_voronoi_feature_code_distance_to_edge,
    metal_voronoi_feature_code_n_sphere_radius
} metal_voronoi_feature_code;

typedef enum metal_wave_type_code { metal_wave_type_code_bands, metal_wave_type_code_rings } metal_wave_type_code;

typedef enum metal_wave_profile_code { metal_wave_profile_code_sine, metal_wave_profile_code_saw, metal_wave_profile_code_triangle, metal_wave_profile_code_square } metal_wave_profile_code;

typedef enum metal_octaves_limit : uint32_t { metal_octaves_limit_count = 24U, metal_octaves_limit_cells = 12U } metal_octaves_limit;

typedef enum metal_noise_limit : uint32_t { metal_noise_limit_stages = 4U, metal_noise_limit_shards = 8U } metal_noise_limit;

typedef struct metal_octaves_parameters {
    float detail PARAMETER(parameter_unit_one, 0.0F, metal_octaves_limit_count - 1U, "Octaves over the first, the last of them faded in by its fraction") USUAL(0.0F, 8.0F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of an octave over the one below it") USUAL(0.3F, 0.7F);
    float lacunarity PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Frequency of an octave over the one below it") USUAL(1.8F, 2.2F);
    float damping PARAMETER(parameter_unit_one, 0.0F, 100.0F, "How far steep ground below flattens an octave, which leaves ridges crisp and valleys smooth") USUAL(0.0F, 2.0F);
    float advection PARAMETER(parameter_unit_one, -10.0F, 10.0F, "How far an octave slides along the slope below it") USUAL(-0.5F, 0.5F);
    float turn PARAMETER(parameter_unit_radian, -6.2832F, 6.2832F, "Turn of an octave against the one below it");
} metal_octaves_parameters;

typedef struct metal_perlin_parameters {
    metal_fractal_code fractal;
    float offset;
    float gain;
} metal_perlin_parameters;

typedef struct metal_voronoi_parameters {
    metal_voronoi_feature_code feature;
    float exponent;
    float randomness;
    float smoothness;
} metal_voronoi_parameters;

typedef struct metal_gabor_parameters {
    float frequency;
    float anisotropy;
    float orientation;
} metal_gabor_parameters;

typedef struct metal_shard_parameters {
    float sharpness PARAMETER(parameter_unit_one, 0.015625F, 1000.0F, "Steepness of a break over that of the ground around it") USUAL(2.0F, 30.0F);
    uint32_t count PARAMETER(parameter_unit_one, 1, metal_noise_limit_shards, "Breaks that start in a cell");
} metal_shard_parameters;

typedef struct metal_magic_parameters {
    uint32_t depth;
} metal_magic_parameters;

typedef struct metal_wave_noise_parameters {
    metal_wave_type_code type;
    metal_wave_profile_code profile;
    float phase;
    float detail_scale;
} metal_wave_noise_parameters;

typedef struct metal_noise_source_parameters {
    float scale_x;
    float scale_y;
    float drift_x;
    float drift_y;
    float evolution;
    metal_octaves_parameters octaves;
    float distortion;
    uint32_t stages PARAMETER(parameter_unit_one, 0, metal_noise_limit_stages, "Times the distortion is bent by itself. 0 and 1 bend once");
    int32_t dimensions;
    metal_noise_basis_code basis;
    metal_perlin_parameters perlin;
    metal_voronoi_parameters voronoi;
    metal_gabor_parameters gabor;
    metal_magic_parameters magic;
    metal_wave_noise_parameters wave;
    metal_shard_parameters shard;
} metal_noise_source_parameters;

typedef struct metal_noise_parameters {
    metal_noise_source_parameters source;
    metal_packed_float3x2 frame;
    metal_seed_parameters seed;
    float fourth_coordinate;
} metal_noise_parameters;

typedef struct metal_normals_parameters {
    metal_seed_parameters seed;
    uint32_t has_lines;
    int32_t lines;
} metal_normals_parameters;

typedef struct metal_tiled_parameters {
    metal_table_texture tile;
    metal_packed_float3x2 frame;
    uint32_t has_seed;
    metal_seed_parameters seed;
} metal_tiled_parameters;

static_assert(sizeof(metal_octaves_parameters) == 24U && alignof(metal_octaves_parameters) == 4U);
static_assert(sizeof(metal_perlin_parameters) == 12U && alignof(metal_perlin_parameters) == 4U);
static_assert(sizeof(metal_voronoi_parameters) == 16U && alignof(metal_voronoi_parameters) == 4U);
static_assert(sizeof(metal_gabor_parameters) == 12U && alignof(metal_gabor_parameters) == 4U);
static_assert(sizeof(metal_shard_parameters) == 8U && alignof(metal_shard_parameters) == 4U);
static_assert(sizeof(metal_magic_parameters) == 4U && alignof(metal_magic_parameters) == 4U);
static_assert(sizeof(metal_wave_noise_parameters) == 16U && alignof(metal_wave_noise_parameters) == 4U);
static_assert(sizeof(metal_noise_source_parameters) == 128U && alignof(metal_noise_source_parameters) == 4U);
static_assert(sizeof(metal_noise_parameters) == 168U && alignof(metal_noise_parameters) == 4U);
static_assert(sizeof(metal_normals_parameters) == 20U && alignof(metal_normals_parameters) == 4U);
static_assert(sizeof(metal_tiled_parameters) == 48U && alignof(metal_tiled_parameters) == 8U);

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float noise_deviation = 0.28F;
constexpr constant float finest_relief = 1.0e-4F;
constexpr constant float brownian = 0.5F;
constexpr constant uint wander_octaves = 12U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Lattice_kernel {
    float gain;
    float width;
    float falloff;
};

constexpr constant metal::array<Lattice_kernel, 4> lattice_quadratures{
    {{2.688810F, 0.103949F, 1.570664F}, {2.812040F, 0.115659F, 1.264103F}, {2.772671F, 0.121110F, 1.159131F}, {2.797117F, 0.124183F, 1.105957F}}
};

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

struct Noise_sample {
    float value;
    float4 site;
    float4 displacement = 0.0F;
};

struct Octave {
    uint index;
    float frequency;
    float amplitude;
    float weight;
};

struct Steady_heading {
    float angle;

    auto operator()(const float2) const -> float { return angle; }
};

template <metal_wave_profile_code Code>
struct Wave_profile {
    static constexpr constant bool square = Code == metal_wave_profile_code_square;

    static constexpr auto profile() {
        if constexpr (Code == metal_wave_profile_code_sine) {
            return Profile<Sine_shape>{};
        } else {
            constexpr float rise = Code == metal_wave_profile_code_saw ? 1.0F : square ? 0.0F : 0.5F;
            return Profile<Wave_shape>{{.rise = rise, .hold = square ? 0.5F : 0.0F, .fall = Code == metal_wave_profile_code_triangle ? 0.5F : 0.0F}};
        }
    }

    static auto phase(const float x) -> float { return x - metal::rint(x) - (square ? 0.5F : 0.0F); }

    auto level(const float x) const -> float { return profile().shape.integral(phase(x)).z; }

    auto averaged(const float x, const Blur blur) const -> Response<float> {
        constexpr float widest = 0x1p8F;
        const auto whole = [&] {
            const auto cycle = profile().shape.integral(1.0F);
            return Response<float>{cycle.x, 0.0F, 0.0F, metal::fdim(cycle.y, cycle.x * cycle.x), profile().shape.steepness(1.0F)};
        };
        return blur.width >= widest ? whole() : profile().averaged(phase(x), blur);
    }
};

struct Relief_bands {
    Dual<2> height;
    Dual<2> support;
};

struct Wander {
    float4 shift;
    float4 blur_rate;
    float seen_rate = 0.0F;
    metal::float3x4 rate;
    metal::float3x4 diagonal;
    metal::float3x4 mixed;
    float deviation = 1.0F;
    float seen = 1.0F;
    float unseen_slope = 0.0F;

    auto standard() const -> float4 { return shift / deviation; }

    auto uneven(const int lane) const -> Unevenness<float> { return {shift[lane] / deviation, seen}; }

    auto uneven(const int lane, const Surface_location at) const -> Unevenness<Dual<2>> { return {along(relief(lane), at) / deviation, seen}; }

    auto relief(const int lane) const -> Dual<3> {
        const auto row = [lane](const metal::float3x4 data) { return float3(data[0][lane], data[1][lane], data[2][lane]); };
        const float3 d = row(diagonal);
        const float3 m = row(mixed);
        const metal::float3x3 bend(float3(d.x, m.x, m.z), float3(m.x, d.y, m.y), float3(m.z, m.y, d.z));
        return {shift[lane], row(rate), bend, 0.0F, 3.0F * unseen_slope};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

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

// --- [PERIODS]

static inline auto period_product(const float left, const float right) -> float {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const float product = left * right;
    const float residual = metal::fma(left, right, -product);
    return metal::select((product - metal::rint(product)) + (residual - metal::rint(residual)), 0.0F, metal::isinf(product));
}

// --- [CASCADES]

template <uint Most = metal_octaves_limit_count, typename T, typename Step>
[[gnu::always_inline]] static inline auto octave_fold(const T initial, const metal_octaves_parameters spectrum, const Step step) -> T {
#pragma METAL fp math_mode(safe)
    const float requested = spectrum.roughness == 0.0F ? 0.0F : spectrum.detail;
    const float detail = metal::isfinite(requested) ? metal::min(requested, float(Most - 1U)) : -1.0F;

    struct Held {
        T value;
        float frequency;
        float amplitude;
    };

    const auto stepped = [&](const uint index, const Held held) __attribute__((always_inline)) {
        const Octave octave{index, held.frequency, held.amplitude, metal::min(1.0F, detail - float(index) + 1.0F)};
        constexpr float finest_lattice = 0x1p60F;
        return Held{step(held.value, octave), metal::min(held.frequency * spectrum.lacunarity, finest_lattice), held.amplitude * spectrum.roughness};
    };
    return fold(Steps<Most>(metal::ceil(detail) + 1.0F), Held{initial, 1.0F, 1.0F}, stepped, [](const Held held) { return held.amplitude != 0.0F; }).value;
}

template <metal_fractal_code Law = metal_fractal_code_fbm, uint Most = metal_octaves_limit_count>
struct Octaves {
    metal_octaves_parameters spectrum;
    float offset = 0.0F;
    float gain = 0.0F;

    template <typename Source, int Rank, int L, bool Filtered, bool Tiled>
    [[gnu::always_inline]] auto operator()(const Field<Source> source, const Place<Rank, L, Filtered, Tiled> at) const -> Dual<L> {
        constexpr bool ridged = Law == metal_fractal_code_ridged_multifractal;
        constexpr bool feeding = ridged || Law == metal_fractal_code_hybrid_multifractal;
        constexpr bool multiplying = Law == metal_fractal_code_multifractal || Law == metal_fractal_code_hetero_terrain;

        struct Terrain {
            Dual<L> level;
            Dual<L> control;
            Dual<L> relief;
        };

        const auto eased_by = [&](const Dual<L>& steepness) __attribute__((always_inline)) {
            const float share = 1.0F / (1.0F + spectrum.damping * steepness.value);
            const float unsettled = spectrum.damping * spectrum.damping * steepness.variance * share * share;
            return steepness.mapped(share * (1.0F + unsettled), -spectrum.damping * share * share * (1.0F + 3.0F * unsettled), 2.0F * spectrum.damping * spectrum.damping * share * share * share);
        };
        const auto share_of = [&](const Dual<L>& control) __attribute__((always_inline)) { return Filtered ? at.averaged(Profile<Ramp_shape>{}, control) : saturate(control); };
        const auto raised = [&](const Terrain held, const Octave octave) __attribute__((always_inline)) {
            const auto scaled = at.scaled(octave.frequency).branched(octave.index);
            const auto carried = spectrum.advection != 0.0F ? scaled.moved(scaled.at + gradient(held.relief) * spectrum.advection) : scaled;
            const auto aimed = Tiled || spectrum.turn == 0.0F ? carried : carried.moved(carried.at.template turned<Rank>(bearing(spectrum.turn * float(octave.index))));
            const Dual<L> noise = source(aimed);
            const Dual<L> eased = spectrum.damping != 0.0F ? eased_by(held.relief.slope_energy()) : Dual<L>(1.0F);
            const Dual<L> relief = held.relief + noise * (octave.weight * octave.amplitude);
            const Dual<L> share = eased * (octave.weight * octave.amplitude);
            if constexpr (ridged) {
                const Dual<L> fed = share_of(held.control) * squared(offset - aimed.magnitude(noise));
                return Terrain{held.level + fed * share, fed * gain, relief};
            } else if constexpr (feeding) {
                const Dual<L> fed = share_of(held.control) * (noise + offset);
                return Terrain{held.level + fed * share, fed * eased * (gain * octave.amplitude), relief};
            } else if constexpr (multiplying) {
                return Terrain{held.level * (held.control + (noise + offset) * share), 1.0F, relief};
            } else {
                return Terrain{held.level + noise * share, held.control + octave.weight * octave.amplitude, relief};
            }
        };
        const Terrain start{float(multiplying), float(feeding || Law == metal_fractal_code_multifractal), 0.0F};
        const Terrain formed = octave_fold<Most>(start, spectrum, raised);
        return feeding || multiplying ? formed.level : formed.level * safe_div(1.0F, formed.control.value);
    }
};

struct Cascade {
    metal_octaves_parameters spectrum;
    metal_perlin_parameters law;

    template <typename Source, typename At>
    [[gnu::always_inline]] auto operator()(const Field<Source> source, const At at) const {
        return chosen<metal_fractal_code_fbm, metal_fractal_code_multifractal, metal_fractal_code_hetero_terrain, metal_fractal_code_hybrid_multifractal, metal_fractal_code_ridged_multifractal>(
            law.fractal, [&](const auto known) __attribute__((always_inline)) { return Octaves<decltype(known)::value>{spectrum, law.offset, law.gain}(source, at); });
    }
};

static inline auto fbm(const uint seed, const metal_octaves_parameters spectrum) { return gradient_noise(seed).octaves(Octaves<>{spectrum}); }

template <typename Point>
static inline auto fbm(const Point point, const metal_octaves_parameters spectrum, const uint field, const float footprint = 0.0F) -> float {
    const auto drawn = fbm(field, spectrum);
    return footprint > 0.0F ? drawn(placed(point, footprint)).value : drawn(placed(point)).value;
}

// --- [WAVELETS]

template <typename Heading = Steady_heading, uint Most = 8U>
struct Wavelets {
    float frequency;
    float spread;
    uint impulses;
    Heading heading;

    template <int Rank, int N, bool Filtered, bool Tiled>
    [[gnu::always_inline]] auto operator()(const Place<Rank, N, Filtered, Tiled> at) const -> Dual_vector<2, N> {
        constexpr int L = Lattice<Rank>::lanes;
        constexpr Impulse_kernel envelope = impulse_quadratures[L - 1];
        const auto place = at.local_place();
        const auto steps = place.footprint();
        const float seen = place.spread(envelope.width).volume.value;
        const auto passed = [&](const metal::vec<float, L> wave) {
            const float2 cycles = (wave * steps) * seen;
            const auto across = cycles.x * steps[1] - cycles.y * steps[0];
            const float power = metal::length_squared(cycles) + metal::length_squared(across) / (12.0F * envelope.width);
            return metal::sqrt(seen) * metal::exp(-(M_PI_F * M_PI_F / 6.0F) * power);
        };

        const auto aimed = [&](const float4 draw, const float2 site) {
            const float across = (draw.x - 0.5F) * spread;
            const float2 turned = bearing(heading(site) + (L == 2 ? M_PI_F : math_tau) * across);
            const float rise = L == 2 ? 0.0F : (2.0F * draw.y - 1.0F) * metal::min(2.0F * spread, 1.0F);
            const float4 whole(metal::sqrt(1.0F - rise * rise) * turned, L == 4 ? rise * bearing(math_tau * draw.z) : float2(rise, 0.0F));
            return frequency * lanes_of<L, float>([&](const int axis) { return whole[axis]; });
        };

        struct Packet {
            Dual_vector<2, L> wave;
            float2 energy;
            metal::matrix<float, L, L> lost_slope;
        };

        const float gain = noise_deviation / metal::sqrt(0.5F * float(metal::max(Steps<Most>(impulses).count, 1U)) * envelope.energy);
        const Packet summed = splatted<L>(Packet{}, place, Steps<Most>(impulses), [&](const Packet sum, const Impulse<L> impulse) __attribute__((always_inline)) {
            const float4 draw = unit_draws(pcg(impulse.words));
            const metal::vec<float, L> wave = aimed(draw, impulse.site.xy);
            const float transmission = Filtered && seen > unseen_energy ? passed(wave) : float(!Filtered);
            const float kept = transmission * metal::smoothstep(unseen_energy, 2.0F * unseen_energy, transmission * transmission);
            const float area = impulse.window.value * impulse.window.value;
            const float missing = 1.0F - kept * kept;
            const float2 energy = sum.energy + area * float2(missing, 1.0F);
            const auto slopes = Dual<L>::outer(wave, wave * (area * math_tau * math_tau)) + Dual<L>::outer(impulse.window.slope, impulse.window.slope);
            const auto lit = [&]() __attribute__((always_inline)) {
                const Dual<L> phase = impulse.along(2.0F * wave, 2.0F * draw.w);
                const Dual<L> wavelet = impulse.window * (gain * kept);
                const float2 circle(metal::cospi(phase.value), metal::sinpi(phase.value));
                const float2 rate = M_PI_F * float2(-circle.y, circle.x);
                return sum.wave
                       + Dual_vector<2, L>::made([&](const int part) __attribute__((always_inline)) { return wavelet * phase.mapped(circle[part], rate[part], -M_PI_F * M_PI_F * circle[part]); });
            };
            return Packet{kept > 0.0F ? lit() : sum.wave, energy, sum.lost_slope + slopes * missing};
        });
        const float normalization = Filtered ? safe_div(noise_deviation * noise_deviation, summed.energy.y) : 0.0F;
        const Dual<L> lost(0.0F, 0.0F, metal::matrix<float, L, L>(0.0F), normalization * summed.energy.x, summed.lost_slope * normalization);
        return Dual_vector<2, N>::made([&](const int part) __attribute__((always_inline)) { return composed<Rank>(summed.wave[part] + lost, at.at); });
    }
};

template <typename Heading, uint Most>
static inline auto gabor_noise(const Wavelets<Heading, Most> wavelets, const uint seed) {
    return field_of([wavelets](const auto& at) __attribute__((always_inline)) { return wavelets(at)[1]; }).branched(seed);
}

template <typename Heading, uint Most>
static inline auto phasor_noise(const Wavelets<Heading, Most> wavelets, const uint seed) {
    return field_of([wavelets](const auto& at) __attribute__((always_inline)) {
        const auto wave = wavelets(at);
        const auto phase = turn(wave[0], wave[1]);
        const float resolved = metal::length_squared(wave.value());
        const float hidden = 0.5F * (wave[0].variance + wave[1].variance);
        const float coherence = metal::sqrt(safe_div(resolved, resolved + hidden, 1.0F));
        return decltype(phase){phase.value, phase.slope * coherence, phase.curvature * coherence, phase.variance, phase.slope_covariance};
    }).branched(seed);
}

// --- [SHARDS]

template <int L>
[[gnu::always_inline]] static inline auto shard_row(
    const metal::matrix<float, 3, L> offset, const metal::matrix<float, 3, L> direction, const float3 squared, const metal::matrix<float, 2, L> pixel, const float sharpness) -> Dual<L> {
    const auto window = impulse_window(squared);
    const float3 points = lanes_of<3, float>([&](const int lane) { return metal::dot(offset[lane], direction[lane]); });
    const auto scaled = [](const metal::matrix<float, 3, L> axes, const float3 weights) { return metal::matrix<float, 3, L>(axes[0] * weights.x, axes[1] * weights.y, axes[2] * weights.z); };
    const auto radial = metal::transpose(offset);
    const auto along = metal::transpose(direction);
    const auto profile = Sigmoid_profile{sharpness}.averaged(points, along * pixel);
    const float3 energy = window.level * window.level;
    const float3 mixed = window.rate * profile.rate;
    const auto cross = scaled(offset, mixed) * along;
    const auto curvature =
        metal::matrix<float, L, L>(metal::dot(window.rate, profile.level)) + scaled(offset, window.bend * profile.level) * radial + scaled(direction, window.level * profile.bend) * along;
    return {
        metal::dot(window.level, profile.level),
        offset * (window.rate * profile.level) + direction * (window.level * profile.rate),
        curvature + cross + metal::transpose(cross),
        metal::dot(energy, profile.variance),
        scaled(offset, window.rate * window.rate * profile.variance) * radial + scaled(direction, energy * profile.slope_variance) * along
    };
}

static inline auto shard_noise(const float sharpness, const uint seed, const uint count = 1U) {
    const Steps<metal_noise_limit_shards> shards(metal::max(count, 1U));
    return field_of([sharpness, shards](const auto at) __attribute__((always_inline)) {
        constexpr int rank = decltype(at)::rank;
        const Impulse_kernel envelope = impulse_quadratures[rank - 1];
        const float contrast = sharpness * sharpness * envelope.width;
        const float gain = noise_deviation * metal::sqrt((1.0F + contrast) / (contrast * envelope.energy * float(shards.count)));
        const auto summed = [&](const auto place) __attribute__((always_inline)) {
            constexpr int L = decltype(place)::lanes;
            const auto lattice = Lattice<rank>::at(place.at.value(), place.period);
            const auto row = [&](const Dual<L>& sum, const uint4 mixed, const auto offset, const float3 squared) __attribute__((always_inline)) {
                const auto added = [&]() __attribute__((always_inline)) {
                    const auto normal = [&](const int lane) { return unit_gradient<rank>(pcg(cell_words(mixed[lane])), place.phase); };
                    return sum + shard_row(offset, metal::matrix<float, 3, L>(normal(0), normal(1), normal(2)), squared, place.pixel, sharpness);
                };
                return metal::any(squared < 1.0F) ? added() : sum;
            };
            const auto splat = [&](const uint index, const Dual<L>& held)
                                   __attribute__((always_inline)) { return impulse_rows<decltype(place)::repeats>(lattice, branch(place.stream, index), held, row); };
            return fold(shards, Dual<L>(), splat) * gain;
        };
        return at.resolved({0.0F, noise_deviation * noise_deviation, envelope.width, 1.0F}, [&]() __attribute__((always_inline)) { return at.local(summed); });
    }).branched(seed);
}

// --- [LATTICE_TILING]

template <typename Sample, typename Value>
static inline auto stochastic_tiling(const float2 point, const float sharpness, const uint seed, const Value mean, const Sample sample) -> Value {
    const float2 skewed = float2(point.x, 0.0F) + point.y * metal::rsqrt(3.0F) * float2(-1.0F, 2.0F);
    const float2 local = metal::fract(skewed);
    const int2 cell = int2(metal::floor(skewed));
    const bool upper = local.x + local.y > 1.0F;
    const float2 near = metal::select(local, 1.0F - local.yx, bool2(upper));
    const float3 share = metal::powr(metal::max(float3(1.0F - near.x - near.y, near), 0.0F), metal::max(sharpness, 1.0F));
    const Value sum = unrolled<0, 3>(Value(0.0F), [&](const int corner, const Value held) {
        const int2 site = cell + metal::select(int2(corner == 1, corner == 2), int2(upper), corner == 0);
        return held + share[corner] * (sample(unit_draws(site, seed)) - mean);
    });
    return mean + sum * metal::rsqrt(metal::length_squared(share));
}

// --- [NOISE_BASES]

template <metal_voronoi_feature_code Feature, int Rank, int N, bool Filtered, bool Tiled>
static inline auto voronoi_sample(
    const Place<Rank, N, Filtered, Tiled>& place, const metal_octaves_parameters octaves, const metal_voronoi_parameters record, const uint field, const float anchor = 0.5F) -> Noise_sample {
#pragma METAL fp math_mode(safe)
    constexpr int L = Lattice<Rank>::lanes;
    constexpr float least_exponent = 0x1p-5F;
    constexpr bool edge = Feature == metal_voronoi_feature_code_distance_to_edge;
    constexpr bool radius = Feature == metal_voronoi_feature_code_n_sphere_radius;
    constexpr bool second = Feature == metal_voronoi_feature_code_f2;
    const float exponent = edge || radius ? 2.0F : metal::max(record.exponent, least_exponent);
    const float axes = edge || radius ? 1.0F : metal::powr(float(Rank), -1.0F / exponent);
    const float support = (0.5F + 0.5F * record.randomness) * (second ? 2.0F : 1.0F);
    const auto norm = [&] {
        if constexpr (edge || radius) {
            return Euclidean_norm{};
        } else {
            return Minkowski_norm{exponent};
        }
    };
    const Cells<decltype(norm()), second ? 2U : 1U> cells{norm(), record.randomness, 0.0F};
    const auto shift = lanes_of<L, float>([&](const int axis) { return axis < Rank ? (0.5F - anchor) * (1.0F - record.randomness) : 0.0F; });

    struct Measured {
        float level;
        metal::vec<float, L> from;
    };

    struct Cell_octaves {
        float value;
        float mass;
        float4 site;
    };

    const auto measured = [&](const auto& found) {
        if constexpr (edge) {
            return Measured{found.border().value, found.first.from};
        } else if constexpr (radius) {
            return Measured{found.radius(), found.first.from};
        } else if constexpr (second) {
            return Measured{found.second_distance().value, found.other.from};
        } else {
            const auto blended = [&] {
                const auto soft = found.softened(0.125F * record.smoothness / M_LN2_F);
                return Measured{soft.distance, soft.from};
            };
            return record.smoothness > 0.0F ? blended() : Measured{found.distance().value, found.first.from};
        }
    };
    const auto layered = [&](const Cell_octaves held, const Octave octave) {
        const auto scaled = place.scaled(octave.frequency).branched(field);
        const Measured seen = measured(cells(scaled.moved(scaled.at + shift)));
        const float share = octave.amplitude * octave.weight;
        const auto reached = safe_div(scaled.at.value() + seen.from, metal::vec<float, L>(octave.frequency));
        const float4 site = metal::mix(held.site, lanes_of<4, float>([&](const int axis) { return axis < Rank ? reached[axis] : 0.0F; }), share);
        if constexpr (edge) {
            const float2 own = safe_div(float2(seen.level, support), float2(octave.frequency), float2(held.value, held.mass));
            const float2 before = octave.index > 0U ? float2(held.value, held.mass) : own;
            const float2 joined = metal::mix(before, float2(metal::min(before.x, own.x), own.y), share);
            return Cell_octaves{joined.x, joined.y, site};
        } else {
            const float mass = held.mass + share;
            return Cell_octaves{metal::mix(held.value, seen.level * axes, safe_div(share, mass)), mass, site};
        }
    };
    const auto sum = octave_fold<radius ? 1U : uint(metal_octaves_limit_cells)>(
        Cell_octaves{}, {.detail = radius ? 0.0F : octaves.detail, .roughness = octaves.roughness, .lacunarity = octaves.lacunarity}, layered);
    return Noise_sample{radius ? sum.value : safe_div(sum.value, edge ? sum.mass : support), sum.site};
}

template <typename At>
static inline auto voronoi_sample(const At& place, const metal_octaves_parameters octaves, const metal_voronoi_parameters record, const uint field, const float anchor = 0.5F) -> Noise_sample {
    return chosen<metal_voronoi_feature_code_f1, metal_voronoi_feature_code_f2, metal_voronoi_feature_code_distance_to_edge, metal_voronoi_feature_code_n_sphere_radius>(
        record.feature, [&](const auto known) { return voronoi_sample<decltype(known)::value>(place, octaves, record, field, anchor); });
}

static inline auto magic_sample(const float3 point, const uint depth, const float distortion, const float footprint = 0.0F) -> float3 {
    constexpr uint turns = 10U;
    constexpr uint4 negated = uint4(0b0100111100U, 0b1100000111U, 0b0010001110U, 0b1100111001U);
    constexpr uint3 written = uint3(0b0101001010U, 0b1000110001U, 0b0010000100U);
    constexpr uint sine = 0b1010010100U;
    constexpr float period = math_tau / 5.0F;
    const float3 phase = 2.0F * (metal::precise::fmod(point, float3(period)) / period);
    const float3 seed(metal::sinpi(phase.x + phase.y + phase.z), metal::cospi(-phase.x + phase.y - phase.z), -metal::cospi(-phase.x - phase.y + phase.z));
    const float turned_by = footprint / period;
    const float response = wave_response(turned_by);
    const auto turned = [&](const uint index, const float3 held) {
        const float4 signs = 1.0F - 2.0F * float4((negated >> index) & 1U);
        const float3 phases = distortion * held;
        const float angle = metal::dot(signs.xyz, metal::abs(distortion) <= FLT_MAX / 3.0F ? phases : metal::precise::fmod(phases, float3(math_tau)));
        const float wave = ((sine >> index) & 1U) != 0U ? metal::sin(angle) : metal::cos(angle);
        return metal::select(held, float3(signs.w * wave), bool3((written >> index) & 1U));
    };
    const auto swirled = [&] { return 0.5F - 0.5F * fold(Steps<turns>(depth), seed, turned); };
    const float3 carrier = (response * response) * seed;
    return depth == 0U ? 0.5F - (distortion == 0.0F ? carrier : (0.5F * carrier) / distortion) : distortion == 0.0F ? float3(0.5F) : swirled();
}

template <typename Then>
static inline auto with_profile(const metal_wave_profile_code profile, const Then then) {
    return chosen<metal_wave_profile_code_sine, metal_wave_profile_code_saw, metal_wave_profile_code_triangle, metal_wave_profile_code_square>(
        profile, [&](const auto known) { return then(Wave_profile<decltype(known)::value>{}); });
}

static inline auto wave_level(const metal_wave_profile_code profile, const float periods, const float span = 0.0F) -> float {
    return with_profile(profile, [&](const auto wave) { return span > 0.0F ? wave.averaged(periods, Blur{span, 0.0F}).level : wave.level(periods); });
}

template <int Rank>
[[gnu::always_inline]] static inline auto wave_sample(const thread metal_noise_source_parameters& source, const float4 point, const float2 carrier, const uint field, const metal::float2x2 pixel)
    -> float {
    constexpr float turns_per_unit = math_tau / 20.0F;
    const float slice = Rank == 4 ? point.w : 0.0F;
    const float2 phase = carrier - metal::rint(carrier);
    const float periods = phase.x - phase.y + (slice - metal::rint(slice)) + source.wave.phase / math_tau;
    const auto at = placed_within<Rank>(float4(point.xy, 0.0F, slice), pixel);
    const auto across = source.wave.type == metal_wave_type_code_rings && Rank > 1 ? length(at.at[0], at.at[1]) : at.at[0];
    const auto steady = across + (periods - across.value);
    const auto bent = [&]() __attribute__((always_inline)) {
        return steady + fbm(branch(field, 0U), source.octaves).scaled(turns_per_unit * source.wave.detail_scale)(at) * (source.distortion / math_tau);
    };
    const auto level = source.distortion != 0.0F ? bent() : steady;
    return with_profile(source.wave.profile, [&](const auto wave) { return at.averaged(wave, level).value; });
}

template <typename Point>
static inline auto white(const Point point, const uint field) -> float4 {
    return unit_draws(lattice_at(point).cell, field);
}

template <int Columns, int Rows>
static inline auto noise_footprint(const metal::matrix<float, Columns, Rows> frame) -> float {
    const float scale = metal::max(metal::length(frame[0]), metal::length(frame[1]));
    const auto singular = [&] {
        const auto a = frame[0] / scale;
        const auto b = frame[1] / scale;
        const float2 widths(metal::length_squared(a), metal::length_squared(b));
        return scale * metal::sqrt(0.5F * (widths.x + widths.y + metal::length(float2(widths.x - widths.y, 2.0F * metal::dot(a, b)))));
    };
    return scale > 0.0F ? singular() : 0.0F;
}

template <int Rank, int N, bool Filtered, bool Tiled>
static inline auto white(const Place<Rank, N, Filtered, Tiled> at, const uint field) -> float {
#pragma METAL fp math_mode(safe)
    constexpr int L = Lattice<Rank>::lanes;
    const auto steps = at.footprint();
    const float span = noise_footprint(steps);
    const auto lattice = Lattice<Rank>::at(at.at.value(), at.period);
    const auto drawn = [&](const metal::vec<int, L> offset) { return unit_draws(lattice.template neighbor<Tiled>(offset), field).x; };
    const auto box = [&] {
        const auto reach = 0.5F * (metal::abs(steps[0]) + metal::abs(steps[1]));
        const auto low = metal::vec<int, L>(metal::floor(lattice.local - reach));
        const auto high = metal::vec<int, L>(metal::ceil(lattice.local + reach)) - 1;
        const auto cells = Cell_window<L>::between(low, metal::max(low, high), 4U);
        return fold(Steps<1U << (2 * Rank)>(cells.count()), 0.0F, [&](const uint index, const float held) {
            const auto offset = cells[index];
            const auto left = metal::vec<float, L>(offset) - lattice.local;
            const auto covered = safe_div(metal::max(metal::min(reach, left + 1.0F) - metal::max(-reach, left), 0.0F), 2.0F * reach, metal::vec<float, L>(offset == 0));
            const float share = unrolled<0, Rank>(1.0F, [&](const int axis, const float product) { return product * covered[axis]; });
            return share > 0.0F ? held + share * drawn(offset) : held;
        });
    };
    const auto resolved = [&] { return span > FLT_MIN ? metal::mix(0.5F, box(), noise_visibility(0.5F * span)) : drawn(metal::vec<int, L>(0)); };
    return span >= 2.0F ? 0.5F : resolved();
}

// --- [FIELD_CONSTRUCTION]

template <metal_noise_basis_code Basis, int Rank>
[[gnu::noinline]] static inline auto basis_sample(const thread metal_noise_source_parameters& source, const float4 point, const uint field, const metal::float2x2 pixel) -> Noise_sample {
    constexpr uint impulses = 8U;
    constexpr uint streams = 16U;
    if constexpr (Basis == metal_noise_basis_code_magic) {
        return {metal::dot(magic_sample(point.xyz, source.magic.depth, source.distortion, noise_footprint(pixel)), float3(1.0F / 3.0F)), point};
    } else if constexpr (Basis == metal_noise_basis_code_wave) {
        return {wave_sample<Rank>(source, point, float2(source.wave.type == metal_wave_type_code_rings ? metal::length(point.xy) : point.x, point.z), field, pixel), point};
    } else {
        const auto still = placed_within<Rank>(point, pixel);
        const Steps<metal_noise_limit_stages> stages(source.distortion != 0.0F ? metal::max(source.stages, 1U) : 0U);
        const auto at = fold(stages, still, [&](const uint stage, const auto& held) __attribute__((always_inline)) {
            return still.moved(still.at + gradient_noise(branch(field, streams * stage)).vector(source.distortion)(held));
        });
        const auto way = at.at.value() - still.at.value();
        const float4 displacement = lanes_of<4, float>([&](const int axis) { return axis < Rank ? way[axis] : 0.0F; });
        if constexpr (Basis == metal_noise_basis_code_perlin) {
            const float noise = gradient_noise(branch(field, 1U)).octaves(Cascade{source.octaves, source.perlin})(at).value;
            return {source.perlin.fractal == metal_fractal_code_fbm ? 0.5F + 0.5F * noise : noise, point, displacement};
        } else if constexpr (Basis == metal_noise_basis_code_voronoi) {
            const Noise_sample cell = voronoi_sample(at, source.octaves, source.voronoi, field, 0.0F);
            return {cell.value, cell.site, displacement};
        } else if constexpr (Basis == metal_noise_basis_code_gabor) {
            return {
                0.5F
                    + 0.5F
                          * gabor_noise(Wavelets<>{.frequency = source.gabor.frequency, .spread = 1.0F - source.gabor.anisotropy, .impulses = impulses, .heading = {source.gabor.orientation}}, field)(
                              at)
                              .value,
                point,
                displacement
            };
        } else if constexpr (Basis == metal_noise_basis_code_shard) {
            constexpr float dullest = 0x1p-6F;
            return {
                0.5F
                    + 0.5F
                          * shard_noise(metal::max(source.shard.sharpness, dullest), branch(field, 1U), source.shard.count)
                              .octaves(Octaves<metal_fractal_code_fbm, metal_octaves_limit_cells>{source.octaves})(at)
                              .value,
                point,
                displacement
            };
        } else {
            return {white(at, field), point, displacement};
        }
    }
}

template <metal_noise_basis_code Basis, int Rank>
[[gnu::noinline]] static inline auto noise_sample(const thread metal_noise_source_parameters& source, const float4 point, const uint field, const metal::float2x2 pixel) -> Noise_sample {
    const float2 scale(source.scale_x, source.scale_y);
    const float2 drift(source.drift_x, source.drift_y);
    const float2 xy = (point.xy - drift) / scale;
    const float4 site(xy, point.z / scale.x + source.evolution, point.w);
    const metal::float2x2 steps(pixel[0] / scale, pixel[1] / scale);
    if constexpr (Basis == metal_noise_basis_code_wave) {
        const bool rings = source.wave.type == metal_wave_type_code_rings;
        const bool straight = !rings && source.distortion == 0.0F;
        const float period = metal::abs(scale.x);
        const float drifted = straight ? drift.x : coordinate_remainder(drift.x, period) / scale.x;
        const float distance = rings ? metal::length(xy) : coordinate_remainder(point.x, period) / scale.x - (drifted - metal::rint(drifted));
        const float time = coordinate_remainder(point.z, period) / scale.x + (source.evolution - metal::rint(source.evolution));
        const float4 place(straight ? point.x / scale.x - drift.x : xy.x, site.yzw);
        return {wave_sample<Rank>(source, place, float2(distance, time), field, steps), place};
    } else {
        return basis_sample<Basis, Rank>(source, site, field, steps);
    }
}

template <typename Then>
[[gnu::always_inline]] static inline auto with_noise(const metal_noise_source_parameters source, const Then then) {
    return chosen<metal_noise_basis_code_perlin,
        metal_noise_basis_code_voronoi,
        metal_noise_basis_code_gabor,
        metal_noise_basis_code_magic,
        metal_noise_basis_code_wave,
        metal_noise_basis_code_shard,
        metal_noise_basis_code_white>(source.basis, [&](const auto basis) { return chosen<1, 2, 3, 4>(metal::max(source.dimensions, 1), [&](const auto rank) { return then(basis, rank); }); });
}

[[gnu::always_inline]] static inline auto basis_sample(const metal_noise_source_parameters source, const float4 point, const uint field, const metal::float2x2 pixel) -> Noise_sample {
    return with_noise(source, [&](const auto basis, const auto rank) { return basis_sample<decltype(basis)::value, decltype(rank)::value>(source, point, field, pixel); });
}

[[gnu::always_inline]] static inline auto basis_sample(const metal_noise_source_parameters source, const float4 point, const uint field, const float footprint = 0.0F) -> Noise_sample {
    return basis_sample(source, point, field, metal::float2x2(footprint));
}

[[gnu::always_inline]] static inline auto noise_sample(const metal_noise_source_parameters source, const float4 point, const uint field, const metal::float2x2 pixel) -> Noise_sample {
    return with_noise(source, [&](const auto basis, const auto rank) { return noise_sample<decltype(basis)::value, decltype(rank)::value>(source, point, field, pixel); });
}

[[gnu::always_inline]] static inline auto noise_sample(const metal_noise_source_parameters source, const float4 point, const uint field, const float footprint = 0.0F) -> Noise_sample {
    return noise_sample(source, point, field, metal::float2x2(footprint));
}

[[gnu::always_inline]] static inline auto noise_pair(const metal_noise_source_parameters source, const float4 point, const uint2 fields, const float footprint = 0.0F) -> float2 {
    return with_noise(source, [&](const auto basis, const auto rank) {
        constexpr auto code = decltype(basis)::value;
        const auto sample = [&](const uint field) { return noise_sample<code, decltype(rank)::value>(source, point, field, metal::float2x2(footprint)).value; };
        const float first = sample(fields.x);
        const bool uniform = code == metal_noise_basis_code_magic || (code == metal_noise_basis_code_wave && source.distortion == 0.0F);
        return float2(first, uniform ? first : sample(fields.y));
    });
}

// --- [SELF_AFFINE_FIELDS]

static inline auto undulation(const Surface_location at, const float3 pitch, const uint seed) -> Dual<2> {
    return along(gradient_noise(seed).scaled(1.0F / metal::max(pitch, finest_relief))(at), at) * (1.0F / noise_deviation);
}

static inline auto summed_octaves(const float ratio, const float octaves) -> float {
    const float whole = metal::floor(octaves);
    const float last = metal::pow(ratio, whole);
    return safe_div(1.0F - last, 1.0F - ratio, whole) + (octaves - whole) * (octaves - whole) * last;
}

static inline auto relief_bands(const Place<3, 2, true> at, const float3 pitch, const float persistence, const uint seed, const float span = 0.0F) -> Relief_bands {
    struct Drawn {
        Dual<2> level;
        Dual<2> support;
        float power;
        float steepness;
    };

    constexpr Lattice_kernel support = lattice_quadratures[2];
    constexpr float steepness = (0.5F + support.falloff / 3.0F) / support.width;
    const float3 frequency = 1.0F / metal::max(pitch, finest_relief);
    const auto scaled = at.scaled(frequency);
    const auto across = scaled.displacement(0);
    const auto down = scaled.displacement(1);
    const auto x = length_squared(across);
    const auto y = length_squared(down);
    const auto projected = 0.5F * (x + y + length(x - y, 2.0F * dot(across, down)));
    const float spread = metal::max3(scaled.at[0].variance, scaled.at[1].variance, scaled.at[2].variance);
    const Dual<2> width = sqrt(max(projected, 12.0F * spread));
    const float rate = metal::max3(frequency.x, frequency.y, frequency.z);
    const float finest = rate * finest_relief;
    const float drawable = metal::clamp(1.0F - metal::log2(finest), 1.0F, float(metal_octaves_limit_count));
    const float lasting = persistence * persistence;
    const float growth = 4.0F * lasting;
    const float power = 1.0F / summed_octaves(lasting, drawable);
    const auto sampled = [&] {
        const float count = metal::min(-metal::log2(metal::max(width.value, FLT_MIN)), drawable);
        const auto noise = gradient_noise(seed);
        return octave_fold(Drawn{}, {.detail = count - 1.0F, .roughness = persistence, .lacunarity = 2.0F}, [&](const Drawn sum, const Octave octave) {
            const auto visible = smootherstep(saturate(2.0F * (1.0F - width * octave.frequency)));
            const auto weight = visible * (octave.amplitude * metal::min(drawable - float(octave.index), 1.0F));
            const float energy = weight.value * weight.value;
            const auto level = noise(scaled.scaled(octave.frequency).branched(octave.index)) * weight;
            const float carried = span > 0.0F ? noise_visibility(span * rate * octave.frequency) : 0.0F;
            return Drawn{sum.level + level, sum.support + level * carried, sum.power + energy, sum.steepness + energy * octave.frequency * octave.frequency};
        });
    };
    const Drawn drawn = width.value < 1.0F ? sampled() : Drawn{};
    const float lost = metal::saturate(1.0F - power * drawn.power);
    const float finer = steepness * power * metal::fdim(summed_octaves(growth, drawable), drawn.steepness);
    const auto unresolved = hidden(scaled.at[0], finer) + hidden(scaled.at[1], finer) + hidden(scaled.at[2], finer);
    const float scale = metal::sqrt(power) / noise_deviation;
    return {drawn.level * scale + Dual<2>(0.0F, 0.0F, metal::float2x2(0.0F), lost, unresolved.slope_covariance), drawn.support.without_unresolved_variance() * scale};
}

static inline auto relief_bands(const Surface_location at, const float3 pitch, const float persistence, const uint seed, const float span, const metal::float3x3 bend) -> Relief_bands {
    const auto point = Dual_vector<3, 2>::made([&](const int axis) {
        const metal::float2x2 curvature(bend[0][axis], bend[1][axis], bend[1][axis], bend[2][axis]);
        return Dual<2>(at.point[axis], float2(at.dx[axis], at.dy[axis]), curvature);
    });
    return relief_bands(Place<3, 2, true>{.at = point, .pixel = metal::float2x2(1.0F)}, pitch, persistence, seed, span);
}

static inline auto ruggedness(const Surface_location at, const float3 pitch, const float persistence, const uint seed, const metal::float3x3 bend = metal::float3x3(0.0F)) -> Dual<2> {
    return relief_bands(at, pitch, persistence, seed, 0.0F, bend).height;
}

template <uint Most = wander_octaves>
static inline auto wander(const float3 at, const float reach, const float hurst, const float ductility, const float blur, const uint seed, const float3 origin = 0.0F) -> Wander {
    constexpr float quintic = 30.0F;
    constexpr float corner_variance = 1.0F / 3.0F;
    constexpr float straight = 1.0F / 3.0F;
    constexpr float crossed = 5.0F / 14.0F;
    constexpr float smooth = 181.0F / 462.0F;
    constexpr float smooth_steepness = 10.0F / 7.0F;
    const float stated = 1.0F + metal::max(metal::log2(reach / finest_relief), 0.0F);
    const float drawable = metal::min(stated, float(Most));
    const float drawn_octaves = metal::clamp(metal::log2(reach / metal::max(2.0F * blur, FLT_MIN)), 0.0F, drawable);
    const float2 ratios = metal::exp2(float2(-2.0F * hurst, 2.0F - 2.0F * hurst));
    const float averaged = 2.0F * metal::mix(metal::mix(straight, crossed, ductility), metal::mix(crossed, smooth, ductility), ductility);
    const float steepness = 2.0F * metal::mix(1.0F, metal::mix(1.0F, smooth_steepness, ductility), ductility);
    const float whole_energy = summed_octaves(ratios.x, drawable);
    const float linear = 1.0F - ductility;
    const Wander none{
        .shift = 0.0F,
        .blur_rate = 0.0F,
        .rate = metal::float3x4(0.0F),
        .diagonal = metal::float3x4(0.0F),
        .mixed = metal::float3x4(0.0F),
        .deviation = metal::sqrt(corner_variance * averaged * averaged * averaged * whole_energy),
        .seen = 0.0F,
        .unseen_slope = safe_div(corner_variance * averaged * averaged * steepness * (summed_octaves(ratios.y, stated) - summed_octaves(ratios.y, drawn_octaves)), reach * reach)
    };
    return fold(Steps<Most>(metal::ceil(drawn_octaves)), none, [&](const uint octave, const Wander held) {
        const float frequency = metal::exp2(float(octave)) / reach;
        const uint3 words = pcg(uint3(seed, octave, 0U));
        const float3 base = metal::rint(origin * frequency);
        const float3 offset = metal::fma(origin, float3(frequency), -base) + unit_draws(words);
        const float3 point = metal::fma(at, float3(frequency), offset);
        const float3 whole = metal::floor(point);
        const int3 cell = int3(base) + int3(whole);
        const float3 local = point - whole;
        const float3 slope = local * (1.0F - local);
        const float3 rise = metal::mix(local, smootherstep(local), ductility);
        const float3 rate = metal::mix(float3(1.0F), quintic * slope * slope, ductility) * frequency;
        const float3 bend = (2.0F * quintic * ductility * frequency * frequency) * slope * (1.0F - 2.0F * local);
        const float amplitude = metal::exp2(-hurst * float(octave));
        const float share = metal::saturate(drawn_octaves - float(octave));
        const float gain = share * amplitude;
        const float change = share < 1.0F && drawn_octaves < drawable ? -amplitude * M_LOG2E_F / blur : 0.0F;
        const float span_rate = M_SQRT1_2_F * frequency;
        const float span = span_rate * blur;
        const float3 offset_to_edge = local - metal::rint(local);
        const float3 part = metal::max(span - metal::abs(offset_to_edge), 0.0F) * safe_div(1.0F, span);
        const float3 coverage = linear * part * part;
        const float3 fillet = coverage * part * (span / 6.0F);
        const float3 turn = -0.5F * frequency * metal::copysign(coverage, offset_to_edge);
        const float3 curvature = linear * frequency * frequency * part * safe_div(1.0F, span);
        const float3 widening = (span_rate / 6.0F) * coverage * (3.0F - 2.0F * part);
        const int3 extra = metal::select(int3(-1), int3(2), offset_to_edge < 0.0F);
        const auto difference = [](const auto low, const auto high, const auto beyond, const int side) { return beyond + (side < 0 ? high - 2.0F * low : low - 2.0F * high); };
        const auto corner = [&](const int x, const int y, const int z) { return signed_draws(hashed(int4(cell + int3(x, y, z), 0), words.x)); };
        const auto edge = [&](const int y, const int z) {
            const float4 low = corner(0, y, z);
            const float4 high = corner(1, y, z);
            const float4 climb = high - low;
            const float4 crease = coverage.x > 0.0F ? difference(low, high, corner(extra.x, y, z), extra.x) : float4(0.0F);
            return metal::float4x4(low + rise.x * climb + fillet.x * crease, rate.x * climb + turn.x * crease, bend.x * climb + curvature.x * crease, widening.x * crease);
        };
        struct Plane {
            metal::float4x4 along;
            metal::float3x4 across;
        };
        const auto side = [&](const int z) -> Plane {
            const auto low = edge(0, z);
            const auto high = edge(1, z);
            const auto climb = high - low;
            const auto crease = coverage.y > 0.0F ? difference(low, high, edge(extra.y, z), extra.y) : metal::float4x4(0.0F);
            const auto value = low + rise.y * climb + fillet.y * crease;
            const auto grade = rate.y * climb + turn.y * crease;
            return {metal::float4x4(value[0], value[1], value[2], value[3] + widening.y * crease[0]), metal::float3x4(grade[0], grade[1], bend.y * climb[0] + curvature.y * crease[0])};
        };
        const Plane low = side(0);
        const Plane high = side(1);
        const Plane climb{high.along - low.along, high.across - low.across};
        const auto crossed_edge = [&] {
            const Plane beyond = side(extra.z);
            return Plane{difference(low.along, high.along, beyond.along, extra.z), difference(low.across, high.across, beyond.across, extra.z)};
        };
        const Plane crease = coverage.z > 0.0F ? crossed_edge() : Plane{metal::float4x4(0.0F), metal::float3x4(0.0F)};
        const auto along = low.along + rise.z * climb.along + fillet.z * crease.along;
        const auto across = low.across + rise.z * climb.across + fillet.z * crease.across;
        const auto grade = rate.z * climb.along + turn.z * crease.along;

        const float square = span * span;
        const float cube = square * span;
        const float2 sharp = linear * span * float2(31.0F / 210.0F, 31.0F / 70.0F);
        const float2 soft = ductility * cube * (float2(1.0F / 7.0F, 5.0F / 7.0F) + span * (float2(-3.0F / 28.0F, -9.0F / 14.0F) + span * float2(1.0F / 42.0F, 1.0F / 6.0F)));
        const float2 energy = linear * float2(square, span * span_rate) * (sharp + soft - float2(1.0F, 2.0F) / 3.0F);
        const float softened = linear * span * (1.4F * linear + 6.0F * ductility * square * (1.0F - span + (2.0F / 7.0F) * square));
        const float kept = averaged + energy.x;
        const float normalized = gain * kept * kept / (averaged * averaged * averaged * whole_energy);
        const float folded = frequency * frequency * gain * gain * corner_variance * (kept * kept * softened - energy.x * (averaged + kept) * steepness);
        return Wander{
            .shift = held.shift + gain * along[0],
            .blur_rate = held.blur_rate + change * along[0] + gain * (along[3] + widening.z * crease.along[0]),
            .seen_rate = held.seen_rate + normalized * (2.0F * change * kept + 3.0F * gain * energy.y),
            .rate = held.rate + gain * metal::float3x4(along[1], across[0], grade[0]),
            .diagonal = held.diagonal + gain * metal::float3x4(along[2], across[2], bend.z * climb.along[0] + curvature.z * crease.along[0]),
            .mixed = held.mixed + gain * metal::float3x4(across[1], rate.z * climb.across[0] + turn.z * crease.across[0], grade[1]),
            .deviation = held.deviation,
            .seen = held.seen + normalized * gain * kept,
            .unseen_slope = held.unseen_slope + folded
        };
    });
}

static inline auto uneven(const float3 at, const float size, const float hurst, const float deviation, const float blur, const uint seed) -> float {
    return deviation > 0.0F && size > 0.0F ? wander(at, size, hurst, 1.0F, blur, seed).uneven(0)(deviation) : 1.0F;
}
#endif
