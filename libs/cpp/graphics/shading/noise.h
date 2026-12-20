#pragma once

#include "hash.h"
#include "primitives.h"
#ifdef __METAL_VERSION__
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
struct Noise_domain {
    Noise_point point;
    float span;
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

// --- [GABOR]

static inline auto gabor(const Noise_point point, const metal_gabor_parameters wavelet, const uint field, const float footprint = 0.0F) -> float2 {
    constexpr uint impulses = 8U;
    const int rank = metal::max(2, point.rank);
    const float isotropy = 1.0F - wavelet.anisotropy;
    const float visibility = noise_visibility(footprint);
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
                const float4 relative = lattice.local - neighbor;
                const int4 cell = lattice_neighbor(lattice.cell, neighbor);
                const auto sampled = [&] {
                    const float4 center = unit_draws(cell, fields.x);
                    const float4 delta = relative - ranked(center, rank);
                    const float squared = metal::length_squared(delta);
                    const auto wave = [&] {
                        const float4 draw = unit_draws(cell, fields.y);
                        const float4 direction = oriented(draw);
                        const float2 span = footprint > 0.0F ? metal::abs(wavelet.frequency * direction.xy) * footprint : float2(0.0F);
                        const float response = period_response(span.x) * (point.rank > 1 ? period_response(span.y) : 1.0F);
                        const float window = metal::cospi(0.5F * squared);
                        const float magnitude = metal::exp(-M_PI_F * squared) * window * window;
                        const float phase = 2.0F * period_product(wavelet.frequency, metal::dot(delta, direction));
                        return held + metal::copysign(magnitude, (rank == 4 ? draw.w : center.w) - 0.5F) * response * float2(metal::cospi(phase), metal::sinpi(phase));
                    };
                    return squared < 1.0F ? wave() : held;
                };
                return metal::length_squared(relative - metal::saturate(relative)) < 1.0F ? sampled() : held;
            };
            return lattice_fold<3>(phasor, rank, packet);
        };
        const float normalization = 6.0F * metal::sqrt(float(impulses) * 0.5F * metal::exp2(-1.0F - 0.5F * float(rank)));
        return fold(0U, impulses, 1U, float2(0.0F), summed) * (visibility / normalization);
    };
    return visibility > 0.0F ? filtered() : float2(0.0F);
}

// --- [MAGIC]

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

template <bool Differentiate = false>
[[gnu::always_inline]] static inline auto fractal_sample(const Noise_point point, const metal_octaves_parameters octaves, const metal_perlin_parameters perlin, const uint field, const float footprint)
    -> Gradient_sample {
    struct Fractal {
        Gradient_sample level;
        Gradient_sample control;
    };

    const auto stepped = [&](const Fractal held, const float frequency, const float amplitude, const float weight) -> Fractal {
        const float visibility = footprint > 0.0F ? noise_visibility(footprint * metal::abs(frequency)) : 1.0F;
        const auto drawn = [&] {
            const Noise_point scaled = point * frequency;
            const Gradient_sample noise = gradient_differential<Differentiate>(scaled, field);
            return Gradient_sample{visibility * noise.value, (frequency * visibility) * noise.derivative};
        };
        const Gradient_sample noise = visibility > 0.0F ? drawn() : Gradient_sample{};
        const float share = weight * amplitude;
        const Gradient_sample signal{noise.value + perlin.offset, noise.derivative};
        constexpr Gradient_sample one{1.0F, float4(0.0F)};
        switch (perlin.fractal) {
        case metal_fractal_code_fbm: {
            const float total = held.control.value + share;
            const float part = total != 0.0F ? share / total : 0.0F;
            return {{metal::mix(held.level.value, noise.value, part), metal::mix(held.level.derivative, noise.derivative, part)}, {total, float4(0.0F)}};
        }
        case metal_fractal_code_multifractal:
            return {held.level * (one + signal * share), {}};
        case metal_fractal_code_hetero_terrain:
            return {held.level * (held.control + signal * share), one};
        case metal_fractal_code_hybrid_multifractal: {
            const Gradient_sample raised = held.control.saturated() * signal * amplitude;
            return {held.level + raised * weight, raised * perlin.gain};
        }
        case metal_fractal_code_ridged_multifractal: {
            const Gradient_sample ridge{perlin.offset - metal::abs(noise.value), -metal::sign(noise.value) * noise.derivative};
            const Gradient_sample crest = ridge * ridge * held.control;
            return {held.level + crest * amplitude, (crest * perlin.gain).saturated()};
        }
        }
    };
    const bool ridged = perlin.fractal == metal_fractal_code_ridged_multifractal;
    const bool product = perlin.fractal == metal_fractal_code_multifractal || perlin.fractal == metal_fractal_code_hetero_terrain;
    const Fractal initial{{float(product), float4(0.0F)}, {float(ridged || perlin.fractal == metal_fractal_code_hybrid_multifractal), float4(0.0F)}};
    const metal_octaves_parameters spectrum{ridged ? metal::floor(octaves.detail) : octaves.detail, octaves.roughness, octaves.lacunarity};
    return octave_fold(initial, 1.0F, spectrum, stepped).level;
}

static inline auto fractal(const Noise_point point, const metal_octaves_parameters octaves, const metal_perlin_parameters perlin, const uint field, const float footprint = 0.0F) -> float {
    return fractal_sample(point, octaves, perlin, field, footprint).value;
}

static inline auto fbm(const Noise_point point, const metal_octaves_parameters octaves, const uint field, const float footprint = 0.0F) -> float {
    return fractal(point, octaves, {metal_fractal_code_fbm, 0.0F, 0.0F}, field, footprint);
}

// --- [VORONOI]

static inline auto voronoi_sample(const Noise_point point, const metal_octaves_parameters octaves, const metal_voronoi_parameters cells, const uint field, const float footprint = 0.0F)
    -> Noise_sample {
#pragma METAL fp math_mode(safe)
    const bool edge = cells.feature == metal_voronoi_feature_code_distance_to_edge;
    const bool radius = cells.feature == metal_voronoi_feature_code_n_sphere_radius;
    const bool second = cells.feature == metal_voronoi_feature_code_f2;
    const float support = (0.5F + 0.5F * cells.randomness) * (second ? 2.0F : 1.0F);
    const float smooth = !edge && !radius && !second ? 0.5F * cells.smoothness : 0.0F;
    const float width = smooth == 0.0F || point.rank == 1 ? smooth : metal::precise::exp(metal::precise::log(smooth) - metal::precise::log(float(point.rank)) / cells.exponent);
    const float site_width = smooth < 1.0F ? smooth / (1.0F + 3.0F * smooth) : 1.0F / (1.0F / smooth + 3.0F);
    const auto sampled = [&](const Noise_point position) {
        const Cell_lattice lattice{position, cells.randomness, field};
        const auto ranked_site = [&] {
            const float exponent = edge || radius ? 2.0F : cells.exponent;
            const Cell_metric metric = lattice.metric(exponent);
            const Voronoi_site selected = second ? voronoi_ranked(lattice, metric, metric.support).second : voronoi_ranked<false>(lattice, metric, metric.support).first;
            const float value = radius ? voronoi_radius(lattice, selected) : edge ? voronoi_edge(lattice, selected).plane.distance : metric.distance(selected.order);
            return Noise_sample{value, selected.site};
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
            const Noise_point position = point * scale;
            const float visibility = held.mass > 0.0F && footprint > 0.0F ? noise_visibility(footprint * scale) : 1.0F;
            const float share = amplitude * weight * visibility;
            const auto blend = [&] {
                const Noise_sample found = sampled(position);
                const float total = held.mass + share;
                const float value = edge ? found.value / scale : found.value;
                const float next = edge ? metal::min(held.sample.value, value) : value;
                const float amount = edge ? share : share / total;
                const float norm = edge ? metal::mix(held.mass, support / scale, share) : total;
                const float picked = held.mass > 0.0F ? metal::mix(held.sample.value, next, amount) : value;
                return Cell_octaves{{picked, metal::mix(held.sample.site, found.site / scale, share)}, norm};
            };
            return scale > 0.0F && metal::isfinite(scale) && present(ranked(position.at, point.rank)) && share > 0.0F ? blend() : held;
        };
        const auto sum = octave_fold(Cell_octaves{}, 1.0F, octaves, step);
        return Noise_sample{sum.sample.value / (edge && sum.mass > 0.0F ? sum.mass : support), sum.sample.site};
    };
    return radius ? sampled(point) : folded();
}

// --- [WAVES]

static inline auto wave_level(const metal_wave_profile_code profile, const float periods, const float span = 0.0F) -> float {
#pragma METAL fp math_mode(safe)
    const float phase = periods - metal::rint(periods);
    const auto sine = [&] { return 0.5F - 0.5F * metal::cospi(2.0F * phase) * period_response(span); };
    const auto linear = [&](const float4 ends) {
        const auto segment = [ends](const bool second) { return second ? ends.zw : ends.xy; };
        const float turn = metal::fract(phase);
        const float2 occupied = segment(turn >= 0.5F);
        const float level = metal::mix(occupied.x, occupied.y, metal::fract(2.0F * turn));
        const auto narrow = [&] {
            const float seam = 0.5F * metal::rint(2.0F * phase);
            const float offset = (phase - seam) / span;
            const float left = metal::saturate(0.5F - offset);
            const float2 share(left, 1.0F - left);
            const float2 before = segment(seam == 0.0F);
            const float2 after = segment(seam != 0.0F);
            const float2 adjacent(before.y, after.x);
            const float2 slope(before.x - before.y, after.y - after.x);
            return metal::abs(offset) < 0.5F ? metal::dot(share, metal::fma(slope, share * span, adjacent)) : level;
        };
        const auto integrated = [&] {
            const auto primitive = [&](const float at) {
                const float part = metal::fract(at);
                const bool second = part >= 0.5F;
                const float2 interval = segment(second);
                const float local = metal::fract(2.0F * part);
                const float first = second ? 0.25F * (ends.x + ends.y - 1.0F) : 0.0F;
                return first + 0.5F * local * (metal::mix(interval.x, interval.y, 0.5F * local) - 0.5F);
            };
            const float radius = metal::fract(0.5F * span);
            return 0.5F + (primitive(phase + radius) - primitive(phase - radius)) / span;
        };
        return metal::isinf(span) ? 0.5F : span >= 0.5F ? integrated() : span > 0.0F ? narrow() : level;
    };
    switch (profile) {
    case metal_wave_profile_code_sine:
        return sine();
    case metal_wave_profile_code_saw:
        return linear(float4(0.0F, 0.5F, 0.5F, 1.0F));
    case metal_wave_profile_code_triangle:
        return linear(float4(0.0F, 1.0F, 1.0F, 0.0F));
    case metal_wave_profile_code_square:
        return linear(float4(0.0F, 0.0F, 1.0F, 1.0F));
    }
}

static inline auto wave_sample(const metal_noise_source_parameters source, const float4 point, const float2 carrier, const uint field, const float footprint) -> float {
    const float slice = source.dimensions == 4 ? point.w : 0.0F;
    const float2 phase = carrier - metal::rint(carrier);
    const float periods = phase.x - phase.y + (slice - metal::rint(slice)) + source.wave.phase / math_tau;
    const auto bent = [&] {
        const float frequency = (math_tau / 20.0F) * source.wave.detail_scale;
        const Noise_point domain{float4(point.xy, 0.0F, slice) * frequency, source.dimensions};
        const float width = footprint > 0.0F ? footprint * metal::abs(frequency) : 0.0F;
        const uint warp = branch(field, 0U);
        const Gradient_sample sample =
            footprint > 0.0F ? fractal_sample<true>(domain, source.octaves, {metal_fractal_code_fbm, 0.0F, 0.0F}, warp, width) : Gradient_sample{fbm(domain, source.octaves, warp), float4(0.0F)};
        const float2 carrier_slope = source.wave.type == metal_wave_type_code_rings && carrier.x > 0.0F ? point.xy / carrier.x : float2(1.0F, 0.0F);
        const float distort = source.distortion / math_tau;
        const float2 slope = carrier_slope + (distort * frequency) * sample.derivative.xy;
        return wave_level(source.wave.profile, periods + distort * sample.value, footprint > 0.0F ? footprint * metal::length(slope) : 0.0F);
    };
    return source.distortion != 0.0F ? bent() : wave_level(source.wave.profile, periods, footprint);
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
            const Gradient_sample sample = footprint > 0.0F ? gradient_differential(point, stream) : gradient_differential<false>(point, stream);
            const float displacement = (distortion * visibility) * sample.value;
            const float4 offset = metal::select(held.offset, held.offset + displacement, uint4(0U, 1U, 2U, 3U) == axis);
            return Warp{offset, held.slope_squared + metal::length_squared(sample.derivative)};
        };
        const Warp domain = fold(0U, uint(point.rank), 1U, Warp{point.displacement, 0.0F}, moved);
        return Noise_domain{{point.at, point.rank, domain.offset}, footprint * (1.0F + metal::abs(distortion * visibility) * metal::sqrt(domain.slope_squared))};
    };
    return distortion != 0.0F && visibility > 0.0F ? warped() : Noise_domain{point, footprint};
}

static inline auto white(const Noise_point point, const uint field) -> float4 { return unit_draws(lattice_split(point).cell, field); }

static inline auto white_filtered(const Noise_point point, const uint field, const float span) -> float {
#pragma METAL fp math_mode(safe)
    const auto box = [&] {
        const Lattice_point lattice = lattice_split(point);
        const float half_span = 0.5F * span;
        const auto integrate = [&](const float held, const float4 shift) {
            const float2 left = shift.xy - lattice.local.xy;
            const float2 right = (shift.xy + 1.0F) - lattice.local.xy;
            const float2 covered = metal::max(metal::min(half_span, right) - metal::max(-half_span, left), 0.0F) / span;
            const float share = covered.x * (point.rank > 1 ? covered.y : 1.0F);
            return share > 0.0F ? metal::fma(share, unit_draws(lattice_neighbor(lattice.cell, shift), field).x, held) : held;
        };
        return metal::mix(0.5F, lattice_fold<3>(0.0F, metal::min(point.rank, 2), integrate), noise_visibility(half_span));
    };
    return span >= 2.0F ? 0.5F : span > FLT_MIN ? box() : white(point, field).x;
}

static inline auto basis_sample(const metal_noise_source_parameters source, const float4 point, const uint field, const float footprint = 0.0F) -> Noise_sample {
    const Noise_point position{point, source.dimensions};
    const bool warped = source.basis != metal_noise_basis_code_magic && source.basis != metal_noise_basis_code_wave;
    const Noise_domain domain = warped ? noise_warp(position, source.distortion, branch(field, 0U), footprint) : Noise_domain{position, footprint};
    switch (source.basis) {
    case metal_noise_basis_code_perlin: {
        const float noise = fractal(domain.point, source.octaves, source.perlin, branch(field, 1U), domain.span);
        return {source.perlin.fractal == metal_fractal_code_fbm ? 0.5F + 0.5F * noise : noise, point};
    }
    case metal_noise_basis_code_voronoi:
        return voronoi_sample(domain.point, source.octaves, source.voronoi, field, domain.span);
    case metal_noise_basis_code_gabor:
        return {0.5F + 0.5F * gabor(domain.point, source.gabor, field, domain.span).y, point};
    case metal_noise_basis_code_magic: {
        const float3 turned = magic_sample(point.xyz, source.magic.depth, source.distortion, footprint);
        return {metal::dot(turned, float3(1.0F / 3.0F)), point};
    }
    case metal_noise_basis_code_wave: {
        const float distance = source.wave.type == metal_wave_type_code_rings ? metal::length(point.xy) : point.x;
        return {wave_sample(source, point, float2(distance, point.z), field, footprint), point};
    }
    case metal_noise_basis_code_white:
        return {white_filtered(domain.point, field, domain.span), point};
    }
}

static inline auto noise_footprint(const metal::float3x2 frame) -> float {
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

static inline auto noise_sample(const metal_noise_source_parameters source, const float4 point, const uint field, const float footprint = 0.0F) -> Noise_sample {
    const bool wave = source.basis == metal_noise_basis_code_wave;
    const bool rings = wave && source.wave.type == metal_wave_type_code_rings;
    const bool plain_bands = wave && !rings && source.distortion == 0.0F;
    const float2 scale(source.scale_x, source.scale_y);
    const float2 drift(source.drift_x, source.drift_y);
    const float2 xy = (point.xy - float2(plain_bands ? 0.0F : drift.x, drift.y)) / scale;
    const float4 site(plain_bands ? xy.x - drift.x : xy.x, xy.y, point.z / scale.x + source.evolution, point.w);
    const float span = footprint > 0.0F ? footprint / (plain_bands ? metal::abs(scale.x) : metal::min(metal::abs(scale.x), metal::abs(scale.y))) : 0.0F;
    const auto periodic = [&] {
        const float period = metal::abs(scale.x);
        const float x = coordinate_remainder(point.x, period) / scale.x;
        const float drift_x = plain_bands ? drift.x : coordinate_remainder(drift.x, period) / scale.x;
        const float distance = rings ? metal::length(site.xy) : x - (drift_x - metal::rint(drift_x));
        const float evolution = source.evolution - metal::rint(source.evolution);
        const float time = coordinate_remainder(point.z, period) / scale.x + evolution;
        return Noise_sample{wave_sample(source, site, float2(distance, time), field, span), site};
    };
    return wave ? periodic() : basis_sample(source, site, field, span);
}
#endif
