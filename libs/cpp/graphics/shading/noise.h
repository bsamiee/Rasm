#pragma once

#include "hash.h"
#include "primitives.h"
#ifdef __METAL_VERSION__
#include "cells.h"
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

typedef enum metal_octaves_limit : uint32_t { metal_octaves_limit_count = 24U } metal_octaves_limit;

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
struct Noise_sample {
    float value;
    float4 site;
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

struct Wave_profile {
    metal_wave_profile_code code;

    auto averaged(const float x, const Blur blur) const -> Response {
        constexpr float widest = 0x1p8F;
        constexpr metal::array<Wave_shape, 3> forms{{{.rise = 1.0F, .hold = 0.0F, .fall = 0.0F}, {.rise = 0.5F, .hold = 0.0F, .fall = 0.5F}, {.rise = 0.0F, .hold = 0.5F, .fall = 0.0F}}};
        const float phase = x - metal::rint(x) - 0.5F * float(code == metal_wave_profile_code_square);
        const Blur within{metal::min(blur.width, widest), blur.shoulder};
        return code == metal_wave_profile_code_sine ? Profile<Sine_shape>{}.averaged(phase, within) : Profile<Wave_shape>{forms[code - metal_wave_profile_code_saw]}.averaged(phase, within);
    }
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

// --- [CASCADES]

template <typename T, typename Step>
static inline auto octave_fold(const T initial, const metal_octaves_parameters spectrum, const Step step) -> T {
#pragma METAL fp math_mode(safe)
    const float requested = spectrum.roughness == 0.0F ? 0.0F : spectrum.detail;
    const float detail = metal::isfinite(requested) ? metal::min(requested, float(metal_octaves_limit_count - 1U)) : -1.0F;

    struct Held {
        T value;
        float frequency;
        float amplitude;
    };

    const auto stepped = [&](const uint index, const Held held) {
        const Octave octave{index, held.frequency, held.amplitude, metal::min(1.0F, detail - float(index) + 1.0F)};
        return Held{step(held.value, octave), held.frequency * spectrum.lacunarity, held.amplitude * spectrum.roughness};
    };
    return fold(Steps<metal_octaves_limit_count>(metal::ceil(detail) + 1.0F), Held{initial, 1.0F, 1.0F}, stepped, [](const Held held) { return held.amplitude != 0.0F; }).value;
}

struct Cascade {
    metal_octaves_parameters spectrum;
    metal_perlin_parameters law{};
    float damping = 0.0F;
    float advection = 0.0F;
    float turn = 0.0F;

    template <typename Source, int Rank, int L, bool Filtered, bool Tiled>
    auto operator()(const Field<Source> source, const Place<Rank, L, Filtered, Tiled> at) const -> Dual<L> {
#pragma METAL fp math_mode(safe)
        const bool ridged = law.fractal == metal_fractal_code_ridged_multifractal;
        const bool feeding = ridged || law.fractal == metal_fractal_code_hybrid_multifractal;
        const bool multiplying = law.fractal == metal_fractal_code_multifractal || law.fractal == metal_fractal_code_hetero_terrain;
        const bool flowing = advection != 0.0F;

        struct Terrain {
            Dual<L> level;
            Dual<L> control;
            Dual<L> relief;
        };

        const auto raised = [&](const Terrain held, const Octave octave) -> Terrain {
            const auto slope = gradient(held.relief);
            const auto scaled = at.scaled(octave.frequency).branched(octave.index);
            const auto aimed = [&](const Dual_vector<L, L> point) { return scaled.moved(Tiled || turn == 0.0F ? point : point.template turned<Rank>(bearing(turn * float(octave.index)))); };
            const auto still = aimed(scaled.at);
            const auto carried = flowing ? aimed(scaled.at + slope * advection) : still;
            const Dual<L> noise = source(carried);
            const Dual<L> rise = damping == 0.0F && !flowing ? Dual<L>() : (flowing ? source(still) : noise) * (1.0F / octave.frequency);
            const Dual<L> eased = damping == 0.0F ? Dual<L>(1.0F) : Dual<L>(1.0F) / (1.0F + damping * length_squared(slope));
            const Dual<L> share = eased * (octave.weight * octave.amplitude);
            const Dual<L> response = ridged ? squared(law.offset - carried.magnitude(noise)) : noise + law.offset;
            const Dual<L> fed = saturate(held.control) * response;
            return feeding       ? Terrain{held.level + fed * share, fed * law.gain * (ridged ? Dual<L>(1.0F) : eased * octave.amplitude), held.relief + rise}
                   : multiplying ? Terrain{held.level * (held.control + response * share), 1.0F, held.relief + rise}
                                 : Terrain{held.level + noise * share, held.control + octave.weight * octave.amplitude, held.relief + rise};
        };
        const Terrain start{float(multiplying), float(feeding || law.fractal == metal_fractal_code_multifractal), 0.0F};
        const Terrain formed = octave_fold(start, {ridged ? metal::floor(spectrum.detail) : spectrum.detail, spectrum.roughness, spectrum.lacunarity}, raised);
        return feeding || multiplying ? formed.level : formed.level * safe_div(1.0F, formed.control.value);
    }
};

static inline auto fbm(const uint seed, const metal_octaves_parameters spectrum) { return gradient_noise(seed).octaves(Cascade{spectrum}); }

template <typename Point>
static inline auto fbm(const Point point, const metal_octaves_parameters spectrum, const uint field, const float footprint = 0.0F) -> float {
    const auto drawn = fbm(field, spectrum);
    return footprint > 0.0F ? drawn(placed(point, footprint)).value : drawn(placed(point)).value;
}

// --- [WAVELETS]

template <typename Heading = Steady_heading>
struct Wavelets {
    float frequency;
    float spread;
    uint impulses;
    Heading heading;

    template <int Rank, int N, bool Filtered, bool Tiled>
    auto operator()(const Place<Rank, N, Filtered, Tiled> at) const -> Dual_vector<2, N> {
        constexpr int L = Lattice<Rank>::lanes;
        constexpr Impulse_kernel envelope = impulse_quadratures[L - 1];
        const auto place = at.local_place();
        const auto steps = place.footprint();
        const float4 seen = place.spread(envelope.width);
        const auto passed = [&](const metal::vec<float, L> wave) {
            const float2 cycles = wave * steps;
            const float power = metal::dot(cycles * cycles, 1.0F + seen.yx) - 2.0F * cycles.x * cycles.y * seen.z;
            return metal::powr(seen.w, -0.25F) * metal::exp(-(M_PI_F * M_PI_F / 6.0F) * power / seen.w);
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
        };

        const float gain = noise_deviation / metal::sqrt(0.5F * float(metal::max(Steps<impulse_limit>(impulses).count, 1U)) * envelope.energy);
        const Packet summed = splatted<L>(Packet{}, place, impulses, [&](const Packet sum, const Impulse<L> impulse) {
            const float4 draw = unit_draws(pcg(impulse.words));
            const metal::vec<float, L> wave = aimed(draw, impulse.site.xy);
            const float kept = Filtered ? passed(wave) : 1.0F;
            const float2 energy = sum.energy + impulse.window.value * impulse.window.value * float2(kept * kept, 1.0F);
            const auto lit = [&] {
                const Dual<L> phase = 2.0F * (dot(impulse.delta, wave) + draw.w);
                const Dual<L> wavelet = impulse.window * (gain * kept);
                return sum.wave + Dual_vector<2, L>{{{wavelet * cospi(phase), wavelet * cospi(phase - 0.5F)}}};
            };
            return Packet{kept * kept > unseen_energy ? lit() : sum.wave, energy};
        });
        const float lost = Filtered ? noise_deviation * noise_deviation * (1.0F - safe_div(summed.energy.x, summed.energy.y, 1.0F)) : 0.0F;
        const float steepness = float(Rank) * (math_tau * math_tau * frequency * frequency / float(L) + 0.5F / envelope.width);
        return Dual_vector<2, N>::made([&](const int part) { return composed<Rank>(summed.wave[part] + Dual<L>(0.0F, 0.0F, metal::matrix<float, L, L>(0.0F), lost, lost * steepness), at.at); });
    }
};

template <typename Heading>
static inline auto gabor_noise(const Wavelets<Heading> wavelets, const uint seed) {
    return field_of([wavelets](const auto at) { return wavelets(at)[1]; }).branched(seed);
}

template <typename Heading>
static inline auto phasor_noise(const Wavelets<Heading> wavelets, const uint seed) {
    return field_of([wavelets](const auto at) {
        const auto wave = wavelets(at);
        return turn(wave[0], wave[1]);
    }).branched(seed);
}

static inline auto shard_noise(const float sharpness, const uint seed) {
    return field_of([sharpness](const auto at) {
        constexpr int rank = decltype(at)::rank;
        const Impulse_kernel envelope = impulse_quadratures[rank - 1];
        const float contrast = sharpness * sharpness * envelope.width;
        const float gain = noise_deviation * metal::sqrt((1.0F + contrast) / (contrast * envelope.energy));
        const auto summed = [&](const auto place) {
            return splatted<rank>(decltype(place.at[0])(), place, 1U, [&](const auto sum, const auto impulse) {
                return sum + impulse.window * place.averaged(Profile<Sigmoid_shape>{{sharpness}}, dot(impulse.delta, unit_gradient<rank>(pcg(impulse.words), place.phase)));
            }) * gain;
        };
        return at.resolved({0.0F, noise_deviation * noise_deviation, envelope.width, 1.0F}, [&] { return at.local(summed); });
    }).branched(seed);
}

// --- [TILINGS]

template <typename Sample, typename Value>
static inline auto stochastic_tiling(const float2 point, const float sharpness, const uint seed, const Value mean, const Sample sample) -> Value {
    const float2 skewed = float2(point.x, 0.0F) + point.y * metal::rsqrt(3.0F) * float2(-1.0F, 2.0F);
    const float2 local = metal::fract(skewed);
    const int2 cell = int2(metal::floor(skewed));
    const bool upper = local.x + local.y > 1.0F;
    const float2 near = metal::select(local, 1.0F - local.yx, bool2(upper));
    const float3 share = metal::powr(metal::max(float3(1.0F - near.x - near.y, near), 0.0F), sharpness);
    const Value sum = unrolled<0, 3>(Value(0.0F), [&](const int corner, const Value held) {
        const int2 site = cell + metal::select(int2(corner == 1, corner == 2), int2(upper), corner == 0);
        return held + share[corner] * (sample(unit_draws(site, seed)) - mean);
    });
    return mean + sum * metal::rsqrt(metal::length_squared(share));
}

// --- [BASES]

template <int Rank, int N, bool Filtered, bool Tiled>
static inline auto voronoi_sample(const Place<Rank, N, Filtered, Tiled> place, const metal_octaves_parameters octaves, const metal_voronoi_parameters record, const uint field, const float anchor = 0.5F) -> Noise_sample {
#pragma METAL fp math_mode(safe)
    constexpr int L = Lattice<Rank>::lanes;
    constexpr float least_exponent = 0x1p-5F;
    const bool edge = record.feature == metal_voronoi_feature_code_distance_to_edge;
    const bool radius = record.feature == metal_voronoi_feature_code_n_sphere_radius;
    const bool second = record.feature == metal_voronoi_feature_code_f2;
    const float exponent = edge || radius ? 2.0F : metal::max(record.exponent, least_exponent);
    const float axes = edge || radius ? 1.0F : metal::powr(float(Rank), -1.0F / exponent);
    const float support = (0.5F + 0.5F * record.randomness) * (second ? 2.0F : 1.0F);
    const float dip = edge || radius || second ? 0.0F : 0.125F * record.smoothness;
    const Cells<> cells{{exponent}, record.randomness, 0.0F};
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

    const auto layered = [&](const Cell_octaves held, const Octave octave) {
        const auto scaled = place.scaled(octave.frequency).branched(field);
        const auto found = cells(scaled.moved(scaled.at + shift));
        const auto blended = [&] {
            const auto soft = found.softened(dip / M_LN2_F);
            return Measured{soft.distance.value, soft.from};
        };
        const auto plain = [&] {
            const float level = radius ? found.radius() : edge ? found.border().value : second ? found.second_distance().value : found.distance().value;
            return Measured{level, second ? found.other.from : found.first.from};
        };
        const Measured seen = dip > 0.0F ? blended() : plain();
        const float value = seen.level * axes / (edge ? octave.frequency : 1.0F);
        const float share = octave.amplitude * octave.weight;
        const float total = held.mass + share;
        const auto site = (scaled.at.value() + seen.from) / octave.frequency;
        return Cell_octaves{held.mass <= 0.0F ? value : metal::mix(held.value, edge ? metal::min(held.value, value) : value, edge ? share : share / total),
            edge ? metal::mix(held.mass, support / octave.frequency, held.mass > 0.0F ? share : 1.0F) : total,
            metal::mix(held.site, lanes_of<4, float>([&](const int axis) { return axis < Rank ? site[axis] : 0.0F; }), share)};
    };
    const auto sum = octave_fold(Cell_octaves{}, {radius ? 0.0F : octaves.detail, octaves.roughness, octaves.lacunarity}, layered);
    return Noise_sample{radius ? sum.value : safe_div(sum.value, edge ? sum.mass : support), sum.site};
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
    const float response = turned_by > FLT_EPSILON && turned_by < INFINITY ? M_1_PI_F * metal::sinpi(turned_by) / turned_by : float(turned_by < INFINITY);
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

static inline auto wave_level(const metal_wave_profile_code profile, const float periods, const float span = 0.0F) -> float { return Wave_profile{profile}.averaged(periods, Blur{span, 0.0F}).level; }

static inline auto wave_sample(const metal_noise_source_parameters source, const float4 point, const float2 carrier, const uint field, const metal::float2x2 pixel) -> float {
    constexpr float turns_per_unit = math_tau / 20.0F;
    const float slice = source.dimensions == 4 ? point.w : 0.0F;
    const float2 phase = carrier - metal::rint(carrier);
    const float periods = phase.x - phase.y + (slice - metal::rint(slice)) + source.wave.phase / math_tau;
    return placed(float4(point.xy, 0.0F, slice), source.dimensions, pixel, [&](const auto at) {
        const auto across = source.wave.type == metal_wave_type_code_rings && decltype(at)::rank > 1 ? length(at.at[0], at.at[1]) : at.at[0];
        const auto steady = across + (periods - across.value);
        const auto bent = [&] { return steady + fbm(branch(field, 0U), source.octaves).scaled(turns_per_unit * source.wave.detail_scale)(at) * (source.distortion / math_tau); };
        return at.averaged(Wave_profile{source.wave.profile}, source.distortion != 0.0F ? bent() : steady).value;
    });
}

template <typename Point>
static inline auto white(const Point point, const uint field) -> float4 {
    const auto lattice = lattice_at(point);
    return unit_draws(lanes_of<4, int>([&](const int axis) { return axis < decltype(lattice)::lanes ? lattice.cell[axis] : 0; }), field);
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
    const float span = noise_footprint(at.footprint());
    const auto lattice = Lattice<Rank>::at(at.at.value(), at.period);
    const auto drawn = [&](const metal::vec<int, L> offset) { return unit_draws(lattice.template neighbor<Tiled>(offset), field).x; };
    const auto box = [&] {
        return neighborhood<Rank, (Rank > 1 ? 2 : 1)>(0.0F, [&](const float held, const metal::vec<int, L> offset) {
            const float2 left = float2(offset.xy) - lattice.local.xy;
            const float2 covered = metal::max(metal::min(0.5F * span, left + 1.0F) - metal::max(-0.5F * span, left), 0.0F) / span;
            const float share = covered.x * (Rank > 1 ? covered.y : 1.0F);
            return share > 0.0F ? held + share * drawn(offset) : held;
        });
    };
    return span >= 2.0F ? 0.5F : span > FLT_MIN ? metal::mix(0.5F, box(), noise_visibility(0.5F * span)) : drawn(metal::vec<int, L>(0));
}

// --- [SOURCES]

static inline auto basis_sample(const metal_noise_source_parameters source, const float4 point, const uint field, const metal::float2x2 pixel) -> Noise_sample {
    constexpr uint impulses = 8U;
    const auto strayed = [&](const auto drawn) {
        return placed(point, source.dimensions, pixel, [&](const auto at) {
            const auto stray = gradient_noise(branch(field, 0U)).vector(source.distortion);
            return drawn(source.distortion != 0.0F ? at.moved(at.at + stray(at)) : at);
        });
    };
    switch (source.basis) {
    case metal_noise_basis_code_perlin: {
        const float noise = strayed([&](const auto at) { return gradient_noise(branch(field, 1U)).octaves(Cascade{source.octaves, source.perlin})(at).value; });
        return {source.perlin.fractal == metal_fractal_code_fbm ? 0.5F + 0.5F * noise : noise, point};
    }
    case metal_noise_basis_code_voronoi:
        return strayed([&](const auto at) { return voronoi_sample(at, source.octaves, source.voronoi, field, 0.0F); });
    case metal_noise_basis_code_gabor:
        return {0.5F + 0.5F * strayed([&](const auto at) { return gabor_noise(Wavelets<>{source.gabor.frequency, 1.0F - source.gabor.anisotropy, impulses, {source.gabor.orientation}}, field)(at).value; }), point};
    case metal_noise_basis_code_magic:
        return {metal::dot(magic_sample(point.xyz, source.magic.depth, source.distortion, noise_footprint(pixel)), float3(1.0F / 3.0F)), point};
    case metal_noise_basis_code_wave:
        return {wave_sample(source, point, float2(source.wave.type == metal_wave_type_code_rings ? metal::length(point.xy) : point.x, point.z), field, pixel), point};
    case metal_noise_basis_code_white:
        return {strayed([&](const auto at) { return white(at, field); }), point};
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
