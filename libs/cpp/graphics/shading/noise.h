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

typedef struct rasm_metal_perlin_parameters {
    rasm_metal_fractal_code fractal;
    float offset;
    float gain;
} rasm_metal_perlin_parameters;

typedef struct rasm_metal_voronoi_parameters {
    rasm_metal_voronoi_feature_code feature;
    float exponent;
    float randomness;
    float smoothness;
} rasm_metal_voronoi_parameters;

typedef struct rasm_metal_gabor_parameters {
    float frequency;
    float anisotropy;
    float orientation;
} rasm_metal_gabor_parameters;

typedef struct rasm_metal_magic_parameters {
    uint32_t depth;
} rasm_metal_magic_parameters;

typedef struct rasm_metal_wave_noise_parameters {
    rasm_metal_wave_type_code type;
    rasm_metal_wave_profile_code profile;
    float phase;
    float detail_scale;
} rasm_metal_wave_noise_parameters;

typedef struct rasm_metal_noise_source_parameters {
    float scale_x;
    float scale_y;
    float drift_x;
    float drift_y;
    float evolution;
    rasm_metal_octaves_parameters octaves;
    float distortion;
    int32_t dimensions;
    rasm_metal_noise_basis_code basis;
    rasm_metal_perlin_parameters perlin;
    rasm_metal_voronoi_parameters voronoi;
    rasm_metal_gabor_parameters gabor;
    rasm_metal_magic_parameters magic;
    rasm_metal_wave_noise_parameters wave;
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

static_assert(sizeof(rasm_metal_octaves_parameters) == 12U && alignof(rasm_metal_octaves_parameters) == 4U);
static_assert(sizeof(rasm_metal_noise_source_parameters) == 104U && alignof(rasm_metal_noise_source_parameters) == 4U);
static_assert(sizeof(rasm_metal_noise_parameters) == 140U && alignof(rasm_metal_noise_parameters) == 4U);
static_assert(sizeof(rasm_metal_normals_parameters) == 20U && alignof(rasm_metal_normals_parameters) == 4U);
static_assert(sizeof(rasm_metal_tiled_parameters) == 48U && alignof(rasm_metal_tiled_parameters) == 8U);

#ifdef __METAL_VERSION__
struct Noise_point {
    float4 at;
    int rank;

    Noise_point(const float point)
        : at(point, 0.0F, 0.0F, 0.0F), rank(1) {}

    Noise_point(const float2 point)
        : at(point, 0.0F, 0.0F), rank(2) {}

    Noise_point(const float3 point)
        : at(point, 0.0F), rank(3) {}

    Noise_point(const float4 point, const int dimensions = 4)
        : at(point), rank(dimensions) {}

    auto operator*(const float scale) const -> Noise_point { return {at * scale, rank}; }
};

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

static inline auto ranked(const float4 value, const int rank) -> float4 { return metal::select(float4(0.0F), value, int4(0, 1, 2, 3) < rank); }

template <int Span, typename T, typename Step, typename Done, typename... Bound>
static inline auto lattice_fold(const T initial, const int rank, const Step& step, const Done& done, const Bound... bound) {
    const int4 spans = metal::select(int4(1), int4(Span), int4(0, 1, 2, 3) < rank);
    const int count = spans.x * spans.y * spans.z * spans.w;
    const auto fold = [&](const auto& self, const T state, const int index) -> decltype(done(initial)) {
        const int4 offset = int4(index) / int4(1, Span, Span * Span, Span * Span * Span) % Span + (1 - Span) / 2;
        return index < count ? self(self, step(state, ranked(float4(offset), rank), bound...), index + 1) : done(state);
    };
    return fold(fold, initial, 0);
}

static inline auto lattice_split(const Noise_point point) -> Lattice_point {
    const float4 finite = ranked(metal::select(float4(0.0F), point.at, metal::isfinite(point.at)), point.rank);
    const float4 whole = metal::floor(finite);
    const auto wrapped = [whole]() -> int4 {
        const uint4 steps = uint4(metal::fract(metal::abs(whole) * 0x1p-32F) * 0x1p32F);
        return as_type<int4>(metal::select(steps, 0U - steps, whole < 0.0F));
    };
    return Lattice_point{metal::all(metal::abs(whole) < 0x1p31F) ? int4(whole) : wrapped(), whole, finite - whole};
}

static inline auto lattice_neighbor(const int4 cell, const float4 offset) -> int4 { return as_type<int4>(as_type<uint4>(cell) + as_type<uint4>(int4(offset))); }

// --- [GRADIENTS]

[[gnu::always_inline]] static inline auto gradient_lattice(const Noise_point point, const uint field) -> Lattice_point {
#pragma METAL fp math_mode(safe)
    constexpr float repeat = 100000.0F;
    const float4 shift = 100.0F * (1.0F + unit_draws(int4(0), field));
    const float4 magnitude = ranked(metal::abs(point.at), point.rank);
    const auto folded = [&]() -> float4 { return metal::fmod(point.at, float4(repeat)) + metal::select(float4(0.0F), float4(0.5F), magnitude >= 10.0F * repeat); };
    return lattice_split({(metal::any(magnitude >= repeat) ? folded() : point.at) + shift, point.rank});
}

[[gnu::always_inline]] static inline auto gradient_noise(const Noise_point point, const uint field) -> float {
#pragma METAL fp math_mode(safe)
    const int rank = point.rank;
    const Lattice_point lattice = gradient_lattice(point, field);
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

[[gnu::always_inline]] static inline auto gradient_noise_slope(const float3 point, const uint field) -> float4 {
#pragma METAL fp math_mode(safe)
    const Lattice_point lattice = gradient_lattice(point, field);
    const float3 local = lattice.local.xyz;
    const float3 fade = smootherstep(local);
    const float3 rate = 30.0F * (local * (local - 1.0F)) * (local * (local - 1.0F));
    const auto summed = [&](const float4 sum, const float4 corner) {
        const uint h = hashed(lattice_neighbor(lattice.cell, corner), field).x >> 28U;
        const float3 first = metal::select(float3(0.0F), float3(1.0F), bool3(h < 8U, h >= 8U, false));
        const float3 second = metal::select(float3(0.0F), float3(1.0F), bool3(h == 12U || h == 14U, h < 4U, h >= 4U && h != 12U && h != 14U));
        const float3 heading = metal::select(first, -first, (h & 1U) != 0U) + metal::select(second, -second, (h & 2U) != 0U);
        const bool3 upper = corner.xyz > 0.0F;
        const float3 weights = metal::select(1.0F - fade, fade, upper);
        const float3 slopes = metal::select(-rate, rate, upper);
        const float along = metal::dot(heading, local - corner.xyz);
        const float share = weights.x * weights.y * weights.z;
        return sum + float4(slopes * weights.yzx * weights.zxy * along + share * heading, share * along);
    };
    return lattice_fold<2>(float4(0.0F), 3, summed, [](const float4 sum) { return rasm_metal_gradient_scale_three * sum; });
}

static inline auto noise_distorted(const Noise_point point, const float distortion, const uint field) -> Noise_point {
    const auto moved = [&](const auto& self, const float4 held, const int axis) -> float4 {
        const auto shifted = [&] { return metal::select(held, held + distortion * gradient_noise(point, branch(field, uint(axis))), int4(0, 1, 2, 3) == axis); };
        return axis < point.rank ? self(self, shifted(), axis + 1) : held;
    };
    return distortion == 0.0F ? point : Noise_point{moved(moved, point.at, 0), point.rank};
}

static inline auto white(const Noise_point point, const uint field) -> float4 { return unit_draws(lattice_split(point).cell, field); }

// --- [CELLS]

static inline auto cell_order(const float4 delta, const int rank, const float exponent) -> float {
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
           : exponent == 2.0F   ? metal::length_squared(magnitude)
                                : logarithm();
}

static inline auto cell_level(const float order, const int rank, const float exponent) -> float { return exponent == 2.0F && rank > 1 ? metal::sqrt(order / float(rank)) : order; }

static inline auto cell_site(const int4 cell, const float4 offset, const int rank, const float randomness, const uint field) -> float4 {
    return offset + ranked(unit_draws(lattice_neighbor(cell, offset), field) * randomness, rank);
}

template <typename Then>
static inline auto cell_ranked(const Noise_point point, const float exponent, const float randomness, const uint field, const Then& then) {
    const int rank = point.rank;
    const Lattice_point lattice = lattice_split(point);
    const Noise_sample farthest = Noise_sample{FLT_MAX, float4(0.0F)};
    const auto nearer = [&](const Ranked_sites nearest, const float4 offset) {
        const float4 site = cell_site(lattice.cell, offset, rank, randomness, field);
        const Noise_sample found = Noise_sample{cell_order(site - lattice.local, rank, exponent), site};
        const Noise_sample runner = found.value < nearest.second.value ? found : nearest.second;
        return found.value < nearest.first.value ? Ranked_sites{found, nearest.first} : Ranked_sites{nearest.first, runner};
    };
    const auto placed = [&](const Noise_sample found) { return Noise_sample{cell_level(found.value, rank, exponent), lattice.origin + found.site}; };
    return lattice_fold<3>(Ranked_sites{farthest, farthest}, rank, nearer, [&](const Ranked_sites nearest) { return then(placed(nearest.first), placed(nearest.second)); });
}

template <typename Reach>
static inline auto cell_smoothed(const Noise_point point, const float exponent, const float randomness, const float2 widths, const uint field, const Reach& reach) -> Noise_sample {
    const int rank = point.rank;
    const Lattice_point lattice = lattice_split(point);
    const auto blended = [&](const Noise_sample held, const float4 offset) {
        const float4 site = cell_site(lattice.cell, offset, rank, randomness, field);
        const float distance = reach(cell_level(cell_order(site - lattice.local, rank, exponent), rank, exponent));
        const float blend = metal::smoothstep(0.0F, 1.0F, 0.5F + 0.5F * (held.value - distance) / widths.x);
        const float2 correction = widths * (blend * (1.0F - blend));
        return metal::isnan(held.value) ? Noise_sample{distance, site}
                                        : Noise_sample{metal::mix(held.value, distance, blend) - correction.x, metal::mix(held.site, site, blend) - ranked(float4(correction.y), rank)};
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

static inline auto edge_distance(const Noise_point point, const float randomness, const uint field) -> Noise_sample {
    const int rank = point.rank;
    const Lattice_point lattice = lattice_split(point);
    return closest_site(lattice, rank, randomness, field, [&](const float4 closest, const float4) {
        const auto nearer = [&](const float nearest, const float4 offset) {
            const float4 toward = cell_site(lattice.cell, offset, rank, randomness, field);
            const float4 normal = toward - closest;
            const float squared = metal::length_squared(normal);
            const float distance = metal::dot((closest + toward) / 2.0F - lattice.local, normal) * metal::fast::rsqrt(squared);
            return metal::select(nearest, metal::min(nearest, distance), squared > 0.0F);
        };
        return lattice_fold<3>(FLT_MAX, rank, nearer, [&](const float edge) { return Noise_sample{edge, lattice.origin + closest}; });
    });
}

static inline auto sphere_radius(const Noise_point point, const float randomness, const uint field) -> Noise_sample {
    const int rank = point.rank;
    const Lattice_point lattice = lattice_split(point);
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

static inline auto gabor(const Noise_point point, const rasm_metal_gabor_parameters wavelet, const uint field) -> float2 {
    constexpr uint impulses = 8U;
    const int rank = metal::clamp(point.rank, 2, 3);
    const float isotropy = 1.0F - wavelet.anisotropy;
    const Lattice_point lattice = lattice_split({point.at, metal::min(point.rank, rank)});
    const auto oriented = [&](const float4 draw) -> float4 {
        const float2 turn = bearing(wavelet.orientation + (rank == 2 ? draw.x - 0.5F : draw.y) * M_PI_F * isotropy);
        const float2 tilt = rank == 2 ? float2(0.0F, 1.0F) : bearing(M_PI_F / 2.0F + draw.x * M_PI_F * isotropy);
        return float4(tilt.y * turn, tilt.x, 0.0F);
    };
    const auto packet = [&](const float2 phasor, const float4 neighbor, const uint2 fields) -> float2 {
        const int4 cell = lattice_neighbor(lattice.cell, neighbor);
        const float4 center = unit_draws(cell, fields.x);
        const float4 reach = lattice.local - neighbor - ranked(center, rank);
        const float spread = metal::length_squared(reach);
        const auto wave = [&]() -> float2 {
            const float projected = metal::dot(reach, oriented(unit_draws(cell, fields.y)));
            const float window = metal::exp(-M_PI_F * spread) * (0.5F + 0.5F * metal::cospi(spread));
            const float phase = 2.0F * period_product(wavelet.frequency, projected);
            return metal::copysign(window, center.w - 0.5F) * float2(metal::cospi(phase), metal::sinpi(phase));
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
    constexpr uint4 negated = uint4(0b0100111100U, 0b1100000111U, 0b0010001110U, 0b1100111001U);
    constexpr uint3 written = uint3(0b0101001010U, 0b1000110001U, 0b0010000100U);
    constexpr uint sine = 0b1010010100U;
    const float3 turn = metal::fmod(point, float3(math_tau));
    const float3 wrapped = metal::select(turn, turn + math_tau, turn < 0.0F);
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

static inline auto fractal(const Noise_point point, const rasm_metal_octaves_parameters octaves, const rasm_metal_perlin_parameters perlin, const uint field) -> float {
    const float offset = perlin.offset;
    const float gain = perlin.gain;
    const bool averaged = perlin.fractal == rasm_metal_fractal_code_fbm;
    const bool hybrid = perlin.fractal == rasm_metal_fractal_code_hybrid_multifractal;
    const bool ridged = perlin.fractal == rasm_metal_fractal_code_ridged_multifractal;
    const auto stepped = [&](const float3 held, const Noise_point scaled, const float amplitude, const float weight) {
        const bool live = !hybrid || held.y > 0.001F;
        const float level = live ? gradient_noise(scaled, field) : 0.0F;
        const float2 sums = held.yz + float2(level, 1.0F) * amplitude;
        const float crest = (offset - metal::abs(level)) * (offset - metal::abs(level)) * held.y;
        const float signal = (level + offset) * amplitude;
        const float raised = metal::min(held.y, 1.0F) * signal;
        return averaged ? float3(metal::mix(held.x, sums.x / sums.y, weight), sums)
               : ridged ? float3(held.x + crest * amplitude, metal::clamp(crest * gain, 0.0F, 1.0F), 0.0F)
               : hybrid ? metal::select(held, float3(held.x + weight * raised, gain * raised, 0.0F), bool3(live))
                        : float3(held.x * (held.y + weight * signal), 1.0F, 0.0F);
    };
    const bool product = perlin.fractal == rasm_metal_fractal_code_multifractal;
    const float3 initial = float3(float(!averaged && !hybrid && !ridged), float(product || hybrid || ridged), 0.0F);
    const rasm_metal_octaves_parameters whole = rasm_metal_octaves_parameters{ridged ? metal::floor(octaves.detail) : octaves.detail, octaves.roughness, octaves.lacunarity};
    return octave_fold(initial, point, whole, stepped, [](const float3 held) { return held.x; });
}

static inline auto fbm(const Noise_point point, const rasm_metal_octaves_parameters octaves, const uint field) -> float {
    return fractal(point, octaves, {rasm_metal_fractal_code_fbm, 0.0F, 0.0F}, field);
}

// --- [VORONOI]

template <typename Sample, typename Merge, typename Done>
static inline auto cell_folded(const Noise_point point, const rasm_metal_octaves_parameters octaves, const float2 initial, const Sample& sampled, const Merge& merged, const Done& done)
    -> Noise_sample {
    const float4 active = ranked(point.at, point.rank);
    const auto stepped = [&](const metal::float2x4 held, const float scale, const float amplitude, const float weight) {
        const float4 scaled = active * scale;
        const bool4 finite = metal::isfinite(scaled);
        const Noise_sample found = sampled(Noise_point{metal::select(float4(0.0F), scaled, finite), point.rank});
        const float share = amplitude * weight;
        return metal::float2x4(merged(held[0].xy, found.value, scale, share).xyyy, metal::mix(held[1], metal::select(active, found.site / scale, finite), share));
    };
    return octave_fold(metal::float2x4(initial.xyyy, float4(0.0F)), 1.0F, octaves, stepped, [&](const metal::float2x4 held) { return Noise_sample{done(held[0].xy), held[1]}; });
}

static inline auto edge_folded(const Noise_point point, const rasm_metal_octaves_parameters octaves, const float randomness, const uint field) -> Noise_sample {
    const float limit = 0.5F + 0.5F * randomness;
    const auto merged = [&](const float2 held, const float edge, const float scale, const float share) { return metal::mix(held, float2(metal::min(held.x, edge / scale), limit / scale), share); };
    return cell_folded(point, octaves, float2(8.0F, limit), [&](const Noise_point at) { return edge_distance(at, randomness, field); }, merged, [](const float2 held) { return held.x / held.y; });
}

static inline auto cell_averaged(const Noise_point point, const rasm_metal_octaves_parameters octaves, const rasm_metal_voronoi_parameters cells, const uint field) -> Noise_sample {
    const int rank = point.rank;
    const float exponent = cells.exponent;
    const float randomness = cells.randomness;
    const bool runner = cells.feature == rasm_metal_voronoi_feature_code_f2;
    const float limit = (runner ? 2.0F : 1.0F) * (0.5F + 0.5F * randomness);
    const bool logarithmic = rank > 1 && exponent != 1.0F && exponent != 2.0F && exponent != INFINITY;
    const float smooth = runner ? 0.0F : 0.5F * cells.smoothness;
    const float width = smooth == 0.0F || rank == 1 ? smooth : metal::exp(metal::log(smooth) - metal::log(float(rank)) / exponent);
    const float site_width = metal::select(1.0F / (1.0F / smooth + 3.0F), smooth / (1.0F + 3.0F * smooth), smooth < 1.0F);
    const auto reach = [=](const float measure) { return logarithmic ? metal::exp(measure) : measure; };
    const auto nearest = [&](const Noise_sample first, const Noise_sample second) {
        const Noise_sample closest = runner ? second : first;
        return Noise_sample{reach(closest.value), closest.site};
    };
    const auto sampled = [&](const Noise_point at) {
        return width == 0.0F ? cell_ranked(at, exponent, randomness, field, nearest) : cell_smoothed(at, exponent, randomness, float2(width, site_width), field, reach);
    };
    const auto merged = [](const float2 held, const float distance, const float, const float share) { return float2(metal::mix(held.x, distance, share / (held.y + share)), held.y + share); };
    return cell_folded(point, octaves, float2(0.0F), sampled, merged, [&](const float2 held) { return held.x / limit; });
}

static inline auto voronoi_sample(const Noise_point point, const rasm_metal_octaves_parameters octaves, const rasm_metal_voronoi_parameters cells, const uint field) -> Noise_sample {
    switch (cells.feature) {
    case rasm_metal_voronoi_feature_code_f1:
    case rasm_metal_voronoi_feature_code_f2:
        return cell_averaged(point, octaves, cells, field);
    case rasm_metal_voronoi_feature_code_distance_to_edge:
        return edge_folded(point, octaves, cells.randomness, field);
    case rasm_metal_voronoi_feature_code_n_sphere_radius:
        return sphere_radius(point, cells.randomness, field);
    }
}

// --- [WAVES]

static inline auto wave_level(const rasm_metal_wave_profile_code profile, const float periods) -> float {
    const float centered = periods - metal::rint(periods);
    const float risen = periods - metal::floor(periods);
    return profile == rasm_metal_wave_profile_code_sine ? 0.5F - 0.5F * metal::cospi(2.0F * centered) : float3(risen, 2.0F * metal::abs(centered), metal::floor(2.0F * risen))[profile - 1];
}

// --- [SOURCES]

static inline auto basis_sample(const rasm_metal_noise_source_parameters source, const float4 point, const uint field) -> Noise_sample {
    const bool warped = source.basis != rasm_metal_noise_basis_code_magic && source.basis != rasm_metal_noise_basis_code_wave;
    const Noise_point placed = noise_distorted({point, source.dimensions}, warped ? source.distortion : 0.0F, branch(field, 0U));
    const auto perlin = [&]() -> float {
        const float folded = fractal(placed, source.octaves, source.perlin, branch(field, 1U));
        return metal::select(folded, 0.5F + 0.5F * folded, source.perlin.fractal == rasm_metal_fractal_code_fbm);
    };
    const auto magic = [&]() -> float {
        const float3 turned = magic_sample(point.xyz, source.magic.depth, source.distortion);
        return (turned.x + turned.y + turned.z) / 3.0F;
    };
    const auto wave = [&]() -> float {
        const float2 travel = float2(metal::select(point.x, metal::length(point.xy), source.wave.type == rasm_metal_wave_type_code_rings), point.z);
        const float2 phase = travel - metal::rint(travel);
        const float periods = phase.x - phase.y + source.wave.phase / math_tau;
        const auto bent = [&]() -> float {
            const Noise_point within{float4(point.xy, 0.0F, 0.0F) * (math_tau / 20.0F * source.wave.detail_scale), source.dimensions};
            return periods + source.distortion * fbm(within, source.octaves, branch(field, 0U)) / math_tau;
        };
        return wave_level(source.wave.profile, source.distortion == 0.0F ? periods : bent());
    };
    switch (source.basis) {
    case rasm_metal_noise_basis_code_perlin:
        return {perlin(), point};
    case rasm_metal_noise_basis_code_voronoi:
        return voronoi_sample(placed, source.octaves, source.voronoi, field);
    case rasm_metal_noise_basis_code_gabor:
        return {0.5F + 0.5F * gabor(placed, source.gabor, field).y, point};
    case rasm_metal_noise_basis_code_magic:
        return {magic(), point};
    case rasm_metal_noise_basis_code_wave:
        return {wave(), point};
    case rasm_metal_noise_basis_code_white:
        return {white(placed, field).x, point};
    }
}

static inline auto noise_sample(const rasm_metal_noise_source_parameters source, const float4 point, const uint field) -> Noise_sample {
    const bool wave = source.basis == rasm_metal_noise_basis_code_wave;
    const bool bands = wave && source.wave.type == rasm_metal_wave_type_code_bands && source.distortion == 0.0F;
    const float4 origin = float4(metal::select(source.drift_x, 0.0F, bands), source.drift_y, 0.0F, 0.0F);
    const float4 phase = float4(metal::select(0.0F, -source.drift_x, bands), 0.0F, source.evolution, 0.0F);
    const float4 site = (point - origin) / float4(source.scale_x, source.scale_y, source.scale_x, 1.0F) + phase;
    const float2 turn = wave ? metal::fmod(point.xz, float2(source.scale_x)) / source.scale_x + float2(-source.drift_x, source.evolution) : site.xz;
    const Noise_sample found = basis_sample(source, float4(metal::select(site.x, turn.x, bands), site.y, turn.y, site.w), field);
    return Noise_sample{found.value, metal::select(found.site, site, bool4(wave))};
}
#endif
