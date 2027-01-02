#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"

#include "field.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"

#include "cellular.h"
#include "filtered.h"
#include "repeats.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) shading_noise_basis : uint32_t {
    shading_noise_basis_perlin,
    shading_noise_basis_voronoi,
    shading_noise_basis_gabor,
    shading_noise_basis_magic,
    shading_noise_basis_wave,
    shading_noise_basis_white,
    shading_noise_basis_shard
} shading_noise_basis;

typedef enum __attribute__((enum_extensibility(closed))) shading_fractal : uint32_t {
    shading_fractal_fbm,
    shading_fractal_multifractal,
    shading_fractal_hetero_terrain,
    shading_fractal_hybrid_multifractal,
    shading_fractal_ridged_multifractal,
    shading_fractal_turbulence
} shading_fractal;

typedef enum __attribute__((enum_extensibility(closed))) shading_voronoi_feature : uint32_t {
    shading_voronoi_feature_f1,
    shading_voronoi_feature_f2,
    shading_voronoi_feature_distance_to_edge,
    shading_voronoi_feature_n_sphere_radius,
    shading_voronoi_feature_walls
    MEANING("Walls with a body: 1 in them and 0 in the cells, then in the second lane the distance to their face over the wavelength, below 0 inside, and in the fourth the draw of the cell. Detail "
            "of 1 to 3 stands as many further sets of cells in those walls, each smaller by the lacunarity")
} shading_voronoi_feature;

typedef enum __attribute__((enum_extensibility(closed))) shading_wave_type : uint32_t { shading_wave_type_bands, shading_wave_type_rings } shading_wave_type;

typedef enum __attribute__((enum_extensibility(closed))) shading_wave_profile : uint32_t {
    shading_wave_profile_sine,
    shading_wave_profile_sawtooth,
    shading_wave_profile_triangle,
    shading_wave_profile_square
} shading_wave_profile;

typedef enum __attribute__((enum_extensibility(closed))) shading_octaves_limit : uint32_t { shading_octaves_limit_count = 24U, shading_octaves_limit_cells = 12U } shading_octaves_limit;

typedef enum __attribute__((enum_extensibility(closed))) shading_noise_limit : uint32_t { shading_noise_limit_stages = 4U, shading_noise_limit_shards = 8U } shading_noise_limit;

enum : uint32_t { shading_gabor_impulse_limit MEMBER(shading_gabor, maximum_impulses) = 8U };

typedef struct SUBJECT(pattern) shading_octaves {
    float detail PARAMETER(parameter_unit_one, 0.0F, shading_octaves_limit_count - 1U, "Octaves over the first, the last of them faded in by its fraction") USUAL(0.0F, 8.0F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of an octave over the one below it") USUAL(0.3F, 0.7F);
    float lacunarity PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Frequency of an octave over the one below it") USUAL(1.8F, 2.2F) PER_PIECE;
    float damping PARAMETER(parameter_unit_one, 0.0F, 100.0F, "How far steep ground below flattens an octave, which leaves ridges crisp and valleys smooth") USUAL(0.0F, 2.0F);
    float advection PARAMETER(parameter_unit_one, -10.0F, 10.0F, "How far an octave slides along the slope below it") USUAL(-0.5F, 0.5F);
    float turn PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn of an octave against the one below it") USUAL(-3.1415927F, 3.1415927F) PER_PIECE;
} shading_octaves;

typedef struct SUBJECT(pattern) shading_perlin {
    shading_fractal fractal;
    float offset PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Level added to each octave before the next multiplies it, for the kinds that multiply. It raises the valleys") USUAL(0.0F, 2.0F);
    float gain PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Weight a high octave gives the one above it, for ridges and hybrids") USUAL(0.0F, 4.0F);
} shading_perlin;

typedef struct SUBJECT(pattern) shading_voronoi {
    shading_voronoi_feature feature;
    float exponent PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Exponent of the distance: 1 for diamonds, 2 for round cells, more toward squares") USUAL(0.5F, 8.0F);
    float randomness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the points stray from a square grid");
    float smoothness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How softly neighboring cells run together");
    float sizes PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of the sizes of cells that border on straight walls, 0 for cells alike and 1 for small ones beside large ones");
    float wall PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mean width of a wall over the wavelength") USUAL(0.02F, 0.3F);
    float wall_spread PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Farthest a wall departs from that width, over it. Past 1 some walls are missing and their cells run together") USUAL(0.0F, 1.0F);
    float corner PARAMETER(parameter_unit_one, 0.0F, 0.6F, "Radius of the corners of a cell over the wavelength, which thickens walls where they meet") USUAL(0.0F, 0.5F);
} shading_voronoi;

typedef struct SUBJECT(pattern) shading_gabor {
    float frequency PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Waves in one cell") USUAL(1.0F, 8.0F);
    float anisotropy PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How closely the waves keep to one heading, 0 for every heading");
    float orientation PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Heading of the waves") USUAL(-3.1415927F, 3.1415927F);
} shading_gabor;

typedef struct SUBJECT(pattern) shading_shard {
    float sharpness PARAMETER(parameter_unit_one, 0.015625F, 1000.0F, "Steepness of a break over that of the ground around it") USUAL(2.0F, 30.0F);
    uint32_t count PARAMETER(parameter_unit_one, 1, shading_noise_limit_shards, "Breaks that start in a cell");
} shading_shard;

typedef struct SUBJECT(pattern) shading_magic {
    uint32_t depth PARAMETER(parameter_unit_one, 0, 10, "Times its turns are bent by each other");
} shading_magic;

typedef struct SUBJECT(pattern) shading_wave_noise {
    shading_wave_type type;
    shading_wave_profile profile;
    float phase PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Place along a wave at which the pattern starts") USUAL(-3.1416F, 3.1416F);
    float detail_scale PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Frequency of the noise that bends the waves, over theirs") USUAL(0.0F, 4.0F) PER_PIECE;
} shading_wave_noise;

typedef struct LANES("level", "rank", "phase", "draw") SUBJECT(pattern) field_noise {
    field_placement place;
    packed_float3 wavelength PARAMETER(parameter_unit_drawing,
        0.0F,
        INFINITY,
        "Distance from one swell, cell or wave to the next along each axis of its place, 0 to leave an axis out so the pattern runs on along it. Where the place repeats it is fitted to close at the "
        "edge") SUBJECT(pattern) PER_PIECE;
    packed_float3 drift PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Length it travels a second along each axis") SUBJECT(motion);
    float evolution PARAMETER(parameter_unit_hertz, 0.0F, INFINITY, "Times a second it turns into another pattern, 0 to keep one") USUAL(0.0F, 4.0F) SUBJECT(motion);
    float period PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time in which its patterns come back to the first, 0 for never") USUAL(0.0F, 30.0F) SUBJECT(motion);
    uint32_t clock FIELD("Field whose seconds it moves by, counted from 1, 0 for the time of the picture");
    uint32_t seed SEED("Another draw of the same pattern");
    float distortion PARAMETER(
        parameter_unit_one, 0.0F, INFINITY, "How far another noise pulls it out of place, as a standard deviation in wavelengths. Magic noise bends each of its turns by it instead") USUAL(0.0F, 1.0F)
        SUBJECT(pattern);
    uint32_t stages PARAMETER(parameter_unit_one, 0, shading_noise_limit_stages, "Times the pull is bent by itself. 0 and 1 bend once") SUBJECT(pattern);
    shading_noise_basis basis MEANING("Perlin, Gabor and shards answer with a level in standard deviations about 0 and its rank, the share of the area that lies below it");
    shading_octaves octaves;
    shading_perlin perlin;
    shading_voronoi voronoi;
    uint32_t drawn MEANING("1 for the draw of the nearest Voronoi cell in the fourth lane too, which takes a second search");
    shading_gabor gabor;
    uint32_t impulses ACTIVE_WHEN(basis, shading_noise_basis_gabor) UNUSED_WHEN_ZERO PARAMETER(parameter_unit_one, 1, shading_gabor_impulse_limit, "Gabor wavelets in a cell, few leave it patchy")
        SUBJECT(quality);
    shading_magic magic;
    shading_wave_noise wave;
    shading_shard shard ACTIVE_WHEN(basis, shading_noise_basis_shard) UNUSED_WHEN_ZERO;
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(const Field_site& at, const Read& read, uint variants = ~0U) const -> Field_sample;
    MEANING("Way of a level of one standard deviation from the middle of a share, 0 for a basis that answers from 0 to 1") auto swing() const -> float;
    MEANING("Level from 0 to 1 with its middle at one half, read at a place of its own outside a chain, for a noise another record holds") template <typename Select = void>
    auto share(const Field_site& at) const -> Dual<2>;
#endif
} field_noise;

static_assert(sizeof(shading_octaves) == 24U && alignof(shading_octaves) == 4U);
static_assert(sizeof(shading_perlin) == 12U && alignof(shading_perlin) == 4U);
static_assert(sizeof(shading_voronoi) == 32U && alignof(shading_voronoi) == 4U);
static_assert(sizeof(shading_gabor) == 12U && alignof(shading_gabor) == 4U);
static_assert(sizeof(shading_shard) == 8U && alignof(shading_shard) == 4U);
static_assert(sizeof(shading_magic) == 4U && alignof(shading_magic) == 4U);
static_assert(sizeof(shading_wave_noise) == 16U && alignof(shading_wave_noise) == 4U);
static_assert(sizeof(field_noise) == 196U && alignof(field_noise) == 4U && __builtin_offsetof(field_noise, clock) == 60U);

static inline uint32_t field_noise_bit(shading_noise_basis basis, uint32_t rank) { return field_kind_bit(4U * STATIC_CAST(uint32_t, basis) + rank); }

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float noise_reach = 1.0F / 0.28F;
constexpr constant float finest_relief = 1.0e-4F;
constexpr constant float brownian = 0.5F;
constexpr constant float facet_steepness = 5.0F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Lattice_kernel {
    float gain;
    float width;
    float falloff;

    static constexpr auto over(const int rank) -> Lattice_kernel {
        constexpr Lattice_kernel fitted[] = {{2.688810F, 0.103949F, 1.570664F}, {2.812040F, 0.115659F, 1.264103F}, {2.772671F, 0.121110F, 1.159131F}, {2.797117F, 0.124183F, 1.105957F}};
        return fitted[rank - 1];
    }

    constexpr auto steepness(const int rank) const -> float { return (0.5F + falloff / float(rank)) / width; }
};

constexpr constant float gradient_steepness = Lattice_kernel::over(3).steepness(3);

struct Impulse_kernel {
    float energy;
    float width;

    static constexpr auto over(const int rank) -> Impulse_kernel {
        constexpr Impulse_kernel fitted[] = {{0.659249F, 0.124261F}, {0.418715F, 0.116750F}, {0.257357F, 0.110331F}, {0.153577F, 0.104736F}};
        return fitted[rank - 1];
    }
};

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

    [[gnu::always_inline]] static auto at(const uint4 words, const metal::vec<float, L> site, const metal::vec<float, L> delta) -> Impulse {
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

template <shading_wave_profile Code>
struct Wave_profile {
    static constexpr constant bool square = Code == shading_wave_profile_square;

    static auto profile() {
        if constexpr (Code == shading_wave_profile_sine) {
            return Repeated<Profile<Sine_shape>>{};
        } else {
            constexpr float rise = Code == shading_wave_profile_sawtooth ? 1.0F : square ? 0.0F : 0.5F;
            return wave_form(rise, square ? 0.5F : 0.0F, Code == shading_wave_profile_triangle ? 0.5F : 0.0F);
        }
    }

    static auto phase(const float x) -> float { return x - metal::rint(x) - (square ? 0.5F : 0.0F); }

    auto level(const float x) const -> float { return profile().at(phase(x)).height; }

    auto averaged(const float x, const Blur blur) const -> Response<float> { return profile().averaged(phase(x), blur); }
};

struct Shot_noise {
    float share MEANING("Sum over its mean") = 1.0F;
    float2 aside MEANING("Strays of the mean direction of its elements along both axes, of the same deviation") = 0.0F;
    float variance MEANING("Of that sum over its mean squared") = 0.0F;
};

template <int N = 2>
struct Relief_bands {
    Dual<N> height;
    Dual<N> support;
};

struct Tiling_start {
    float2 ahead = float2(0.0F);
    int2 cell = int2(0);
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <int Count, int L>
static inline auto axis_product(const metal::vec<float, L> values, const float start = 1.0F) -> float {
    return unrolled<0, Count>(start, [&](const int axis, const float held) { return held * values[axis]; });
}

template <typename Band>
[[gnu::always_inline]] static inline auto octave_blend(const float ratio, const Band band) {
    const float octave = metal::log2(metal::max(ratio, 1.0F));
    const float first = metal::floor(octave);
    const float turn = 0.5F * metal::smoothstep(0.0F, 1.0F, octave - first);
    const auto low = band(first);
    return turn > 0.0F ? low * metal::cospi(turn) + band(first + 1.0F) * metal::sinpi(turn) : low;
}

static inline auto period_product(const float left, const float right) -> float {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const float product = left * right;
    const float residual = metal::fma(left, right, -product);
    return metal::select((product - metal::rint(product)) + (residual - metal::rint(residual)), 0.0F, metal::isinf(product));
}

// --- [GRADIENT_NOISE]

struct Gradient_lattice {
    template <int Rank>
    static auto direction(const uint4 words, const uint phase) -> metal::vec<float, Lattice<Rank>::lanes> {
        const float2 turn = 0x1p-31F * float2(as_type<int2>(words.xy + phase));
        const float4 wave = sine(float4(0.5F - metal::abs(turn), turn));
        if constexpr (Rank < 3) {
            return float2(wave.x, Rank == 2 ? wave.z : 0.0F);
        } else {
            const float share = 0.5F + 0x1p-32F * float(as_type<int>(words.z));
            const float4 heading = M_SQRT2_F * metal::fast::sqrt(float2(share, 1.0F - share)).xyxy * wave;
            return lanes_of<Rank, float>([&](const int axis) { return heading[axis]; });
        }
    }

    template <int Rank, bool Tiled = false, typename Value = Dual<Lattice<Rank>::lanes>>
    [[gnu::always_inline]] static auto level(const Lattice<Rank> lattice, const uint field, const uint phase = 0U) -> Value {
        return by_reference<(Rank == 4)>([&]() __attribute__((always_inline)) -> Value {
#pragma METAL fp math_mode(fast)
            constexpr int L = Lattice<Rank>::lanes;
            constexpr float fade_reach = 5.0F / 42.0F;
            constexpr float falloff = 1.0F / (float(Rank) * fade_reach);
            constexpr float gain = Lattice_kernel::over(Rank).gain;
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
                const metal::vec<float, L> slope = gain * direction<Rank>(words, phase);
                const metal::vec<float, L> x = lattice.local - offset;
                return sampled({level + metal::dot(x, slope) + 0.5F * bend * metal::dot(x, x), slope + bend * x, metal::matrix<float, L, L>(bend)});
            };
            const auto blend = [&](const int axis, const Value low, const Value high) __attribute__((always_inline)) {
                const Value fade = sampled(smootherstep(Dual<L>::variable(lattice.local[axis], axis)));
                if constexpr (metal::is_same_v<Value, Dual<L>>) {
                    const float step = high.value - low.value;
                    const auto change = high.slope - low.slope;
                    const auto mixed = Dual<L>::outer(fade.slope, change);
                    return Value{
                        low.value + fade.value * step,
                        low.slope + (fade.slope * step + change * fade.value),
                        low.curvature + (fade.curvature * step + (high.curvature - low.curvature) * fade.value + mixed + metal::transpose(mixed))
                    };
                } else if constexpr (metal::is_same_v<Value, float4>) {
                    const float4 step = high - low;
                    return low + fade.w * step + float4(fade.xyz * step.w, 0.0F);
                } else {
                    return low + fade * (high - low);
                }
            };
            constexpr bool leaning = Tiled && Rank > 1;
            const auto corner = [&](const int across, const int far) {
                return as_type<metal::vec<uint, L>>(lattice.template neighbor<Tiled>(lanes_of<L, int>([&](const int axis) { return axis == 0 ? across : axis < Rank ? far : 0; })));
            };
            const metal::array<metal::vec<uint, L>, 2> cells{{corner(0, 0), corner(1, 1)}};
            const uint4 across = leaning ? uint4(cells[0].x, corner(1, 0).x, corner(0, 1).x, cells[1].x) : uint2(cells[0].x, cells[1].x).xyxy;
            if constexpr (Rank == 2 && metal::is_same_v<Value, float>) {
                const uint4 columns = leaning ? shading_mixed_word(cell_root(field) + across) : shading_mixed_word(cell_root(field) + across.xy).xyxy;
                const uint4 words = cell_word(shading_mixed_word(columns + uint2(cells[0].y, cells[1].y).xxyy), 0);
                const float4 level = height(float4(as_type<int4>(words)));
                const float4 turn = 0x1p-31F * float4(as_type<int4>(words + phase));
                const float4 x = lattice.local.x - float4(0.0F, 1.0F, 0.0F, 1.0F);
                const float4 y = lattice.local.y - float4(0.0F, 0.0F, 1.0F, 1.0F);
                const float4 slope = x * (gain * sine(0.5F - metal::abs(turn))) + y * (gain * sine(turn));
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
                        const uint begun = leaning && Own == 1 ? shading_mixed_word(held + across[Met & 3]) : held;
                        return shading_mixed_word(begun + cells[uint(Met >> Own & 1)][Own]);
                    }
                };
                return blended<Rank>(reached, cell_root(field), named, blend);
            }
        });
    }

private:
    static auto sine(const float4 cycle) -> float4 {
        constexpr float parabola_power = 1.0F / 30.0F;
        return metal::sqrt(1.0F / parabola_power) * cycle * (1.0F - metal::abs(cycle));
    }

    template <int Rank, int Axis = 0, int Corner = 0, typename Reached, typename Named, typename Blend>
    [[gnu::always_inline]] static auto blended(const Reached reached, const uint held, const Named named, const Blend blend) {
        if constexpr (Axis == Lattice<Rank>::lanes) {
            return reached(cell_words(held), lanes_of<Lattice<Rank>::lanes, float>([](const int axis) { return Corner >> axis & 1; }));
        } else {
            const auto side = [&](const auto far) __attribute__((always_inline)) {
                constexpr int Far = decltype(far)::value;
                constexpr int Met = Corner | (Far << Axis);
                return blended<Rank, Axis + 1, Met>(reached, named(held, metal::integral_constant<int, Axis>{}, metal::integral_constant<int, Met>{}), named, blend);
            };
            const auto near = side(metal::integral_constant<int, 0>{});
            if constexpr (Axis < Rank) {
                return blend(Axis, near, side(metal::integral_constant<int, 1>{}));
            } else {
                return near;
            }
        }
    }
};

static inline auto gradient_noise(const uint seed) {
    return field_of([](const auto at) __attribute__((always_inline)) {
        constexpr int rank = decltype(at)::rank;
        constexpr Lattice_kernel fitted = Lattice_kernel::over(rank);
        const Spectrum spectrum{0.0F, 1.0F, fitted.width, fitted.falloff};
        const auto gradient = [](const auto& place) __attribute__((always_inline)) {
            return Gradient_lattice::level<rank, decltype(at)::repeats>(Lattice<rank>::at(place.at.value(), place.period, place.slant), place.stream, place.phase);
        };
        return by_reference([&]() __attribute__((always_inline)) { return at.resolved(spectrum, [&]() __attribute__((always_inline)) { return at.local(gradient); }); });
    }).branched(seed);
}

template <typename Value = float, typename Point>
[[gnu::always_inline]] static inline auto gradient_noise(const Point point, const uint field) -> Value {
    const auto lattice = lattice_at(point);
    return Gradient_lattice::level<decltype(lattice)::rank, false, Value>(lattice, field);
}

static inline auto perlin_noise(const uint seed) {
    return gradient_noise(seed).then([](const auto level, const auto) __attribute__((always_inline)) { return level * (1.0F / noise_reach); });
}

template <typename Value = float, typename Point>
[[gnu::always_inline]] static inline auto perlin_noise(const Point point, const uint field) -> Value {
    return gradient_noise<Value>(point, field) * (1.0F / noise_reach);
}

template <typename T>
[[gnu::always_inline]] static inline auto frequency_clamp(const T span) -> T {
    using metal::smoothstep;
    return 1.0F - smoothstep(0.5F, 1.0F, span);
}

static inline auto grain_population(const Surface_location& at, const float size) -> float { return 1.0F + safe_div(metal::length(metal::cross(at.dx, at.dy)), size * size); }

MEANING("Zero-mean fluctuation of the pixel average, in units of the point standard deviation. Grain is the square root of projected area in meters. Resolved is the amplitude already drawn, 0 to 1. "
        "Packing is the occupied fraction, 0 for independent scatter and 1 for fixed cover. Campbell shot variance falls as inverse area, reduced by the vacant fraction for excluded volume. "
        "Use one draw for cover, tone and height. Its derivatives are per pixel, with no hidden variance added") static inline auto
grain_deviation(const Surface_location& at, const float grain, const float resolved, const float packing, const uint seed) -> Dual<2> {
    const auto averaged = [&] {
        const auto band = [&](const float level) {
            const float pitch = 2.0F * grain * metal::exp2(level);
            return along(gradient_noise(branch(seed, uint(level))).repeating(at.tile(), float3(pitch))(at.point), at);
        };
        const float variance = (1.0F - resolved * resolved) * (1.0F - packing) / grain_population(at, grain);
        return octave_blend(at.footprint() / grain, band) * metal::sqrt(variance);
    };
    return grain > 0.0F && resolved < 1.0F && packing < 1.0F ? averaged() : Dual<2>();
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
        const uint3 reached = impulse_rows<At::repeats>(lattice, stream, uint3(0U), [&](const uint3 found, const uint4, const auto, const float3 squared) {
            return (found >> 1U) | metal::select(uint3(0U), uint3(1U << (rows - 1U)), squared < 1.0F);
        });

        struct Splat {
            uint3 left;
            T sum;
        };

        const auto splat = [&](const uint, const Splat sofar) {
            const uint word = uint(sofar.left.x == 0U) + uint((sofar.left.x | sofar.left.y) == 0U);
            const uint index = word * rows + metal::ctz(sofar.left[word]);
            const auto cell = lanes_of<L, int>([&](const int axis) { return axis < Rank ? int(index / stride[axis] % 3U) - 1 : 0; });
            const uint4 words = hashed(lattice.template neighbor<At::repeats>(cell), stream);
            const float4 draw = unit_draws(words);
            const auto away = lattice.local - metal::vec<float, L>(cell) - lanes_of<L, float>([&](const int axis) { return axis < Rank ? draw[axis] : 0.0F; });
            const uint3 left = metal::select(sofar.left, sofar.left & (sofar.left - 1U), uint3(0U, 1U, 2U) == uint3(word));
            return Splat{left, emit(sofar.sum, Impulse<L>::at(words, lattice.origin + lattice.local - away, away))};
        };
        return fold(Steps<3U * rows>(), Splat{reached, held}, splat, [](const Splat& sofar) { return metal::any(sofar.left != 0U); }).sum;
    });
}

// --- [CASCADES]

template <uint Most = shading_octaves_limit_count, typename T, typename Step>
[[gnu::always_inline]] static inline auto octave_fold(const T initial, const shading_octaves spectrum, const Step step) -> T {
#pragma METAL fp math_mode(safe)
    const float requested = spectrum.roughness == 0.0F ? 0.0F : spectrum.detail;
    const float detail = metal::isfinite(requested) ? metal::min(requested, float(Most - 1U)) : -1.0F;

    struct Held {
        T value;
        float frequency;
        float amplitude;
    };

    const auto stepped = [&](const uint index, const Held& held) __attribute__((always_inline)) {
        const Octave octave{index, held.frequency, held.amplitude, metal::min(1.0F, detail - float(index) + 1.0F)};
        constexpr float finest_lattice = 0x1p60F;
        return Held{step(held.value, octave), metal::min(held.frequency * spectrum.lacunarity, finest_lattice), held.amplitude * spectrum.roughness};
    };
    return fold(Steps<Most>(metal::ceil(detail) + 1.0F), Held{initial, 1.0F, 1.0F}, stepped, [](const Held& held) { return held.amplitude != 0.0F; }).value;
}

struct Cascade {
    shading_octaves spectrum;
    shading_perlin law;

    template <uint Most = shading_octaves_limit_count, typename Source, int Rank, int L, bool Filtered, bool Tiled>
    [[gnu::always_inline]] auto operator()(const Field<Source> source, const Place<Rank, L, Filtered, Tiled> at) const -> Dual<L> {
        const shading_fractal code = law.fractal;
        const bool ridged = code == shading_fractal_ridged_multifractal;
        const bool feeding = ridged || code == shading_fractal_hybrid_multifractal;
        const bool multiplying = code == shading_fractal_multifractal || code == shading_fractal_hetero_terrain;
        const bool squared_weights = code == shading_fractal_fbm;
        const bool advected = spectrum.advection != 0.0F;
        const bool attenuated = spectrum.damping != 0.0F;
        const bool aligned = spectrum.turn == 0.0F || metal::any(at.period > 0);

        struct Terrain {
            Dual<L> level;
            Dual<L> control;
            Dual<L> relief;
        };

        const auto eased_by = [&](const Dual<L>& steepness) __attribute__((always_inline)) {
            const float share = 1.0F / (1.0F + spectrum.damping * steepness.value);
            const float scale = spectrum.damping * share;
            const float unsettled = scale * scale * steepness.variance;
            return steepness.mapped(share * (1.0F + unsettled), -scale * share * (1.0F + 3.0F * unsettled), 2.0F * scale * scale * share);
        };
        const auto raised = [&](const Terrain& held, const Octave octave) __attribute__((always_inline)) -> Terrain {
            const auto scaled = octave.placed(at);
            const auto carried = advected ? scaled.moved(scaled.at + gradient(held.relief) * spectrum.advection) : scaled;
            const auto aimed = aligned ? carried : carried.moved(carried.at.template turned<Rank>(bearing(spectrum.turn * float(octave.index))));
            const Dual<L> noise = source(aimed);
            const auto damped = [&](const Dual<L>& value) __attribute__((always_inline)) { return attenuated ? value * eased_by(held.relief.slope_energy()) : value; };
            const float weight = octave.share();
            const Dual<L> relief = advected || attenuated ? held.relief + noise * weight : held.relief;
            const auto fed = [&]() __attribute__((always_inline)) -> Terrain {
                const Dual<L> share = Filtered ? at.averaged(ramp_form(), held.control) : saturate(held.control);
                const Dual<L> base = share * (ridged ? squared(law.offset - aimed.magnitude(noise)) : noise + law.offset);
                const Dual<L> height = damped(base);
                const Dual<L> feedback = ridged ? base * law.gain : height * (law.gain * octave.amplitude);
                return {held.level + height * weight, feedback, relief};
            };
            return feeding ? fed()
                   : multiplying
                       ? Terrain{held.level * (held.control.value + damped(noise + law.offset) * weight), 1.0F, relief}
                       : Terrain{
                             held.level + damped(code == shading_fractal_turbulence ? aimed.magnitude(noise) : noise) * weight, held.control + (squared_weights ? weight * weight : weight), relief
                         };
        };
        const Terrain formed = octave_fold<Most>(Terrain{float(multiplying), float(feeding || code == shading_fractal_multifractal), 0.0F}, spectrum, raised);
        const float total = formed.control.value;
        return feeding || multiplying ? formed.level : formed.level * safe_div(1.0F, squared_weights ? metal::sqrt(total) : total);
    }
};

template <shading_fractal Law = shading_fractal_fbm, uint Most = shading_octaves_limit_count>
struct Octaves {
    shading_octaves spectrum;
    float offset = 0.0F;
    float gain = 0.0F;

    template <typename Source, int Rank, int L, bool Filtered, bool Tiled>
    [[gnu::always_inline]] auto operator()(const Field<Source> source, const Place<Rank, L, Filtered, Tiled> at) const -> Dual<L> {
        return Cascade{spectrum, {Law, offset, gain}}.operator()<Most>(source, at);
    }
};

template <uint Most = shading_octaves_limit_count>
struct Minimum_octaves {
    shading_octaves spectrum;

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

static inline auto summed_octaves(const float ratio, const float octaves, const bool squared = true) -> float {
#pragma METAL fp math_mode(safe)
    const float count = metal::max(octaves, 0.0F);
    const float whole = metal::floor(count);
    const float tail = count - whole;
    const float step = ratio - 1.0F;
    const float last = whole > 0.0F ? metal::powr(ratio, whole) : 1.0F;
    const float geometric = metal::abs(step) < 0.25F ? safe_div(expm1(whole * log1p(step)), step, whole) : (last - 1.0F) / step;
    return geometric + (squared ? tail * tail : tail) * last;
}

static inline auto fbm(const uint seed, const shading_octaves spectrum) { return gradient_noise(seed).octaves(Octaves<>{spectrum}); }

template <uint Most = shading_octaves_limit_count>
static inline auto normalized_deviation(const shading_octaves spectrum) -> float {
#pragma METAL fp math_mode(safe)
    const float requested = spectrum.roughness == 0.0F ? 0.0F : spectrum.detail;
    const float octaves = metal::isfinite(requested) ? metal::clamp(requested + 1.0F, 0.0F, float(Most)) : 0.0F;
    const float gain = metal::max(spectrum.roughness, 0.0F);
    return safe_div(metal::sqrt(summed_octaves(gain * gain, octaves)), summed_octaves(gain, octaves, false));
}

static inline auto perlin_noise(const uint seed, const shading_octaves spectrum) {
    const float scale = normalized_deviation(spectrum) / noise_reach;
    return fbm(seed, spectrum).then([scale](const auto level, const auto) __attribute__((always_inline)) { return level * scale; });
}

template <typename Point>
static inline auto fbm(const Point point, const shading_octaves spectrum, const uint field, const float footprint = 0.0F) -> float {
    const auto drawn = fbm(field, spectrum);
    return footprint > 0.0F ? drawn(placed(point, footprint)).value : drawn(placed(point)).value;
}

// --- [WAVELETS]

template <typename Heading = Steady_heading, uint Most = shading_gabor_impulse_limit>
struct Wavelets {
    float frequency;
    float spread;
    uint impulses;
    Heading heading;

    template <int Rank, int N, bool Filtered, bool Tiled>
    [[gnu::always_inline]] auto operator()(const Place<Rank, N, Filtered, Tiled> at) const -> Dual_vector<2, N> {
        constexpr int L = Lattice<Rank>::lanes;
        constexpr Impulse_kernel envelope = Impulse_kernel::over(L);
        const auto place = at.local_place();
        const auto steps = place.footprint();
        const float seen = place.spread(envelope.width).volume.value;
        const auto passed = [&](const metal::vec<float, L> wave) __attribute__((always_inline)) {
            const float2 cycles = (wave * steps) * seen;
            const auto across = cycles.x * steps[1] - cycles.y * steps[0];
            const float power = metal::length_squared(cycles) + resolved_variance(across) / envelope.width;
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

        const Steps<Most> draws(impulses);
        const float gain = metal::rsqrt(0.5F * float(metal::max(draws.count, 1U)) * envelope.energy);
        const Packet summed = splatted<L>(Packet{}, place, draws, [&](const Packet sum, const Impulse<L> impulse) __attribute__((always_inline)) {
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
                return sum.wave + bearing_pi(phase) * wavelet;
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
[[gnu::always_inline]] static inline auto phase_of(const Dual_vector<2, N> wave) -> Dual<N> {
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

static inline auto shard_noise(const float sharpness, const uint seed, const uint count = 1U) {
    const Steps<shading_noise_limit_shards> shards(metal::max(count, 1U));
    return field_of([sharpness, shards](const auto at) __attribute__((always_inline)) {
        constexpr int rank = decltype(at)::rank;
        constexpr Impulse_kernel envelope = Impulse_kernel::over(rank);
        const float contrast = sharpness * sharpness * envelope.width;
        const float gain = metal::sqrt((1.0F + contrast) / (contrast * envelope.energy * float(shards.count)));
        const auto summed = [&](const auto place) __attribute__((always_inline)) {
            constexpr int L = decltype(place)::lanes;
            const auto lattice = Lattice<rank>::at(place.at.value(), place.period, place.slant);
            const auto broken = [&](const metal::matrix<float, 3, L> offset, const metal::matrix<float, 3, L> direction, const float3 squared) __attribute__((always_inline)) -> Dual<L> {
                const auto window = impulse_window(squared);
                const float3 points = lanes_of<3, float>([&](const int lane) { return metal::dot(offset[lane], direction[lane]); });
                const auto weighted = [&](const auto axes, const auto transposed, const float3 weights) {
                    return metal::matrix<float, 3, L>(axes[0] * weights.x, axes[1] * weights.y, axes[2] * weights.z) * transposed;
                };
                const auto radial = metal::transpose(offset);
                const auto along = metal::transpose(direction);
                const auto profile = Sigmoid_profile{sharpness}.averaged(points, along * place.pixel);
                const float3 energy = window.level * window.level;
                const auto cross = weighted(offset, along, window.rate * profile.rate);
                const auto curvature = metal::matrix<float, L, L>(metal::dot(window.rate, profile.level)) + weighted(offset, radial, window.bend * profile.level)
                                       + weighted(direction, along, window.level * profile.bend);
                return {
                    metal::dot(window.level, profile.level),
                    offset * (window.rate * profile.level) + direction * (window.level * profile.rate),
                    curvature + cross + metal::transpose(cross),
                    metal::dot(energy, profile.variance),
                    weighted(offset, radial, window.rate * window.rate * profile.variance) + weighted(direction, along, energy * profile.slope_variance)
                };
            };
            const auto row = [&](const Dual<L>& sum, const uint4 mixed, const auto offset, const float3 squared) __attribute__((always_inline)) {
                const auto normal = [&](const int lane) { return Gradient_lattice::direction<rank>(pcg(cell_words(mixed[lane])), place.phase); };
                return metal::any(squared < 1.0F) ? sum + broken(offset, metal::matrix<float, 3, L>(normal(0), normal(1), normal(2)), squared) : sum;
            };
            return fold(shards, Dual<L>(), [&](const uint index, const Dual<L>& held) __attribute__((always_inline)) {
                return impulse_rows<decltype(place)::repeats>(lattice, branch(place.stream, index), held, row);
            }) * gain;
        };
        return by_reference([&]() __attribute__((always_inline)) { return at.resolved({0.0F, 1.0F, envelope.width, 1.0F}, [&]() __attribute__((always_inline)) { return at.local(summed); }); });
    }).branched(seed);
}

// --- [LATTICE_TILING]

template <typename Sample, typename Value>
[[gnu::always_inline]] static inline auto stochastic_tiling(const float2 point, const Tiling_start start, const float sharpness, const uint seed, const Value mean, const Sample sample) -> Value {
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

static inline auto voronoi_noise(const shading_voronoi record, const shading_octaves octaves, const uint seed) {
    return field_of([record, octaves](const auto at) __attribute__((always_inline)) {
        constexpr uint most = shading_octaves_limit_cells;
        const float extent = 0.5F + 0.5F * record.randomness;
        const Cells<Euclidean_norm, 1U> polygons{{}, record.randomness, record.sizes};
        const auto cornered = [&](const auto field) __attribute__((always_inline)) { return field.shifted(0.5F * (1.0F - record.randomness)); };
        const auto edge = [&]() __attribute__((always_inline)) {
            const Minimum_octaves<most> nearest{octaves};
            return cornered(polygons.border()).octaves(nearest)(at) * (1.0F / nearest.highest(extent));
        };
        const auto distance = [&]() __attribute__((always_inline)) {
            const float exponent = metal::max(record.exponent, 0x1p-5F);
            const Cells<Minkowski_norm> cells{{exponent}, record.randomness, 0.0F};
            const bool second = record.feature == shading_voronoi_feature_f2;
            const auto nearest = cells.distance(0.125F * record.smoothness / M_LN2_F);
            const auto source = field_of([&](const auto& place) __attribute__((always_inline)) { return second ? cells.second()(place) : nearest(place); });
            const float scale = metal::powr(float(decltype(at)::rank), -1.0F / exponent) / extent * normalized_deviation<most>(octaves);
            const auto level = cornered(source).octaves(Octaves<shading_fractal_fbm, most>{octaves})(at) * scale;
            return second ? level * 0.5F : level;
        };
        switch (record.feature) {
        case shading_voronoi_feature_distance_to_edge:
            return edge();
        case shading_voronoi_feature_n_sphere_radius:
        case shading_voronoi_feature_walls:
            return cornered(polygons.radius())(at);
        case shading_voronoi_feature_f2:
        case shading_voronoi_feature_f1:
            return distance();
        }
    }).branched(seed);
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
        const auto wrapped = [](const Dual<N> phase, const float whole) __attribute__((always_inline)) { return with<&Dual<N>::value>(phase, coordinate_remainder(phase.value, whole)); };
        const auto wave = [&](const Dual<N> phase, const bool rising)
                              __attribute__((always_inline)) { return 1.0F - 2.0F * at.averaged(Wave_profile<shading_wave_profile_sine>{}, wrapped(phase, 1.0F) - 0.25F * float(rising)); };
        const auto place =
            Dual_vector<3, N>::made([&](const int axis) __attribute__((always_inline)) { return axis < decltype(at)::rank ? wrapped(at.at[axis], period) * (1.0F / period) : Dual<N>(); });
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
[[gnu::always_inline]] static inline auto with_profile(const shading_wave_profile profile, const Then then) {
    return chosen<shading_wave_profile_sine, shading_wave_profile_sawtooth, shading_wave_profile_triangle, shading_wave_profile_square>(
        profile, [&](const auto known) __attribute__((always_inline)) { return then(Wave_profile<decltype(known)::value>{}); });
}

static inline auto wave_level(const shading_wave_profile profile, const float periods, const float span = 0.0F) -> float {
    return with_profile(profile, [&](const auto wave) { return span > 0.0F ? wave.averaged(periods, Blur{span, 0.0F}).level : wave.level(periods); });
}

static inline auto wave_noise(const shading_wave_noise record, const shading_octaves octaves, const float distortion, const uint seed) {
    return field_of([=](const auto at) __attribute__((always_inline)) {
        constexpr float turns_per_unit = math_tau / 20.0F;
        constexpr int rank = decltype(at)::rank;
        constexpr int N = decltype(at)::variables;
        const bool ringed = record.type == shading_wave_type_rings && rank > 1;
        const auto place = at.at.value();
        const float2 beyond = lanes_of<2, float>([&](const int axis) { return axis + 2 < rank ? place[axis + 2] : 0.0F; });
        const float3 turns(ringed ? metal::length(place.xy) : place.x, beyond);
        const float3 part = turns - metal::rint(turns);
        const auto across = ringed ? length(at.at[0], at.at[1]) : at.at[0];
        const auto steady = with<&Dual<N>::value>(across, part.x - part.y + part.z + record.phase / math_tau);
        const auto phase = distortion != 0.0F ? steady + perlin_noise(seed, octaves).scaled(turns_per_unit * record.detail_scale)(at) * (distortion / math_tau) : steady;
        return with_profile(record.profile, [&](const auto wave) __attribute__((always_inline)) { return at.averaged(wave, phase); });
    });
}

// --- [WHITE_NOISE]

template <typename Point>
static inline auto white(const Point point, const uint field) -> float4 {
    return unit_draws(lattice_at(point).cell, field);
}

static inline auto white_noise(const uint seed) {
    return field_of([](const auto at) __attribute__((always_inline)) {
#pragma METAL fp math_mode(safe)
        constexpr int rank = decltype(at)::rank;
        constexpr int L = decltype(at)::lanes;
        constexpr int N = decltype(at)::variables;
        const auto steps = at.footprint();
        const auto lattice = Lattice<rank>::at(at.at.value(), at.period, at.slant);
        const auto reach = 0.5F * (metal::abs(steps[0]) + metal::abs(steps[1]));
        const float seen = frequency_clamp(0.5F * footprint_width(steps));
        const auto low = metal::vec<int, L>(metal::floor(lattice.local - reach));
        const auto high = metal::vec<int, L>(metal::ceil(lattice.local + reach)) - 1;
        const auto cells = Cell_window<L>::between(low, metal::max(low, high), 4U);
        const float2 sum = fold(Steps<1U << (2 * rank)>(seen > 0.0F ? cells.count() : 0U), float2(0.0F), [&](const uint index, const float2 held) {
            const auto offset = cells[index];
            const auto left = metal::vec<float, L>(offset) - lattice.local;
            const auto covered = safe_div(metal::fdim(metal::min(reach, left + 1.0F), metal::max(-reach, left)), 2.0F * reach, metal::vec<float, L>(offset == 0));
            const float share = axis_product<rank>(covered);
            const auto drawn = [&] { return unit_draws(lattice.template neighbor<decltype(at)::repeats>(offset), at.stream).x; };
            return share > 0.0F ? held + share * float2(drawn(), share) : held;
        });
        return Dual<N>(metal::mix(0.5F, sum.x, seen), 0.0F, metal::matrix<float, N, N>(0.0F), (1.0F - seen * seen * sum.y) / 12.0F);
    }).branched(seed);
}

// --- [SELF_AFFINE_FIELDS]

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
    const auto scaled = at.repeating(sides, longest);
    const auto across = scaled.displacement(0);
    const auto down = scaled.displacement(1);
    const auto x = length_squared(across);
    const auto y = length_squared(down);
    const auto projected = 0.5F * (x + y + length(x - y, 2.0F * dot(across, down)));
    const float spread = metal::max3(scaled.at[0].variance, scaled.at[1].variance, scaled.at[2].variance);
    const Dual<N> width = sqrt(max(projected, 12.0F * spread));
    const float rate = 1.0F / metal::min3(longest.x, longest.y, longest.z);
    const float drawable = metal::clamp(1.0F - metal::log2(rate * shortest), 1.0F, float(Most));
    const float persistence = metal::exp2(-hurst);
    const float lasting = persistence * persistence;
    const float power = 1.0F / summed_octaves(lasting, drawable);
    const auto sampled = [&]() __attribute__((always_inline)) {
        const float count = metal::min(-metal::log2(metal::max(width.value, FLT_MIN)), drawable);
        return octave_fold<Most>(Drawn{}, {.detail = count - 1.0F, .roughness = persistence, .lacunarity = 2.0F}, [&](const Drawn sum, const Octave octave) __attribute__((always_inline)) {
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
    const auto unresolved = unrolled<0, 3>(metal::matrix<float, N, N>(0.0F), [&](const int axis, const metal::matrix<float, N, N> sum) {
        return sum + scaled.at[axis].slope_covariance + Dual<N>::outer(scaled.at[axis].slope, scaled.at[axis].slope);
    }) * finer;
    const float scale = metal::sqrt(power);
    return {drawn.level * scale + Dual<N>(0.0F, 0.0F, metal::matrix<float, N, N>(0.0F), lost, unresolved), drawn.support.without_unresolved_variance() * scale};
}

template <uint Most = shading_octaves_limit_count>
[[gnu::always_inline]] static inline auto self_affine(const Dual_vector<3, 2> at,
    const float3 wavelength,
    const float hurst,
    const uint seed,
    const float finest = finest_relief,
    const float span = 0.0F,
    const metal::float2x2 sides = metal::float2x2(0.0F)) -> Relief_bands<> {
    return self_affine<Most>(placed(at), sides, wavelength, hurst, finest, span, gradient_steepness, gradient_noise(seed));
}

template <uint Most = shading_octaves_limit_count>
[[gnu::always_inline]] static inline auto self_affine(
    const Surface_location& at, const float3 wavelength, const float hurst, const uint seed, const float finest = finest_relief, const float span = 0.0F) -> Relief_bands<> {
    return self_affine<Most>(at.coordinates(), wavelength, hurst, seed, finest, span, at.tile());
}

static inline auto undulation(const Surface_location& at, const float3 pitch, const uint seed) -> Dual<2> {
    return along(gradient_noise(seed).repeating(at.tile(), metal::max(pitch, finest_relief))(at), at);
}

// --- [SHOT_NOISE]

MEANING("What strewn elements a pixel cannot tell apart add up to there. The place decides it, closing on its tile, and it settles to the mean as the pixel holds more of them. Extent is the sides of "
        "one, variance that of what lies over a point over its mean squared, 1 over their number where all are alike, and fan how far they stray from the first axis over their length") template <int
        L>
static inline auto shot_noise(const metal::vec<float, L> point,
    const metal::matrix<float, 2, L> steps,
    const metal::float2x2 sides,
    const metal::vec<float, L> extent,
    const float variance,
    const uint seed,
    const float fan = 1.0F) -> Shot_noise {
    constexpr float most = 4.0F;
    constexpr float grain = 1.5F;
    constexpr float steepness = Lattice_kernel::over(L).steepness(L);
    const auto right = steps[0] / extent;
    const auto down = steps[1] / extent;
    const float met = metal::dot(right, down);
    const float left = metal::min(variance * metal::rsqrt((1.0F + metal::length_squared(right)) * (1.0F + metal::length_squared(down)) - met * met), most);
    const auto strayed = [&]() -> Shot_noise {
        const float narrow = unrolled<1, L>(extent[0], [&](const int axis, const float least) { return metal::min(least, extent[axis]); });
        const auto drawn = [&](const float level) {
            const float pixel = narrow * metal::exp2(level);
            const auto run = metal::min(extent, pixel / metal::max(fan, FLT_MIN));
            const auto cell = metal::sqrt(run * run + pixel * pixel);
            const Dual<L> held = gradient_noise(branch(seed, uint(level))).repeating(sides, cell)(point);
            return float3(held.value, held.slope.xy * cell.xy * metal::rsqrt(steepness));
        };
        const float3 strays = octave_blend(grain * footprint_width(steps) / narrow, drawn);
        return {lognormal(lognormal_deviation(metal::sqrt(left)), strays.x), metal::sqrt(left) * strays.yz, left};
    };
    return left > 0.0F ? strayed() : Shot_noise{};
}

MEANING("The same for strands along a guide, round one that closes the rings it turns in") static inline auto shot_noise(
    const Strand_guide& guide, const float2 extent, const float variance, const uint seed, const float fan) -> Shot_noise {
    const float turn = guide.closed ? math_tau * metal::exp2(metal::rint(metal::log2(metal::max(guide.across.value, extent.y)))) : 1.0F;
    const metal::float2x2 sides = guide.closed ? metal::float2x2(float2(turn, 0.0F), float2(0.0F)) : guide.tile;
    return shot_noise(float2(guide.along.value * turn, guide.across.value), metal::transpose(guide.metric()), sides, extent, variance, seed, fan);
}

// --- [NOISE_FIELDS]

struct Noise_place {
    float4 at;
    metal::float2x4 steps;
    float4 hidden;
    int4 period;
    int rank;

    template <typename Read>
    [[gnu::always_inline]] static auto of(const thread field_noise& noise, const Field_site& site, const Read& read) -> Noise_place {
        const Field_site laid = noise.place(read.placed(read.timed(site, noise.clock), noise.place.basis));
        const float4 rate(safe_div(float3(1.0F), float3(noise.wavelength)), noise.evolution);
        const float4 whole(laid.period(), noise.period);
        const float4 cells = lanes_of<4, float>([&](const int axis) { return shading_pattern_repeat_count(whole[axis] * rate[axis]); });
        const float4 fitted = metal::select(rate, safe_div(cells, whole), cells > 0.0F);
        const uint4 varying = uint4(fitted > 0.0F);
        const uint4 before(0U, varying.x, varying.x + varying.y, varying.x + varying.y + varying.z);
        const metal::float4x4 compact = Dual<4>::columns([&](const int lane) { return float4(varying * uint4(before == uint(lane))); });
        const float4 travel(float3(noise.drift), -1.0F);
        const float4 swept = travel * laid.shutter * fitted;
        return {
            ((float4(laid.point, 0.0F) - travel * laid.time) * fitted) * compact,
            metal::float2x4((float4(laid.dx, 0.0F) * fitted) * compact, (float4(laid.dy, 0.0F) * fitted) * compact),
            (swept * swept / 12.0F) * compact,
            int4(cells * compact),
            metal::max(int(before.w + varying.w), 1)
        };
    }

    template <int Rank>
    [[gnu::always_inline]] auto place(const thread field_noise& noise, const uint field) const -> Place<Rank, 2, true, true> {
        constexpr int L = Place<Rank, 2>::lanes;
        const auto axes = Dual_vector<L, 2>::made(
            [&](const int axis) __attribute__((always_inline)) { return axis < Rank ? Dual<2>(at[axis], float2(steps[0][axis], steps[1][axis]), metal::float2x2(0.0F), hidden[axis]) : Dual<2>(); });
        const Place<Rank, 2, true, true> still{axes, metal::float2x2(1.0F), lanes_of<L, int>([&](const int axis) { return axis < Rank ? period[axis] : 0; }), 0U, 0U};
        const auto warped = [&]() __attribute__((always_inline)) {
            constexpr uint streams = 16U;
            return fold(Steps<shading_noise_limit_stages>(metal::max(noise.stages, 1U)), still, [&](const uint stage, const auto& held) __attribute__((always_inline)) {
                return still.moved(still.at + gradient_noise(branch(field, streams * stage)).vector(noise.distortion)(held));
            });
        };
        const bool bends = noise.basis != shading_noise_basis_wave && noise.basis != shading_noise_basis_magic;
        return bends && noise.distortion != 0.0F ? by_reference(warped) : still;
    }
};

template <shading_noise_basis Basis, int Rank>
static inline auto noise_answer(const thread field_noise& noise, const thread Place<Rank, 2, true, true>& at, const uint field) -> Field_sample {
    const auto ranked_level = [](const Dual<2> level) { return Field_sample(beyond_slope(level), beyond_slope(ranked(level))); };
    if constexpr (Basis == shading_noise_basis_perlin) {
        return ranked_level(gradient_noise(field).octaves(Cascade{noise.octaves, noise.perlin})(at));
    } else if constexpr (Basis == shading_noise_basis_gabor) {
        const auto waves = Wavelets<>{noise.gabor.frequency, 1.0F - noise.gabor.anisotropy, noise.impulses, {noise.gabor.orientation}}(at.branched(field));
        return Field_sample(beyond_slope(waves[1]), beyond_slope(ranked(waves[1])), beyond_slope(phase_of(waves)));
    } else if constexpr (Basis == shading_noise_basis_shard) {
        return ranked_level(shard_noise(metal::max(noise.shard.sharpness, 0x1p-6F), field, noise.shard.count).octaves(Octaves<shading_fractal_fbm, shading_octaves_limit_cells>{noise.octaves})(at));
    } else if constexpr (Basis == shading_noise_basis_voronoi) {
        const auto& voronoi = noise.voronoi;
        const auto cornered = at.branched(field).branched(0U).moved(at.at + 0.5F * (1.0F - voronoi.randomness));
        const auto bodied = [&]() -> Field_sample {
            const auto found = walled(Cells<Euclidean_norm, 1U>{{}, voronoi.randomness, voronoi.sizes},
                {voronoi.wall, voronoi.wall_spread, voronoi.corner},
                cornered,
                uint(metal::rint(noise.octaves.detail)),
                safe_div(1.0F, noise.octaves.lacunarity, 1.0F));
            return Field_sample(beyond_slope(found.covered), beyond_slope(found.face), Dual<2>(), found.draw);
        };
        const auto measured = [&]() -> Field_sample {
            const bool straight = voronoi.feature == shading_voronoi_feature_distance_to_edge || voronoi.feature == shading_voronoi_feature_n_sphere_radius;
            const Dual<2> cell_draw = noise.drawn != 0U
                                          ? Cells<Minkowski_norm, 1U>{{straight ? 2.0F : metal::max(voronoi.exponent, 0x1p-5F)}, voronoi.randomness, straight ? voronoi.sizes : 0.0F}(cornered).level()
                                          : Dual<2>();
            return Field_sample(beyond_slope(voronoi_noise(voronoi, noise.octaves, field)(at)), Dual<2>(), Dual<2>(), cell_draw);
        };
        return voronoi.feature == shading_voronoi_feature_walls ? bodied() : measured();
    } else if constexpr (Basis == shading_noise_basis_wave) {
        return beyond_slope(wave_noise(noise.wave, noise.octaves, safe_div(noise.distortion * math_tau * noise_reach, normalized_deviation(noise.octaves)), field)(at));
    } else if constexpr (Basis == shading_noise_basis_magic) {
        return beyond_slope(magic_noise(noise.magic.depth, noise.distortion)(at.moved(at.at * (math_tau / 5.0F))));
    } else {
        return white_noise(field)(at);
    }
}

template <typename Read>
[[gnu::always_inline]] inline auto field_noise::operator()(const Field_site& at, const Read& read, const uint variants) const -> Field_sample {
    const field_noise own = *this;
    const Noise_place laid = Noise_place::of(own, at, read);
    const uint field = branch(own.seed, 0U);
    return chosen<1, 2, 3, 4>(laid.rank, [&](const auto rank) __attribute__((always_inline)) {
        const auto placed = laid.template place<decltype(rank)::value>(own, field);
        return chosen<shading_noise_basis_perlin,
            shading_noise_basis_voronoi,
            shading_noise_basis_gabor,
            shading_noise_basis_magic,
            shading_noise_basis_wave,
            shading_noise_basis_shard,
            shading_noise_basis_white>(own.basis, [&](const auto known) __attribute__((always_inline)) {
            constexpr auto selected = decltype(known)::value;
            return (variants & field_noise_bit(selected, decltype(rank)::value)) != 0U ? noise_answer<selected>(own, placed, branch(field, 1U)) : Field_sample();
        });
    });
}

inline auto field_noise::swing() const -> float {
    constexpr float farthest = 0.5F / noise_reach;
    switch (basis) {
    case shading_noise_basis_perlin:
        return farthest * normalized_deviation(octaves);
    case shading_noise_basis_shard:
        return farthest * normalized_deviation<shading_octaves_limit_cells>(octaves);
    case shading_noise_basis_gabor:
        return farthest;
    case shading_noise_basis_voronoi:
    case shading_noise_basis_magic:
    case shading_noise_basis_wave:
    case shading_noise_basis_white:
        return 0.0F;
    }
}

template <typename Select>
inline auto field_noise::share(const Field_site& at) const -> Dual<2> {
    struct Alone {
        [[gnu::always_inline]] auto timed(const Field_site& site, const uint) const -> const Field_site& { return site; }

        [[gnu::always_inline]] auto placed(const Field_site& site, const field_basis) const -> const Field_site& { return site; }
    };

    const auto selected = [&]() __attribute__((always_inline)) {
        if constexpr (metal::is_same_v<Select, void>) {
            return *this;
        } else {
            return with<&field_noise::basis>(*this, Select::basis(basis));
        }
    };
    const field_noise noise = selected();
    const Dual<2> level = noise(at, Alone{}).lane(field_lane_x);
    const float scale = noise.swing();
    return scale > 0.0F ? 0.5F + level * scale : level;
}

#endif
