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
struct Noise_sample {
    float value;
    float4 site;
};

struct Ranked_sites {
    Noise_sample first;
    Noise_sample second;
};

struct Cell_lattice {
    Lattice_point point;
    int rank;
    float randomness;
    uint field;

    auto site(const float4 offset) const -> float4 {
        return randomness == 0.0F ? offset : offset + ranked(unit_draws(lattice_neighbor(point.cell, offset), field) * randomness, rank);
    }

    template <typename T, typename Step>
    auto outside(const float4 center, const float window, const float4 scanned, const T initial, const Step step) const -> T {
        const float radius = metal::nextafter(window, INFINITY);
        const int4 first = int4(ranked(metal::ceil(center - radius - randomness), rank));
        const int4 last = int4(ranked(metal::floor(center + radius), rank));
        const int4 size = last - first + 1;
        const int4 stride(1, size.x, size.x * size.y, size.x * size.y * size.z);
        const auto visited = [&](const uint index, const T held) {
            const float4 offset = float4(first + int4(int(index)) / stride % size);
            return metal::any(metal::abs(offset - scanned) > 1.0F) ? step(held, offset) : held;
        };
        return metal::all(first <= last) && metal::any(float4(first) < scanned - 1.0F || float4(last) > scanned + 1.0F)
                   ? fold(0U, uint(stride.w * size.w), 1U, initial, visited)
                   : initial;
    }
};
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

// --- [CELLS]

static inline auto cell_order(const float4 delta, const int rank, const float exponent) -> float {
#pragma METAL fp math_mode(safe)
    const float4 magnitude = metal::abs(delta);
    const float largest = metal::max(metal::max(magnitude.x, magnitude.y), metal::max(magnitude.z, magnitude.w));
    const auto sum = [rank](const float4 value) { return metal::dot(ranked(value, rank), float4(1.0F)); };
    const auto logarithm = [&] {
        const float peak = metal::precise::log(largest);
        const float4 ratio = metal::select(metal::precise::log(magnitude) - peak, float4(-INFINITY), magnitude == 0.0F);
        const float4 power = exponent * ratio;
        const float4 raised = metal::precise::exp(power);
        const auto near_zero = [&] {
            const float4 half_power = 0.5F * metal::max(power, -1.0F);
            const float4 loss = metal::select(raised - 1.0F, 2.0F * metal::precise::exp(half_power) * metal::precise::sinh(half_power), power >= -1.0F);
            const float mean_slope = sum(metal::select(loss / exponent, ratio, metal::abs(power) < FLT_EPSILON)) / float(rank);
            const float deficit = mean_slope * exponent;
            return metal::abs(deficit) < FLT_EPSILON ? mean_slope : 2.0F * metal::precise::atanh(deficit / (2.0F + deficit)) / exponent;
        };
        return peak + (exponent >= 0.125F ? metal::precise::log(sum(raised) / float(rank)) / exponent : near_zero());
    };
    return rank == 1        ? magnitude.x
           : exponent == 1.0F ? sum(magnitude) / float(rank)
           : exponent == 2.0F ? metal::length_squared(magnitude)
           : exponent == INFINITY ? largest
           : largest > 0.0F ? logarithm()
                            : -INFINITY;
}

static inline auto cell_level(const float order, const int rank, const float exponent) -> float {
    return rank == 1 || exponent == 1.0F || exponent == INFINITY ? order : exponent == 2.0F ? metal::sqrt(order / float(rank)) : metal::precise::exp(order);
}

static inline auto cell_ranked(const Cell_lattice lattice, const float exponent, const bool runner) -> Ranked_sites {
    const Noise_sample farthest{INFINITY, float4(0.0F)};
    const auto nearer = [&](const Ranked_sites nearest, const float4 offset) {
        const float4 site = lattice.site(offset);
        const Noise_sample incoming{cell_order(site - lattice.point.local, lattice.rank, exponent), site};
        const Noise_sample alternate = incoming.value < nearest.second.value ? incoming : nearest.second;
        return incoming.value < nearest.first.value ? Ranked_sites{incoming, nearest.first} : Ranked_sites{nearest.first, alternate};
    };
    const Ranked_sites local = lattice_fold<3>(Ranked_sites{farthest, farthest}, lattice.rank, nearer);
    const auto expanded = [&] {
        const float order = runner ? local.second.value : local.first.value;
        const float reach = lattice.rank == 1 || exponent == INFINITY ? order
                            : exponent == 1.0F                       ? order * float(lattice.rank)
                            : exponent == 2.0F                       ? metal::sqrt(order)
                                                                      : metal::precise::exp(order + metal::precise::log(float(lattice.rank)) / exponent);
        return lattice.outside(lattice.point.local, reach, float4(0.0F), local, nearer);
    };
    return exponent >= 1.0F && lattice.randomness > 0.0F ? expanded() : local;
}

template <typename Then>
static inline auto cell_ranked(const Noise_point point, const float exponent, const float randomness, const uint field, const Then then) {
    const Cell_lattice lattice{lattice_split(point), point.rank, randomness, field};
    const auto nearest = cell_ranked(lattice, exponent, true);
    const auto placed = [&](const Noise_sample found) { return Noise_sample{cell_level(found.value, point.rank, exponent), lattice.point.origin + found.site}; };
    return then(placed(nearest.first), placed(nearest.second));
}

static inline auto cell_smoothed(const Cell_lattice lattice, const float exponent, const float2 widths) -> Noise_sample {
    const auto blended = [&](const Noise_sample held, const float4 offset) {
        const float4 site = lattice.site(offset);
        const float4 delta = site - lattice.point.local;
        const float4 gaps = metal::abs(delta);
        const float reach = metal::max(metal::max(gaps.x, gaps.y), metal::max(gaps.z, gaps.w));
        const auto included = [&] {
            const float window = 1.0F - smootherstep(1.0F, 2.0F, reach);
            const float measure = cell_level(cell_order(delta, lattice.rank, exponent), lattice.rank, exponent);
            const float distance = measure + widths.x * (1.0F - window) / window;
            const float mix = metal::smoothstep(0.0F, 1.0F, 0.5F + 0.5F * ((held.value - distance) / widths.x));
            const float2 correction = widths * (mix * (1.0F - mix));
            return distance == INFINITY ? held
                   : held.value == INFINITY ? Noise_sample{distance, site}
                                            : Noise_sample{metal::mix(held.value, distance, mix) - correction.x,
                                                  metal::mix(held.site, site, mix) - ranked(float4(correction.y), lattice.rank)};
        };
        return reach < 2.0F ? included() : held;
    };
    return lattice_fold<5>(Noise_sample{INFINITY, float4(0.0F)}, lattice.rank, blended);
}

static inline auto cell_boundary(const Noise_point point, const float randomness, const uint field, const bool radius) -> Noise_sample {
    const Cell_lattice lattice{lattice_split(point), point.rank, randomness, field};
    const float4 closest = cell_ranked(lattice, 2.0F, false).first.site;
    const float4 local = lattice.point.local;
    const float4 address = metal::floor(closest);
    const float4 scanned = radius ? address : float4(0.0F);
    const auto measure = [&](const float held, const float4 offset) {
        const float4 neighbor = lattice.site(offset);
        const float4 difference = neighbor - closest;
        const float squared = metal::length_squared(difference);
        const float gap = squared > 0.0F ? (radius ? squared : metal::dot(0.5F * (closest + neighbor) - local, difference) * metal::rsqrt(squared)) : INFINITY;
        return metal::min(held, gap);
    };
    const float local_gap = lattice_fold<3>(INFINITY, point.rank, [&](const float held, const float4 offset) { return measure(held, scanned + offset); });
    const float reach = radius ? metal::sqrt(local_gap) : metal::distance(closest, local) + 2.0F * local_gap;
    const float gap = randomness > 0.0F ? lattice.outside(radius ? closest : local, reach, scanned, local_gap, measure) : local_gap;
    return {radius ? 0.5F * metal::sqrt(gap) : metal::max(gap, 0.0F), lattice.point.origin + closest};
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

static inline auto gabor(const Noise_point point, const metal_gabor_parameters wavelet, const uint field, const float footprint = 0.0F) -> float2 {
    constexpr uint impulses = 8U;
    const int rank = metal::max(2, point.rank);
    const float isotropy = 1.0F - wavelet.anisotropy;
    const float visibility = footprint > 0.0F ? noise_visibility(footprint * metal::max(1.0F, wavelet.frequency)) : 1.0F;
    const auto oriented = [&](const float4 draw) -> float4 {
        const float azimuth = rank == 3 ? (draw.y - 0.5F) * math_tau : (rank == 2 ? draw.x - 0.5F : draw.y) * M_PI_F;
        const float2 turn = bearing(coordinate_remainder(wavelet.orientation, math_tau) + azimuth * isotropy);
        const float tilt = rank == 3 ? metal::asin(2.0F * draw.x - 1.0F) * isotropy : rank == 4 ? metal::asin(metal::sqrt(draw.x)) * isotropy : 0.0F;
        const float2 orbit = bearing(tilt);
        return float4(orbit.x * turn, orbit.y * (rank == 4 ? bearing(math_tau * draw.z) : float2(1.0F, 0.0F)));
    };
    const auto filtered = [&] {
        const Lattice_point lattice = lattice_split(point);
        const auto summed = [&](const uint impulse, const float2 phasor) {
            const uint2 fields(branch(field, 2U * impulse), branch(field, 2U * impulse + 1U));
            const auto packet = [&](const float2 held, const float4 neighbor) {
                const int4 cell = lattice_neighbor(lattice.cell, neighbor);
                const float4 center = unit_draws(cell, fields.x);
                const float4 delta = lattice.local - neighbor - ranked(center, rank);
                const float squared = metal::length_squared(delta);
                const auto wave = [&] {
                    const float4 draw = unit_draws(cell, fields.y);
                    const float projected = metal::dot(delta, oriented(draw));
                    const float window = metal::cospi(0.5F * squared);
                    const float magnitude = metal::exp(-M_PI_F * squared) * window * window;
                    const float phase = 2.0F * period_product(wavelet.frequency, projected);
                    return metal::copysign(magnitude, (rank == 4 ? draw.w : center.w) - 0.5F) * float2(metal::cospi(phase), metal::sinpi(phase));
                };
                return squared < 1.0F ? held + wave() : held;
            };
            return lattice_fold<3>(phasor, rank, packet);
        };
        const float normalization = 6.0F * metal::sqrt(float(impulses) * 0.5F * metal::exp2(-1.0F - 0.5F * float(rank)));
        return fold(0U, impulses, 1U, float2(0.0F), summed) * (visibility / normalization);
    };
    return visibility > 0.0F ? filtered() : float2(0.0F);
}

// --- [MAGIC]

static inline auto magic_sample(const float3 point, const uint depth, const float distortion) -> float3 {
    constexpr uint4 negated = uint4(0b0100111100U, 0b1100000111U, 0b0010001110U, 0b1100111001U);
    constexpr uint3 written = uint3(0b0101001010U, 0b1000110001U, 0b0010000100U);
    constexpr uint sine = 0b1010010100U;
    constexpr float period = math_tau / 5.0F;
    const float3 phase = 2.0F * (metal::precise::fmod(point, float3(period)) / period);
    const float3 seed = float3(metal::sinpi(phase.x + phase.y + phase.z), metal::cospi(-phase.x + phase.y - phase.z), -metal::cospi(-phase.x - phase.y + phase.z))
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

template <typename T, typename Place, typename Step>
static inline auto octave_fold(const T initial, const Place origin, const metal_octaves_parameters octaves, const Step step) -> T {
#pragma METAL fp math_mode(safe)
    constexpr uint exact_steps = 1U << metal::numeric_limits<float>::digits;
    const float requested = octaves.roughness == 0.0F ? 0.0F : octaves.detail;
    const float detail = metal::isfinite(requested) ? metal::min(requested, float(exact_steps)) : -1.0F;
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

static inline auto fractal(const Noise_point point, const metal_octaves_parameters octaves, const metal_perlin_parameters perlin, const uint field, const float footprint = 0.0F) -> float {
    const auto stepped = [&](const float2 held, const float frequency, const float amplitude, const float weight) -> float2 {
        const float visibility = footprint > 0.0F ? noise_visibility(footprint * metal::abs(frequency)) : 1.0F;
        const float noise = visibility > 0.0F ? visibility * gradient_noise(point * frequency, field) : 0.0F;
        const float share = weight * amplitude;
        const float signal = noise + perlin.offset;
        switch (perlin.fractal) {
        case metal_fractal_code_fbm: {
            const float total = held.y + share;
            return {total != 0.0F ? metal::mix(held.x, noise, share / total) : 0.0F, total};
        }
        case metal_fractal_code_multifractal:
            return {held.x * (1.0F + share * signal), 0.0F};
        case metal_fractal_code_hetero_terrain:
            return {held.x * (held.y + share * signal), 1.0F};
        case metal_fractal_code_hybrid_multifractal: {
            const float raised = metal::saturate(held.y) * signal * amplitude;
            return {held.x + weight * raised, perlin.gain * raised};
        }
        case metal_fractal_code_ridged_multifractal: {
            const float ridge = perlin.offset - metal::abs(noise);
            const float crest = ridge * ridge * held.y;
            return {held.x + crest * amplitude, metal::saturate(crest * perlin.gain)};
        }
        }
    };
    const bool ridged = perlin.fractal == metal_fractal_code_ridged_multifractal;
    const bool product = perlin.fractal == metal_fractal_code_multifractal || perlin.fractal == metal_fractal_code_hetero_terrain;
    return octave_fold(float2(float(product), float(ridged || perlin.fractal == metal_fractal_code_hybrid_multifractal)), 1.0F,
        metal_octaves_parameters{ridged ? metal::floor(octaves.detail) : octaves.detail, octaves.roughness, octaves.lacunarity}, stepped).x;
}

static inline auto fbm(const Noise_point point, const metal_octaves_parameters octaves, const uint field, const float footprint = 0.0F) -> float {
    return fractal(point, octaves, {metal_fractal_code_fbm, 0.0F, 0.0F}, field, footprint);
}

// --- [VORONOI]

static inline auto voronoi_sample(const Noise_point point, const metal_octaves_parameters octaves, const metal_voronoi_parameters cells, const uint field) -> Noise_sample {
#pragma METAL fp math_mode(safe)
    const bool edge = cells.feature == metal_voronoi_feature_code_distance_to_edge;
    const bool radius = cells.feature == metal_voronoi_feature_code_n_sphere_radius;
    const bool second = cells.feature == metal_voronoi_feature_code_f2;
    const float support = (0.5F + 0.5F * cells.randomness) * (second ? 2.0F : 1.0F);
    const float smooth = !edge && !radius && !second ? 0.5F * cells.smoothness : 0.0F;
    const float width = smooth == 0.0F || point.rank == 1 ? smooth : smooth * metal::precise::exp(-metal::precise::log(float(point.rank)) / cells.exponent);
    const float site_width = smooth > 0.0F ? 1.0F / (1.0F / smooth + 3.0F) : 0.0F;
    const auto sampled = [&](const Noise_point position) {
        const Cell_lattice lattice{lattice_split(position), point.rank, cells.randomness, field};
        const auto ranked_site = [&] {
            const auto nearest = cell_ranked(lattice, cells.exponent, second);
            const Noise_sample selected = second ? nearest.second : nearest.first;
            return Noise_sample{cell_level(selected.value, point.rank, cells.exponent), selected.site};
        };
        const Noise_sample found = width > 0.0F ? cell_smoothed(lattice, cells.exponent, float2(width, site_width)) : ranked_site();
        return Noise_sample{found.value, lattice.point.origin + found.site};
    };
    struct Cell_octaves {
        Noise_sample sample;
        float mass;
    };
    const auto folded = [&] {
        const auto step = [&](const Cell_octaves held, const float scale, const float amplitude, const float weight) {
            const float4 scaled = ranked(point.at, point.rank) * scale;
            const auto blend = [&] {
                const Noise_point position{scaled, point.rank};
                const Noise_sample found = edge ? cell_boundary(position, cells.randomness, field, false) : sampled(position);
                const float share = amplitude * weight;
                const float total = held.mass + share;
                const float value = edge ? found.value / scale : found.value;
                const float next = edge ? metal::min(held.sample.value, value) : value;
                const float amount = edge ? share : share / total;
                const float norm = edge ? metal::mix(held.mass, support / scale, share) : total;
                const float picked = held.mass > 0.0F ? metal::mix(held.sample.value, next, amount) : value;
                return Cell_octaves{{picked, metal::mix(held.sample.site, found.site / scale, share)}, norm};
            };
            return scale > 0.0F && metal::isfinite(scale) && present(scaled) && amplitude * weight > 0.0F ? blend() : held;
        };
        const auto sum = octave_fold(Cell_octaves{}, 1.0F, octaves, step);
        return Noise_sample{sum.sample.value / (edge && sum.mass > 0.0F ? sum.mass : support), sum.sample.site};
    };
    return radius ? cell_boundary(point, cells.randomness, field, true) : folded();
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
