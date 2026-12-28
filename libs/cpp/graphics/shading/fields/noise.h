#pragma once

#include "field.h"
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
#include "repeats.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

PRESET float metal_noise_peak_one = 1.06F;
PRESET float metal_noise_peak_two = 1.36F;
PRESET float metal_noise_peak_three = 1.92F;
PRESET float metal_noise_peak_four = 2.16F;

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) metal_noise_basis_code {
    metal_noise_basis_code_perlin,
    metal_noise_basis_code_voronoi,
    metal_noise_basis_code_gabor,
    metal_noise_basis_code_magic,
    metal_noise_basis_code_wave,
    metal_noise_basis_code_white,
    metal_noise_basis_code_shard
} metal_noise_basis_code;

typedef enum __attribute__((enum_extensibility(closed))) metal_fractal_code {
    metal_fractal_code_fbm,
    metal_fractal_code_multifractal,
    metal_fractal_code_hetero_terrain,
    metal_fractal_code_hybrid_multifractal,
    metal_fractal_code_ridged_multifractal,
    metal_fractal_code_turbulence
} metal_fractal_code;

typedef enum __attribute__((enum_extensibility(closed))) metal_voronoi_feature_code {
    metal_voronoi_feature_code_f1,
    metal_voronoi_feature_code_f2,
    metal_voronoi_feature_code_distance_to_edge,
    metal_voronoi_feature_code_n_sphere_radius
} metal_voronoi_feature_code;

typedef enum __attribute__((enum_extensibility(closed))) metal_wave_type_code { metal_wave_type_code_bands, metal_wave_type_code_rings } metal_wave_type_code;

typedef enum __attribute__((enum_extensibility(closed))) metal_wave_profile_code {
    metal_wave_profile_code_sine,
    metal_wave_profile_code_saw,
    metal_wave_profile_code_triangle,
    metal_wave_profile_code_square
} metal_wave_profile_code;

typedef enum metal_octaves_limit : uint32_t { metal_octaves_limit_count = 24U, metal_octaves_limit_cells = 12U } metal_octaves_limit;

typedef enum metal_noise_limit : uint32_t { metal_noise_limit_stages = 4U, metal_noise_limit_shards = 8U } metal_noise_limit;

typedef struct SUBJECT(pattern) metal_octaves_parameters {
    float detail PARAMETER(parameter_unit_one, 0.0F, metal_octaves_limit_count - 1U, "Octaves over the first, the last of them faded in by its fraction") USUAL(0.0F, 8.0F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of an octave over the one below it") USUAL(0.3F, 0.7F);
    float lacunarity PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Frequency of an octave over the one below it") USUAL(1.8F, 2.2F);
    float damping PARAMETER(parameter_unit_one, 0.0F, 100.0F, "How far steep ground below flattens an octave, which leaves ridges crisp and valleys smooth") USUAL(0.0F, 2.0F);
    float advection PARAMETER(parameter_unit_one, -10.0F, 10.0F, "How far an octave slides along the slope below it") USUAL(-0.5F, 0.5F);
    float turn PARAMETER(parameter_unit_radian, -6.2832F, 6.2832F, "Turn of an octave against the one below it");
} metal_octaves_parameters;

typedef struct SUBJECT(pattern) metal_perlin_parameters {
    metal_fractal_code fractal;
    float offset PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Level added to each octave before the next multiplies it, for the kinds that multiply. It raises the valleys") USUAL(0.0F, 2.0F);
    float gain PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Weight a high octave gives the one above it, for ridges and hybrids") USUAL(0.0F, 4.0F);
} metal_perlin_parameters;

typedef struct SUBJECT(pattern) metal_voronoi_parameters {
    metal_voronoi_feature_code feature;
    float exponent PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Exponent of the distance: 1 for diamonds, 2 for round cells, more toward squares") USUAL(0.5F, 8.0F);
    float randomness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the points stray from a square grid");
    float smoothness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How softly neighboring cells run together");
} metal_voronoi_parameters;

typedef struct SUBJECT(pattern) metal_gabor_parameters {
    float frequency PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Waves in one cell") USUAL(1.0F, 8.0F);
    float anisotropy PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How closely the waves keep to one heading, 0 for every heading");
    float orientation PARAMETER(parameter_unit_radian, -6.2832F, 6.2832F, "Heading of the waves");
} metal_gabor_parameters;

typedef struct SUBJECT(pattern) metal_shard_parameters {
    float sharpness PARAMETER(parameter_unit_one, 0.015625F, 1000.0F, "Steepness of a break over that of the ground around it") USUAL(2.0F, 30.0F);
    uint32_t count PARAMETER(parameter_unit_one, 1, metal_noise_limit_shards, "Breaks that start in a cell");
} metal_shard_parameters;

typedef struct metal_magic_parameters {
    uint32_t depth;
} metal_magic_parameters;

typedef struct SUBJECT(pattern) metal_wave_noise_parameters {
    metal_wave_type_code type;
    metal_wave_profile_code profile;
    float phase PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Place along a wave at which the pattern starts") USUAL(-3.1416F, 3.1416F);
    float detail_scale PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Frequency of the noise that bends the waves, over theirs") USUAL(0.0F, 4.0F);
} metal_wave_noise_parameters;

typedef struct SUBJECT(pattern) metal_noise_source_parameters {
    float scale_x PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Distance from one swell or cell to the next across");
    float scale_y PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "The same distance down");
    float drift_x PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Length the pattern has moved across");
    float drift_y PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Length it has moved down");
    float evolution PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Patterns it has turned through");
    metal_octaves_parameters octaves;
    float distortion PARAMETER(parameter_unit_one, 0.0F, INFINITY, "How far another noise pulls it out of place, in lengths of a swell") USUAL(0.0F, 1.0F);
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

typedef struct LANES("level", "rank", "phase", "draw") SUBJECT(pattern) field_noise {
    field_placement place;
    packed_float3 wavelength PARAMETER(parameter_unit_drawing,
        0.0F,
        INFINITY,
        "Distance from one swell, cell or wave to the next along each axis of its place, 0 to leave an axis out so the pattern runs on along it. Where the place repeats it is fitted to close at the "
        "edge") SUBJECT(pattern);
    packed_float3 drift PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Length it travels a second along each axis") SUBJECT(motion);
    float evolution PARAMETER(parameter_unit_hertz, 0.0F, INFINITY, "Times a second it turns into another pattern, 0 to keep one") USUAL(0.0F, 4.0F) SUBJECT(motion);
    float period PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time in which its patterns come back to the first, 0 for never") USUAL(0.0F, 30.0F) SUBJECT(motion);
    uint32_t clock FIELD("Field whose seconds it moves by, counted from 1, 0 for the time of the picture");
    uint32_t seed SEED("Another draw of the same pattern");
    float distortion PARAMETER(
        parameter_unit_one, 0.0F, INFINITY, "How far another noise pulls it out of place, as a standard deviation in wavelengths. Magic noise bends each of its turns by it instead") USUAL(0.0F, 1.0F)
        SUBJECT(pattern);
    uint32_t stages PARAMETER(parameter_unit_one, 0, metal_noise_limit_stages, "Times the pull is bent by itself. 0 and 1 bend once") SUBJECT(pattern);
    metal_noise_basis_code basis MEANING("Perlin, Gabor and shards answer with a level in standard deviations about 0 and its rank, the share of the area that lies below it");
    metal_octaves_parameters octaves;
    metal_perlin_parameters perlin;
    metal_voronoi_parameters voronoi;
    uint32_t drawn MEANING("1 for the draw of the nearest Voronoi cell in the fourth lane too, which takes a second search");
    metal_gabor_parameters gabor;
    uint32_t impulses PARAMETER(parameter_unit_one, 1, 8, "Gabor wavelets in a cell, few leave it patchy") SUBJECT(quality);
    metal_magic_parameters magic;
    metal_wave_noise_parameters wave;
    metal_shard_parameters shard;
#ifdef __METAL_VERSION__
    template <typename Read>
    auto placed(Field_site at, Read read) const -> struct Noise_place;
    template <metal_noise_basis_code Basis, typename At>
    auto answered(At at, uint field) const -> Field_sample;
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} field_noise;

static_assert(sizeof(metal_octaves_parameters) == 24U && alignof(metal_octaves_parameters) == 4U);
static_assert(sizeof(metal_perlin_parameters) == 12U && alignof(metal_perlin_parameters) == 4U);
static_assert(sizeof(metal_voronoi_parameters) == 16U && alignof(metal_voronoi_parameters) == 4U);
static_assert(sizeof(metal_gabor_parameters) == 12U && alignof(metal_gabor_parameters) == 4U);
static_assert(sizeof(metal_shard_parameters) == 8U && alignof(metal_shard_parameters) == 4U);
static_assert(sizeof(metal_magic_parameters) == 4U && alignof(metal_magic_parameters) == 4U);
static_assert(sizeof(metal_wave_noise_parameters) == 16U && alignof(metal_wave_noise_parameters) == 4U);
static_assert(sizeof(metal_noise_source_parameters) == 128U && alignof(metal_noise_source_parameters) == 4U);
static_assert(sizeof(field_noise) == 180U && alignof(field_noise) == 4U && __builtin_offsetof(field_noise, clock) == 60U);
static_assert(sizeof(metal_noise_parameters) == 168U && alignof(metal_noise_parameters) == 4U);
static_assert(sizeof(metal_normals_parameters) == 20U && alignof(metal_normals_parameters) == 4U);
static_assert(sizeof(metal_tiled_parameters) == 48U && alignof(metal_tiled_parameters) == 8U);

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float noise_reach = 1.0F / 0.28F;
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

constexpr constant float gradient_steepness = (0.5F + lattice_quadratures[2].falloff / 3.0F) / lattice_quadratures[2].width;
constexpr constant float facet_steepness = 5.0F;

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

struct Octave {
    uint index;
    float frequency;
    float amplitude;
    float weight;

    auto share() const -> float { return weight * amplitude; }

    template <typename At>
    [[gnu::always_inline]] auto placed(const At at) const -> At {
        return at.scaled(frequency).branched(index);
    }
};

struct Steady_heading {
    float angle;

    auto operator()(const float2) const -> float { return angle; }
};

template <metal_wave_profile_code Code>
struct Wave_profile {
    static constexpr constant bool square = Code == metal_wave_profile_code_square;

    static auto profile() {
        if constexpr (Code == metal_wave_profile_code_sine) {
            return Repeated<Profile<Sine_shape>>{};
        } else {
            constexpr float rise = Code == metal_wave_profile_code_saw ? 1.0F : square ? 0.0F : 0.5F;
            return wave_form(rise, square ? 0.5F : 0.0F, Code == metal_wave_profile_code_triangle ? 0.5F : 0.0F);
        }
    }

    static auto phase(const float x) -> float { return x - metal::rint(x) - (square ? 0.5F : 0.0F); }

    auto level(const float x) const -> float { return profile().at(phase(x)).height; }

    auto averaged(const float x, const Blur blur) const -> Response<float> { return profile().averaged(phase(x), blur); }
};

template <int N = 2>
struct Relief_bands {
    Dual<N> height;
    Dual<N> support;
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
    float drawable = 1.0F;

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

struct Self_affine_fields {
    Wander field;
    Surface_location at;
    Dual<2> width;

    static constexpr auto oblique() -> metal::float3x3 { return metal::float3x3(float3(2.0F, -2.0F, 1.0F) / 3.0F, float3(1.0F, 2.0F, 2.0F) / 3.0F, float3(-2.0F, -1.0F, 2.0F) / 3.0F); }

    auto volume(const int lane) const -> Dual<3> { return with<&Dual<3>::variance>(field.relief(lane).pulled_back(oblique()) * (1.0F / field.deviation), metal::fdim(field.drawable, field.seen)); }

    auto operator[](const int lane) const -> Dual<2> { return along(volume(lane), at) + width.mapped(0.0F, field.blur_rate[lane] / field.deviation); }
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

template <int Rank, int Axis = 0, int Corner = 0, typename Reached, typename Named, typename Blend>
[[gnu::always_inline]] static inline auto blended_corners(const Reached reached, const uint held, const Named named, const Blend blend) {
    if constexpr (Axis == Lattice<Rank>::lanes) {
        return reached(cell_words(held), lanes_of<Lattice<Rank>::lanes, float>([](const int axis) { return Corner >> axis & 1; }));
    } else {
        const auto side = [&](const auto far) __attribute__((always_inline)) {
            constexpr int Far = decltype(far)::value;
            constexpr int Met = Corner | (Far << Axis);
            return blended_corners<Rank, Axis + 1, Met>(reached, named(held, metal::integral_constant<int, Axis>{}, metal::integral_constant<int, Met>{}), named, blend);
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
    constexpr float gain = lattice_quadratures[Rank - 1].gain;
    const auto height = [](const auto bits) { return metal::sqrt(3.0F) * (2.0F * metal::fract(0x1p-20F * bits) - 1.0F); };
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
    constexpr bool leaning = Tiled && Rank > 1;
    const auto corner = [&](const int across, const int far) {
        return as_type<metal::vec<uint, L>>(lattice.template neighbor<Tiled>(lanes_of<L, int>([&](const int axis) { return axis == 0 ? across : axis < Rank ? far : 0; })));
    };
    const metal::array<metal::vec<uint, L>, 2> cells{{corner(0, 0), corner(1, 1)}};
    const uint4 across = [&] {
        if constexpr (leaning) {
            return uint4(cells[0].x, corner(1, 0).x, corner(0, 1).x, cells[1].x);
        } else {
            return uint2(cells[0].x, cells[1].x).xyxy;
        }
    }();
    if constexpr (Rank == 2 && metal::is_same_v<Value, float>) {
        const uint4 columns = [&] {
            if constexpr (leaning) {
                return mixed_word(cell_root(field) + across);
            } else {
                return mixed_word(cell_root(field) + across.xy).xyxy;
            }
        }();
        const uint4 words = cell_word(mixed_word(columns + uint2(cells[0].y, cells[1].y).xxyy), 0);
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
        const auto named = [&](const uint held, const auto axis, const auto met) __attribute__((always_inline)) -> uint {
            constexpr int Own = decltype(axis)::value;
            constexpr int Met = decltype(met)::value;
            if constexpr (leaning && Own == 0) {
                return held;
            } else {
                const uint begun = leaning && Own == 1 ? mixed_word(held + across[Met & 3]) : held;
                return mixed_word(begun + cells[uint(Met >> Own & 1)][Own]);
            }
        };
        return blended_corners<Rank>(reached, cell_root(field), named, blend);
    }
}

static inline auto gradient_noise(const uint seed) {
    return field_of([](const auto at) __attribute__((always_inline)) {
        constexpr int rank = decltype(at)::rank;
        const Spectrum spectrum{0.0F, 1.0F, lattice_quadratures[rank - 1].width, lattice_quadratures[rank - 1].falloff};
        const auto gradient = [](const auto& place) __attribute__((always_inline)) {
            return lattice_gradient<rank, decltype(at)::repeats>(Lattice<rank>::at(place.at.value(), place.period, place.slant), place.stream, place.phase);
        };
        return at.resolved(spectrum, [&]() __attribute__((always_inline)) { return at.local(gradient); });
    }).branched(seed);
}

template <typename Value = float, typename Point>
[[gnu::always_inline]] static inline auto gradient_noise(const Point point, const uint field) -> Value {
    const auto lattice = lattice_at(point);
    return lattice_gradient<decltype(lattice)::rank, false, Value>(lattice, field);
}

static inline auto perlin_noise(const uint seed) {
    return gradient_noise(seed).then([](const auto level, const auto) __attribute__((always_inline)) { return level * (1.0F / noise_reach); });
}

template <typename Value = float, typename Point>
[[gnu::always_inline]] static inline auto perlin_noise(const Point point, const uint field) -> Value {
    return gradient_noise<Value>(point, field) * (1.0F / noise_reach);
}

static inline auto frequency_clamp(const float span) -> float { return 1.0F - metal::smoothstep(0.5F, 1.0F, span); }

template <int N>
static inline auto frequency_clamp(const Dual<N> span) -> Dual<N> {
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
    const auto lattice = Lattice<Rank>::at(at.at.value(), at.period, at.slant);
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
        const auto share_of = [&](const Dual<L>& control) __attribute__((always_inline)) { return Filtered ? at.averaged(ramp_form(), control) : saturate(control); };
        const auto raised = [&](const Terrain held, const Octave octave) __attribute__((always_inline)) {
            const auto scaled = octave.placed(at);
            const auto carried = spectrum.advection != 0.0F ? scaled.moved(scaled.at + gradient(held.relief) * spectrum.advection) : scaled;
            const auto aimed = spectrum.turn == 0.0F || metal::any(at.period > 0) ? carried : carried.moved(carried.at.template turned<Rank>(bearing(spectrum.turn * float(octave.index))));
            const Dual<L> noise = source(aimed);
            const Dual<L> eased = spectrum.damping != 0.0F ? eased_by(held.relief.slope_energy()) : Dual<L>(1.0F);
            const Dual<L> relief = held.relief + noise * octave.share();
            const Dual<L> share = eased * octave.share();
            if constexpr (ridged) {
                const Dual<L> fed = share_of(held.control) * squared(offset - aimed.magnitude(noise));
                return Terrain{held.level + fed * share, fed * gain, relief};
            } else if constexpr (feeding) {
                const Dual<L> fed = share_of(held.control) * (noise + offset);
                return Terrain{held.level + fed * share, fed * eased * (gain * octave.amplitude), relief};
            } else if constexpr (multiplying) {
                return Terrain{held.level * (held.control + (noise + offset) * share), 1.0F, relief};
            } else {
                const Dual<L> own = Law == metal_fractal_code_turbulence ? aimed.magnitude(noise) : noise;
                return Terrain{held.level + own * share, held.control + octave.share() * (Law == metal_fractal_code_fbm ? octave.share() : 1.0F), relief};
            }
        };
        const Terrain start{float(multiplying), float(feeding || Law == metal_fractal_code_multifractal), 0.0F};
        const Terrain formed = octave_fold<Most>(start, spectrum, raised);
        const float total = formed.control.value;
        return feeding || multiplying ? formed.level : formed.level * safe_div(1.0F, Law == metal_fractal_code_fbm ? metal::sqrt(total) : total);
    }
};

template <uint Most = metal_octaves_limit_count>
struct Minimum_octaves {
    metal_octaves_parameters spectrum;

    auto highest(const float first) const -> float {
        const auto joined = [&](const float held, const Octave octave) { return octave.index > 0U ? metal::mix(held, safe_div(first, octave.frequency, held), octave.share()) : first; };
        return octave_fold<Most>(first, spectrum, joined);
    }

    template <typename Source, int Rank, int L, bool Filtered, bool Tiled>
    [[gnu::always_inline]] auto operator()(const Field<Source> source, const Place<Rank, L, Filtered, Tiled> at) const -> Dual<L> {
        return octave_fold<Most>(Dual<L>(), spectrum, [&](const Dual<L>& held, const Octave octave) __attribute__((always_inline)) {
            const Dual<L> own = source(octave.placed(at)) * safe_div(1.0F, octave.frequency, INFINITY);
            const auto lower = [&]() __attribute__((always_inline)) { return own.value < held.value ? mix(held, own, octave.share()) : held; };
            return octave.index > 0U ? lower() : own;
        });
    }
};

struct Cascade {
    metal_octaves_parameters spectrum;
    metal_perlin_parameters law;

    template <typename Source, typename At>
    [[gnu::always_inline]] auto operator()(const Field<Source> source, const At at) const {
        return chosen<metal_fractal_code_fbm,
            metal_fractal_code_multifractal,
            metal_fractal_code_hetero_terrain,
            metal_fractal_code_hybrid_multifractal,
            metal_fractal_code_ridged_multifractal,
            metal_fractal_code_turbulence>(law.fractal, [&](const auto known) __attribute__((always_inline)) { return Octaves<decltype(known)::value>{spectrum, law.offset, law.gain}(source, at); });
    }
};

static inline auto fbm(const uint seed, const metal_octaves_parameters spectrum) { return gradient_noise(seed).octaves(Octaves<>{spectrum}); }

template <uint Most = metal_octaves_limit_count>
static inline auto normalized_deviation(const metal_octaves_parameters spectrum) -> float {
    const float2 summed = octave_fold<Most>(float2(0.0F), spectrum, [](const float2 sum, const Octave octave) { return sum + octave.share() * float2(1.0F, octave.share()); });
    return safe_div(metal::sqrt(summed.y), summed.x);
}

static inline auto perlin_noise(const uint seed, const metal_octaves_parameters spectrum) {
    const float scale = normalized_deviation(spectrum) / noise_reach;
    return fbm(seed, spectrum).then([scale](const auto level, const auto) __attribute__((always_inline)) { return level * scale; });
}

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

        const float gain = metal::rsqrt(0.5F * float(metal::max(Steps<Most>(impulses).count, 1U)) * envelope.energy);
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
        const float normalization = Filtered ? safe_div(1.0F, summed.energy.y) : 0.0F;
        const Dual<L> lost(0.0F, 0.0F, metal::matrix<float, L, L>(0.0F), normalization * summed.energy.x, summed.lost_slope * normalization);
        return Dual_vector<2, N>::made([&](const int part) __attribute__((always_inline)) { return composed<Rank>(summed.wave[part] + lost, at.at); });
    }
};

template <typename Heading, uint Most>
static inline auto gabor_noise(const Wavelets<Heading, Most> wavelets, const uint seed) {
    return field_of([wavelets](const auto& at) __attribute__((always_inline)) { return wavelets(at)[1]; }).branched(seed);
}

template <int N>
static inline auto phase_of(const Dual_vector<2, N> wave) -> Dual<N> {
    const Dual<N> phase = turn(wave[0], wave[1]);
    const float resolved = metal::length_squared(wave.value());
    const float hidden = 0.5F * (wave[0].variance + wave[1].variance);
    const float coherence = metal::sqrt(safe_div(resolved, resolved + hidden, 1.0F));
    return {phase.value, phase.slope * coherence, phase.curvature * coherence, phase.variance, phase.slope_covariance};
}

template <typename Heading, uint Most>
static inline auto phasor_noise(const Wavelets<Heading, Most> wavelets, const uint seed) {
    return field_of([wavelets](const auto& at) __attribute__((always_inline)) { return phase_of(wavelets(at)); }).branched(seed);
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
        const float gain = metal::sqrt((1.0F + contrast) / (contrast * envelope.energy * float(shards.count)));
        const auto summed = [&](const auto place) __attribute__((always_inline)) {
            constexpr int L = decltype(place)::lanes;
            const auto lattice = Lattice<rank>::at(place.at.value(), place.period, place.slant);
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
        return at.resolved({0.0F, 1.0F, envelope.width, 1.0F}, [&]() __attribute__((always_inline)) { return at.local(summed); });
    }).branched(seed);
}

// --- [LATTICE_TILING]

struct Tiling_start {
    float2 ahead = float2(0.0F);
    int2 cell = int2(0);
};

template <typename Sample, typename Value>
static inline auto stochastic_tiling(const float2 point, const Tiling_start start, const float sharpness, const uint seed, const Value mean, const Sample sample) -> Value {
    const float2 skewed = float2(point.x, 0.0F) + point.y * metal::rsqrt(3.0F) * float2(-1.0F, 2.0F) + start.ahead;
    const float2 local = metal::fract(skewed);
    const int2 cell = int2(metal::floor(skewed));
    const bool upper = local.x + local.y > 1.0F;
    const float2 near = metal::select(local, 1.0F - local.yx, bool2(upper));
    const float3 share = metal::powr(metal::max(float3(1.0F - near.x - near.y, near), 0.0F), metal::max(sharpness, 1.0F));
    const Value sum = unrolled<0, 3>(Value(0.0F), [&](const int corner, const Value held) {
        const int2 site = cell + metal::select(int2(corner == 1, corner == 2), int2(upper), corner == 0);
        const int2 numbered = as_type<int2>(as_type<uint2>(site) + as_type<uint2>(start.cell));
        const float2 away = float2(site) - start.ahead;
        return held + share[corner] * (sample(unit_draws(numbered, seed), float2(away.x + 0.5F * away.y, 0.5F * metal::sqrt(3.0F) * away.y)) - mean);
    });
    return mean + sum * metal::rsqrt(metal::length_squared(share));
}

template <typename Sample, typename Unseen = float>
static inline auto stochastic_tiling(
    const float2 point, const Tiling_start start, const float sharpness, const uint seed, const Normal_scores histogram, const Sample scored, const Unseen unseen = Unseen(0.0F)) -> float4 {
    return histogram.restored(stochastic_tiling(point, start, sharpness, seed, float4(0.0F), scored), unseen);
}

// --- [CELLULAR_NOISE]

static inline auto voronoi_noise(const metal_voronoi_parameters record, const metal_octaves_parameters octaves, const uint seed) {
    return field_of([record, octaves](const auto at) __attribute__((always_inline)) {
        constexpr int rank = decltype(at)::rank;
        constexpr uint most = metal_octaves_limit_cells;
        constexpr float least_exponent = 0x1p-5F;
        const float extent = 0.5F + 0.5F * record.randomness;
        const float exponent = metal::max(record.exponent, least_exponent);
        const float scale = metal::powr(float(rank), -1.0F / exponent) / extent * normalized_deviation<most>(octaves);
        const Cells<Euclidean_norm, 1U> polygons{{}, record.randomness, 0.0F};
        const Cells<Minkowski_norm> cells{{exponent}, record.randomness, 0.0F};
        const Octaves<metal_fractal_code_fbm, most> summed{octaves};
        const Minimum_octaves<most> nearest{octaves};
        const auto cornered = [&](const auto field) __attribute__((always_inline)) { return field.shifted(0.5F * (1.0F - record.randomness)); };
        return chosen<metal_voronoi_feature_code_f1, metal_voronoi_feature_code_f2, metal_voronoi_feature_code_distance_to_edge, metal_voronoi_feature_code_n_sphere_radius>(
            record.feature, [&](const auto known) __attribute__((always_inline)) {
                constexpr auto feature = decltype(known)::value;
                if constexpr (feature == metal_voronoi_feature_code_distance_to_edge) {
                    return cornered(polygons.border()).octaves(nearest)(at) * (1.0F / nearest.highest(extent));
                } else if constexpr (feature == metal_voronoi_feature_code_n_sphere_radius) {
                    return cornered(polygons.radius())(at);
                } else if constexpr (feature == metal_voronoi_feature_code_f2) {
                    return cornered(cells.second()).octaves(summed)(at) * (0.5F * scale);
                } else {
                    const auto smooth = [&]() __attribute__((always_inline)) { return cornered(cells.softened(0.125F * record.smoothness / M_LN2_F)).octaves(summed)(at) * scale; };
                    return record.smoothness > 0.0F ? smooth() : cornered(cells.distance()).octaves(summed)(at) * scale;
                }
            });
    }).branched(seed);
}

template <typename At>
static inline auto voronoi_site(const At at, const metal_voronoi_parameters record, const metal_octaves_parameters octaves) {
    constexpr int L = At::lanes;
    const bool polygonal = record.feature == metal_voronoi_feature_code_distance_to_edge || record.feature == metal_voronoi_feature_code_n_sphere_radius;
    const Cells<Minkowski_norm> cells{{polygonal ? 2.0F : record.exponent}, record.randomness, 0.0F};
    const auto offset = [&](const auto& found) {
        const auto single = [&] { return record.feature == metal_voronoi_feature_code_f2 ? found.other.from : found.first.from; };
        return record.feature == metal_voronoi_feature_code_f1 && record.smoothness > 0.0F ? found.softened(0.125F * record.smoothness / M_LN2_F).from : single();
    };
    const metal_octaves_parameters layered = with<&metal_octaves_parameters::detail>(octaves, record.feature == metal_voronoi_feature_code_n_sphere_radius ? 0.0F : octaves.detail);
    return octave_fold<metal_octaves_limit_cells>(metal::vec<float, L>(0.0F), layered, [&](const metal::vec<float, L> held, const Octave octave) {
        const auto placed = octave.placed(at);
        return metal::mix(held, safe_div(placed.at.value() + offset(cells(placed)), metal::vec<float, L>(octave.frequency)), octave.share());
    });
}

// --- [MAGIC_NOISE]

static inline auto magic_noise(const uint depth, const float distortion) {
    return field_of([depth, distortion](const auto at) __attribute__((always_inline)) {
        constexpr int N = decltype(at)::variables;
        constexpr uint turns = 10U;
        constexpr uint4 negated = uint4(0b0100111100U, 0b1100000111U, 0b0010001110U, 0b1100111001U);
        constexpr uint3 written = uint3(0b0101001010U, 0b1000110001U, 0b0010000100U);
        constexpr uint sine = 0b1010010100U;
        constexpr float period = math_tau / 5.0F;
        const auto wrapped = [](const Dual<N> phase, const float whole) { return with<&Dual<N>::value>(phase, coordinate_remainder(phase.value, whole)); };
        const auto wave = [&](const Dual<N> phase, const bool rising)
                              __attribute__((always_inline)) { return 1.0F - 2.0F * at.averaged(Wave_profile<metal_wave_profile_code_sine>{}, wrapped(phase, 1.0F) - 0.25F * float(rising)); };
        const auto place = Dual_vector<3, N>::made([&](const int axis) { return axis < decltype(at)::rank ? wrapped(at.at[axis], period) * (1.0F / period) : Dual<N>(); });
        const Dual_vector<3, N> seed{{{wave(dot(place, float3(1.0F)), true), wave(dot(place, float3(-1.0F, 1.0F, -1.0F)), false), -wave(dot(place, float3(-1.0F, -1.0F, 1.0F)), false)}}};
        const auto turned = [&](const uint index, const Dual_vector<3, N>& held) __attribute__((always_inline)) {
            const float4 signs = 1.0F - 2.0F * float4((negated >> index) & 1U);
            const Dual<N> next = wave(dot(held, signs.xyz * (distortion / math_tau)), ((sine >> index) & 1U) != 0U) * signs.w;
            return Dual_vector<3, N>::made([&](const int axis) __attribute__((always_inline)) { return ((written[axis] >> index) & 1U) != 0U ? next : held[axis]; });
        };
        const float scale = distortion == 0.0F ? float(depth == 0U) : 0.5F / (depth == 0U ? distortion : 1.0F);
        const auto swirled = fold(Steps<turns>(distortion == 0.0F ? 0U : depth), seed, turned);
        return 0.5F - dot(swirled, float3(scale / 3.0F));
    });
}

// --- [WAVE_NOISE]

template <typename Then>
static inline auto with_profile(const metal_wave_profile_code profile, const Then then) {
    return chosen<metal_wave_profile_code_sine, metal_wave_profile_code_saw, metal_wave_profile_code_triangle, metal_wave_profile_code_square>(
        profile, [&](const auto known) { return then(Wave_profile<decltype(known)::value>{}); });
}

static inline auto wave_level(const metal_wave_profile_code profile, const float periods, const float span = 0.0F) -> float {
    return with_profile(profile, [&](const auto wave) { return span > 0.0F ? wave.averaged(periods, Blur{span, 0.0F}).level : wave.level(periods); });
}

static inline auto wave_periods(const metal_wave_noise_parameters wave, const float3 turns) -> float {
    const float3 part = turns - metal::rint(turns);
    return part.x - part.y + part.z + wave.phase / math_tau;
}

template <typename At>
[[gnu::always_inline]] static inline auto wave_noise(
    const At at, const metal_wave_noise_parameters record, const metal_octaves_parameters octaves, const float distortion, const float periods, const uint seed) {
    constexpr float turns_per_unit = math_tau / 20.0F;
    const auto across = record.type == metal_wave_type_code_rings && At::rank > 1 ? length(at.at[0], at.at[1]) : at.at[0];
    const auto steady = across + (periods - across.value);
    const auto bent = [&]() __attribute__((always_inline)) { return steady + perlin_noise(seed, octaves).scaled(turns_per_unit * record.detail_scale)(at) * (distortion / math_tau); };
    const auto phase = distortion != 0.0F ? bent() : steady;
    return with_profile(record.profile, [&](const auto wave) { return at.averaged(wave, phase); });
}

static inline auto wave_noise(const metal_wave_noise_parameters record, const metal_octaves_parameters octaves, const float distortion, const uint seed) {
    return field_of([=](const auto at) __attribute__((always_inline)) {
        constexpr int rank = decltype(at)::rank;
        const auto place = at.at.value();
        const float distance = record.type == metal_wave_type_code_rings && rank > 1 ? metal::length(place.xy) : place.x;
        const float2 beyond = lanes_of<2, float>([&](const int axis) { return axis + 2 < rank ? place[axis + 2] : 0.0F; });
        return wave_noise(at, record, octaves, distortion, wave_periods(record, float3(distance, beyond)), seed);
    });
}

// --- [WHITE_NOISE]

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

static inline auto white_noise(const uint seed) {
    return field_of([](const auto at) {
#pragma METAL fp math_mode(safe)
        constexpr int rank = decltype(at)::rank;
        constexpr int L = decltype(at)::lanes;
        constexpr int N = decltype(at)::variables;
        const auto steps = at.footprint();
        const auto lattice = Lattice<rank>::at(at.at.value(), at.period, at.slant);
        const auto reach = 0.5F * (metal::abs(steps[0]) + metal::abs(steps[1]));
        const float seen = frequency_clamp(0.5F * noise_footprint(steps));
        const auto low = metal::vec<int, L>(metal::floor(lattice.local - reach));
        const auto high = metal::vec<int, L>(metal::ceil(lattice.local + reach)) - 1;
        const auto cells = Cell_window<L>::between(low, metal::max(low, high), 4U);
        const float2 sum = fold(Steps<1U << (2 * rank)>(seen > 0.0F ? cells.count() : 0U), float2(0.0F), [&](const uint index, const float2 held) {
            const auto offset = cells[index];
            const auto left = metal::vec<float, L>(offset) - lattice.local;
            const auto covered = safe_div(metal::max(metal::min(reach, left + 1.0F) - metal::max(-reach, left), 0.0F), 2.0F * reach, metal::vec<float, L>(offset == 0));
            const float share = unrolled<0, rank>(1.0F, [&](const int axis, const float product) { return product * covered[axis]; });
            const auto drawn = [&] { return unit_draws(lattice.template neighbor<decltype(at)::repeats>(offset), at.stream).x; };
            return share > 0.0F ? held + share * float2(drawn(), share) : held;
        });
        return Dual<N>(metal::mix(0.5F, sum.x, seen), 0.0F, metal::matrix<float, N, N>(0.0F), (1.0F - seen * seen * sum.y) / 12.0F);
    }).branched(seed);
}

// --- [NOISE_SOURCES]

template <typename At>
[[gnu::always_inline]] static inline auto domain_warped(const At still, const float amount, const uint stages, const uint seed) -> At {
    constexpr uint streams = 16U;
    const Steps<metal_noise_limit_stages> steps(amount != 0.0F ? metal::max(stages, 1U) : 0U);
    return fold(
        steps, still, [&](const uint stage, const At& held) __attribute__((always_inline)) { return still.moved(still.at + gradient_noise(branch(seed, streams * stage)).vector(amount)(held)); });
}

template <metal_noise_basis_code Basis, typename At>
[[gnu::always_inline]] static inline auto source_noise(const thread metal_noise_source_parameters& source, const At still, const float periods, const uint field) -> Dual<At::variables> {
    if constexpr (Basis == metal_noise_basis_code_magic) {
        return magic_noise(source.magic.depth, source.distortion)(still);
    } else if constexpr (Basis == metal_noise_basis_code_wave) {
        return wave_noise(still, source.wave, source.octaves, source.distortion, periods, branch(field, 0U));
    } else {
        const auto at = domain_warped(still, source.distortion / noise_reach, source.stages, field);
        if constexpr (Basis == metal_noise_basis_code_perlin) {
            const auto level = perlin_noise(branch(field, 1U)).octaves(Cascade{source.octaves, source.perlin})(at);
            return source.perlin.fractal == metal_fractal_code_fbm ? 0.5F + level * (0.5F * normalized_deviation(source.octaves)) : level;
        } else if constexpr (Basis == metal_noise_basis_code_voronoi) {
            return voronoi_noise(source.voronoi, source.octaves, field)(at);
        } else if constexpr (Basis == metal_noise_basis_code_gabor) {
            constexpr uint impulses = 8U;
            const Wavelets<> wavelets{.frequency = source.gabor.frequency, .spread = 1.0F - source.gabor.anisotropy, .impulses = impulses, .heading = {source.gabor.orientation}};
            return 0.5F + gabor_noise(wavelets, field)(at) * (0.5F / noise_reach);
        } else if constexpr (Basis == metal_noise_basis_code_shard) {
            constexpr float dullest = 0x1p-6F;
            const Octaves<metal_fractal_code_fbm, metal_octaves_limit_cells> octaves{source.octaves};
            const float scale = normalized_deviation<metal_octaves_limit_cells>(source.octaves) / noise_reach;
            return 0.5F + shard_noise(metal::max(source.shard.sharpness, dullest), branch(field, 1U), source.shard.count).octaves(octaves)(at) * (0.5F * scale);
        } else {
            return white_noise(field)(at);
        }
    }
}

template <typename Value, metal_noise_basis_code Basis, int Rank>
[[gnu::noinline]] static inline auto source_level(const thread metal_noise_source_parameters& source, const float4 point, const float3 turns, const uint field, const metal::float2x2 pixel) -> Value {
    constexpr int L = Place<Rank, 2>::lanes;
    const bool waving = Basis == metal_noise_basis_code_wave;
    const auto lanes = Dual_vector<L, 2>::made(
        [&](const int axis) { return axis < Rank ? Dual<2>(waving && axis == 2 ? 0.0F : point[axis], axis < 2 ? float2(pixel[0][axis], pixel[1][axis]) : float2(0.0F)) : Dual<2>(); });
    const Dual<2> level = source_noise<Basis>(source, Place<Rank, 2, true>{lanes, metal::float2x2(1.0F), metal::vec<int, L>(0), 0U, 0U}, wave_periods(source.wave, turns), field);
    if constexpr (metal::is_same_v<Value, float>) {
        return level.value;
    } else {
        return level;
    }
}

template <typename Then>
[[gnu::always_inline]] static inline auto with_basis(const metal_noise_basis_code basis, const int dimensions, const Then then) {
    return chosen<metal_noise_basis_code_perlin,
        metal_noise_basis_code_voronoi,
        metal_noise_basis_code_gabor,
        metal_noise_basis_code_magic,
        metal_noise_basis_code_wave,
        metal_noise_basis_code_shard,
        metal_noise_basis_code_white>(basis, [&](const auto known) { return chosen<1, 2, 3, 4>(metal::max(dimensions, 1), [&](const auto rank) { return then(known, rank); }); });
}

template <typename Value = Dual<2>, typename Pixel = float>
[[gnu::always_inline]] static inline auto basis_sample(const metal_noise_source_parameters source, const float4 point, const uint field, const Pixel pixel = 0.0F) -> Value {
    return with_basis(source.basis, source.dimensions, [&](const auto basis, const auto rank) {
        constexpr int axes = decltype(rank)::value;
        const float distance = source.wave.type == metal_wave_type_code_rings ? metal::length(point.xy) : point.x;
        return source_level<Value, decltype(basis)::value, axes>(source, point, float3(distance, point.z, axes == 4 ? point.w : 0.0F), field, metal::float2x2(pixel));
    });
}

template <typename Value, metal_noise_basis_code Basis, int Rank>
[[gnu::always_inline]] static inline auto noise_sample(const thread metal_noise_source_parameters& source, const float4 point, const uint field, const metal::float2x2 pixel) -> Value {
    const float2 scale(source.scale_x, source.scale_y);
    const float2 drift(source.drift_x, source.drift_y);
    const float2 xy = (point.xy - drift) / scale;
    const float slice = Rank == 4 ? point.w : 0.0F;
    const float4 site(xy, point.z / scale.x + source.evolution, point.w);
    const metal::float2x2 steps(pixel[0] / scale, pixel[1] / scale);
    if constexpr (Basis == metal_noise_basis_code_wave) {
        const bool rings = source.wave.type == metal_wave_type_code_rings;
        const bool straight = !rings && source.distortion == 0.0F;
        const float period = metal::abs(scale.x);
        const float drifted = straight ? drift.x : coordinate_remainder(drift.x, period) / scale.x;
        const float distance = rings ? metal::length(xy) : coordinate_remainder(point.x, period) / scale.x - (drifted - metal::rint(drifted));
        const float time = coordinate_remainder(point.z, period) / scale.x + (source.evolution - metal::rint(source.evolution));
        return source_level<Value, Basis, Rank>(source, float4(straight ? point.x / scale.x - drift.x : xy.x, site.yzw), float3(distance, time, slice), field, steps);
    } else {
        return source_level<Value, Basis, Rank>(source, site, float3(0.0F), field, steps);
    }
}

template <typename Value = Dual<2>, typename Pixel = float>
[[gnu::always_inline]] static inline auto noise_sample(const metal_noise_source_parameters source, const float4 point, const uint field, const Pixel pixel = 0.0F) -> Value {
    return with_basis(source.basis, source.dimensions, [&](const auto basis, const auto rank) {
        return noise_sample<Value, decltype(basis)::value, decltype(rank)::value>(source, point, field, metal::float2x2(pixel));
    });
}

[[gnu::always_inline]] static inline auto noise_pair(const metal_noise_source_parameters source, const float4 point, const uint2 fields, const float footprint = 0.0F) -> float2 {
    return with_basis(source.basis, source.dimensions, [&](const auto basis, const auto rank) {
        constexpr auto code = decltype(basis)::value;
        const auto sample = [&](const uint field) { return noise_sample<float, code, decltype(rank)::value>(source, point, field, metal::float2x2(footprint)); };
        const float first = sample(fields.x);
        const bool uniform = code == metal_noise_basis_code_magic || (code == metal_noise_basis_code_wave && source.distortion == 0.0F);
        return float2(first, uniform ? first : sample(fields.y));
    });
}

// --- [SELF_AFFINE_FIELDS]

static inline auto summed_octaves(const float ratio, const float octaves) -> float {
    const float whole = metal::floor(octaves);
    const float last = metal::pow(ratio, whole);
    return safe_div(1.0F - last, 1.0F - ratio, whole) + (octaves - whole) * (octaves - whole) * last;
}

static inline auto facet_noise(const uint seed) {
    return field_of([](const auto at) __attribute__((always_inline)) {
        return at.local([](const auto place) __attribute__((always_inline)) -> Dual<3> {
            constexpr float gain = 2.7386128F;
            const auto lattice = Lattice<3>::at(place.at.value() + unit_draws(pcg(uint3(place.stream, 0U, 0U))), place.period, place.slant);
            const float3 x = lattice.local;
            const bool3 after(x.y > x.x, x.z > x.x, x.z > x.y);
            const int3 before(int(after.x) + int(after.y), int(!after.x) + int(after.z), int(!after.y) + int(!after.z));
            const float4 levels =
                lanes_of<4, float>([&](const int corner) { return gain * signed_draws(hashed(lattice.template neighbor<decltype(place)::repeats>(int3(before < corner)), place.stream)).x; });
            const float3 slope = lanes_of<3, float>([&](const int axis) { return levels[before[axis] + 1] - levels[before[axis]]; });
            return {levels.x + metal::dot(x, slope), slope};
        });
    }).branched(seed);
}

template <uint Most, int N, typename Noise>
[[gnu::always_inline]] static inline auto self_affine(
    const Place<3, N, true> at, const metal::float2x2 sides, const float3 wavelength, const float hurst, const float finest, const float span, const float steepness, const Noise noise)
    -> Relief_bands<N> {
    struct Drawn {
        Dual<N> level;
        Dual<N> support;
        float power;
        float steepness;
    };

    const float shortest = metal::max(finest, finest_relief);
    const float3 longest = metal::max(wavelength, shortest);
    const float3 frequency = 1.0F / longest;
    const auto scaled = at.repeating(sides, longest);
    const auto across = scaled.displacement(0);
    const auto down = scaled.displacement(1);
    const auto x = length_squared(across);
    const auto y = length_squared(down);
    const auto projected = 0.5F * (x + y + length(x - y, 2.0F * dot(across, down)));
    const float spread = metal::max3(scaled.at[0].variance, scaled.at[1].variance, scaled.at[2].variance);
    const Dual<N> width = sqrt(max(projected, 12.0F * spread));
    const float rate = metal::max3(frequency.x, frequency.y, frequency.z);
    const float drawable = metal::clamp(1.0F - metal::log2(rate * shortest), 1.0F, float(Most));
    const float persistence = metal::exp2(-hurst);
    const float lasting = persistence * persistence;
    const float power = 1.0F / summed_octaves(lasting, drawable);
    const auto sampled = [&] {
        const float count = metal::min(-metal::log2(metal::max(width.value, FLT_MIN)), drawable);
        return octave_fold<Most>(Drawn{}, {.detail = count - 1.0F, .roughness = persistence, .lacunarity = 2.0F}, [&](const Drawn sum, const Octave octave) {
            const auto visible = smootherstep(saturate(2.0F * (1.0F - width * octave.frequency)));
            const auto weight = visible * (octave.amplitude * metal::min(drawable - float(octave.index), 1.0F));
            const float energy = weight.value * weight.value;
            const auto level = noise(octave.placed(scaled)) * weight;
            const float carried = span > 0.0F ? frequency_clamp(span * rate * octave.frequency) : 0.0F;
            return Drawn{sum.level + level, sum.support + level * carried, sum.power + energy, sum.steepness + energy * octave.frequency * octave.frequency};
        });
    };
    const Drawn drawn = width.value < 1.0F ? sampled() : Drawn{};
    const float lost = metal::saturate(1.0F - power * drawn.power);
    const float finer = steepness * power * metal::fdim(summed_octaves(4.0F * lasting, drawable), drawn.steepness);
    const auto unresolved = unrolled<0, 3>(metal::matrix<float, N, N>(0.0F),
        [&](const int axis, const metal::matrix<float, N, N> sum) { return sum + (scaled.at[axis].slope_covariance + Dual<N>::outer(scaled.at[axis].slope, scaled.at[axis].slope)) * finer; });
    const float scale = metal::sqrt(power);
    return {drawn.level * scale + Dual<N>(0.0F, 0.0F, metal::matrix<float, N, N>(0.0F), lost, unresolved), drawn.support.without_unresolved_variance() * scale};
}

template <uint Most = metal_octaves_limit_count>
static inline auto self_affine(const Dual_vector<3, 2> at,
    const float3 wavelength,
    const float hurst,
    const uint seed,
    const float finest = finest_relief,
    const float span = 0.0F,
    const metal::float2x2 sides = metal::float2x2(0.0F)) -> Relief_bands<> {
    return self_affine<Most>(Place<3, 2, true>{at, metal::float2x2(1.0F), int3(0), 0U, 0U}, sides, wavelength, hurst, finest, span, gradient_steepness, gradient_noise(seed));
}

template <uint Most = metal_octaves_limit_count>
static inline auto self_affine(const Surface_location at, const float3 wavelength, const float hurst, const uint seed, const float finest = finest_relief, const float span = 0.0F) -> Relief_bands<> {
    return self_affine<Most>(at.coordinates(), wavelength, hurst, seed, finest, span, metal::float2x2(at.sides[0].xy, at.sides[1].xy));
}

static inline auto undulation(const Surface_location at, const float3 pitch, const uint seed) -> Dual<2> {
    return along(gradient_noise(seed).repeating(metal::float2x2(at.sides[0].xy, at.sides[1].xy), metal::max(pitch, finest_relief))(at), at);
}

template <uint Most = wander_octaves>
static inline auto wander(const float3 at,
    const float reach,
    const float hurst,
    const float ductility,
    const float blur,
    const uint seed,
    const float3 origin = 0.0F,
    const float finest = finest_relief,
    const float smoothing = 0.0F) -> Wander {
    constexpr float quintic = 30.0F;
    constexpr float corner_variance = 1.0F / 3.0F;
    constexpr float straight = 1.0F / 3.0F;
    constexpr float crossed = 5.0F / 14.0F;
    constexpr float smooth = 181.0F / 462.0F;
    constexpr float smooth_steepness = 10.0F / 7.0F;
    const auto octaves_above = [&](const float width) { return metal::log2(reach / metal::max(2.0F * width, FLT_MIN)); };
    const float stated = 1.0F + metal::max(metal::log2(reach / metal::max(finest, finest_relief)), 0.0F);
    const float drawable = metal::min(stated, float(Most));
    const float drawn_octaves = metal::clamp(octaves_above(metal::max(blur, smoothing)), 0.0F, drawable);
    const float smoothed = metal::clamp(octaves_above(smoothing), 0.0F, stated);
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
        .unseen_slope = safe_div(corner_variance * averaged * averaged * steepness * (summed_octaves(ratios.y, smoothed) - summed_octaves(ratios.y, drawn_octaves)), reach * reach),
        .drawable = summed_octaves(ratios.x, metal::min(smoothed, drawable)) / whole_energy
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
        const bool widens = blur > smoothing;
        const float change = widens && share < 1.0F && drawn_octaves < drawable ? -amplitude * M_LOG2E_F / blur : 0.0F;
        const float span = M_SQRT1_2_F * frequency * metal::max(blur, smoothing);
        const float span_rate = widens ? M_SQRT1_2_F * frequency : 0.0F;
        const float3 offset_to_edge = local - metal::rint(local);
        const float3 part = metal::max(span - metal::abs(offset_to_edge), 0.0F) * safe_div(1.0F, span);
        const float3 coverage = linear * part * part;
        const float3 fillet = coverage * part * (span / 6.0F);
        const float3 turn = -0.5F * frequency * metal::copysign(coverage, offset_to_edge);
        const float3 curvature = linear * frequency * frequency * part * safe_div(1.0F, span);
        const float3 widening = (span_rate / 6.0F) * coverage * (3.0F - 2.0F * part);
        const int3 extra = metal::select(int3(-1), int3(2), offset_to_edge < 0.0F);
        const auto difference = [](const auto low, const auto high, const auto beyond, const int side) { return beyond + (side < 0 ? high - 2.0F * low : low - 2.0F * high); };
        const auto stepped = [](const uint prefix, const int place) { return mixed_word(prefix + as_type<uint>(place)); };
        const auto edge = [&](const int y, const uint sheet) {
            const uint row = stepped(sheet, cell.y + y);
            const auto corner = [&](const int x) { return signed_draws(cell_words(stepped(row, cell.x + x))); };
            const float4 low = corner(0);
            const float4 high = corner(1);
            const float4 climb = high - low;
            const float4 crease = coverage.x > 0.0F ? difference(low, high, corner(extra.x), extra.x) : float4(0.0F);
            return metal::float4x4(low + rise.x * climb + fillet.x * crease, rate.x * climb + turn.x * crease, bend.x * climb + curvature.x * crease, widening.x * crease);
        };
        struct Plane {
            metal::float4x4 along;
            metal::float3x4 across;
        };
        const auto side = [&](const int z) -> Plane {
            const uint sheet = stepped(cell_root(words.x), cell.z + z);
            const auto low = edge(0, sheet);
            const auto high = edge(1, sheet);
            const auto climb = high - low;
            const auto crease = coverage.y > 0.0F ? difference(low, high, edge(extra.y, sheet), extra.y) : metal::float4x4(0.0F);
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
            .unseen_slope = held.unseen_slope + folded,
            .drawable = held.drawable
        };
    });
}

template <uint Most = wander_octaves>
static inline auto self_affine_fields(const Surface_location at,
    const float wavelength,
    const float hurst,
    const float ductility,
    const uint seed,
    const float finest = finest_relief,
    const float smoothing = 0.0F,
    const float3 origin = 0.0F) -> Self_affine_fields {
    const auto turn = Self_affine_fields::oblique();
    const Dual<2> width = at.pixel();
    return {wander<Most>(turn * at.point, wavelength, hurst, ductility, width.value, seed, turn * origin, finest, smoothing), at, width};
}

static inline auto uneven(const float3 at, const float size, const float hurst, const float deviation, const float blur, const uint seed) -> float {
    return deviation > 0.0F && size > 0.0F ? wander(at, size, hurst, 1.0F, blur, seed).uneven(0)(deviation) : 1.0F;
}

// --- [NOISE_FIELDS]

struct Noise_place {
    float4 at;
    metal::float2x4 steps;
    float4 hidden;
    int4 period;
    int rank;

    template <int Rank>
    [[gnu::always_inline]] auto place() const -> Place<Rank, 2, true, true> {
        constexpr int L = Place<Rank, 2>::lanes;
        const auto axes =
            Dual_vector<L, 2>::made([&](const int axis) { return axis < Rank ? Dual<2>(at[axis], float2(steps[0][axis], steps[1][axis]), metal::float2x2(0.0F), hidden[axis]) : Dual<2>(); });
        return {axes, metal::float2x2(1.0F), lanes_of<L, int>([&](const int axis) { return axis < Rank ? period[axis] : 0; }), 0U, 0U};
    }
};

template <typename Read>
[[gnu::always_inline]] inline auto field_noise::placed(const Field_site at, const Read read) const -> Noise_place {
    const Field_site laid = place(read.placed(read.timed(at, clock), place.basis));
    const float4 rate(safe_div(float3(1.0F), float3(wavelength)), evolution);
    const float4 whole(laid.period(), period);
    const float4 laps = whole * rate;
    const float4 cells = lanes_of<4, float>([&](const int axis) { return laps[axis] > 0.0F ? metal::max(pattern_repeat_count(laps[axis], metal::floor(laps[axis])), 1.0F) : 0.0F; });
    const float4 fitted = metal::select(rate, safe_div(cells, whole), cells > 0.0F);
    const uint4 varying = uint4(fitted > 0.0F);
    const uint4 before(0U, varying.x, varying.x + varying.y, varying.x + varying.y + varying.z);
    const auto packed = [&](const float4 along) { return lanes_of<4, float>([&](const int lane) { return metal::dot(along, float4(varying * uint4(before == uint(lane)))); }); };
    const float4 travel(float3(drift), -1.0F);
    const float4 swept = travel * laid.shutter * fitted;
    return {
        packed((float4(laid.point, 0.0F) - travel * laid.time) * fitted),
        metal::float2x4(packed(float4(laid.dx, 0.0F) * fitted), packed(float4(laid.dy, 0.0F) * fitted)),
        packed(swept * swept / 12.0F),
        int4(packed(cells)),
        metal::max(int(before.w + varying.w), 1)
    };
}

template <metal_noise_basis_code Basis, typename At>
[[gnu::always_inline]] inline auto field_noise::answered(const At at, const uint field) const -> Field_sample {
    const auto ranked_level = [](const Dual<2> level) { return Field_sample(beyond_slope(level), beyond_slope(ranked(level))); };
    if constexpr (Basis == metal_noise_basis_code_perlin) {
        return ranked_level(gradient_noise(field).octaves(Cascade{octaves, perlin})(at));
    } else if constexpr (Basis == metal_noise_basis_code_gabor) {
        const Wavelets<> wavelets{.frequency = gabor.frequency, .spread = 1.0F - gabor.anisotropy, .impulses = impulses, .heading = {gabor.orientation}};
        const auto waves = wavelets(at.branched(field));
        return Field_sample(beyond_slope(waves[1]), beyond_slope(ranked(waves[1])), beyond_slope(phase_of(waves)));
    } else if constexpr (Basis == metal_noise_basis_code_shard) {
        constexpr float dullest = 0x1p-6F;
        return ranked_level(shard_noise(metal::max(shard.sharpness, dullest), field, shard.count).octaves(Octaves<metal_fractal_code_fbm, metal_octaves_limit_cells>{octaves})(at));
    } else if constexpr (Basis == metal_noise_basis_code_voronoi) {
        const auto own = [&] {
            return Cells<Minkowski_norm, 1U>{{voronoi.exponent}, voronoi.randomness, 0.0F}(at.branched(field).branched(0U).moved(at.at + 0.5F * (1.0F - voronoi.randomness))).level();
        };
        return Field_sample(beyond_slope(voronoi_noise(voronoi, octaves, field)(at)), Dual<2>(), Dual<2>(), drawn != 0U ? own() : Dual<2>());
    } else if constexpr (Basis == metal_noise_basis_code_wave) {
        const float bending = safe_div(distortion * math_tau * noise_reach, normalized_deviation(octaves));
        return beyond_slope(wave_noise(wave, octaves, bending, field)(at));
    } else if constexpr (Basis == metal_noise_basis_code_magic) {
        constexpr float repeat = math_tau / 5.0F;
        return beyond_slope(magic_noise(magic.depth, distortion)(at.moved(at.at * repeat)));
    } else {
        return white_noise(field)(at);
    }
}

template <metal_noise_basis_code Basis, int Rank>
[[gnu::noinline]] static inline auto noise_answer(const thread field_noise& noise, const thread Noise_place& laid) -> Field_sample {
    constexpr bool bends = Basis != metal_noise_basis_code_wave && Basis != metal_noise_basis_code_magic;
    const uint field = branch(noise.seed, 0U);
    return noise.template answered<Basis>(domain_warped(laid.template place<Rank>(), bends ? noise.distortion : 0.0F, noise.stages, field), branch(field, 1U));
}

template <typename Read>
[[gnu::always_inline]] inline auto field_noise::operator()(const Field_site at, const Read read) const -> Field_sample {
    const field_noise own = *this;
    const Noise_place laid = placed(at, read);
    return with_basis(basis, laid.rank, [&](const auto known, const auto rank) { return noise_answer<decltype(known)::value, decltype(rank)::value>(own, laid); });
}

#endif
