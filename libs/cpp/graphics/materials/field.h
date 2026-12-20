#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/material.h"
#include "graphics/materials/footprint.h"
#include "graphics/shading/noise.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Surface_coat {
    float weight;
    float roughness;
    float height;
    float3 transmittance = float3(1.0F);
    float thickness = 0.0F;
};

struct Surface_material {
    float4 color;
    float4 features;
    float height;
    float2 orientation;
    float roughness;
    float metalness;
    float sheen;
    float anisotropy_weight;
    Surface_coat coat;
    float3 height_gradient;

    auto coated(const float coverage, const float layer_roughness, const float layer_height, const float4 transmission) const -> Surface_material {
        const Surface_coat layer{coat.weight * metal::saturate(coverage), metal::saturate(layer_roughness), layer_height, transmission.rgb, transmission.a};
        return {color, features, height, orientation, roughness, metalness, sheen, anisotropy_weight, layer, height_gradient};
    }

    auto heights() const -> float2 { return float2(height, coat.height); }
};

struct Material_field {
    shader_surface_finish finish;
    const device uchar* payload;
    float meters_per_unit = 1.0F;

    template <typename T>
    auto items() const -> const device T* {
        return reinterpret_cast<const device T*>(payload);
    }

    auto drawn(const float2 cell, const uint stream) const -> float4 { return white(cell, branch(finish.seed, stream)); }

    auto built(const float4 color,
        const float height,
        const float roughness,
        const float4 features = float4(0.0F),
        const float2 orientation = float2(1.0F, 0.0F),
        const float anisotropy_weight = 1.0F,
        const float conductor_coverage = 0.0F,
        const float3 height_gradient = float3(0.0F)) const -> Surface_material {
        const float metalness = metal::mix(finish.metalness, 1.0F, conductor_coverage);
        const Surface_coat coat{finish.clear_coat, finish.coat_roughness, height};
        return {color, features, height, orientation, metal::saturate(roughness), metalness, finish.sheen, anisotropy_weight, coat, height_gradient};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto cell_index(const float cell, const uint period) -> uint { return uint(wrapped_index(metal_wrap_mode_code_periodic, int(cell), int(period))); }

static inline auto axial_moment(const float2 direction) -> float2 { return float2(direction.x * direction.x - direction.y * direction.y, 2.0F * direction.x * direction.y); }

template <typename Pattern>
static inline auto material_orientation(const Pattern, const float2 moment, const metal::float3x3 axes) -> float2 {
    return chart_moment(moment, axes);
}

template <typename T>
static inline auto filtered_gradient(const T point, const float span, const uint seed) -> float {
    const float resolved = detail_weight(span);
    return resolved > 0.0F ? resolved * gradient_noise(point, seed) : 0.0F;
}

template <typename Value, typename Sample>
static inline auto filtered_octaves(const Value zero, const float span, const metal_octaves_parameters octaves, const Sample sample) -> Value {
    struct Average {
        Value mean;
        float total;
    };

    const auto layer = [&](const Average held, const float frequency, const float amplitude, const float weight) {
        const float visible = detail_weight(span * metal::abs(frequency));
        const Value signal = visible > 0.0F ? visible * sample(frequency) : zero;
        const float total = held.total + amplitude;
        return Average{metal::mix(held.mean, signal, weight * (amplitude / total)), total};
    };
    return span < 1.0F ? octave_fold(Average{zero, 0.0F}, 1.0F, octaves, layer).mean : zero;
}

template <typename T>
static inline auto filtered_fbm(const T point, const float span, const metal_octaves_parameters octaves, const uint seed) -> float {
    return filtered_octaves(0.0F, span, octaves, [&](const float frequency) { return gradient_noise(point * frequency, seed); });
}

static inline auto filtered_fbm(const Surface_location at, const metal_octaves_parameters octaves, const uint seed) -> float3 {
    return filtered_octaves(float3(0.0F), at.footprint(), octaves, [&](const float frequency) {
        const float4 sample = gradient_noise_slope(at.point * frequency, seed);
        return float3(sample.w, at.differential(sample.xyz * frequency));
    });
}

template <typename T>
static inline auto roughness_variance(const T roughness) -> T {
    const T alpha = roughness * roughness;
    return alpha * alpha;
}

template <typename T>
static inline auto variance_roughness(const T variance) -> T {
    return metal::fast::sqrt(metal::fast::sqrt(variance));
}

static inline auto variance_roughness(const float roughness, const float variance) -> float { return variance_roughness(roughness_variance(roughness) + variance); }

static inline auto phase_roughness(const float binder, const float inclusion, const float fraction, const float variance) -> float {
    return variance_roughness(metal::mix(roughness_variance(binder), roughness_variance(inclusion), fraction) + variance);
}

struct Lit {
    shader_lit record;

    auto operator()(const Material_field field, const Surface_location, const float4 source) const -> Surface_material {
        return field.built(record.sourced != 0U ? float4(source.rgb, 1.0F) : record.base, record.relief * rec709_luma(source.rgb), field.finish.roughness);
    }
};

struct Thin_film {
    shader_thin_film record;

    auto operator()(const Material_field field, const Surface_location, const float4 source) const -> Surface_material {
        const auto film = field.finish.film;
        const float thickness = metal::max(0.0F, film.thickness + record.variation * rec709_luma(source.rgb));
        return field.built(record.sourced != 0U ? float4(source.rgb, 1.0F) : record.base, 0.0F, field.finish.roughness, float4(thickness, film.refractive_index, film.substrate_index, film.strength));
    }
};

template <typename Pattern>
static inline auto material_source_coverage(const device Pattern&, const float4) -> float {
    return 1.0F;
}

static inline auto material_source_coverage(const device Lit& pattern, const float4 source) -> float { return pattern.record.sourced != 0U ? source.a : 1.0F; }

static inline auto material_source_coverage(const device Thin_film& pattern, const float4 source) -> float { return pattern.record.sourced != 0U ? source.a : 1.0F; }

#endif
