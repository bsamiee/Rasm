#pragma once

#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/shader_types.h"
#ifdef __METAL_VERSION__
#include "metal/shaders/shared/gradient_noise.h"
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

struct Closest_site {
    float4 offset;
    float4 site;
};
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
// --- [LATTICES]

inline auto lattice_mask(const int rank) -> float4 { return metal::clamp(float4(rank) - float4(0.0F, 1.0F, 2.0F, 3.0F), 0.0F, 1.0F); }

inline auto lattice_count(const int rank, const int span) -> int { return rank == 1 ? span : rank == 2 ? span * span : rank == 3 ? span * span * span : span * span * span * span; }

inline auto lattice_offset(const int index, const int rank, const int low, const int span) -> float4 {
    return metal::select(float4(0.0F), float4(int4(index) / int4(1, span, span * span, span * span * span) % span + low), int4(0, 1, 2, 3) < rank);
}

inline auto lattice_split(const float4 point) -> Lattice_point {
    const float4 finite = metal::select(float4(0.0F), point, metal::isfinite(point));
    const float4 whole = metal::floor(finite);
    constexpr float boundary = float(1U << 31U);
    constexpr float period = 2.0F * boundary;
    float4 address = whole;
    if (metal::any(whole >= boundary || whole < -boundary)) {
        const float4 word = metal::fmod(whole, float4(period));
        address = metal::select(word, word - metal::copysign(float4(period), word), word >= boundary || word < -boundary);
    }
    return Lattice_point{int4(address), whole, finite - whole};
}

inline auto lattice_neighbor(const int4 cell, const float4 offset) -> int4 { return as_type<int4>(as_type<uint4>(cell) + as_type<uint4>(int4(offset))); }

// --- [GRADIENTS]

inline auto bit_flipped(const uint word, const uint bit, const float value) -> float { return (word & bit) != 0U ? -value : value; }

inline auto gradient_slope(const int rank, const uint word, const float4 offset) -> float {
    const uint h = word >> (rank == 2 ? 29U : rank == 4 ? 27U : 28U);
    return rank == 1   ? float(1U + (h & 7U)) * bit_flipped(h, 8U, offset.x)
           : rank == 2 ? bit_flipped(h, 1U, h < 4U ? offset.x : offset.y) + bit_flipped(h, 2U, 2.0F) * (h < 4U ? offset.y : offset.x)
           : rank == 3 ? bit_flipped(h, 1U, h < 8U ? offset.x : offset.y)
                             + bit_flipped(h,
                                           2U,
                                           h < 4U                 ? offset.y
                                           : h == 12U || h == 14U ? offset.x
                                                                  : offset.z)
                       : bit_flipped(h, 1U, h < 24U ? offset.x : offset.y) + bit_flipped(h, 2U, h < 16U ? offset.y : offset.z) + bit_flipped(h, 4U, h < 8U ? offset.z : offset.w);
}

inline auto gradient_scale(const int rank) -> float {
    return rank == 1 ? rasm_metal_gradient_scale_one : rank == 2 ? rasm_metal_gradient_scale_two : rank == 3 ? rasm_metal_gradient_scale_three : rasm_metal_gradient_scale_four;
}

inline constexpr auto gradient_repeat() -> float { return 100000.0F; }

inline auto gradient_noise(const int rank, const float4 point, const uint field) -> float {
    const float4 magnitude = metal::abs(point);
    const float4 folded = metal::any(magnitude >= gradient_repeat()) ? metal::fmod(point, float4(gradient_repeat())) : point;
    const float4 phase = metal::select(float4(0.0F), float4(0.5F), magnitude >= 10.0F * gradient_repeat());
    const Lattice_point lattice = lattice_split((folded + phase + 100.0F * (1.0F + uniforms(int4(0), field))) * lattice_mask(rank));
    const float4 fade = lattice.local * lattice.local * lattice.local * (lattice.local * (6.0F * lattice.local - 15.0F) + 10.0F);
    const int corners = lattice_count(rank, 2);
    float level = 0.0F;
    for (int index = 0; index < corners; ++index) {
        const float4 corner = lattice_offset(index, rank, 0, 2);
        const float4 weights = metal::select(1.0F - fade, fade, corner > 0.0F);
        level += weights.x * weights.y * weights.z * weights.w * gradient_slope(rank, hashed(lattice_neighbor(lattice.cell, corner), field).x, lattice.local - corner);
    }
    return gradient_scale(rank) * level;
}

inline auto noise_distorted(const int rank, const float4 point, const float distortion, const uint field) -> float4 {
    float4 moved = float4(0.0F);
    for (int axis = 0; axis < (distortion == 0.0F ? 0 : rank); ++axis) {
        moved[axis] = distortion * gradient_noise(rank, point, branch(field, uint(axis)));
    }
    return point + moved;
}

inline auto white(const int dimensions, const float4 point, const uint field) -> float4 { return uniforms(lattice_split(point * lattice_mask(dimensions)).cell, field); }

// --- [CELLS]

inline auto cell_measure(const float4 delta, const int rank, const float exponent, const bool logarithmic) -> float {
    const float4 magnitude = metal::abs(delta);
    if (!logarithmic) {
        return exponent == INFINITY ? metal::max(metal::max(magnitude.x, magnitude.y), metal::max(magnitude.z, magnitude.w))
               : rank == 1          ? magnitude.x
               : exponent == 1.0F   ? (magnitude.x + magnitude.y + magnitude.z + magnitude.w) / float(rank)
                                    : metal::length(magnitude) * metal::rsqrt(float(rank));
    }
    const float largest = metal::max(metal::max(magnitude.x, magnitude.y), metal::max(magnitude.z, magnitude.w));
    if (largest == 0.0F) {
        return -INFINITY;
    }
    const float log_largest = metal::log(largest);
    const float4 log_ratio = metal::log(magnitude) - log_largest;
    const float4 powers = metal::exp(exponent * log_ratio);
    const float count = float(rank);
    if (exponent >= 1.0F) {
        return log_largest + metal::log((powers.x + powers.y + powers.z + powers.w) / count) / exponent;
    }
    const float4 loss = powers - 1.0F;
    const float4 slope = metal::select(loss / exponent, loss * (log_ratio / metal::log(powers)), powers >= 0.5F);
    const float4 active = metal::select(float4(0.0F), metal::select(slope, log_ratio, powers == 1.0F), int4(0, 1, 2, 3) < rank);
    const float mean_slope = (active.x + active.y + active.z + active.w) / count;
    const float denominator = 2.0F + mean_slope * exponent;
    const float ratio = mean_slope * exponent / denominator;
    return log_largest + mean_slope * (2.0F / denominator) * (metal::abs(ratio) < FLT_MIN ? 1.0F : metal::atanh(ratio) / ratio);
}

inline auto cell_site(const int4 cell, const float4 offset, const int rank, const float randomness, const uint field) -> float4 {
    return offset + uniforms(lattice_neighbor(cell, offset), field) * lattice_mask(rank) * randomness;
}

inline auto cell_ranked(const int rank, const float4 point, const float exponent, const float randomness, const bool logarithmic, const uint field) -> Ranked_sites {
    const Lattice_point lattice = lattice_split(point * lattice_mask(rank));
    const int count = lattice_count(rank, 3);
    Ranked_sites nearest = Ranked_sites{Noise_sample{FLT_MAX, float4(0.0F)}, Noise_sample{FLT_MAX, float4(0.0F)}};
    for (int index = 0; index < count; ++index) {
        const float4 site = cell_site(lattice.cell, lattice_offset(index, rank, -1, 3), rank, randomness, field);
        const float distance = cell_measure(site - lattice.local, rank, exponent, logarithmic);
        nearest = distance < nearest.first.value    ? Ranked_sites{Noise_sample{distance, site}, nearest.first}
                  : distance < nearest.second.value ? Ranked_sites{nearest.first, Noise_sample{distance, site}}
                                                    : nearest;
    }
    return Ranked_sites{Noise_sample{nearest.first.value, lattice.origin + nearest.first.site}, Noise_sample{nearest.second.value, lattice.origin + nearest.second.site}};
}

inline auto cell_smoothed(const int rank, const float4 point, const float exponent, const float randomness, const float width, const float site_width, const bool logarithmic, const uint field)
    -> Noise_sample {
    const Lattice_point lattice = lattice_split(point * lattice_mask(rank));
    const int count = lattice_count(rank, 5);
    Noise_sample blended = Noise_sample{0.0F, float4(0.0F)};
    for (int index = 0; index < count; ++index) {
        const float4 next = cell_site(lattice.cell, lattice_offset(index, rank, -2, 5), rank, randomness, field);
        const float measure = cell_measure(next - lattice.local, rank, exponent, logarithmic);
        const float reach = logarithmic ? metal::exp(measure) : measure;
        const float blend = index == 0 ? 1.0F : metal::smoothstep(0.0F, 1.0F, 0.5F + 0.5F * (blended.value - reach) / width);
        const float correction = blend * (1.0F - blend);
        blended = Noise_sample{metal::mix(blended.value, reach, blend) - width * correction, metal::mix(blended.site, next, blend) - site_width * correction * lattice_mask(rank)};
    }
    return Noise_sample{blended.value, lattice.origin + blended.site};
}

inline auto closest_site(const Lattice_point lattice, const int rank, const float randomness, const uint field) -> Closest_site {
    const int count = lattice_count(rank, 3);
    Closest_site closest = Closest_site{float4(0.0F), float4(0.0F)};
    float minimum = INFINITY;
    for (int index = 0; index < count; ++index) {
        const float4 offset = lattice_offset(index, rank, -1, 3);
        const float4 site = cell_site(lattice.cell, offset, rank, randomness, field);
        const float squared = metal::distance_squared(site, lattice.local);
        if (squared < minimum) {
            closest = Closest_site{offset, site};
            minimum = squared;
        }
    }
    return closest;
}

inline auto edge_distance(const int rank, const float4 point, const float randomness, const uint field) -> Noise_sample {
    const Lattice_point lattice = lattice_split(point * lattice_mask(rank));
    const float4 closest = closest_site(lattice, rank, randomness, field).site;
    const int count = lattice_count(rank, 3);
    float edge = FLT_MAX;
    for (int index = 0; index < count; ++index) {
        const float4 toward = cell_site(lattice.cell, lattice_offset(index, rank, -1, 3), rank, randomness, field);
        const float4 normal = toward - closest;
        const float squared = metal::length_squared(normal);
        edge = squared > 0.0F ? metal::min(edge, metal::dot((closest + toward) / 2.0F - lattice.local, normal) * metal::rsqrt(squared)) : edge;
    }
    return Noise_sample{edge, lattice.origin + closest};
}

inline auto sphere_radius(const int rank, const float4 point, const float randomness, const uint field) -> Noise_sample {
    const Lattice_point lattice = lattice_split(point * lattice_mask(rank));
    const Closest_site closest = closest_site(lattice, rank, randomness, field);
    const int count = lattice_count(rank, 3);
    float squared_gap = FLT_MAX;
    for (int index = 0; index < count; ++index) {
        const float4 step = lattice_offset(index, rank, -1, 3);
        if (metal::any(step != 0.0F)) {
            const float4 site = cell_site(lattice.cell, closest.offset + step, rank, randomness, field);
            squared_gap = metal::min(squared_gap, metal::distance_squared(site, closest.site));
        }
    }
    return Noise_sample{metal::sqrt(squared_gap) / 2.0F, lattice.origin + closest.site};
}

// --- [PERIODS]

inline auto period_product(const float left, const float right) -> float {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const float product = left * right;
    if (metal::isinf(product)) {
        return 0.0F;
    }
    const float residual = metal::fma(left, right, -product);
    return (product - metal::rint(product)) + (residual - metal::rint(residual));
}

// --- [GABOR]

inline constexpr auto gabor_impulses() -> uint { return 8U; }

inline auto gabor_normalization(const int rank) -> float { return 6.0F * metal::sqrt(float(gabor_impulses()) * 0.5F * metal::exp2(-1.0F - float(rank) / 2.0F)); }

inline auto gabor_orient(const int rank, const float angle, const float isotropy, const float4 draw) -> float4 {
    const float turn = angle + (draw.x - 0.5F) * M_PI_F * isotropy;
    const float inclination = M_PI_F / 2.0F + draw.x * M_PI_F * isotropy;
    const float azimuth = angle + draw.y * M_PI_F * isotropy;
    return rank == 2 ? float4(metal::cos(turn), metal::sin(turn), 0.0F, 0.0F)
                     : float4(metal::sin(inclination) * metal::cos(azimuth), metal::sin(inclination) * metal::sin(azimuth), metal::cos(inclination), 0.0F);
}

inline auto gabor(const int dimensions, const float4 point, const float frequency, const float anisotropy, const float orientation, const uint field) -> float2 {
    const int rank = metal::clamp(dimensions, 2, 3);
    const float4 shape = lattice_mask(rank);
    const Lattice_point lattice = lattice_split(point * lattice_mask(dimensions) * shape);
    const int count = lattice_count(rank, 3);
    float2 phasor = float2(0.0F);
    for (uint impulse = 0U; impulse < gabor_impulses(); ++impulse) {
        const uint centers = branch(field, 2U * impulse);
        const uint turns = branch(field, 2U * impulse + 1U);
        for (int index = 0; index < count; ++index) {
            const float4 neighbor = lattice_offset(index, rank, -1, 3);
            const int4 cell = lattice_neighbor(lattice.cell, neighbor);
            const float4 center = uniforms(cell, centers);
            const float4 reach = lattice.local - neighbor - center * shape;
            const float spread = metal::length_squared(reach);
            if (spread < 1.0F) {
                const float projected = metal::dot(reach, gabor_orient(rank, orientation, 1.0F - anisotropy, uniforms(cell, turns)));
                const float phase = 2.0F * period_product(frequency, projected);
                phasor += metal::copysign(metal::exp(-M_PI_F * spread) * (0.5F + 0.5F * metal::cospi(spread)), center.w - 0.5F) * float2(metal::cospi(phase), metal::sinpi(phase));
            }
        }
    }
    return phasor / gabor_normalization(rank);
}

// --- [MAGIC]

inline auto magic_centered(const float3 turned, const float distortion) -> float3 { return 0.5F - (distortion == 0.0F ? turned : turned / (2.0F * distortion)); }

inline auto magic_turned(const float3 turned, const int depth, const int row, const int axis, const float3 coefficients, const float gain, const bool cosine, const float distortion) -> float3 {
    const float angle = metal::dot(coefficients, turned);
    return row < depth ? metal::select(turned, float3(gain * (cosine ? metal::cos(angle) : metal::sin(angle)) * distortion), int3(0, 1, 2) == axis) : turned;
}

inline auto magic_sample(const float3 point, const int depth, const float distortion) -> float3 {
    constexpr float period = 2.0F * M_PI_F;
    const float3 turn = metal::fmod(point, float3(period));
    const float3 wrapped = metal::select(turn, turn + period, turn < 0.0F);
    const float3 seed =
        float3(metal::sin((wrapped.x + wrapped.y + wrapped.z) * 5.0F), metal::cos((-wrapped.x + wrapped.y - wrapped.z) * 5.0F), -metal::cos((-wrapped.x - wrapped.y + wrapped.z) * 5.0F))
        * (depth == 0 ? 1.0F : distortion);
    const float3 first = magic_turned(seed, depth, 0, 1, float3(1.0F, -1.0F, 1.0F), -1.0F, true, distortion);
    const float3 second = magic_turned(first, depth, 1, 0, float3(1.0F, -1.0F, -1.0F), 1.0F, true, distortion);
    const float3 third = magic_turned(second, depth, 2, 2, float3(-1.0F, -1.0F, -1.0F), 1.0F, false, distortion);
    const float3 fourth = magic_turned(third, depth, 3, 0, float3(-1.0F, 1.0F, -1.0F), -1.0F, true, distortion);
    const float3 fifth = magic_turned(fourth, depth, 4, 1, float3(-1.0F, 1.0F, 1.0F), -1.0F, false, distortion);
    const float3 sixth = magic_turned(fifth, depth, 5, 1, float3(-1.0F, 1.0F, 1.0F), -1.0F, true, distortion);
    const float3 seventh = magic_turned(sixth, depth, 6, 0, float3(1.0F, 1.0F, 1.0F), 1.0F, true, distortion);
    const float3 eighth = magic_turned(seventh, depth, 7, 2, float3(1.0F, 1.0F, -1.0F), 1.0F, false, distortion);
    const float3 ninth = magic_turned(eighth, depth, 8, 0, float3(-1.0F, -1.0F, 1.0F), -1.0F, true, distortion);
    return magic_centered(magic_turned(ninth, depth, 9, 1, float3(1.0F, -1.0F, 1.0F), -1.0F, false, distortion), distortion);
}

// --- [FRACTALS]

inline auto octave_weight(const rasm_metal_octaves_parameters octaves, const int octave) -> float { return metal::min(1.0F, octaves.detail - float(octave - 1)); }

inline auto fbm(const int dimensions, const float4 point, const rasm_metal_octaves_parameters octaves, const uint field) -> float {
    float sum = 0.0F;
    float total = 0.0F;
    float level = 0.0F;
    float amplitude = 1.0F;
    float4 scaled = point;
    for (int octave = 0; octave_weight(octaves, octave) > 0.0F; ++octave) {
        sum += gradient_noise(dimensions, scaled, field) * amplitude;
        total += amplitude;
        level = metal::mix(level, sum / total, octave_weight(octaves, octave));
        amplitude *= octaves.roughness;
        scaled *= octaves.lacunarity;
    }
    return level;
}

inline auto product_folded(const int rank, const float4 point, const rasm_metal_octaves_parameters octaves, const float offset, const float lead, const uint field) -> float {
    float value = 1.0F;
    float amplitude = 1.0F;
    float4 scaled = point;
    for (int octave = 0; octave_weight(octaves, octave) > 0.0F; ++octave) {
        value *= (octave == 0 ? lead : 1.0F) + octave_weight(octaves, octave) * amplitude * (gradient_noise(rank, scaled, field) + offset);
        amplitude *= octaves.roughness;
        scaled *= octaves.lacunarity;
    }
    return value;
}

inline auto hybrid_folded(const int rank, const float4 point, const rasm_metal_octaves_parameters octaves, const float offset, const float gain, const uint field) -> float {
    float value = 0.0F;
    float weight = 1.0F;
    float amplitude = 1.0F;
    float4 scaled = point;
    for (int octave = 0; weight > 0.001F && octave_weight(octaves, octave) > 0.0F; ++octave) {
        const float held = metal::min(weight, 1.0F);
        const float signal = (gradient_noise(rank, scaled, field) + offset) * amplitude;
        value += octave_weight(octaves, octave) * held * signal;
        weight = held * gain * signal;
        amplitude *= octaves.roughness;
        scaled *= octaves.lacunarity;
    }
    return value;
}

inline auto ridged_folded(const int rank, const float4 point, const rasm_metal_octaves_parameters octaves, const float offset, const float gain, const uint field) -> float {
    float signal = 0.0F;
    float value = 0.0F;
    float amplitude = 1.0F;
    float4 scaled = point;
    for (int octave = 0; octave_weight(octaves, octave) >= 1.0F; ++octave) {
        const float ridge = offset - metal::abs(gradient_noise(rank, scaled, field));
        signal = ridge * ridge * (octave == 0 ? 1.0F : metal::clamp(signal * gain, 0.0F, 1.0F));
        value += signal * amplitude;
        amplitude *= octaves.roughness;
        scaled *= octaves.lacunarity;
    }
    return value;
}

inline auto
fractal_folded(const rasm_metal_fractal_code fractal, const int rank, const float4 point, const rasm_metal_octaves_parameters octaves, const float offset, const float gain, const uint field)
    -> float {
    switch (fractal) {
    case rasm_metal_fractal_code_fbm:
        return fbm(rank, point, octaves, field);
    case rasm_metal_fractal_code_multifractal:
        return product_folded(rank, point, octaves, offset, 1.0F, field);
    case rasm_metal_fractal_code_hetero_terrain:
        return product_folded(rank, point, octaves, offset, 0.0F, field);
    case rasm_metal_fractal_code_hybrid_multifractal:
        return hybrid_folded(rank, point, octaves, offset, gain, field);
    case rasm_metal_fractal_code_ridged_multifractal:
        return ridged_folded(rank, point, octaves, offset, gain, field);
    }
}

// --- [VORONOI]

inline auto edge_folded(const int rank, const float4 point, const rasm_metal_octaves_parameters octaves, const float randomness, const uint field) -> Noise_sample {
    const float limit = 0.5F + 0.5F * randomness;
    const float4 active = point * lattice_mask(rank);
    float scale = 1.0F;
    float bound = limit;
    float distance = 8.0F;
    float amplitude = 1.0F;
    float4 site = float4(0.0F);
    for (int octave = 0; amplitude > 0.0F && octave_weight(octaves, octave) > 0.0F; ++octave) {
        const float weight = amplitude * octave_weight(octaves, octave);
        const float4 scaled = active * scale;
        const bool4 finite = metal::isfinite(scaled);
        const Noise_sample edge = edge_distance(rank, metal::select(float4(0.0F), scaled, finite), randomness, field);
        bound = metal::mix(bound, limit / scale, weight);
        distance = metal::mix(distance, metal::min(distance, edge.value / scale), weight);
        site = metal::mix(site, metal::select(active, edge.site / scale, finite), weight);
        amplitude *= octaves.roughness;
        scale *= octaves.lacunarity;
    }
    return Noise_sample{distance / bound, site};
}

inline auto
cell_averaged(const int rank, const float4 point, const rasm_metal_octaves_parameters octaves, const float exponent, const float randomness, const float smoothness, const int span, const uint field)
    -> Noise_sample {
    const float limit = float(span) * (0.5F + 0.5F * randomness);
    const bool logarithmic = rank > 1 && exponent != 1.0F && exponent != 2.0F && exponent != INFINITY;
    const float smooth = 0.5F * smoothness;
    const float width = smooth == 0.0F || rank == 1 ? smooth : metal::exp(metal::log(smooth) - metal::log(float(rank)) / exponent);
    const float site_width = smooth < 1.0F ? smooth / (1.0F + 3.0F * smooth) : 1.0F / (1.0F / smooth + 3.0F);
    const float4 active = point * lattice_mask(rank);
    float total = 0.0F;
    float distance = 0.0F;
    float amplitude = 1.0F;
    float scale = 1.0F;
    float4 site = float4(0.0F);
    for (int octave = 0; amplitude > 0.0F && octave_weight(octaves, octave) > 0.0F; ++octave) {
        const float4 scaled = active * scale;
        const bool4 finite = metal::isfinite(scaled);
        const float4 local = metal::select(float4(0.0F), scaled, finite);
        const Ranked_sites ranked = width == 0.0F ? cell_ranked(rank, local, exponent, randomness, logarithmic, field) : Ranked_sites{};
        const Noise_sample closest = span == 2 ? ranked.second : ranked.first;
        const Noise_sample found = width == 0.0F ? Noise_sample{logarithmic ? metal::exp(closest.value) : closest.value, closest.site}
                                                 : cell_smoothed(rank, local, exponent, randomness, width, site_width, logarithmic, field);
        const float weight = amplitude * octave_weight(octaves, octave);
        total += weight;
        distance = metal::mix(distance, found.value, weight / total);
        site = metal::mix(site, metal::select(active, found.site / scale, finite), weight);
        amplitude *= octaves.roughness;
        scale *= octaves.lacunarity;
    }
    return Noise_sample{distance / limit, site};
}

inline auto voronoi_sample(const rasm_metal_voronoi_feature_code feature,
                           const int rank,
                           const float4 point,
                           const rasm_metal_octaves_parameters octaves,
                           const float exponent,
                           const float randomness,
                           const float smoothness,
                           const uint field) -> Noise_sample {
    switch (feature) {
    case rasm_metal_voronoi_feature_code_f1:
        return cell_averaged(rank, point, octaves, exponent, randomness, smoothness, 1, field);
    case rasm_metal_voronoi_feature_code_f2:
        return cell_averaged(rank, point, octaves, exponent, randomness, 0.0F, 2, field);
    case rasm_metal_voronoi_feature_code_distance_to_edge:
        return edge_folded(rank, point, octaves, randomness, field);
    case rasm_metal_voronoi_feature_code_n_sphere_radius:
        return sphere_radius(rank, point, randomness, field);
    }
}

// --- [WAVES]

inline auto wave_level(const rasm_metal_wave_profile_code profile, const float periods) -> float {
    switch (profile) {
    case rasm_metal_wave_profile_code_sine:
        return 0.5F - 0.5F * metal::cospi(2.0F * (periods - metal::rint(periods)));
    case rasm_metal_wave_profile_code_saw:
        return periods - metal::floor(periods);
    case rasm_metal_wave_profile_code_triangle:
        return 2.0F * metal::abs(periods - metal::rint(periods));
    case rasm_metal_wave_profile_code_square:
        return metal::floor(2.0F * (periods - metal::floor(periods)));
    }
}

inline auto wave_periods(const rasm_metal_wave_type_code type, const float4 point) -> float {
    switch (type) {
    case rasm_metal_wave_type_code_bands:
        return point.x;
    case rasm_metal_wave_type_code_rings:
        return metal::length(point.xy);
    }
}

inline auto wave_sample(const rasm_metal_wave_profile_code profile,
                        const int dimensions,
                        const float periods,
                        const float4 point,
                        const float distortion,
                        const rasm_metal_octaves_parameters octaves,
                        const float detail_scale,
                        const uint field) -> float {
    return wave_level(profile, distortion == 0.0F ? periods : periods + distortion * fbm(dimensions, point * (2.0F * M_PI_F / 20.0F * detail_scale), octaves, branch(field, 0U)) / (2.0F * M_PI_F));
}

// --- [SOURCES]

inline auto basis_sample(const rasm_metal_noise_source_parameters source, const float4 point, const uint field) -> Noise_sample {
    switch (source.basis) {
    case rasm_metal_noise_basis_code_perlin: {
        const rasm_metal_fractal_code fractal = static_cast<rasm_metal_fractal_code>(source.variant);
        const float folded =
            fractal_folded(fractal, source.dimensions, noise_distorted(source.dimensions, point, source.distortion, branch(field, 0U)), source.octaves, source.first, source.second, branch(field, 1U));
        return Noise_sample{fractal == rasm_metal_fractal_code_fbm ? 0.5F + 0.5F * folded : folded, point};
    }
    case rasm_metal_noise_basis_code_voronoi:
        return voronoi_sample(static_cast<rasm_metal_voronoi_feature_code>(source.variant), source.dimensions, point, source.octaves, source.first, source.second, source.third, field);
    case rasm_metal_noise_basis_code_gabor:
        return Noise_sample{0.5F + 0.5F * gabor(source.dimensions, point, source.first, source.second, source.third, field).y, point};
    case rasm_metal_noise_basis_code_magic: {
        const float3 turned = magic_sample(point.xyz, int(source.variant), source.distortion);
        return Noise_sample{(turned.x + turned.y + turned.z) / 3.0F, point};
    }
    case rasm_metal_noise_basis_code_wave: {
        const float travel = wave_periods(static_cast<rasm_metal_wave_type_code>(source.variant), point);
        const float phase = (travel - metal::rint(travel)) - (point.z - metal::rint(point.z)) + source.first / (2.0F * M_PI_F);
        return Noise_sample{wave_sample(source.profile, source.dimensions, phase, float4(point.xy, 0.0F, 0.0F), source.distortion, source.octaves, source.second, field), point};
    }
    case rasm_metal_noise_basis_code_white:
        return Noise_sample{white(source.dimensions, point, field).x, point};
    }
}

inline auto noise_sample(const rasm_metal_noise_source_parameters source, const float4 point, const uint field) -> Noise_sample {
    const bool wave = source.basis == rasm_metal_noise_basis_code_wave;
    const bool bands = wave && source.variant == rasm_metal_wave_type_code_bands && source.distortion == 0.0F;
    const float4 origin = float4(bands ? 0.0F : source.drift_x, source.drift_y, 0.0F, 0.0F);
    const float4 phase = float4(bands ? -source.drift_x : 0.0F, 0.0F, source.evolution, 0.0F);
    const float4 site = (point - origin) / float4(source.scale_x, source.scale_y, source.scale_x, 1.0F) + phase;
    if (!wave) {
        return basis_sample(source, site, field);
    }
    const float travel = bands ? metal::fmod(point.x, source.scale_x) / source.scale_x - source.drift_x : site.x;
    const float evolution = metal::fmod(point.z, source.scale_x) / source.scale_x + source.evolution;
    return Noise_sample{basis_sample(source, float4(travel, site.y, evolution, site.w), field).value, site};
}
#endif
