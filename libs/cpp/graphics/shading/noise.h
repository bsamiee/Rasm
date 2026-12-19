#pragma once

#include "hash.h"
#include "primitives.h"
#ifdef __METAL_VERSION__
#include "gradient_noise.h"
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

// --- [MODELS] --------------------------------------------------------------------------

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
        : at(point), rank(metal::clamp(dimensions, 1, 4)) {}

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
    const int count = int4(Span, Span * Span, Span * Span * Span, Span * Span * Span * Span)[rank - 1];
    const auto sampled = [&](const uint index, const T state) {
        const int4 offset = int4(int(index)) / int4(1, Span, Span * Span, Span * Span * Span) % Span + (1 - Span) / 2;
        return step(state, ranked(float4(offset), rank), bound...);
    };
    return done(fold(0U, uint(count), 1U, initial, sampled));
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

[[gnu::always_inline]] static inline auto gradient_direction(const uint word, const int rank) -> float4 {
    const uint h = word >> uint4(28U, 29U, 28U, 27U)[rank - 1];
    const float3 signs = metal::select(float3(1.0F), float3(-1.0F), (h & uint3(rank == 1 ? 8U : 1U, 2U, 4U)) != 0U);
    const auto plane = [&] {
        const float2 axis = signs.xy * float2(1.0F, 2.0F);
        return float4(h < 4U ? axis : axis.yx, 0.0F, 0.0F);
    };
    const auto volume = [&] {
        const float3 first = h < 8U ? float3(signs.x, 0.0F, 0.0F) : float3(0.0F, signs.x, 0.0F);
        const float3 second = h < 4U ? float3(0.0F, signs.y, 0.0F) : h == 12U || h == 14U ? float3(signs.y, 0.0F, 0.0F) : float3(0.0F, 0.0F, signs.y);
        return float4(first + second, 0.0F);
    };
    return rank == 1   ? float4(signs.x * float(1U + (h & 7U)), 0.0F, 0.0F, 0.0F)
           : rank == 2 ? plane()
           : rank == 3 ? volume()
           : h < 8U    ? float4(signs, 0.0F)
           : h < 16U   ? float4(signs.xy, 0.0F, signs.z)
           : h < 24U   ? float4(signs.x, 0.0F, signs.yz)
                       : float4(0.0F, signs);
}

template <typename T, typename Term>
[[gnu::always_inline]] static inline auto gradient_sum(const Noise_point point, const uint field, const T initial, const Term& term) -> T {
#pragma METAL fp math_mode(safe)
    const Lattice_point lattice = gradient_lattice(point, field);
    const float4 fade = smootherstep(lattice.local);
    const float3 edge = lattice.local.xyz * (lattice.local.xyz - 1.0F);
    const float3 rate = 30.0F * edge * edge;
    const float scale = float4(metal_gradient_scale_one, metal_gradient_scale_two, metal_gradient_scale_three, metal_gradient_scale_four)[point.rank - 1];
    const auto summed = [&](const T sum, const float4 corner) {
        const float4 heading = gradient_direction(hashed(lattice_neighbor(lattice.cell, corner), field).x, point.rank);
        const bool4 upper = corner > 0.0F;
        const float4 weights = metal::select(1.0F - fade, fade, upper);
        const float share = weights.x * weights.y * weights.z * weights.w;
        const float along = metal::dot(heading, lattice.local - corner);
        const float3 slopes = metal::select(-rate, rate, upper.xyz) * weights.yzx * weights.zxy;
        return sum + term(share, along, heading.xyz, slopes);
    };
    return lattice_fold<2>(initial, point.rank, summed, [&](const T level) { return scale * level; });
}

[[gnu::always_inline]] static inline auto gradient_noise(const Noise_point point, const uint field) -> float {
    return gradient_sum(point, field, 0.0F, [](const float share, const float along, const float3, const float3) { return share * along; });
}

[[gnu::always_inline]] static inline auto gradient_noise_slope(const float3 point, const uint field) -> float4 {
    const auto slope = [](const float share, const float along, const float3 heading, const float3 slopes) { return float4(slopes * along + share * heading, share * along); };
    return gradient_sum(point, field, float4(0.0F), slope);
}

static inline auto noise_distorted(const Noise_point point, const float distortion, const uint field) -> Noise_point {
    const auto moved = [&](const uint axis, const float4 held) { return metal::select(held, held + distortion * gradient_noise(point, branch(field, axis)), uint4(0U, 1U, 2U, 3U) == axis); };
    return distortion == 0.0F ? point : Noise_point{fold(0U, uint(point.rank), 1U, point.at, moved), point.rank};
}

static inline auto white(const Noise_point point, const uint field) -> float4 { return unit_draws(lattice_split(point).cell, field); }

// --- [CELLS]

static inline auto cell_order(const float4 delta, const int rank, const float exponent) -> float {
    const float count = float(rank);
    const float4 magnitude = metal::abs(delta);
    const float largest = metal::max(metal::max(magnitude.x, magnitude.y), metal::max(magnitude.z, magnitude.w));
    const auto logarithm = [&]() -> float {
        const float log_largest = metal::fast::log(largest);
        const float4 log_ratio = metal::fast::log(metal::select(magnitude, float4(1.0F), magnitude == 0.0F)) - log_largest;
        const float4 powers = metal::fast::exp(exponent * metal::select(log_ratio, float4(-INFINITY), magnitude == 0.0F));
        const auto flat = [&]() -> float {
            const float4 loss = powers - 1.0F;
            const float4 divisor = metal::log(metal::select(powers, float4(1.0F), powers == 0.0F));
            const float4 slope = metal::select(loss / exponent, safe_div(loss, divisor, float4(1.0F)) * log_ratio, powers >= 0.5F);
            const float4 active = ranked(slope, rank);
            const float mean_slope = (active.x + active.y + active.z + active.w) / count;
            const float denominator = 2.0F + mean_slope * exponent;
            const float ratio = mean_slope * exponent / denominator;
            return mean_slope * (2.0F / denominator) * (metal::abs(ratio) < FLT_MIN ? 1.0F : metal::atanh(ratio) / ratio);
        };
        const float mean = exponent >= 0.125F ? metal::fast::log((powers.x + powers.y + powers.z + powers.w) / count) / exponent : flat();
        return log_largest + mean;
    };
    return exponent == INFINITY ? largest
           : rank == 1          ? magnitude.x
           : exponent == 1.0F   ? (magnitude.x + magnitude.y + magnitude.z + magnitude.w) / count
           : exponent == 2.0F   ? metal::length_squared(magnitude)
           : largest == 0.0F    ? -INFINITY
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

template <typename Measure, typename Finish>
static inline auto cell_boundary(const Noise_point point, const float randomness, const uint field, const Measure& measure, const Finish& finish) -> Noise_sample {
    const Lattice_point lattice = lattice_split(point);
    const auto site = [&](const float4 offset) { return cell_site(lattice.cell, offset, point.rank, randomness, field); };
    const auto nearer = [&](const metal::float3x4 closest, const float4 offset) {
        const float4 found = site(offset);
        const float squared = metal::distance_squared(found, lattice.local);
        return squared < closest[2].x ? metal::float3x4(found, offset, float4(squared)) : closest;
    };
    const auto boundary = [&](const metal::float3x4 closest) {
        const auto narrow = [&](const float gap, const float4 step) { return metal::min(gap, measure(site, step, closest[0], closest[1], lattice.local)); };
        return lattice_fold<3>(FLT_MAX, point.rank, narrow, [&](const float gap) { return Noise_sample{finish(gap), lattice.origin + closest[0]}; });
    };
    return lattice_fold<3>(metal::float3x4(float4(0.0F), float4(0.0F), float4(INFINITY)), point.rank, nearer, boundary);
}

static inline auto edge_distance(const Noise_point point, const float randomness, const uint field) -> Noise_sample {
    const auto measure = [](const auto& site, const float4 offset, const float4 closest, const float4 center, const float4 local) {
        const auto distance = [&] {
            const float4 toward = site(offset);
            const float4 normal = toward - closest;
            const float squared = metal::length_squared(normal);
            return squared > 0.0F ? metal::dot(0.5F * (closest + toward) - local, normal) * metal::fast::rsqrt(squared) : INFINITY;
        };
        return metal::any(offset != center) ? distance() : INFINITY;
    };
    return cell_boundary(point, randomness, field, measure, [](const float gap) { return gap; });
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

static inline auto gabor(const Noise_point point, const metal_gabor_parameters wavelet, const uint field) -> float2 {
    constexpr uint impulses = 8U;
    const int rank = metal::clamp(point.rank, 2, 4);
    const float isotropy = 1.0F - wavelet.anisotropy;
    const Lattice_point lattice = lattice_split({point.at, metal::min(point.rank, rank)});
    const auto oriented = [&](const float4 draw) -> float4 {
        const float2 turn = bearing(wavelet.orientation + (rank == 2 ? draw.x - 0.5F : draw.y) * M_PI_F * isotropy);
        const float2 tilt = rank == 2 ? float2(0.0F, 1.0F) : bearing(M_PI_F / 2.0F + draw.x * M_PI_F * isotropy);
        const auto hypersphere = [&] {
            const float angle = metal::asin(metal::sqrt(draw.x)) * isotropy;
            return float4(metal::cos(angle) * turn, metal::sin(angle) * bearing(math_tau * draw.z));
        };
        return rank == 4 ? hypersphere() : float4(tilt.y * turn, tilt.x, 0.0F);
    };
    const auto packet = [&](const float2 phasor, const float4 neighbor, const uint2 fields) -> float2 {
        const int4 cell = lattice_neighbor(lattice.cell, neighbor);
        const float4 center = unit_draws(cell, fields.x);
        const float4 reach = lattice.local - neighbor - ranked(center, rank);
        const float spread = metal::length_squared(reach);
        const auto wave = [&]() -> float2 {
            const float4 draw = unit_draws(cell, fields.y);
            const float projected = metal::dot(reach, oriented(draw));
            const float window = metal::exp(-M_PI_F * spread) * (0.5F + 0.5F * metal::cospi(spread));
            const float phase = 2.0F * period_product(wavelet.frequency, projected);
            return metal::copysign(window, (rank == 4 ? draw.w : center.w) - 0.5F) * float2(metal::cospi(phase), metal::sinpi(phase));
        };
        return spread < 1.0F ? phasor + wave() : phasor;
    };
    const auto summed = [&](const uint impulse, const float2 phasor) {
        const uint2 fields = uint2(branch(field, 2U * impulse), branch(field, 2U * impulse + 1U));
        return lattice_fold<3>(phasor, rank, packet, [](const float2 sum) { return sum; }, fields);
    };
    return fold(0U, impulses, 1U, float2(0.0F), summed) / (6.0F * metal::sqrt(float(impulses) * 0.5F * metal::exp2(-1.0F - float(rank) / 2.0F)));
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
    const auto turned = [&](const uint index, const float3 held) {
        const float4 signs = 1.0F - 2.0F * float4((negated >> index) & 1U);
        const float angle = metal::dot(signs.xyz, held);
        const float wave = ((sine >> index) & 1U) != 0U ? metal::sin(angle) : metal::cos(angle);
        return metal::select(held, float3(signs.w * wave * distortion), bool3((written >> index) & 1U));
    };
    const uint turns = metal::min(depth, uint(metal::numeric_limits<uint>::digits) - metal::clz(written.x | written.y | written.z));
    const float3 swirled = fold(0U, turns, 1U, seed, turned);
    return 0.5F - (distortion == 0.0F ? swirled : swirled / (2.0F * distortion));
}

// --- [FRACTALS]

template <typename T, typename Place, typename Step, typename Done>
static inline auto octave_fold(const T initial, const Place origin, const metal_octaves_parameters octaves, const Step& step, const Done& done) {
    constexpr uint exact_steps = 1U << metal::numeric_limits<float>::digits;
    const float requested = octaves.roughness == 0.0F ? 0.0F : octaves.detail;
    const float detail = metal::isfinite(requested) ? metal::min(requested, float(exact_steps)) : -1.0F;
    const uint count = detail > -1.0F ? 1U + uint(metal::ceil(detail)) : 0U;
    Place place = origin;
    float amplitude = 1.0F;
    const auto sampled = [&](const uint octave, const T state) {
        const T next = step(state, place, amplitude, metal::min(1.0F, detail - float(int(octave) - 1)));
        place = place * octaves.lacunarity;
        amplitude *= octaves.roughness;
        return next;
    };
    return done(fold(0U, count, 1U, initial, sampled));
}

static inline auto fractal(const Noise_point point, const metal_octaves_parameters octaves, const metal_perlin_parameters perlin, const uint field, const float footprint = 0.0F) -> float {
    const float offset = perlin.offset;
    const float gain = perlin.gain;
    switch (perlin.fractal) {
    case metal_fractal_code_fbm: {
        const auto stepped = [&](const float4 held, const Noise_point scaled, const float amplitude, const float weight) {
            const float span = held.w;
            const float visible = 1.0F - metal::smoothstep(0.5F, 1.0F, span);
            const float value = visible > 0.0F ? visible * gradient_noise(scaled, field) : 0.0F;
            const float2 sums = held.yz + float2(value, 1.0F) * amplitude;
            return float4(metal::mix(held.x, sums.x / sums.y, weight), sums, span * metal::abs(octaves.lacunarity));
        };
        return octave_fold(float4(0.0F, 0.0F, 0.0F, footprint), point, octaves, stepped, [](const float4 held) { return held.x; });
    }
    case metal_fractal_code_multifractal: {
        const auto stepped = [&](const float held, const Noise_point scaled, const float amplitude, const float weight) {
            return held * (1.0F + weight * (gradient_noise(scaled, field) + offset) * amplitude);
        };
        return octave_fold(1.0F, point, octaves, stepped, [](const float held) { return held; });
    }
    case metal_fractal_code_hetero_terrain: {
        const auto stepped = [&](const float2 held, const Noise_point scaled, const float amplitude, const float weight) {
            return float2(held.x * (held.y + weight * (gradient_noise(scaled, field) + offset) * amplitude), 1.0F);
        };
        return octave_fold(float2(1.0F, 0.0F), point, octaves, stepped, [](const float2 held) { return held.x; });
    }
    case metal_fractal_code_hybrid_multifractal: {
        const auto stepped = [&](const float2 held, const Noise_point scaled, const float amplitude, const float weight) {
            const auto advanced = [&] {
                const float raised = metal::min(held.y, 1.0F) * (gradient_noise(scaled, field) + offset) * amplitude;
                return float2(held.x + weight * raised, gain * raised);
            };
            return held.y > 0.001F ? advanced() : held;
        };
        return octave_fold(float2(0.0F, 1.0F), point, octaves, stepped, [](const float2 held) { return held.x; });
    }
    case metal_fractal_code_ridged_multifractal: {
        const auto stepped = [&](const float2 held, const Noise_point scaled, const float amplitude, const float) {
            const float ridge = offset - metal::abs(gradient_noise(scaled, field));
            const float crest = ridge * ridge * held.y;
            return float2(held.x + crest * amplitude, metal::clamp(crest * gain, 0.0F, 1.0F));
        };
        const metal_octaves_parameters whole{metal::floor(octaves.detail), octaves.roughness, octaves.lacunarity};
        return octave_fold(float2(0.0F, 1.0F), point, whole, stepped, [](const float2 held) { return held.x; });
    }
    }
}

static inline auto fbm(const Noise_point point, const metal_octaves_parameters octaves, const uint field, const float footprint = 0.0F) -> float {
    return fractal(point, octaves, {metal_fractal_code_fbm, 0.0F, 0.0F}, field, footprint);
}

// --- [VORONOI]

template <typename Sample, typename Merge, typename Done>
static inline auto cell_folded(const Noise_point point, const metal_octaves_parameters octaves, const float2 initial, const Sample& sampled, const Merge& merged, const Done& done) -> Noise_sample {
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

static inline auto edge_folded(const Noise_point point, const metal_octaves_parameters octaves, const float randomness, const uint field) -> Noise_sample {
    const float limit = 0.5F + 0.5F * randomness;
    const auto merged = [&](const float2 held, const float edge, const float scale, const float share) { return metal::mix(held, float2(metal::min(held.x, edge / scale), limit / scale), share); };
    return cell_folded(point, octaves, float2(8.0F, limit), [&](const Noise_point at) { return edge_distance(at, randomness, field); }, merged, [](const float2 held) { return held.x / held.y; });
}

static inline auto cell_averaged(const Noise_point point, const metal_octaves_parameters octaves, const metal_voronoi_parameters cells, const uint field) -> Noise_sample {
    const int rank = point.rank;
    const float exponent = cells.exponent;
    const float randomness = cells.randomness;
    const bool runner = cells.feature == metal_voronoi_feature_code_f2;
    const float limit = (runner ? 2.0F : 1.0F) * (0.5F + 0.5F * randomness);
    const bool logarithmic = rank > 1 && exponent != 1.0F && exponent != 2.0F && exponent != INFINITY;
    const float smooth = runner ? 0.0F : 0.5F * cells.smoothness;
    const float width = smooth == 0.0F || rank == 1 ? smooth : metal::exp(metal::log(smooth) - metal::log(float(rank)) / exponent);
    const float site_width = smooth < 1.0F ? smooth / (1.0F + 3.0F * smooth) : 1.0F / (1.0F / smooth + 3.0F);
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

static inline auto voronoi_sample(const Noise_point point, const metal_octaves_parameters octaves, const metal_voronoi_parameters cells, const uint field) -> Noise_sample {
    switch (cells.feature) {
    case metal_voronoi_feature_code_f1:
    case metal_voronoi_feature_code_f2:
        return cell_averaged(point, octaves, cells, field);
    case metal_voronoi_feature_code_distance_to_edge:
        return edge_folded(point, octaves, cells.randomness, field);
    case metal_voronoi_feature_code_n_sphere_radius: {
        const auto squared = [](const auto& site, const float4 step, const float4 closest, const float4 center, const float4) {
            return metal::any(step != 0.0F) ? metal::distance_squared(site(center + step), closest) : INFINITY;
        };
        return cell_boundary(point, cells.randomness, field, squared, [](const float gap) { return metal::sqrt(gap) / 2.0F; });
    }
    }
}

// --- [WAVES]

static inline auto wave_level(const metal_wave_profile_code profile, const float periods) -> float {
    const float centered = periods - metal::rint(periods);
    const float risen = periods - metal::floor(periods);
    switch (profile) {
    case metal_wave_profile_code_sine:
        return 0.5F - 0.5F * metal::cospi(2.0F * centered);
    case metal_wave_profile_code_saw:
        return risen;
    case metal_wave_profile_code_triangle:
        return 2.0F * metal::abs(centered);
    case metal_wave_profile_code_square:
        return metal::floor(2.0F * risen);
    }
}

static inline auto wave_filtered(const metal_wave_profile_code profile, const float periods, const float span) -> float {
#pragma METAL fp math_mode(safe)
    const auto integrated = [&] {
        const auto primitive = [&](const float phase) -> float {
            const float turn = metal::fract(phase);
            const float shorter = metal::min(turn, 1.0F - turn);
            switch (profile) {
            case metal_wave_profile_code_sine:
                return -metal::sinpi(2.0F * turn) / (2.0F * math_tau);
            case metal_wave_profile_code_saw:
                return 0.5F * turn * (turn - 1.0F);
            case metal_wave_profile_code_triangle:
                return (turn <= 0.5F ? shorter : -shorter) * (shorter - 0.5F);
            case metal_wave_profile_code_square:
                return -0.5F * shorter;
            }
        };
        const float phase = periods - metal::rint(periods);
        const float radius = 0.5F * span;
        return metal::saturate(0.5F + (primitive(phase + radius) - primitive(phase - radius)) / span);
    };
    return metal::isinf(span) ? 0.5F : span >= metal::sqrt(FLT_EPSILON) ? integrated() : wave_level(profile, periods);
}

// --- [SOURCES]

static inline auto basis_sample(const metal_noise_source_parameters source, const float4 point, const uint field, const float footprint = 0.0F) -> Noise_sample {
    const bool warped = source.basis != metal_noise_basis_code_magic && source.basis != metal_noise_basis_code_wave;
    const Noise_point placed = noise_distorted({point, source.dimensions}, warped ? source.distortion : 0.0F, branch(field, 0U));
    const auto perlin = [&]() -> float {
        const float folded = fractal(placed, source.octaves, source.perlin, branch(field, 1U), footprint);
        return metal::select(folded, 0.5F + 0.5F * folded, source.perlin.fractal == metal_fractal_code_fbm);
    };
    const auto magic = [&]() -> float {
        const float3 turned = magic_sample(point.xyz, source.magic.depth, source.distortion);
        return (turned.x + turned.y + turned.z) / 3.0F;
    };
    const auto wave = [&]() -> float {
        const float2 travel = float2(metal::select(point.x, metal::length(point.xy), source.wave.type == metal_wave_type_code_rings), point.z);
        const float2 phase = travel - metal::rint(travel);
        const float slice = source.dimensions == 4 ? point.w : 0.0F;
        const float periods = phase.x - phase.y + source.wave.phase / math_tau + (slice - metal::rint(slice));
        const auto bent = [&]() -> float {
            const Noise_point within{float4(point.xy, 0.0F, slice) * (math_tau / 20.0F * source.wave.detail_scale), source.dimensions};
            return periods + source.distortion * fbm(within, source.octaves, branch(field, 0U)) / math_tau;
        };
        return source.distortion == 0.0F ? wave_filtered(source.wave.profile, periods, footprint) : wave_level(source.wave.profile, bent());
    };
    switch (source.basis) {
    case metal_noise_basis_code_perlin:
        return {perlin(), point};
    case metal_noise_basis_code_voronoi:
        return voronoi_sample(placed, source.octaves, source.voronoi, field);
    case metal_noise_basis_code_gabor:
        return {0.5F + 0.5F * gabor(placed, source.gabor, field).y, point};
    case metal_noise_basis_code_magic:
        return {magic(), point};
    case metal_noise_basis_code_wave:
        return {wave(), point};
    case metal_noise_basis_code_white:
        return {white(placed, field).x, point};
    }
}

static inline auto noise_footprint(const metal::float3x2 frame) -> float {
    const float2 widths(metal::length_squared(frame[0]), metal::length_squared(frame[1]));
    const float skew = 2.0F * metal::dot(frame[0], frame[1]);
    return metal::sqrt(0.5F * (widths.x + widths.y + metal::length(float2(widths.x - widths.y, skew))));
}

static inline auto noise_sample(const metal_noise_source_parameters source, const float4 point, const uint field, const float footprint = 0.0F) -> Noise_sample {
    const bool wave = source.basis == metal_noise_basis_code_wave;
    const bool bands = wave && source.wave.type == metal_wave_type_code_bands && source.distortion == 0.0F;
    const float2 drift = float2(source.drift_x, source.drift_y);
    const float2 xy = (point.xy - float2(bands ? 0.0F : drift.x, drift.y)) / float2(source.scale_x, source.scale_y);
    const float4 site = float4(bands ? xy.x - drift.x : xy.x, xy.y, point.z / source.scale_x + source.evolution, point.w);
    const float span = footprint > 0.0F ? footprint / (bands ? source.scale_x : metal::min(source.scale_x, source.scale_y)) : 0.0F;
    const auto periodic = [&] {
        const float2 phase = metal::fmod(point.xz, float2(source.scale_x)) / source.scale_x + float2(-drift.x, source.evolution);
        const float4 sample = float4(bands ? phase.x : site.x, site.y, phase.y, site.w);
        return Noise_sample{basis_sample(source, sample, field, span).value, site};
    };
    return wave ? periodic() : basis_sample(source, site, field, span);
}
#endif
