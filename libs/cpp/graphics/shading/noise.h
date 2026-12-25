#pragma once

#include "hash.h"
#include "primitives.h"
#ifdef __METAL_VERSION__
#include "cells.h"
#include "procedural.h"
#include "voronoi.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum metal_noise_basis_code {
    metal_noise_basis_code_perlin,
    metal_noise_basis_code_voronoi,
    metal_noise_basis_code_gabor,
    metal_noise_basis_code_magic,
    metal_noise_basis_code_wave,
    metal_noise_basis_code_white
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

typedef struct metal_octaves_parameters {
    float detail;
    float roughness;
    float lacunarity;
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
    int32_t dimensions;
    metal_noise_basis_code basis;
    metal_perlin_parameters perlin;
    metal_voronoi_parameters voronoi;
    metal_gabor_parameters gabor;
    metal_magic_parameters magic;
    metal_wave_noise_parameters wave;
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

static_assert(sizeof(metal_octaves_parameters) == 12U && alignof(metal_octaves_parameters) == 4U);
static_assert(sizeof(metal_perlin_parameters) == 12U && alignof(metal_perlin_parameters) == 4U);
static_assert(sizeof(metal_voronoi_parameters) == 16U && alignof(metal_voronoi_parameters) == 4U);
static_assert(sizeof(metal_gabor_parameters) == 12U && alignof(metal_gabor_parameters) == 4U);
static_assert(sizeof(metal_magic_parameters) == 4U && alignof(metal_magic_parameters) == 4U);
static_assert(sizeof(metal_wave_noise_parameters) == 16U && alignof(metal_wave_noise_parameters) == 4U);
static_assert(sizeof(metal_noise_source_parameters) == 104U && alignof(metal_noise_source_parameters) == 4U);
static_assert(sizeof(metal_noise_parameters) == 144U && alignof(metal_noise_parameters) == 4U);
static_assert(sizeof(metal_normals_parameters) == 20U && alignof(metal_normals_parameters) == 4U);
static_assert(sizeof(metal_tiled_parameters) == 48U && alignof(metal_tiled_parameters) == 8U);

#ifdef __METAL_VERSION__
struct Noise_domain {
    Noise_point point;
    float span;
};

constexpr constant metal::array<float2, 3> wave_windows{{float2(0.418715F, 0.116750F), float2(0.257357F, 0.110331F), float2(0.153577F, 0.104736F)}};

struct Cascade {
    metal_octaves_parameters spectrum;
    metal_perlin_parameters law;
    float damping;
    float advection;
    float turn;
};

struct Steady_heading {
    float angle;

    auto operator()(const float2) const -> float { return angle; }
};

template <typename Heading = Steady_heading>
struct Wavelets {
    float frequency;
    float spread;
    uint impulses;
    Heading heading;

    template <int Rank, int N, bool Filtered, bool Tiled>
    auto operator()(const Place<Rank, N, Filtered, Tiled> at) const -> Dual_vector<2, N>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PERIODS]

static inline auto period_product(const float left, const float right) -> float {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const float product = left * right;
    const float residual = metal::fma(left, right, -product);
    return metal::select((product - metal::rint(product)) + (residual - metal::rint(residual)), 0.0F, metal::isinf(product));
}

static inline auto period_response(const float span) -> float {
#pragma METAL fp math_mode(safe)
    return metal::isinf(span) ? 0.0F : span > FLT_EPSILON ? M_1_PI_F * (metal::sinpi(span) / span) : 1.0F;
}

// --- [CASCADES]

template <int L>
static inline auto octave_axes(const float angle) -> metal::matrix<float, L, L> {
    const float2 bent = bearing(angle);
    const auto entry = [&](const int row, const int column) {
        const int other = column ^ 1;
        return other >= L ? float(row == column) : row == column ? bent.x : row == other ? (row > column ? bent.y : -bent.y) : 0.0F;
    };
    return unrolled<0, L>(metal::matrix<float, L, L>(1.0F), [&](const int column, const metal::matrix<float, L, L> held) {
        metal::matrix<float, L, L> next = held;
        next[column] = lanes_of<L, float>([&](const int row) { return entry(row, column); });
        return next;
    });
}

template <typename Source, int Rank, int L, bool Filtered, bool Tiled>
static inline auto cascaded(const Field<Source> source, const Place<Rank, L, Filtered, Tiled> at, const Cascade cascade) -> Dual<L> {
#pragma METAL fp math_mode(safe)
    const metal_octaves_parameters spectrum = cascade.spectrum;
    const metal_perlin_parameters law = cascade.law;
    const bool ridged = law.fractal == metal_fractal_code_ridged_multifractal;
    const bool product = law.fractal == metal_fractal_code_multifractal || law.fractal == metal_fractal_code_hetero_terrain;
    const bool advected = cascade.advection != 0.0F;
    const float requested = spectrum.roughness == 0.0F ? 0.0F : ridged ? metal::floor(spectrum.detail) : spectrum.detail;
    const float detail = metal::isfinite(requested) ? metal::min(requested, float(metal::numeric_limits<uint>::digits)) : -1.0F;
    const Dual<L> one = 1.0F;

    struct Octaves {
        Dual<L> level;
        Dual<L> control;
        Dual<L> relief;
        float frequency;
        float amplitude;
    };

    const auto stepped = [&](const uint index, const Octaves held) -> Octaves {
        const auto slope = gradient(held.relief);
        const auto scaled = at.scaled(metal::vec<float, L>(held.frequency)).branched(index);
        const auto place = cascade.turn != 0.0F && !Tiled ? scaled.moved(octave_axes<L>(cascade.turn * float(index)) * scaled.at) : scaled;
        const auto carried = advected ? place.moved(place.at + slope * cascade.advection) : place;
        const Dual<L> noise = source(carried);
        const Dual<L> rise = cascade.damping == 0.0F && !advected ? Dual<L>() : (advected ? source(place) : noise) * (1.0F / held.frequency);
        const Dual<L> eased = cascade.damping != 0.0F ? one / (1.0F + cascade.damping * dot(slope, slope)) : one;
        const float weight = metal::min(1.0F, detail - float(int(index) - 1));
        const Dual<L> share = eased * (weight * held.amplitude);
        const Dual<L> signal = noise + law.offset;
        const auto next = [&](const Dual<L> level, const Dual<L> control) { return Octaves{level, control, held.relief + rise, held.frequency * spectrum.lacunarity, held.amplitude * spectrum.roughness}; };
        switch (law.fractal) {
        case metal_fractal_code_fbm:
            return next(held.level + noise * share, held.control + weight * held.amplitude);
        case metal_fractal_code_multifractal:
            return next(held.level * (one + signal * share), {});
        case metal_fractal_code_hetero_terrain:
            return next(held.level * (held.control + signal * share), one);
        case metal_fractal_code_hybrid_multifractal: {
            const Dual<L> raised = saturate(held.control) * signal * eased * held.amplitude;
            return next(held.level + raised * weight, raised * law.gain);
        }
        case metal_fractal_code_ridged_multifractal: {
            const Dual<L> ridge = law.offset - carried.magnitude(noise);
            const Dual<L> crest = squared(ridge) * held.control;
            return next(held.level + crest * eased * held.amplitude, saturate(crest * law.gain));
        }
        }
    };
    const Octaves start{float(product), float(ridged || law.fractal == metal_fractal_code_hybrid_multifractal), 0.0F, 1.0F, 1.0F};
    const uint count = detail > -1.0F ? 1U + uint(metal::ceil(detail)) : 0U;
    const Octaves summed = fold(0U, count, 1U, start, stepped, [](const Octaves held) { return held.amplitude != 0.0F; });
    return law.fractal == metal_fractal_code_fbm ? summed.level * safe_div(1.0F, summed.control.value) : summed.level;
}

static inline auto fbm(const uint seed, const metal_octaves_parameters spectrum) { return gradient_noise(seed).octaves(Cascade{spectrum, {metal_fractal_code_fbm, 0.0F, 0.0F}, 0.0F, 0.0F, 0.0F}); }

// --- [WAVELETS]

template <int Rank>
static inline auto wave_direction(const float4 draw, const float heading, const float spread) -> metal::vec<float, (Rank > 1 ? Rank : 2)> {
    const float across = (draw.x - 0.5F) * spread;
    if constexpr (Rank < 3) {
        return bearing(heading + M_PI_F * across);
    } else {
        const float2 turn = bearing(heading + math_tau * across);
        const float rise = (2.0F * draw.y - 1.0F) * metal::min(2.0F * spread, 1.0F);
        const float4 whole(metal::sqrt(1.0F - rise * rise) * turn, rise * bearing(math_tau * draw.z));
        return lanes_of<Rank, float>([&](const int axis) { return Rank == 3 && axis == 2 ? rise : whole[axis]; });
    }
}

template <typename Heading>
template <int Rank, int N, bool Filtered, bool Tiled>
inline auto Wavelets<Heading>::operator()(const Place<Rank, N, Filtered, Tiled> at) const -> Dual_vector<2, N> {
    constexpr int L = Rank > 1 ? Rank : 2;
    const float2 envelope = wave_windows[L - 2];
    const auto place = at.local_place();
    const auto lattice = lattice_at(place.at.value(), place.period);
    const auto steps = place.footprint();
    const float width = 12.0F * envelope.y;
    const float3 spread_of = float3(metal::length_squared(steps[0]), metal::length_squared(steps[1]), metal::dot(steps[0], steps[1])) / width;
    const float area = (1.0F + spread_of.x) * (1.0F + spread_of.y) - spread_of.z * spread_of.z;
    const auto passed = [&](const metal::vec<float, L> wave) {
        const float2 cycles = wave * steps;
        const float squared = metal::dot(cycles * cycles, 1.0F + spread_of.yx) - 2.0F * cycles.x * cycles.y * spread_of.z;
        return metal::powr(area, -0.25F) * metal::exp(-(M_PI_F * M_PI_F / 6.0F) * squared / area);
    };

    struct Packet {
        Dual_vector<2, L> wave;
        float2 energy;
    };

    const float gain = noise_deviation / metal::sqrt(0.5F * float(impulses) * envelope.x);
    const auto summed = neighborhood<L>(Packet{}, [&](const Packet held, const metal::vec<int, L> offset) {
        const metal::vec<float, L> corner = lattice.local - metal::vec<float, L>(offset);
        const auto cell = lattice.template neighbor<Tiled>(offset);
        const auto emitted = [&](const uint impulse, const Packet sum) {
#pragma METAL fp math_mode(fast)
            const uint4 words = hashed(cell, branch(place.stream, impulse));
            const metal::vec<float, L> center = lanes_of<L, float>([&](const int axis) { return unit_draws(words)[axis]; });
            const auto delta = Dual_vector<L, L>::made([&](const int axis) { return Dual<L>::variable(corner[axis] - center[axis], axis); });
            const Dual<L> squared = dot(delta, delta);
            const auto packet = [&] {
                const uint4 more = pcg(words);
                const float4 draw = unit_draws(more);
                const metal::vec<float, L> site = lattice.origin + metal::vec<float, L>(offset) + center;
                const metal::vec<float, L> wave = frequency * wave_direction<L>(draw, heading(site.xy), spread);
                const Dual<L> hann = cospi(0.5F * squared);
                const Dual<L> window = exp(-M_PI_F * squared) * hann * hann;
                const Dual<L> phase = 2.0F * (dot(delta, wave) + draw.w);
                const float seen = Filtered ? passed(wave) : 1.0F;
                const Dual<L> lit = window * (gain * seen);
                const float power = window.value * window.value;
                return Packet{sum.wave + Dual_vector<2, L>{{{lit * cospi(phase), lit * cospi(phase - 0.5F)}}}, sum.energy + power * float2(seen * seen, 1.0F)};
            };
            return squared.value < 1.0F ? packet() : sum;
        };
        return fold(0U, impulses, 1U, held, emitted);
    });
    const float lost = Filtered ? noise_deviation * noise_deviation * (1.0F - safe_div(summed.energy.x, summed.energy.y, 1.0F)) : 0.0F;
    const float slope_energy = math_tau * math_tau * (frequency * frequency / float(L) + 0.25F / (math_tau * math_tau * envelope.y) * 2.0F);
    return Dual_vector<2, N>::made([&](const int part) {
        const Dual<L> level = summed.wave[part];
        return composed(Dual<L>{level.value, level.slope, level.curvature, lost, lost * slope_energy}, at.at);
    });
}

template <typename Heading>
static inline auto gabor_noise(const Wavelets<Heading> wavelets, const uint seed) {
    return field_of([wavelets](const auto at) { return wavelets(at)[1]; }).branched(seed);
}

template <typename Heading>
static inline auto phasor_noise(const Wavelets<Heading> wavelets, const uint seed) {
    return field_of([wavelets](const auto at) {
        const auto wave = wavelets(at);
        const auto phase = turn(wave[0], wave[1]);
        return decltype(phase + phase){phase.value, phase.slope, phase.curvature, metal::max(phase.variance - at.ramp(phase) / 24.0F, 0.0F), phase.slope_variance};
    }).branched(seed);
}

// --- [SHARDS]

struct Shards {
    float sharpness;

    template <int Rank, int N, bool Filtered, bool Tiled>
    auto operator()(const Place<Rank, N, Filtered, Tiled> at) const -> Dual<N> {
        constexpr int L = Rank > 1 ? Rank : 2;
        const float2 envelope = wave_windows[L - 2];
        const float contrast = sharpness * sharpness * envelope.y;
        const float gain = noise_deviation * metal::sqrt((1.0F + contrast) / (contrast * envelope.x));
        return at.resolved(at.local([&](const auto place) {
            const auto lattice = lattice_at(place.at.value(), place.period);
            return neighborhood<Rank>(Dual<L>(), [&](const Dual<L> held, const metal::vec<int, L> offset) {
                const uint4 words = hashed(lattice.template neighbor<Tiled>(offset), place.stream);
                const float4 center = unit_draws(words);
                const auto delta = Dual_vector<L, L>::made([&](const int axis) { return Dual<L>::variable(lattice.local[axis] - float(offset[axis]) - (axis < Rank ? center[axis] : 0.0F), axis); });
                const Dual<L> squared_reach = unrolled<0, Rank>(Dual<L>(), [&](const int axis, const Dual<L> sum) { return sum + delta[axis] * delta[axis]; });
                const auto facet = [&] {
                    const auto heading = unit_gradient<Rank>(pcg(words), place.phase);
                    const Dual<L> hann = cospi(0.5F * squared_reach);
                    const Dual<L> window = exp(-M_PI_F * squared_reach) * hann * hann;
                    return held + window * place.averaged(Profile<Sigmoid_shape>{{sharpness}}, dot(delta, heading));
                };
                return squared_reach.value < 1.0F ? facet() : held;
            }) * gain;
        }), {0.0F, noise_deviation * noise_deviation, 0.0F, envelope.y, 1.0F});
    }
};

static inline auto shard_noise(const float sharpness, const uint seed) { return field_of(Shards{sharpness}).branched(seed); }

// --- [TILINGS]

struct Triangle_blend {
    metal::array<int2, 3> vertices;
    float3 weights;
};

static inline auto triangle_blend(const float2 point, const float sharpness) -> Triangle_blend {
    constexpr float rise = 0.57735027F;
    const float2 skewed(point.x - rise * point.y, 2.0F * rise * point.y);
    const int2 cell = int2(metal::floor(skewed));
    const float2 local = skewed - metal::floor(skewed);
    const bool upper = local.x + local.y > 1.0F;
    const float2 near = upper ? 1.0F - local.yx : local;
    const float3 share = metal::powr(float3(1.0F - near.x - near.y, near), sharpness);
    return {{{cell + int(upper), cell + int2(1, 0), cell + int2(0, 1)}}, share / (share.x + share.y + share.z)};
}

template <typename Sample, typename Value>
static inline auto stochastic_tiling(const float2 point, const float sharpness, const uint seed, const Value mean, const Sample sample) -> Value {
    const Triangle_blend blend = triangle_blend(point, sharpness);
    const Value sum = unrolled<0, 3>(Value(0.0F), [&](const int corner, const Value held) { return held + blend.weights[corner] * (sample(unit_draws(blend.vertices[uint(corner)], seed)) - mean); });
    return mean + sum * metal::rsqrt(metal::length_squared(blend.weights));
}

// --- [FRACTALS]

template <typename T, typename Place, typename Step>
static inline auto octave_fold(const T initial, const Place origin, const metal_octaves_parameters octaves, const Step step) -> T {
#pragma METAL fp math_mode(safe)
    const float requested = octaves.roughness == 0.0F ? 0.0F : octaves.detail;
    const float detail = metal::isfinite(requested) ? metal::min(requested, float(metal::numeric_limits<float>::digits)) : -1.0F;
    const uint count = detail > -1.0F ? 1U + uint(metal::ceil(detail)) : 0U;

    struct Octave {
        T value;
        Place place;
        float amplitude;
    };

    const auto sampled = [&](const uint index, const Octave state) {
        const float weight = metal::min(1.0F, detail - float(int(index) - 1));
        return Octave{step(state.value, state.place, state.amplitude, weight), state.place * octaves.lacunarity, state.amplitude * octaves.roughness};
    };
    return fold(0U, count, 1U, Octave{initial, origin, 1.0F}, sampled, [](const Octave state) { return state.amplitude != 0.0F; }).value;
}

template <typename Then>
[[gnu::always_inline]] static inline auto at_rank(const Noise_point point, const metal::float2x2 pixel, const Then then) {
    const float4 at = point.at + point.displacement;
    switch (point.rank) {
    case 1:
        return then(placed_at<1, 2, true>(at.xy, pixel));
    case 2:
        return then(placed(at.xy, pixel));
    case 3:
        return then(placed(at.xyz, metal::float2x3(float3(pixel[0], 0.0F), float3(pixel[1], 0.0F))));
    default:
        return then(placed(at, metal::float2x4(float4(pixel[0], 0.0F, 0.0F), float4(pixel[1], 0.0F, 0.0F))));
    }
}

template <bool Differentiate = false>
[[gnu::always_inline]] static inline auto fractal_sample(const Noise_point point, const metal_octaves_parameters octaves, const metal_perlin_parameters perlin, const uint field, const metal::float2x2 pixel)
    -> Gradient_sample {
    return at_rank(point, pixel, [&](const auto at) {
        constexpr int rank = decltype(at)::rank;
        const auto level = gradient_noise(field).octaves(Cascade{octaves, perlin, 0.0F, 0.0F, 0.0F})(at);
        return Gradient_sample{level.value, lanes_of<4, float>([&](const int axis) { return Differentiate && axis < rank ? level.slope[axis] : 0.0F; })};
    });
}

template <bool Differentiate = false>
[[gnu::always_inline]] static inline auto fractal_sample(const Noise_point point, const metal_octaves_parameters octaves, const metal_perlin_parameters perlin, const uint field, const float footprint)
    -> Gradient_sample {
    return fractal_sample<Differentiate>(point, octaves, perlin, field, metal::float2x2(footprint));
}

static inline auto fractal(const Noise_point point, const metal_octaves_parameters octaves, const metal_perlin_parameters perlin, const uint field, const float footprint = 0.0F) -> float {
    return fractal_sample(point, octaves, perlin, field, footprint).value;
}

static inline auto fbm(const Noise_point point, const metal_octaves_parameters octaves, const uint field, const float footprint = 0.0F) -> float {
    return fractal(point, octaves, {metal_fractal_code_fbm, 0.0F, 0.0F}, field, footprint);
}

// --- [BASES]

static inline auto voronoi_sample(const Noise_point point, const metal_octaves_parameters octaves, const metal_voronoi_parameters record, const uint field, const metal::float2x2 pixel) -> Noise_sample {
#pragma METAL fp math_mode(safe)
    const bool edge = record.feature == metal_voronoi_feature_code_distance_to_edge;
    const bool radius = record.feature == metal_voronoi_feature_code_n_sphere_radius;
    const bool second = record.feature == metal_voronoi_feature_code_f2;
    const float support = (0.5F + 0.5F * record.randomness) * (second ? 2.0F : 1.0F);
    const float width = !edge && !radius && !second ? record.smoothness / (8.0F * M_LN2_F) : 0.0F;
    return at_rank(point, pixel, [&](const auto place) {
        constexpr int rank = decltype(place)::rank;
        const Cells<> cells{{edge || radius ? 2.0F : record.exponent}, record.randomness, 0.0F};
        const float axes = metal::isinf(record.exponent) || edge || radius ? 1.0F : metal::powr(float(rank), -1.0F / record.exponent);

        struct Cell_octaves {
            float value;
            float mass;
            float4 site;
        };

        const auto stepped = [&](const Cell_octaves held, const float scale, const float amplitude, const float weight) {
            const auto at = place.scaled(scale).branched(field);
            const auto found = cells(at);
            const auto softened = [&] { return found.softened(width); };
            const auto level = width > 0.0F ? softened().distance : radius ? decltype(found.distance())(found.radius()) : edge ? found.border() : second ? found.second_distance() : found.distance();
            const auto from = width > 0.0F ? softened().from : found.first.from;
            const auto site = (at.at.value() + from) / scale;
            const float share = amplitude * weight;
            const float value = level.value * axes / (edge ? scale : 1.0F);
            const float total = held.mass + share;
            const float drawn = held.mass <= 0.0F ? value : edge ? metal::mix(held.value, metal::min(held.value, value), share) : metal::mix(held.value, value, share / total);
            const float4 placed = lanes_of<4, float>([&](const int axis) { return axis < rank ? site[axis] : 0.0F; });
            return Cell_octaves{drawn, edge ? metal::mix(held.mass, support / scale, held.mass > 0.0F ? share : 1.0F) : total, metal::mix(held.site, placed, share)};
        };
        const metal_octaves_parameters spectrum{radius ? 0.0F : octaves.detail, octaves.roughness, octaves.lacunarity};
        const auto sum = octave_fold(Cell_octaves{}, 1.0F, spectrum, stepped);
        return Noise_sample{radius ? sum.value : safe_div(sum.value, edge ? sum.mass : support), sum.site};
    });
}

static inline auto voronoi_sample(const Noise_point point, const metal_octaves_parameters octaves, const metal_voronoi_parameters record, const uint field, const float footprint = 0.0F) -> Noise_sample {
    return voronoi_sample(point, octaves, record, field, metal::float2x2(footprint));
}

static inline auto magic_sample(const float3 point, const uint depth, const float distortion, const float footprint = 0.0F) -> float3 {
    constexpr uint4 negated = uint4(0b0100111100U, 0b1100000111U, 0b0010001110U, 0b1100111001U);
    constexpr uint3 written = uint3(0b0101001010U, 0b1000110001U, 0b0010000100U);
    constexpr uint sine = 0b1010010100U;
    constexpr float period = math_tau / 5.0F;
    const float3 phase = 2.0F * (metal::precise::fmod(point, float3(period)) / period);
    const float3 seed(metal::sinpi(phase.x + phase.y + phase.z), metal::cospi(-phase.x + phase.y - phase.z), -metal::cospi(-phase.x - phase.y + phase.z));
    const float response = depth == 0U ? period_response(footprint / period) : 1.0F;
    const auto turned = [&](const uint index, const float3 held) {
        const float4 signs = 1.0F - 2.0F * float4((negated >> index) & 1U);
        const float3 phases = distortion * held;
        const float angle = metal::dot(signs.xyz, metal::abs(distortion) <= FLT_MAX / 3.0F ? phases : metal::precise::fmod(phases, float3(math_tau)));
        const float wave = ((sine >> index) & 1U) != 0U ? metal::sin(angle) : metal::cos(angle);
        return metal::select(held, float3(signs.w * wave), bool3((written >> index) & 1U));
    };
    const uint turns = metal::min(depth, uint(metal::numeric_limits<uint>::digits) - metal::clz(written.x | written.y | written.z));
    const auto swirled = [&] { return 0.5F - 0.5F * fold(0U, turns, 1U, seed, turned); };
    const float3 carrier = (response * response) * seed;
    return depth == 0U ? 0.5F - (distortion == 0.0F ? carrier : (0.5F * carrier) / distortion) : distortion == 0.0F ? float3(0.5F) : swirled();
}

struct Wave_profile {
    metal_wave_profile_code code;

    template <typename Read>
    auto read(const float x, const Read taken) const {
        const float phase = x - metal::rint(x);
        switch (code) {
        case metal_wave_profile_code_sine:
            return taken(Profile<Sine_shape>{}, phase);
        case metal_wave_profile_code_saw:
            return taken(wave_form(1.0F, 0.0F, 0.0F), phase);
        case metal_wave_profile_code_triangle:
            return taken(wave_form(0.5F, 0.0F, 0.5F), phase);
        case metal_wave_profile_code_square:
            return taken(wave_form(0.0F, 0.5F, 0.0F), phase + 0.5F);
        }
    }

    auto averaged(const float x, const Blur blur) const -> float4 {
        constexpr float widest = 0x1p8F;
        return read(x, [&](const auto profile, const float phase) { return profile.averaged(phase, Blur{metal::min(blur.width, widest), blur.shoulder}); });
    }
};

static inline auto wave_level(const metal_wave_profile_code profile, const float periods, const float span = 0.0F) -> float { return Wave_profile{profile}.averaged(periods, Blur{span, 0.0F}).x; }

static inline auto wave_sample(const metal_noise_source_parameters source, const float4 point, const float2 carrier, const uint field, const metal::float2x2 pixel) -> float {
    const float slice = source.dimensions == 4 ? point.w : 0.0F;
    const float2 phase = carrier - metal::rint(carrier);
    const float periods = phase.x - phase.y + (slice - metal::rint(slice)) + source.wave.phase / math_tau;
    const bool rings = source.wave.type == metal_wave_type_code_rings;
    return at_rank({float4(point.xy, 0.0F, slice), source.dimensions}, pixel, [&](const auto at) {
        constexpr float turns_per_unit = math_tau / 20.0F;
        const auto across = rings && decltype(at)::rank > 1 ? length(at.at[0], at.at[1]) : at.at[0];
        const auto bent = fbm(branch(field, 0U), source.octaves).scaled(decltype(at.at.value())(turns_per_unit * source.wave.detail_scale));
        const auto steady = across + (periods - across.value);
        const auto turned = source.distortion != 0.0F ? steady + bent(at) * (source.distortion / math_tau) : steady;
        return at.averaged(Wave_profile{source.wave.profile}, turned).value;
    });
}

static inline auto white(const Noise_point point, const uint field) -> float4 { return unit_draws(lattice_split(point).cell, field); }

static inline auto white_filtered(const Noise_point point, const uint field, const float span) -> float {
#pragma METAL fp math_mode(safe)
    const auto box = [&] {
        const Lattice_point lattice = lattice_split(point);
        const float half_span = 0.5F * span;
        return lattice_fold<3>(0.0F, metal::min(point.rank, 2), [&](const float held, const float4 shift) {
            const float2 left = shift.xy - lattice.local.xy;
            const float2 covered = metal::max(metal::min(half_span, left + 1.0F) - metal::max(-half_span, left), 0.0F) / span;
            const float share = covered.x * (point.rank > 1 ? covered.y : 1.0F);
            return share > 0.0F ? metal::fma(share, unit_draws(lattice_neighbor(lattice.cell, shift), field).x, held) : held;
        });
    };
    return span >= 2.0F ? 0.5F : span > FLT_MIN ? metal::mix(0.5F, box(), noise_visibility(0.5F * span)) : white(point, field).x;
}

// --- [SOURCES]

static inline auto noise_warp(const Noise_point point, const float distortion, const uint field, const float footprint) -> Noise_domain {
    const float visibility = noise_visibility(footprint);
    const auto warped = [&] {
        struct Warp {
            float4 offset;
            float slope_squared;
        };
        const auto moved = [&](const uint axis, const Warp held) {
            const uint stream = branch(field, axis);
            const Gradient_sample sample = gradient_differential(point, stream);
            const float displacement = (distortion * visibility) * sample.value;
            const float4 offset = metal::select(held.offset, held.offset + displacement, uint4(0U, 1U, 2U, 3U) == axis);
            return Warp{offset, held.slope_squared + metal::length_squared(sample.derivative)};
        };
        const Warp domain = fold(0U, uint(point.rank), 1U, Warp{point.displacement, 0.0F}, moved);
        return Noise_domain{{point.at, point.rank, domain.offset}, footprint * (1.0F + metal::abs(distortion * visibility) * metal::sqrt(domain.slope_squared))};
    };
    return distortion != 0.0F && visibility > 0.0F ? warped() : Noise_domain{point, footprint};
}

template <int Columns>
static inline auto noise_footprint(const metal::matrix<float, Columns, 2> frame) -> float {
    const float2 wide = metal::max(metal::abs(frame[0]), metal::abs(frame[1]));
    const float scale = metal::max(wide.x, wide.y);
    const auto singular = [&] {
        const float2 a = frame[0] / scale;
        const float2 b = frame[1] / scale;
        const float2 widths(metal::length_squared(a), metal::length_squared(b));
        return scale * metal::sqrt(0.5F * (widths.x + widths.y + metal::length(float2(widths.x - widths.y, 2.0F * metal::dot(a, b)))));
    };
    return scale > 0.0F ? singular() : 0.0F;
}

static inline auto basis_sample(const metal_noise_source_parameters source, const float4 point, const uint field, const metal::float2x2 pixel) -> Noise_sample {
    constexpr uint impulses = 8U;
    const Noise_point position{point, source.dimensions};
    const float footprint = noise_footprint(pixel);
    const auto warped = [&](const auto basis) {
        const auto stray = gradient_noise(branch(field, 0U)).vector(source.distortion);
        return at_rank(position, pixel, [&](const auto at) { return basis(source.distortion != 0.0F ? at.moved(at.at + stray(at)) : at).value; });
    };
    const auto displaced = [&] { return noise_warp(position, source.distortion, branch(field, 0U), footprint); };
    switch (source.basis) {
    case metal_noise_basis_code_perlin: {
        const float noise = warped(gradient_noise(branch(field, 1U)).octaves(Cascade{source.octaves, source.perlin, 0.0F, 0.0F, 0.0F}));
        return {source.perlin.fractal == metal_fractal_code_fbm ? 0.5F + 0.5F * noise : noise, point};
    }
    case metal_noise_basis_code_voronoi: {
        const Noise_domain domain = displaced();
        return voronoi_sample(domain.point, source.octaves, source.voronoi, field, pixel * safe_div(domain.span, footprint, 1.0F));
    }
    case metal_noise_basis_code_gabor:
        return {0.5F + 0.5F * warped(gabor_noise(Wavelets<>{source.gabor.frequency, 1.0F - source.gabor.anisotropy, impulses, {source.gabor.orientation}}, field)), point};
    case metal_noise_basis_code_magic:
        return {metal::dot(magic_sample(point.xyz, source.magic.depth, source.distortion, footprint), float3(1.0F / 3.0F)), point};
    case metal_noise_basis_code_wave: {
        const float distance = source.wave.type == metal_wave_type_code_rings ? metal::length(point.xy) : point.x;
        return {wave_sample(source, point, float2(distance, point.z), field, pixel), point};
    }
    case metal_noise_basis_code_white: {
        const Noise_domain domain = displaced();
        return {white_filtered(domain.point, field, domain.span), point};
    }
    }
}

static inline auto basis_sample(const metal_noise_source_parameters source, const float4 point, const uint field, const float footprint = 0.0F) -> Noise_sample {
    return basis_sample(source, point, field, metal::float2x2(footprint));
}

static inline auto noise_sample(const metal_noise_source_parameters source, const float4 point, const uint field, const metal::float2x2 pixel) -> Noise_sample {
    const bool wave = source.basis == metal_noise_basis_code_wave;
    const bool rings = wave && source.wave.type == metal_wave_type_code_rings;
    const bool plain_bands = wave && !rings && source.distortion == 0.0F;
    const float2 scale(source.scale_x, source.scale_y);
    const float2 drift(source.drift_x, source.drift_y);
    const float2 xy = (point.xy - float2(plain_bands ? 0.0F : drift.x, drift.y)) / scale;
    const float4 site(plain_bands ? xy.x - drift.x : xy.x, xy.y, point.z / scale.x + source.evolution, point.w);
    const metal::float2x2 steps(pixel[0] / scale, pixel[1] / scale);
    const auto periodic = [&] {
        const float period = metal::abs(scale.x);
        const float x = coordinate_remainder(point.x, period) / scale.x;
        const float drift_x = plain_bands ? drift.x : coordinate_remainder(drift.x, period) / scale.x;
        const float distance = rings ? metal::length(site.xy) : x - (drift_x - metal::rint(drift_x));
        const float evolution = source.evolution - metal::rint(source.evolution);
        const float time = coordinate_remainder(point.z, period) / scale.x + evolution;
        return Noise_sample{wave_sample(source, site, float2(distance, time), field, steps), site};
    };
    return wave ? periodic() : basis_sample(source, site, field, steps);
}

static inline auto noise_sample(const metal_noise_source_parameters source, const float4 point, const uint field, const float footprint = 0.0F) -> Noise_sample {
    return noise_sample(source, point, field, metal::float2x2(footprint));
}
#endif
