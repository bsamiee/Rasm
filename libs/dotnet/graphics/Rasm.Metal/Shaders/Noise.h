#pragma once

#include <Hash.h>
#include <ShaderTypes.h>

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum NoiseBasisCode {
    NoiseBasisCodePerlin,
    NoiseBasisCodeVoronoi,
    NoiseBasisCodeGabor,
    NoiseBasisCodeMagic,
    NoiseBasisCodeWave,
    NoiseBasisCodeWhite,
} NoiseBasisCode;

typedef enum FractalCode {
    FractalCodeFbm,
    FractalCodeMultifractal,
    FractalCodeHeteroTerrain,
    FractalCodeHybridMultifractal,
    FractalCodeRidgedMultifractal,
} FractalCode;

typedef enum VoronoiFeatureCode {
    VoronoiFeatureCodeF1,
    VoronoiFeatureCodeF2,
    VoronoiFeatureCodeDistanceToEdge,
    VoronoiFeatureCodeNSphereRadius,
} VoronoiFeatureCode;

typedef enum WaveFormCode {
    WaveFormCodeBands,
    WaveFormCodeRings,
} WaveFormCode;

typedef enum WaveProfileCode {
    WaveProfileCodeSine,
    WaveProfileCodeSaw,
    WaveProfileCodeTriangle,
    WaveProfileCodeSquare,
} WaveProfileCode;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct OctavesTerms {
    float Detail;
    float Roughness;
    float Lacunarity;
} OctavesTerms;

typedef struct NoiseSourceTerms {
    float ScaleX;
    float ScaleY;
    float DriftX;
    float DriftY;
    float Evolution;
    OctavesTerms Octaves;
    float Distortion;
    float First;
    float Second;
    float Third;
    NoiseBasisCode Basis;
    int32_t Dimensions;
    uint32_t Variant;
    WaveProfileCode Profile;
} NoiseSourceTerms;

typedef struct NoiseTerms {
    NoiseSourceTerms Source;
    packed_float3x2 Frame;
    SeedTerms Seed;
} NoiseTerms;

typedef struct NormalsTerms {
    SeedTerms Seed;
    uint32_t HasLines;
    int32_t Lines;
} NormalsTerms;

typedef struct TiledTerms {
    TableTexture Tile;
    packed_float3x2 Frame;
    uint32_t HasSeed;
    SeedTerms Seed;
} TiledTerms;

#ifdef __METAL_VERSION__
struct NoiseSample {
    float Value;
    float4 Site;
};

struct RankedSites {
    NoiseSample First;
    NoiseSample Second;
};

struct LatticePoint {
    int4 Cell;
    float4 Local;
};

struct ClosestSite {
    float4 Offset;
    float4 Site;
};

struct LatticeSamples {
    int Dimensions;
    uint Field;
};

struct CellEdges {
    int Dimensions;
    float Randomness;
    uint Field;
};

struct ConstantSample {
    float Value;
};
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
// --- [LATTICES]

inline auto lattice_mask(const int rank) -> float4 { return metal::clamp(float4(rank) - float4(0.0f, 1.0f, 2.0f, 3.0f), 0.0f, 1.0f); }

inline auto lattice_count(const int rank, const int span) -> int { return rank == 1 ? span : rank == 2 ? span * span : rank == 3 ? span * span * span : span * span * span * span; }

inline auto lattice_offset(const int index, const int rank, const int low, const int span) -> float4 {
    return metal::select(float4(0.0f), float4(int4(index) / int4(1, span, span * span, span * span * span) % span + low), int4(0, 1, 2, 3) < rank);
}

inline auto lattice_split(const float4 point) -> LatticePoint {
    const float4 whole = metal::floor(point);
    return LatticePoint{int4(whole), point - whole};
}

inline auto lattice_at(const int4 cell, const float4 local) -> float4 { return float4(cell) + local; }

inline auto noise_bound(const float magnitude, const int operations) -> float {
    const float roundoff = float(operations) / 16777216.0f;
    return metal::nextafter(metal::fma(magnitude, roundoff / (1.0f - roundoff), magnitude), INFINITY);
}

// --- [GRADIENTS]

inline auto bit_flipped(const uint word, const uint bit, const float value) -> float { return (word & bit) != 0u ? -value : value; }

inline auto gradient_slope(const int rank, const uint word, const float4 offset) -> float {
    const uint h = word >> (rank == 2 ? 29u : rank == 4 ? 27u : 28u);
    return rank == 1   ? float(1u + (h & 7u)) * bit_flipped(h, 8u, offset.x)
           : rank == 2 ? bit_flipped(h, 1u, h < 4u ? offset.x : offset.y) + bit_flipped(h, 2u, 2.0f) * (h < 4u ? offset.y : offset.x)
           : rank == 3 ? bit_flipped(h, 1u, h < 8u ? offset.x : offset.y)
                             + bit_flipped(h,
                                           2u,
                                           h < 4u                 ? offset.y
                                           : h == 12u || h == 14u ? offset.x
                                                                  : offset.z)
                       : bit_flipped(h, 1u, h < 24u ? offset.x : offset.y) + bit_flipped(h, 2u, h < 16u ? offset.y : offset.z) + bit_flipped(h, 4u, h < 8u ? offset.z : offset.w);
}

inline auto lattice_scale(const int rank) -> float { return rank == 1 ? 0.25f : rank == 2 ? 0.6616f : rank == 3 ? 0.982f : 0.8344f; }

inline auto gradient_bound(const int rank) -> float {
    float peak = 0.0f;
    for (uint top = 0u; top < 32u; ++top) {
        for (int index = 0; index < lattice_count(rank, 2); ++index) {
            peak = metal::max(peak, metal::abs(gradient_slope(rank, top << 27u, (2.0f * lattice_offset(index, rank, 0, 2) - 1.0f) * lattice_mask(rank))));
        }
    }
    return noise_bound(lattice_scale(rank) * peak, rank + lattice_count(rank, 2) + 4);
}

inline constexpr auto gradient_repeat() -> float { return 100000.0f; }

inline auto gradient_noise(const int rank, const float4 point, const uint field) -> float {
    const LatticePoint lattice = lattice_split((point - gradient_repeat() * metal::trunc(point / gradient_repeat())
                                                + metal::select(float4(0.0f), float4(0.5f), metal::abs(point) >= 10.0f * gradient_repeat()) + 100.0f * (1.0f + uniforms(int4(0), field)))
                                               * lattice_mask(rank));
    const float4 fade = lattice.Local * lattice.Local * lattice.Local * (lattice.Local * (6.0f * lattice.Local - 15.0f) + 10.0f);
    const int corners = lattice_count(rank, 2);
    float level = 0.0f;
    for (int index = 0; index < corners; ++index) {
        const float4 corner = lattice_offset(index, rank, 0, 2);
        const float4 weights = metal::select(1.0f - fade, fade, corner > 0.0f);
        level += weights.x * weights.y * weights.z * weights.w * gradient_slope(rank, hashed(lattice.Cell + int4(corner), field).x, lattice.Local - corner);
    }
    return lattice_scale(rank) * level;
}

inline auto noise_distorted(const int rank, const float4 point, const float distortion, const uint field) -> float4 {
    float4 moved = float4(0.0f);
    for (int axis = 0; axis < (distortion == 0.0f ? 0 : rank); ++axis) {
        moved[axis] = distortion * gradient_noise(rank, point, branch(field, uint(axis)));
    }
    return point + moved;
}

inline auto white(const int dimensions, const float4 point, const uint field) -> float4 { return uniforms(lattice_split(point * lattice_mask(dimensions)).Cell, field); }

// --- [CELLS]

inline auto cell_length(const float4 delta, const float exponent) -> float {
    const float4 magnitude = metal::abs(delta);
    return exponent == 1.0f       ? magnitude.x + magnitude.y + magnitude.z + magnitude.w
           : exponent == 2.0f     ? metal::length(magnitude)
           : exponent == INFINITY ? metal::max(metal::max(magnitude.x, magnitude.y), metal::max(magnitude.z, magnitude.w))
                                  : metal::pow(metal::exp(exponent * metal::log(magnitude.x)) + metal::exp(exponent * metal::log(magnitude.y)) + metal::exp(exponent * metal::log(magnitude.z))
                                                   + metal::exp(exponent * metal::log(magnitude.w)),
                                               1.0f / exponent);
}

inline auto cell_site(const int4 cell, const float4 offset, const int rank, const float randomness, const uint field) -> float4 {
    return offset + uniforms(cell + int4(offset), field) * lattice_mask(rank) * randomness;
}

inline auto cell_ranked(const int rank, const float4 point, const float exponent, const float randomness, const uint field) -> RankedSites {
    const LatticePoint lattice = lattice_split(point * lattice_mask(rank));
    const int count = lattice_count(rank, 3);
    RankedSites nearest = RankedSites{NoiseSample{FLT_MAX, float4(0.0f)}, NoiseSample{FLT_MAX, float4(0.0f)}};
    for (int index = 0; index < count; ++index) {
        const float4 site = cell_site(lattice.Cell, lattice_offset(index, rank, -1, 3), rank, randomness, field);
        const float distance = cell_length(site - lattice.Local, exponent);
        nearest = distance < nearest.First.Value    ? RankedSites{NoiseSample{distance, site}, nearest.First}
                  : distance < nearest.Second.Value ? RankedSites{nearest.First, NoiseSample{distance, site}}
                                                    : nearest;
    }
    return RankedSites{NoiseSample{nearest.First.Value, lattice_at(lattice.Cell, nearest.First.Site)}, NoiseSample{nearest.Second.Value, lattice_at(lattice.Cell, nearest.Second.Site)}};
}

inline auto cell_smoothed(const int rank, const float4 point, const float exponent, const float randomness, const float smoothness, const uint field) -> NoiseSample {
    const LatticePoint lattice = lattice_split(point * lattice_mask(rank));
    const int count = lattice_count(rank, 5);
    NoiseSample blended = NoiseSample{0.0f, float4(0.0f)};
    for (int index = 0; index < count; ++index) {
        const float4 next = cell_site(lattice.Cell, lattice_offset(index, rank, -2, 5), rank, randomness, field);
        const float reach = cell_length(next - lattice.Local, exponent);
        const float blend = index == 0 ? 1.0f : metal::smoothstep(0.0f, 1.0f, 0.5f + 0.5f * (blended.Value - reach) / smoothness);
        const float correction = smoothness * blend * (1.0f - blend);
        blended = NoiseSample{metal::mix(blended.Value, reach, blend) - correction, metal::mix(blended.Site, next, blend) - correction / (1.0f + 3.0f * smoothness) * lattice_mask(rank)};
    }
    return NoiseSample{blended.Value, lattice_at(lattice.Cell, blended.Site)};
}

inline auto closest_site(const LatticePoint lattice, const int rank, const float randomness, const uint field) -> ClosestSite {
    const int count = lattice_count(rank, 3);
    ClosestSite closest = ClosestSite{float4(0.0f), float4(FLT_MAX)};
    for (int index = 0; index < count; ++index) {
        const float4 offset = lattice_offset(index, rank, -1, 3);
        const float4 site = cell_site(lattice.Cell, offset, rank, randomness, field);
        closest = metal::distance_squared(site, lattice.Local) < metal::distance_squared(closest.Site, lattice.Local) ? ClosestSite{offset, site} : closest;
    }
    return closest;
}

inline auto edge_distance(const int rank, const float4 point, const float randomness, const uint field) -> NoiseSample {
    const LatticePoint lattice = lattice_split(point * lattice_mask(rank));
    const float4 closest = closest_site(lattice, rank, randomness, field).Site;
    const int count = lattice_count(rank, 3);
    float edge = FLT_MAX;
    for (int index = 0; index < count; ++index) {
        const float4 toward = cell_site(lattice.Cell, lattice_offset(index, rank, -1, 3), rank, randomness, field);
        edge = metal::distance_squared(toward, closest) > 0.0001f ? metal::min(edge, metal::dot((closest + toward) / 2.0f - lattice.Local, metal::normalize(toward - closest))) : edge;
    }
    return NoiseSample{edge, lattice_at(lattice.Cell, closest)};
}

inline auto sphere_radius(const int rank, const float4 point, const float randomness, const uint field) -> NoiseSample {
    const LatticePoint lattice = lattice_split(point * lattice_mask(rank));
    const ClosestSite closest = closest_site(lattice, rank, randomness, field);
    const int count = lattice_count(rank, 3);
    float gap = FLT_MAX;
    for (int index = 0; index < count; ++index) {
        const float4 step = lattice_offset(index, rank, -1, 3);
        gap = metal::all(step == 0.0f) ? gap : metal::min(gap, metal::distance(cell_site(lattice.Cell, closest.Offset + step, rank, randomness, field), closest.Site));
    }
    return NoiseSample{gap / 2.0f, lattice_at(lattice.Cell, closest.Site)};
}

inline auto cell_bound(const int rank, const float exponent, const float randomness, const float smoothness, const int span) -> float {
    const bool smooth = smoothness != 0.0f;
    const int count = lattice_count(rank, smooth ? 5 : 3);
    float first = INFINITY;
    float second = INFINITY;
    float largest = -INFINITY;
    for (int index = 0; index < count; ++index) {
        const float4 offset = lattice_offset(index, rank, smooth ? -2 : -1, smooth ? 5 : 3);
        const float distance = cell_length(metal::max(metal::abs(offset - lattice_mask(rank)), metal::abs(offset + randomness * lattice_mask(rank))), exponent);
        second = distance < first ? first : metal::min(second, distance);
        first = metal::min(first, distance);
        largest = metal::max(largest, distance);
    }
    const float peak = smooth ? noise_bound(largest + smoothness / 2.0f * float(count) / 4.0f, 8 * count) : span == 1 ? first : second;
    return peak / (float(span) * cell_length((0.5f + 0.5f * randomness) * lattice_mask(rank), exponent));
}

// --- [GABOR]

inline constexpr auto gabor_impulses() -> uint { return 8u; }

inline auto gabor_normalization(const int rank) -> float { return 6.0f * metal::sqrt(float(gabor_impulses()) * 0.5f * metal::exp2(-1.0f - float(rank) / 2.0f)); }

inline auto gabor_bound(const int dimensions) -> float {
    const int rank = metal::clamp(dimensions, 2, 3);
    return float(gabor_impulses() * uint(lattice_count(rank, 3))) / gabor_normalization(rank);
}

inline auto gabor_orient(const int rank, const float angle, const float isotropy, const float4 draw) -> float4 {
    const float turn = angle + (draw.x - 0.5f) * M_PI_F * isotropy;
    const float inclination = M_PI_F / 2.0f + draw.x * M_PI_F * isotropy;
    const float azimuth = angle + draw.y * M_PI_F * isotropy;
    return rank == 2 ? float4(metal::cos(turn), metal::sin(turn), 0.0f, 0.0f)
                     : float4(metal::sin(inclination) * metal::cos(azimuth), metal::sin(inclination) * metal::sin(azimuth), metal::cos(inclination), 0.0f);
}

inline auto gabor(const int dimensions, const float4 point, const float frequency, const float anisotropy, const float orientation, const uint field) -> float2 {
    const int rank = metal::clamp(dimensions, 2, 3);
    const float4 shape = lattice_mask(rank);
    const LatticePoint lattice = lattice_split(point * lattice_mask(dimensions) * shape);
    const int count = lattice_count(rank, 3);
    float2 phasor = float2(0.0f);
    for (uint impulse = 0u; impulse < gabor_impulses(); ++impulse) {
        const uint centers = branch(field, 2u * impulse);
        const uint turns = branch(field, 2u * impulse + 1u);
        for (int index = 0; index < count; ++index) {
            const float4 neighbor = lattice_offset(index, rank, -1, 3);
            const int4 cell = lattice.Cell + int4(neighbor);
            const float4 center = uniforms(cell, centers);
            const float4 reach = lattice.Local - neighbor - center * shape;
            const float spread = metal::length_squared(reach);
            const float phase = 2.0f * M_PI_F * frequency * metal::dot(reach, gabor_orient(rank, orientation, 1.0f - anisotropy, uniforms(cell, turns)));
            phasor += metal::copysign(metal::exp(-M_PI_F * spread) * (0.5f + 0.5f * metal::cos(M_PI_F * spread)), center.w - 0.5f)
                      * (spread < 1.0f ? float2(metal::cos(phase), metal::sin(phase)) : float2(0.0f));
        }
    }
    return phasor / gabor_normalization(rank);
}

// --- [MAGIC]

inline auto magic_centered(const float3 turned, const float distortion) -> float3 { return 0.5f - (distortion == 0.0f ? turned : turned / (2.0f * distortion)); }

inline auto magic_turned(const float3 turned, const int depth, const int row, const int axis, const float3 coefficients, const float gain, const bool cosine, const float distortion) -> float3 {
    const float angle = metal::dot(coefficients, turned);
    return row < depth ? metal::select(turned, float3(gain * (cosine ? metal::cos(angle) : metal::sin(angle)) * distortion), int3(0, 1, 2) == axis) : turned;
}

inline auto magic_sample(const float3 point, const int depth, const float distortion) -> float3 {
    const float3 wrapped = point - 2.0f * M_PI_F * metal::floor(point / (2.0f * M_PI_F));
    const float3 seed =
        float3(metal::sin((wrapped.x + wrapped.y + wrapped.z) * 5.0f), metal::cos((-wrapped.x + wrapped.y - wrapped.z) * 5.0f), -metal::cos((-wrapped.x - wrapped.y + wrapped.z) * 5.0f))
        * (depth == 0 ? 1.0f : distortion);
    const float3 first = magic_turned(seed, depth, 0, 1, float3(1.0f, -1.0f, 1.0f), -1.0f, true, distortion);
    const float3 second = magic_turned(first, depth, 1, 0, float3(1.0f, -1.0f, -1.0f), 1.0f, true, distortion);
    const float3 third = magic_turned(second, depth, 2, 2, float3(-1.0f, -1.0f, -1.0f), 1.0f, false, distortion);
    const float3 fourth = magic_turned(third, depth, 3, 0, float3(-1.0f, 1.0f, -1.0f), -1.0f, true, distortion);
    const float3 fifth = magic_turned(fourth, depth, 4, 1, float3(-1.0f, 1.0f, 1.0f), -1.0f, false, distortion);
    const float3 sixth = magic_turned(fifth, depth, 5, 1, float3(-1.0f, 1.0f, 1.0f), -1.0f, true, distortion);
    const float3 seventh = magic_turned(sixth, depth, 6, 0, float3(1.0f, 1.0f, 1.0f), 1.0f, true, distortion);
    const float3 eighth = magic_turned(seventh, depth, 7, 2, float3(1.0f, 1.0f, -1.0f), 1.0f, false, distortion);
    const float3 ninth = magic_turned(eighth, depth, 8, 0, float3(-1.0f, -1.0f, 1.0f), -1.0f, true, distortion);
    return magic_centered(magic_turned(ninth, depth, 9, 1, float3(1.0f, -1.0f, 1.0f), -1.0f, false, distortion), distortion);
}

inline auto magic_range(const int depth, const float distortion) -> float2 {
    const float3 centered = magic_centered(float3(depth == 0 ? 1.0f : metal::abs(distortion)), distortion);
    const float first = (centered.x + centered.y + centered.z) / 3.0f;
    return float2(metal::min(first, 1.0f - first), metal::max(first, 1.0f - first));
}

// --- [FRACTALS]

inline auto octave_weight(const OctavesTerms octaves, const int octave) -> float { return metal::min(1.0f, octaves.Detail - float(octave - 1)); }

inline auto octave_sample(const LatticeSamples samples, const float4 point) -> float { return gradient_noise(samples.Dimensions, point, samples.Field); }

inline auto octave_sample(const ConstantSample sample, const float4) -> float { return sample.Value; }

template <typename Samples>
inline auto fbm_folded(const float4 point, const OctavesTerms octaves, const Samples samples) -> float {
    float sum = 0.0f;
    float total = 0.0f;
    float level = 0.0f;
    float amplitude = 1.0f;
    float4 scaled = point;
    for (int octave = 0; octave_weight(octaves, octave) > 0.0f; ++octave) {
        sum += octave_sample(samples, scaled) * amplitude;
        total += amplitude;
        level = metal::mix(level, sum / total, octave_weight(octaves, octave));
        amplitude *= octaves.Roughness;
        scaled *= octaves.Lacunarity;
    }
    return level;
}

template <typename Samples>
inline auto product_folded(const float4 point, const OctavesTerms octaves, const float offset, const float lead, const Samples samples) -> float {
    float value = 1.0f;
    float amplitude = 1.0f;
    float4 scaled = point;
    for (int octave = 0; octave_weight(octaves, octave) > 0.0f; ++octave) {
        value *= (octave == 0 ? lead : 1.0f) + octave_weight(octaves, octave) * amplitude * (octave_sample(samples, scaled) + offset);
        amplitude *= octaves.Roughness;
        scaled *= octaves.Lacunarity;
    }
    return value;
}

template <typename Samples>
inline auto hybrid_folded(const float4 point, const OctavesTerms octaves, const float offset, const float gain, const Samples samples) -> float {
    float value = 0.0f;
    float weight = 1.0f;
    float amplitude = 1.0f;
    float4 scaled = point;
    for (int octave = 0; weight > 0.001f && octave_weight(octaves, octave) > 0.0f; ++octave) {
        const float held = metal::min(weight, 1.0f);
        const float signal = (octave_sample(samples, scaled) + offset) * amplitude;
        value += octave_weight(octaves, octave) * held * signal;
        weight = held * gain * signal;
        amplitude *= octaves.Roughness;
        scaled *= octaves.Lacunarity;
    }
    return value;
}

template <typename Samples>
inline auto ridged_folded(const float4 point, const OctavesTerms octaves, const float offset, const float gain, const Samples samples) -> float {
    float signal = 0.0f;
    float value = 0.0f;
    float amplitude = 1.0f;
    float4 scaled = point;
    for (int octave = 0; octave_weight(octaves, octave) >= 1.0f; ++octave) {
        const float ridge = offset - metal::abs(octave_sample(samples, scaled));
        signal = ridge * ridge * (octave == 0 ? 1.0f : metal::clamp(signal * gain, 0.0f, 1.0f));
        value += signal * amplitude;
        amplitude *= octaves.Roughness;
        scaled *= octaves.Lacunarity;
    }
    return value;
}

template <typename Samples>
inline auto fractal_folded(const FractalCode fractal, const float4 point, const OctavesTerms octaves, const float offset, const float gain, const Samples samples) -> float {
    switch (fractal) {
    case FractalCodeFbm:
        return fbm_folded(point, octaves, samples);
    case FractalCodeMultifractal:
        return product_folded(point, octaves, offset, 1.0f, samples);
    case FractalCodeHeteroTerrain:
        return product_folded(point, octaves, offset, 0.0f, samples);
    case FractalCodeHybridMultifractal:
        return hybrid_folded(point, octaves, offset, gain, samples);
    case FractalCodeRidgedMultifractal:
        return ridged_folded(point, octaves, offset, gain, samples);
    }
}

inline auto fractal_bound(const FractalCode fractal, const int rank, const OctavesTerms octaves, const float offset, const float gain) -> float {
    return fractal_folded(fractal, float4(0.0f), octaves, 0.0f, gain, ConstantSample{fractal == FractalCodeFbm ? gradient_bound(rank) : gradient_bound(rank) + metal::abs(offset)});
}

inline auto fbm(const int dimensions, const float4 point, const OctavesTerms octaves, const uint field) -> float { return fbm_folded(point, octaves, LatticeSamples{dimensions, field}); }

// --- [VORONOI]

inline auto edge_octave(const CellEdges edges, const float4 point) -> NoiseSample { return edge_distance(edges.Dimensions, point, edges.Randomness, edges.Field); }

inline auto edge_octave(const ConstantSample sample, const float4) -> NoiseSample { return NoiseSample{sample.Value, float4(0.0f)}; }

template <typename Samples>
inline auto edge_folded(const float4 point, const OctavesTerms octaves, const float randomness, const Samples samples) -> NoiseSample {
    const float limit = 0.5f + 0.5f * randomness;
    float scale = 1.0f;
    float bound = limit;
    float distance = 8.0f;
    float amplitude = 1.0f;
    float4 site = float4(0.0f);
    for (int octave = 0; amplitude > 0.0f && octave_weight(octaves, octave) > 0.0f; ++octave) {
        const float weight = amplitude * octave_weight(octaves, octave);
        const NoiseSample edge = edge_octave(samples, point * scale);
        bound = metal::mix(bound, limit / scale, weight);
        distance = metal::mix(distance, metal::min(distance, edge.Value / scale), weight);
        site = metal::mix(site, edge.Site / scale, weight);
        amplitude *= octaves.Roughness;
        scale *= octaves.Lacunarity;
    }
    return NoiseSample{distance / bound, site};
}

inline auto cell_averaged(const int rank, const float4 point, const OctavesTerms octaves, const float exponent, const float randomness, const float smoothness, const int span, const uint field)
    -> NoiseSample {
    const float limit = float(span) * cell_length((0.5f + 0.5f * randomness) * lattice_mask(rank), exponent);
    float total = 0.0f;
    float distance = 0.0f;
    float amplitude = 1.0f;
    float scale = 1.0f;
    float4 site = float4(0.0f);
    for (int octave = 0; amplitude > 0.0f && octave_weight(octaves, octave) > 0.0f; ++octave) {
        const float4 scaled = point * scale;
        const NoiseSample found = span == 2            ? cell_ranked(rank, scaled, exponent, randomness, field).Second
                                  : smoothness == 0.0f ? cell_ranked(rank, scaled, exponent, randomness, field).First
                                                       : cell_smoothed(rank, scaled, exponent, randomness, smoothness / 2.0f, field);
        const float weight = amplitude * octave_weight(octaves, octave);
        total += weight;
        distance += found.Value * weight;
        site = metal::mix(site, found.Site / scale, weight);
        amplitude *= octaves.Roughness;
        scale *= octaves.Lacunarity;
    }
    return NoiseSample{distance / (total * limit), site};
}

inline auto
voronoi_sample(const VoronoiFeatureCode feature, const int rank, const float4 point, const OctavesTerms octaves, const float exponent, const float randomness, const float smoothness, const uint field)
    -> NoiseSample {
    switch (feature) {
    case VoronoiFeatureCodeF1:
        return cell_averaged(rank, point, octaves, exponent, randomness, smoothness, 1, field);
    case VoronoiFeatureCodeF2:
        return cell_averaged(rank, point, octaves, exponent, randomness, 0.0f, 2, field);
    case VoronoiFeatureCodeDistanceToEdge:
        return edge_folded(point, octaves, randomness, CellEdges{rank, randomness, field});
    case VoronoiFeatureCodeNSphereRadius:
        return sphere_radius(rank, point, randomness, field);
    }
}

inline auto voronoi_range(const VoronoiFeatureCode feature, const int rank, const OctavesTerms octaves, const float exponent, const float randomness, const float smoothness) -> float2 {
    switch (feature) {
    case VoronoiFeatureCodeF1:
        return float2(0.0f, cell_bound(rank, exponent, randomness, smoothness, 1));
    case VoronoiFeatureCodeF2:
        return float2(0.0f, cell_bound(rank, exponent, randomness, 0.0f, 2));
    case VoronoiFeatureCodeDistanceToEdge: {
        const float bound = noise_bound(2.0f * float(rank), 3 * rank + 1);
        return float2(edge_folded(float4(0.0f), octaves, randomness, ConstantSample{-bound}).Value, edge_folded(float4(0.0f), octaves, randomness, ConstantSample{bound}).Value);
    }
    case VoronoiFeatureCodeNSphereRadius:
        return float2(0.0f, noise_bound(0.5f * metal::length(float4(1.0f + randomness, randomness, randomness, randomness) * lattice_mask(rank)), 2 * rank + 4));
    }
}

// --- [WAVES]

inline auto wave_level(const WaveProfileCode profile, const float periods) -> float {
    switch (profile) {
    case WaveProfileCodeSine:
        return 0.5f - 0.5f * metal::cospi(2.0f * periods);
    case WaveProfileCodeSaw:
        return periods - metal::floor(periods);
    case WaveProfileCodeTriangle:
        return 2.0f * metal::abs(periods - metal::floor(periods + 0.5f));
    case WaveProfileCodeSquare:
        return metal::floor(2.0f * (periods - metal::floor(periods)));
    }
}

inline auto wave_periods(const WaveFormCode form, const float4 point) -> float {
    switch (form) {
    case WaveFormCodeBands:
        return point.x;
    case WaveFormCodeRings:
        return metal::length(point.xy);
    }
}

inline auto wave_sample(
    const WaveProfileCode profile, const int dimensions, const float periods, const float4 point, const float distortion, const OctavesTerms octaves, const float detail_scale, const uint field)
    -> float {
    return wave_level(profile, distortion == 0.0f ? periods : periods + distortion * fbm(dimensions, point * (2.0f * M_PI_F / 20.0f * detail_scale), octaves, branch(field, 0u)) / (2.0f * M_PI_F));
}

// --- [SOURCES]

inline auto basis_sample(const NoiseSourceTerms source, const float4 point, const uint field) -> NoiseSample {
    switch (source.Basis) {
    case NoiseBasisCodePerlin: {
        const FractalCode fractal = static_cast<FractalCode>(source.Variant);
        const float folded = fractal_folded(fractal,
                                            noise_distorted(source.Dimensions, point, source.Distortion, branch(field, 0u)),
                                            source.Octaves,
                                            source.First,
                                            source.Second,
                                            LatticeSamples{source.Dimensions, branch(field, 1u)});
        return NoiseSample{fractal == FractalCodeFbm ? 0.5f + 0.5f * folded : folded, point};
    }
    case NoiseBasisCodeVoronoi:
        return voronoi_sample(static_cast<VoronoiFeatureCode>(source.Variant), source.Dimensions, point, source.Octaves, source.First, source.Second, source.Third, field);
    case NoiseBasisCodeGabor:
        return NoiseSample{0.5f + 0.5f * gabor(source.Dimensions, point, source.First, source.Second, source.Third, field).y, point};
    case NoiseBasisCodeMagic: {
        const float3 turned = magic_sample(point.xyz, int(source.Variant), source.Distortion);
        return NoiseSample{(turned.x + turned.y + turned.z) / 3.0f, point};
    }
    case NoiseBasisCodeWave:
        return NoiseSample{wave_sample(source.Profile,
                                       source.Dimensions,
                                       wave_periods(static_cast<WaveFormCode>(source.Variant), point) - point.z + source.First / (2.0f * M_PI_F),
                                       float4(point.xy, 0.0f, 0.0f),
                                       source.Distortion,
                                       source.Octaves,
                                       source.Second,
                                       field),
                           point};
    case NoiseBasisCodeWhite:
        return NoiseSample{white(source.Dimensions, point, field).x, point};
    }
}

inline auto noise_sample(const NoiseSourceTerms source, const float4 point, const uint field) -> NoiseSample {
    return basis_sample(
        source, (point - float4(source.DriftX, source.DriftY, 0.0f, 0.0f)) / float4(source.ScaleX, source.ScaleY, source.ScaleX, 1.0f) + float4(0.0f, 0.0f, source.Evolution, 0.0f), field);
}

inline auto noise_range(const NoiseSourceTerms source) -> float2 {
    switch (source.Basis) {
    case NoiseBasisCodePerlin: {
        const FractalCode fractal = static_cast<FractalCode>(source.Variant);
        const float bound = fractal_bound(fractal, source.Dimensions, source.Octaves, source.First, source.Second);
        return fractal == FractalCodeFbm ? float2(0.5f - 0.5f * bound, 0.5f + 0.5f * bound) : fractal == FractalCodeRidgedMultifractal ? float2(0.0f, bound) : float2(-bound, bound);
    }
    case NoiseBasisCodeVoronoi:
        return voronoi_range(static_cast<VoronoiFeatureCode>(source.Variant), source.Dimensions, source.Octaves, source.First, source.Second, source.Third);
    case NoiseBasisCodeGabor:
        return float2(0.5f - 0.5f * gabor_bound(source.Dimensions), 0.5f + 0.5f * gabor_bound(source.Dimensions));
    case NoiseBasisCodeMagic:
        return magic_range(int(source.Variant), source.Distortion);
    case NoiseBasisCodeWave:
    case NoiseBasisCodeWhite:
        return float2(0.0f, 1.0f);
    }
}
#endif
