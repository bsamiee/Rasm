#pragma once

#include "hash.h"
#include "primitives.h"
#ifdef __METAL_VERSION__
#include "gradient_noise.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_metal_noise_basis_code {
    rasm_metal_noise_basis_code_perlin,
    rasm_metal_noise_basis_code_voronoi,
    rasm_metal_noise_basis_code_gabor,
    rasm_metal_noise_basis_code_magic,
    rasm_metal_noise_basis_code_wave,
    rasm_metal_noise_basis_code_white,
} rasm_metal_noise_basis_code;

typedef enum rasm_metal_fractal_code {
    rasm_metal_fractal_code_fbm,
    rasm_metal_fractal_code_multifractal,
    rasm_metal_fractal_code_hetero_terrain,
    rasm_metal_fractal_code_hybrid_multifractal,
    rasm_metal_fractal_code_ridged_multifractal,
} rasm_metal_fractal_code;

typedef enum rasm_metal_voronoi_feature_code {
    rasm_metal_voronoi_feature_code_f1,
    rasm_metal_voronoi_feature_code_f2,
    rasm_metal_voronoi_feature_code_distance_to_edge,
    rasm_metal_voronoi_feature_code_n_sphere_radius,
} rasm_metal_voronoi_feature_code;

typedef enum rasm_metal_wave_type_code {
    rasm_metal_wave_type_code_bands,
    rasm_metal_wave_type_code_rings,
} rasm_metal_wave_type_code;

typedef enum rasm_metal_wave_profile_code {
    rasm_metal_wave_profile_code_sine,
    rasm_metal_wave_profile_code_saw,
    rasm_metal_wave_profile_code_triangle,
    rasm_metal_wave_profile_code_square,
} rasm_metal_wave_profile_code;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_metal_octaves_parameters {
    float detail;
    float roughness;
    float lacunarity;
} rasm_metal_octaves_parameters;

typedef struct rasm_metal_noise_source_parameters {
    float scale_x;
    float scale_y;
    float drift_x;
    float drift_y;
    float evolution;
    rasm_metal_octaves_parameters octaves;
    float distortion;
    float first;
    float second;
    float third;
    rasm_metal_noise_basis_code basis;
    int32_t dimensions;
    uint32_t variant;
    rasm_metal_wave_profile_code profile;
} rasm_metal_noise_source_parameters;

typedef struct rasm_metal_noise_parameters {
    rasm_metal_noise_source_parameters source;
    rasm_metal_packed_float3x2 frame;
    rasm_metal_seed_parameters seed;
} rasm_metal_noise_parameters;

typedef struct rasm_metal_normals_parameters {
    rasm_metal_seed_parameters seed;
    uint32_t has_lines;
    int32_t lines;
} rasm_metal_normals_parameters;

typedef struct rasm_metal_tiled_parameters {
    rasm_metal_table_texture tile;
    rasm_metal_packed_float3x2 frame;
    uint32_t has_seed;
    rasm_metal_seed_parameters seed;
} rasm_metal_tiled_parameters;

static_assert(sizeof(rasm_metal_octaves_parameters) == 12U, "rasm_metal_octaves_parameters size");
static_assert(alignof(rasm_metal_octaves_parameters) == 4U, "rasm_metal_octaves_parameters alignment");
static_assert(__builtin_offsetof(rasm_metal_octaves_parameters, roughness) == 4U, "rasm_metal_octaves_parameters.roughness offset");
static_assert(__builtin_offsetof(rasm_metal_octaves_parameters, lacunarity) == 8U, "rasm_metal_octaves_parameters.lacunarity offset");
static_assert(sizeof(rasm_metal_noise_source_parameters) == 64U, "rasm_metal_noise_source_parameters size");
static_assert(alignof(rasm_metal_noise_source_parameters) == 4U, "rasm_metal_noise_source_parameters alignment");
static_assert(__builtin_offsetof(rasm_metal_noise_source_parameters, scale_y) == 4U, "rasm_metal_noise_source_parameters.scale_y offset");
static_assert(__builtin_offsetof(rasm_metal_noise_source_parameters, drift_x) == 8U, "rasm_metal_noise_source_parameters.drift_x offset");
static_assert(__builtin_offsetof(rasm_metal_noise_source_parameters, drift_y) == 12U, "rasm_metal_noise_source_parameters.drift_y offset");
static_assert(__builtin_offsetof(rasm_metal_noise_source_parameters, evolution) == 16U, "rasm_metal_noise_source_parameters.evolution offset");
static_assert(__builtin_offsetof(rasm_metal_noise_source_parameters, octaves) == 20U, "rasm_metal_noise_source_parameters.octaves offset");
static_assert(__builtin_offsetof(rasm_metal_noise_source_parameters, distortion) == 32U, "rasm_metal_noise_source_parameters.distortion offset");
static_assert(__builtin_offsetof(rasm_metal_noise_source_parameters, first) == 36U, "rasm_metal_noise_source_parameters.first offset");
static_assert(__builtin_offsetof(rasm_metal_noise_source_parameters, second) == 40U, "rasm_metal_noise_source_parameters.second offset");
static_assert(__builtin_offsetof(rasm_metal_noise_source_parameters, third) == 44U, "rasm_metal_noise_source_parameters.third offset");
static_assert(__builtin_offsetof(rasm_metal_noise_source_parameters, basis) == 48U, "rasm_metal_noise_source_parameters.basis offset");
static_assert(__builtin_offsetof(rasm_metal_noise_source_parameters, dimensions) == 52U, "rasm_metal_noise_source_parameters.dimensions offset");
static_assert(__builtin_offsetof(rasm_metal_noise_source_parameters, variant) == 56U, "rasm_metal_noise_source_parameters.variant offset");
static_assert(__builtin_offsetof(rasm_metal_noise_source_parameters, profile) == 60U, "rasm_metal_noise_source_parameters.profile offset");
static_assert(sizeof(rasm_metal_noise_parameters) == 100U, "rasm_metal_noise_parameters size");
static_assert(alignof(rasm_metal_noise_parameters) == 4U, "rasm_metal_noise_parameters alignment");
static_assert(__builtin_offsetof(rasm_metal_noise_parameters, frame) == 64U, "rasm_metal_noise_parameters.frame offset");
static_assert(__builtin_offsetof(rasm_metal_noise_parameters, seed) == 88U, "rasm_metal_noise_parameters.seed offset");
static_assert(sizeof(rasm_metal_normals_parameters) == 20U, "rasm_metal_normals_parameters size");
static_assert(alignof(rasm_metal_normals_parameters) == 4U, "rasm_metal_normals_parameters alignment");
static_assert(__builtin_offsetof(rasm_metal_normals_parameters, has_lines) == 12U, "rasm_metal_normals_parameters.has_lines offset");
static_assert(__builtin_offsetof(rasm_metal_normals_parameters, lines) == 16U, "rasm_metal_normals_parameters.lines offset");
static_assert(sizeof(rasm_metal_tiled_parameters) == 48U, "rasm_metal_tiled_parameters size");
static_assert(alignof(rasm_metal_tiled_parameters) == 8U, "rasm_metal_tiled_parameters alignment");
static_assert(__builtin_offsetof(rasm_metal_tiled_parameters, frame) == 8U, "rasm_metal_tiled_parameters.frame offset");
static_assert(__builtin_offsetof(rasm_metal_tiled_parameters, has_seed) == 32U, "rasm_metal_tiled_parameters.has_seed offset");
static_assert(__builtin_offsetof(rasm_metal_tiled_parameters, seed) == 36U, "rasm_metal_tiled_parameters.seed offset");

#ifdef __METAL_VERSION__
struct Noise_sample {
    float value;
    float4 site;
};

struct Ranked_sites {
    Noise_sample first;
    Noise_sample second;
};

struct Lattice_point {
    int4 cell;
    float4 origin;
    float4 local;
};
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
// --- [LATTICES]

static inline auto lattice_mask(const int rank) -> float4 { return float4(int4(0, 1, 2, 3) < rank); }

template <int Span, typename T, typename Step, typename Done, typename... Bound>
static inline auto lattice_fold(const T initial, const int rank, const Step& step, const Done& done, const Bound... bound) {
    const bool4 active = int4(0, 1, 2, 3) < rank;
    const int4 spans = metal::select(int4(1), int4(Span), active);
    const int count = spans.x * spans.y * spans.z * spans.w;
    const auto fold = [&](const auto& self, const T state, const int index) -> decltype(done(initial)) {
        const int4 offset = int4(index) / int4(1, Span, Span * Span, Span * Span * Span) % Span + (1 - Span) / 2;
        return index < count ? self(self, step(state, metal::select(float4(0.0F), float4(offset), active), bound...), index + 1) : done(state);
    };
    return fold(fold, initial, 0);
}

static inline auto lattice_split(const float4 point) -> Lattice_point {
    constexpr float period = 0x1p32F;
    const float4 finite = metal::select(float4(0.0F), point, metal::isfinite(point));
    const float4 whole = metal::floor(finite);
    const uint4 steps = uint4(metal::fract(metal::abs(whole) / period) * period);
    return Lattice_point{as_type<int4>(metal::select(steps, 0U - steps, whole < 0.0F)), whole, finite - whole};
}

static inline auto lattice_neighbor(const int4 cell, const float4 offset) -> int4 { return as_type<int4>(as_type<uint4>(cell) + as_type<uint4>(int4(offset))); }

// --- [GRADIENTS]

static inline auto gradient_shift(const uint field) -> float4 { return 100.0F * (1.0F + unit_draws(int4(0), field)); }

static inline auto gradient_noise(const int rank, const float4 point, const uint field, const float4 shift) -> float {
#pragma METAL fp math_mode(safe)
    constexpr float repeat = 100000.0F;
    const float4 magnitude = metal::abs(point);
    const float4 folded = metal::any(magnitude >= repeat) ? metal::fmod(point, float4(repeat)) : point;
    const float4 phase = metal::select(float4(0.0F), float4(0.5F), magnitude >= 10.0F * repeat);
    const Lattice_point lattice = lattice_split((folded + phase + shift) * lattice_mask(rank));
    const float4 fade = smootherstep(lattice.local);
    const float scale = float4(rasm_metal_gradient_scale_one, rasm_metal_gradient_scale_two, rasm_metal_gradient_scale_three, rasm_metal_gradient_scale_four)[rank - 1];
    const auto slope = [&](const uint word, const float4 offset) -> float {
        const uint h = word >> uint4(28U, 29U, 28U, 27U)[rank - 1];
        const float3 along = rank == 1   ? float3(float(1U + (h & 7U)) * offset.x, 0.0F, 0.0F)
                             : rank == 2 ? metal::select(offset.yxz, offset.xyz, bool3(h < 4U)) * float3(1.0F, 2.0F, 1.0F)
                             : rank == 3 ? float3(metal::select(float2(offset.y, metal::select(offset.z, offset.x, h == 12U || h == 14U)), offset.xy, h < uint2(8U, 4U)), 0.0F)
                                         : metal::select(offset.yzw, offset.xyz, h < uint3(24U, 16U, 8U));
        const float3 terms = metal::select(along, -along, (h & uint3(rank == 1 ? 8U : 1U, 2U, 4U)) != 0U);
        return terms.x + terms.y + terms.z;
    };
    const auto summed = [&](const float sum, const float4 corner) {
        const float4 weights = metal::select(1.0F - fade, fade, corner > 0.0F);
        return sum + weights.x * weights.y * weights.z * weights.w * slope(hashed(lattice_neighbor(lattice.cell, corner), field).x, lattice.local - corner);
    };
    return lattice_fold<2>(0.0F, rank, summed, [&](const float level) { return scale * level; });
}

static inline auto gradient_noise(const int rank, const float4 point, const uint field) -> float { return gradient_noise(rank, point, field, gradient_shift(field)); }

static inline auto gradient_noise(const float2 point, const uint field) -> float { return gradient_noise(2, float4(point, 0.0F, 0.0F), field); }

static inline auto noise_distorted(const int rank, const float4 point, const float distortion, const uint field) -> float4 {
    const auto moved = [&](const auto... axis) { return float4((axis < rank ? distortion * gradient_noise(rank, point, branch(field, uint(axis))) : 0.0F)...); };
    return distortion == 0.0F ? point : point + moved(0, 1, 2, 3);
}

static inline auto white(const int dimensions, const float4 point, const uint field) -> float4 { return unit_draws(lattice_split(point * lattice_mask(dimensions)).cell, field); }

// --- [CELLS]

static inline auto cell_measure(const float4 delta, const int rank, const float exponent) -> float {
    const float count = float(rank);
    const float4 magnitude = metal::abs(delta);
    const float largest = metal::max(metal::max(magnitude.x, magnitude.y), metal::max(magnitude.z, magnitude.w));
    const auto logarithm = [&]() -> float {
        const float log_largest = metal::log(largest);
        const float4 log_ratio = metal::log(magnitude) - log_largest;
        const float4 powers = metal::exp(exponent * log_ratio);
        const auto flat = [&]() -> float {
            const float4 loss = powers - 1.0F;
            const float4 slope = metal::select(loss / exponent, loss * (log_ratio / metal::log(powers)), powers >= 0.5F);
            const float4 active = metal::select(float4(0.0F), metal::select(slope, log_ratio, powers == 1.0F), int4(0, 1, 2, 3) < rank);
            const float mean_slope = (active.x + active.y + active.z + active.w) / count;
            const float denominator = 2.0F + mean_slope * exponent;
            const float ratio = mean_slope * exponent / denominator;
            return mean_slope * (2.0F / denominator) * metal::select(metal::atanh(ratio) / ratio, 1.0F, metal::abs(ratio) < FLT_MIN);
        };
        const float mean = exponent >= 1.0F ? metal::log((powers.x + powers.y + powers.z + powers.w) / count) / exponent : flat();
        return metal::select(log_largest + mean, -INFINITY, largest == 0.0F);
    };
    return exponent == INFINITY ? largest
           : rank == 1          ? magnitude.x
           : exponent == 1.0F   ? (magnitude.x + magnitude.y + magnitude.z + magnitude.w) / count
           : exponent == 2.0F   ? metal::length(magnitude) * metal::rsqrt(count)
                                : logarithm();
}

static inline auto cell_site(const int4 cell, const float4 offset, const int rank, const float randomness, const uint field) -> float4 {
    return offset + unit_draws(lattice_neighbor(cell, offset), field) * lattice_mask(rank) * randomness;
}

template <typename Then>
static inline auto cell_ranked(const int rank, const float4 point, const float exponent, const float randomness, const uint field, const Then& then) {
    const Lattice_point lattice = lattice_split(point * lattice_mask(rank));
    const Noise_sample farthest = Noise_sample{FLT_MAX, float4(0.0F)};
    const auto nearer = [&](const Ranked_sites nearest, const float4 offset) {
        const float4 site = cell_site(lattice.cell, offset, rank, randomness, field);
        const Noise_sample found = Noise_sample{cell_measure(site - lattice.local, rank, exponent), site};
        const Noise_sample runner = found.value < nearest.second.value ? found : nearest.second;
        return found.value < nearest.first.value ? Ranked_sites{found, nearest.first} : Ranked_sites{nearest.first, runner};
    };
    const auto placed = [&](const Ranked_sites nearest) {
        return then(Noise_sample{nearest.first.value, lattice.origin + nearest.first.site}, Noise_sample{nearest.second.value, lattice.origin + nearest.second.site});
    };
    return lattice_fold<3>(Ranked_sites{farthest, farthest}, rank, nearer, placed);
}

template <typename Reach>
static inline auto cell_smoothed(const int rank, const float4 point, const float exponent, const float randomness, const float2 widths, const uint field, const Reach& reach) -> Noise_sample {
    const float4 mask = lattice_mask(rank);
    const Lattice_point lattice = lattice_split(point * mask);
    const auto blended = [&](const Noise_sample held, const float4 offset) {
        const float4 site = cell_site(lattice.cell, offset, rank, randomness, field);
        const float distance = reach(cell_measure(site - lattice.local, rank, exponent));
        const float blend = metal::smoothstep(0.0F, 1.0F, 0.5F + 0.5F * (held.value - distance) / widths.x);
        const float2 correction = widths * (blend * (1.0F - blend));
        return metal::isnan(held.value) ? Noise_sample{distance, site} : Noise_sample{metal::mix(held.value, distance, blend) - correction.x, metal::mix(held.site, site, blend) - correction.y * mask};
    };
    return lattice_fold<5>(Noise_sample{NAN, float4(0.0F)}, rank, blended, [&](const Noise_sample held) { return Noise_sample{held.value, lattice.origin + held.site}; });
}

template <typename Then>
static inline auto closest_site(const Lattice_point lattice, const int rank, const float randomness, const uint field, const Then& then) {
    const auto nearer = [&](const metal::float3x4 closest, const float4 offset) {
        const float4 site = cell_site(lattice.cell, offset, rank, randomness, field);
        const float squared = metal::distance_squared(site, lattice.local);
        return squared < closest[2].x ? metal::float3x4(site, offset, float4(squared)) : closest;
    };
    return lattice_fold<3>(metal::float3x4(float4(0.0F), float4(0.0F), float4(INFINITY)), rank, nearer, [&](const metal::float3x4 closest) { return then(closest[0], closest[1]); });
}

static inline auto edge_distance(const int rank, const float4 point, const float randomness, const uint field) -> Noise_sample {
    const Lattice_point lattice = lattice_split(point * lattice_mask(rank));
    return closest_site(lattice, rank, randomness, field, [&](const float4 closest, const float4) {
        const auto nearer = [&](const float nearest, const float4 offset) {
            const float4 toward = cell_site(lattice.cell, offset, rank, randomness, field);
            const float4 normal = toward - closest;
            const float squared = metal::length_squared(normal);
            const float distance = metal::dot((closest + toward) / 2.0F - lattice.local, normal) * metal::rsqrt(squared);
            return metal::select(nearest, metal::min(nearest, distance), squared > 0.0F);
        };
        return lattice_fold<3>(FLT_MAX, rank, nearer, [&](const float edge) { return Noise_sample{edge, lattice.origin + closest}; });
    });
}

static inline auto sphere_radius(const int rank, const float4 point, const float randomness, const uint field) -> Noise_sample {
    const Lattice_point lattice = lattice_split(point * lattice_mask(rank));
    return closest_site(lattice, rank, randomness, field, [&](const float4 closest, const float4 center) {
        const auto nearer = [&](const float gap, const float4 step) {
            return metal::any(step != 0.0F) ? metal::min(gap, metal::distance_squared(cell_site(lattice.cell, center + step, rank, randomness, field), closest)) : gap;
        };
        return lattice_fold<3>(FLT_MAX, rank, nearer, [&](const float squared) { return Noise_sample{metal::sqrt(squared) / 2.0F, lattice.origin + closest}; });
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

// --- [GABOR]

static inline auto gabor(const int dimensions, const float4 point, const float frequency, const float anisotropy, const float orientation, const uint field) -> float2 {
    constexpr uint impulses = 8U;
    const int rank = metal::clamp(dimensions, 2, 3);
    const float4 shape = lattice_mask(rank);
    const float isotropy = 1.0F - anisotropy;
    const Lattice_point lattice = lattice_split(point * lattice_mask(dimensions) * shape);
    const auto oriented = [&](const float4 draw) -> float4 {
        const float turn = orientation + (draw.x - 0.5F) * M_PI_F * isotropy;
        const float inclination = M_PI_F / 2.0F + draw.x * M_PI_F * isotropy;
        const float azimuth = orientation + draw.y * M_PI_F * isotropy;
        return rank == 2 ? float4(metal::cos(turn), metal::sin(turn), 0.0F, 0.0F) : float4(metal::sin(inclination) * float2(metal::cos(azimuth), metal::sin(azimuth)), metal::cos(inclination), 0.0F);
    };
    const auto packet = [&](const float2 phasor, const float4 neighbor, const uint2 fields) -> float2 {
        const int4 cell = lattice_neighbor(lattice.cell, neighbor);
        const float4 center = unit_draws(cell, fields.x);
        const float4 reach = lattice.local - neighbor - center * shape;
        const float spread = metal::length_squared(reach);
        const auto wave = [&]() -> float2 {
            const float projected = metal::dot(reach, oriented(unit_draws(cell, fields.y)));
            const float phase = 2.0F * period_product(frequency, projected);
            return metal::copysign(metal::exp(-M_PI_F * spread) * (0.5F + 0.5F * metal::cospi(spread)), center.w - 0.5F) * float2(metal::cospi(phase), metal::sinpi(phase));
        };
        return spread < 1.0F ? phasor + wave() : phasor;
    };
    const auto summed = [&](const auto& self, const float2 phasor, const uint impulse) -> float2 {
        const uint2 fields = uint2(branch(field, 2U * impulse), branch(field, 2U * impulse + 1U));
        return impulse < impulses ? self(self, lattice_fold<3>(phasor, rank, packet, [](const float2 sum) { return sum; }, fields), impulse + 1U) : phasor;
    };
    return summed(summed, float2(0.0F), 0U) / (6.0F * metal::sqrt(float(impulses) * 0.5F * metal::exp2(-1.0F - float(rank) / 2.0F)));
}

// --- [MAGIC]

static inline auto magic_sample(const float3 point, const uint depth, const float distortion) -> float3 {
    constexpr float period = 2.0F * M_PI_F;
    constexpr uint4 negated = uint4(0b0100111100U, 0b1100000111U, 0b0010001110U, 0b1100111001U);
    constexpr uint3 written = uint3(0b0101001010U, 0b1000110001U, 0b0010000100U);
    constexpr uint sine = 0b1010010100U;
    const float3 turn = metal::fmod(point, float3(period));
    const float3 wrapped = metal::select(turn, turn + period, turn < 0.0F);
    const float3 seed =
        float3(metal::sin((wrapped.x + wrapped.y + wrapped.z) * 5.0F), metal::cos((-wrapped.x + wrapped.y - wrapped.z) * 5.0F), -metal::cos((-wrapped.x - wrapped.y + wrapped.z) * 5.0F))
        * metal::select(distortion, 1.0F, depth == 0U);
    const auto turned = [&](const auto& self, const float3 held, const uint index) -> float3 {
        const float4 signs = 1.0F - 2.0F * float4((negated >> index) & 1U);
        const float angle = metal::dot(signs.xyz, held);
        const float wave = ((sine >> index) & 1U) != 0U ? metal::sin(angle) : metal::cos(angle);
        return index < depth && metal::any((written >> index) != 0U) ? self(self, metal::select(held, float3(signs.w * wave * distortion), bool3((written >> index) & 1U)), index + 1U) : held;
    };
    const float3 swirled = turned(turned, seed, 0U);
    return 0.5F - metal::select(swirled / (2.0F * distortion), swirled, bool3(distortion == 0.0F));
}

// --- [FRACTALS]

template <typename T, typename Place, typename Step, typename Done>
static inline auto octave_fold(const T initial, const Place origin, const rasm_metal_octaves_parameters octaves, const Step& step, const Done& done) {
    const float detail = metal::select(octaves.detail, 0.0F, octaves.roughness == 0.0F);
    const auto fold = [&](const auto& self, const T state, const Place place, const float amplitude, const int octave) -> decltype(done(initial)) {
        const float weight = metal::min(1.0F, detail - float(octave - 1));
        return weight > 0.0F ? self(self, step(state, place, amplitude, weight), place * octaves.lacunarity, amplitude * octaves.roughness, octave + 1) : done(state);
    };
    return fold(fold, initial, origin, 1.0F, 0);
}

static inline auto fbm(const int dimensions, const float4 point, const rasm_metal_octaves_parameters octaves, const uint field) -> float {
    const float4 shift = gradient_shift(field);
    const auto averaged = [&](const float3 held, const float4 scaled, const float amplitude, const float weight) {
        const float2 sums = held.xy + float2(gradient_noise(dimensions, scaled, field, shift), 1.0F) * amplitude;
        return float3(sums, metal::mix(held.z, sums.x / sums.y, weight));
    };
    return octave_fold(float3(0.0F), point, octaves, averaged, [](const float3 held) { return held.z; });
}

static inline auto product_folded(const int rank, const float4 point, const rasm_metal_octaves_parameters octaves, const float offset, const float lead, const uint field) -> float {
    const float4 shift = gradient_shift(field);
    const auto multiplied = [&](const float2 held, const float4 scaled, const float amplitude, const float weight) {
        return float2(held.x * (held.y + weight * amplitude * (gradient_noise(rank, scaled, field, shift) + offset)), 1.0F);
    };
    return octave_fold(float2(1.0F, lead), point, octaves, multiplied, [](const float2 held) { return held.x; });
}

static inline auto hybrid_folded(const int rank, const float4 point, const rasm_metal_octaves_parameters octaves, const float offset, const float gain, const uint field) -> float {
    const float4 shift = gradient_shift(field);
    const auto raised = [&](const float2 held, const float4 scaled, const float amplitude, const float weight) {
        const bool live = held.y > 0.001F;
        const float share = metal::min(held.y, 1.0F);
        const float signal = ((live ? gradient_noise(rank, scaled, field, shift) : 0.0F) + offset) * amplitude;
        return metal::select(held, float2(held.x + weight * share * signal, share * gain * signal), bool2(live));
    };
    return octave_fold(float2(0.0F, 1.0F), point, octaves, raised, [](const float2 held) { return held.x; });
}

static inline auto ridged_folded(const int rank, const float4 point, const rasm_metal_octaves_parameters octaves, const float offset, const float gain, const uint field) -> float {
    const float4 shift = gradient_shift(field);
    const auto ridged = [&](const float2 held, const float4 scaled, const float amplitude, const float) {
        const float ridge = offset - metal::abs(gradient_noise(rank, scaled, field, shift));
        const float signal = ridge * ridge * held.y;
        return float2(held.x + signal * amplitude, metal::clamp(signal * gain, 0.0F, 1.0F));
    };
    const rasm_metal_octaves_parameters whole = rasm_metal_octaves_parameters{metal::floor(octaves.detail), octaves.roughness, octaves.lacunarity};
    return octave_fold(float2(0.0F, 1.0F), point, whole, ridged, [](const float2 held) { return held.x; });
}

static inline auto fractal_folded(const rasm_metal_noise_source_parameters source, const float4 point, const uint field) -> float {
    return source.variant == rasm_metal_fractal_code_fbm                   ? fbm(source.dimensions, point, source.octaves, field)
           : source.variant == rasm_metal_fractal_code_hybrid_multifractal ? hybrid_folded(source.dimensions, point, source.octaves, source.first, source.second, field)
           : source.variant == rasm_metal_fractal_code_ridged_multifractal
               ? ridged_folded(source.dimensions, point, source.octaves, source.first, source.second, field)
               : product_folded(source.dimensions, point, source.octaves, source.first, float(source.variant == rasm_metal_fractal_code_multifractal), field);
}

// --- [VORONOI]

static inline auto edge_folded(const int rank, const float4 point, const rasm_metal_octaves_parameters octaves, const float randomness, const uint field) -> Noise_sample {
    const float limit = 0.5F + 0.5F * randomness;
    const float4 active = point * lattice_mask(rank);
    const auto nearer = [&](const metal::float2x4 held, const float scale, const float amplitude, const float weight) {
        const float4 scaled = active * scale;
        const bool4 finite = metal::isfinite(scaled);
        const Noise_sample edge = edge_distance(rank, metal::select(float4(0.0F), scaled, finite), randomness, field);
        const float2 levels = float2(metal::min(held[0].x, edge.value / scale), limit / scale);
        const float share = amplitude * weight;
        return metal::float2x4(metal::mix(held[0], levels.xyyy, share), metal::mix(held[1], metal::select(active, edge.site / scale, finite), share));
    };
    const auto bounded = [](const metal::float2x4 folded) { return Noise_sample{folded[0].x / folded[0].y, folded[1]}; };
    return octave_fold(metal::float2x4(float4(8.0F, float3(limit)), float4(0.0F)), 1.0F, octaves, nearer, bounded);
}

static inline auto cell_averaged(
    const int rank, const float4 point, const rasm_metal_octaves_parameters octaves, const float exponent, const float randomness, const float smoothness, const int span, const uint field)
    -> Noise_sample {
    const float limit = float(span) * (0.5F + 0.5F * randomness);
    const bool logarithmic = rank > 1 && exponent != 1.0F && exponent != 2.0F && exponent != INFINITY;
    const float smooth = 0.5F * smoothness;
    const float width = smooth == 0.0F || rank == 1 ? smooth : metal::exp(metal::log(smooth) - metal::log(float(rank)) / exponent);
    const float site_width = metal::select(1.0F / (1.0F / smooth + 3.0F), smooth / (1.0F + 3.0F * smooth), smooth < 1.0F);
    const float4 active = point * lattice_mask(rank);
    const auto reach = [=](const float measure) { return logarithmic ? metal::exp(measure) : measure; };
    const auto ranked = [&](const Noise_sample first, const Noise_sample second) {
        const Noise_sample closest = span == 2 ? second : first;
        return Noise_sample{reach(closest.value), closest.site};
    };
    const auto averaged = [&](const metal::float2x4 held, const float scale, const float amplitude, const float weight) {
        const float4 scaled = active * scale;
        const bool4 finite = metal::isfinite(scaled);
        const float4 local = metal::select(float4(0.0F), scaled, finite);
        const Noise_sample found =
            width == 0.0F ? cell_ranked(rank, local, exponent, randomness, field, ranked) : cell_smoothed(rank, local, exponent, randomness, float2(width, site_width), field, reach);
        const float share = amplitude * weight;
        const float total = held[0].y + share;
        const float distance = metal::mix(held[0].x, found.value, share / total);
        return metal::float2x4(float4(distance, float3(total)), metal::mix(held[1], metal::select(active, found.site / scale, finite), share));
    };
    return octave_fold(metal::float2x4(0.0F), 1.0F, octaves, averaged, [&](const metal::float2x4 folded) { return Noise_sample{folded[0].x / limit, folded[1]}; });
}

static inline auto voronoi_sample(const rasm_metal_voronoi_feature_code feature,
    const int rank,
    const float4 point,
    const rasm_metal_octaves_parameters octaves,
    const float exponent,
    const float randomness,
    const float smoothness,
    const uint field) -> Noise_sample {
    const bool second = feature == rasm_metal_voronoi_feature_code_f2;
    return feature == rasm_metal_voronoi_feature_code_distance_to_edge  ? edge_folded(rank, point, octaves, randomness, field)
           : feature == rasm_metal_voronoi_feature_code_n_sphere_radius ? sphere_radius(rank, point, randomness, field)
                                                                        : cell_averaged(rank, point, octaves, exponent, randomness, metal::select(smoothness, 0.0F, second), 1 + int(second), field);
}

// --- [WAVES]

static inline auto wave_level(const rasm_metal_wave_profile_code profile, const float periods) -> float {
    const float centered = periods - metal::rint(periods);
    const float risen = periods - metal::floor(periods);
    return profile == rasm_metal_wave_profile_code_sine ? 0.5F - 0.5F * metal::cospi(2.0F * centered) : float3(risen, 2.0F * metal::abs(centered), metal::floor(2.0F * risen))[profile - 1];
}

// --- [SOURCES]

static inline auto basis_sample(const rasm_metal_noise_source_parameters source, const float4 point, const uint field) -> Noise_sample {
    const auto perlin = [&]() -> float {
        const float folded = fractal_folded(source, noise_distorted(source.dimensions, point, source.distortion, branch(field, 0U)), branch(field, 1U));
        return metal::select(folded, 0.5F + 0.5F * folded, source.variant == rasm_metal_fractal_code_fbm);
    };
    const auto magic = [&]() -> float {
        const float3 turned = magic_sample(point.xyz, source.variant, source.distortion);
        return (turned.x + turned.y + turned.z) / 3.0F;
    };
    const auto wave = [&]() -> float {
        const float2 travel = float2(metal::select(point.x, metal::length(point.xy), source.variant == rasm_metal_wave_type_code_rings), point.z);
        const float2 phase = travel - metal::rint(travel);
        const float periods = phase.x - phase.y + source.first / (2.0F * M_PI_F);
        const auto bent = [&]() -> float {
            const float detail = fbm(source.dimensions, float4(point.xy, 0.0F, 0.0F) * (2.0F * M_PI_F / 20.0F * source.second), source.octaves, branch(field, 0U));
            return periods + source.distortion * detail / (2.0F * M_PI_F);
        };
        return wave_level(source.profile, source.distortion == 0.0F ? periods : bent());
    };
    const auto level = [&]() -> float {
        return source.basis == rasm_metal_noise_basis_code_perlin  ? perlin()
               : source.basis == rasm_metal_noise_basis_code_gabor ? 0.5F + 0.5F * gabor(source.dimensions, point, source.first, source.second, source.third, field).y
               : source.basis == rasm_metal_noise_basis_code_magic ? magic()
               : source.basis == rasm_metal_noise_basis_code_wave  ? wave()
                                                                   : white(source.dimensions, point, field).x;
    };
    return source.basis == rasm_metal_noise_basis_code_voronoi
               ? voronoi_sample(static_cast<rasm_metal_voronoi_feature_code>(source.variant), source.dimensions, point, source.octaves, source.first, source.second, source.third, field)
               : Noise_sample{level(), point};
}

static inline auto noise_sample(const rasm_metal_noise_source_parameters source, const float4 point, const uint field) -> Noise_sample {
    const bool wave = source.basis == rasm_metal_noise_basis_code_wave;
    const bool bands = wave && source.variant == rasm_metal_wave_type_code_bands && source.distortion == 0.0F;
    const float4 origin = float4(metal::select(source.drift_x, 0.0F, bands), source.drift_y, 0.0F, 0.0F);
    const float4 phase = float4(metal::select(0.0F, -source.drift_x, bands), 0.0F, source.evolution, 0.0F);
    const float4 site = (point - origin) / float4(source.scale_x, source.scale_y, source.scale_x, 1.0F) + phase;
    const float2 turn = wave ? metal::fmod(point.xz, float2(source.scale_x)) / source.scale_x + float2(-source.drift_x, source.evolution) : site.xz;
    const Noise_sample found = basis_sample(source, float4(metal::select(site.x, turn.x, bands), site.y, turn.y, site.w), field);
    return Noise_sample{found.value, metal::select(found.site, site, bool4(wave))};
}
#endif
