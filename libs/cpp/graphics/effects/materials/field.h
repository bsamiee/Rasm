#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/material.h"
#include "graphics/effects/surface.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/noise.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Surface_material {
    float4 color;
    float4 features;
    float height;
    float2 orientation;
    float roughness;
    float metalness;
    float sheen;
    float anisotropy_weight;
    float coat_weight;
    float coat_roughness;
    float coat_height;
    float4 height_gradient = float4(0.0F);
    float4 coat_transmission = float4(1.0F, 1.0F, 1.0F, 0.0F);

    auto coated(const float coverage, const float layer_roughness, const float layer_height, const float4 transmission) const -> Surface_material {
        return {
            color,
            features,
            height,
            orientation,
            roughness,
            metalness,
            sheen,
            anisotropy_weight,
            coat_weight * metal::saturate(coverage),
            metal::saturate(layer_roughness),
            layer_height,
            height_gradient,
            transmission
        };
    }
};

struct Material_field {
    shader_surface_finish finish;
    const device uchar* payload;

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
        const float4 height_gradient = float4(0.0F)) const -> Surface_material {
        const float metalness = metal::mix(finish.metalness, 1.0F, conductor_coverage);
        return {color, features, height, orientation, metal::saturate(roughness), metalness, finish.sheen, anisotropy_weight, finish.clear_coat, finish.coat_roughness, height, height_gradient};
    }
};

// --- [FILTERING] --------------------------------------------------------------------------

static inline auto cell_index(const float cell, const uint period) -> uint { return uint(wrapped_index(metal_wrap_mode_code_periodic, int(cell), int(period))); }

static inline auto axial_moment(const float2 direction) -> float2 { return float2(direction.x * direction.x - direction.y * direction.y, 2.0F * direction.x * direction.y); }

template <typename Pattern>
static inline auto material_orientation(const Pattern, const float2 moment, const metal::float3x3 axes) -> float2 {
    return chart_moment(moment, axes);
}

static inline auto planar_width(const Surface_location at, const float2 scale = float2(1.0F)) -> float { return (at * float3(scale, 0.0F)).footprint(); }

static inline auto planar_span(const Surface_location at) -> float2 { return metal::abs(at.dx.xy) + metal::abs(at.dy.xy); }

static inline auto planar_reach(const Surface_location at) -> float { return 0.5F * metal::sqrt(metal::max(metal::length_squared(at.dx.xy + at.dy.xy), metal::length_squared(at.dx.xy - at.dy.xy))); }

template <typename T>
static inline auto detail_weight(const T span) -> T {
    return 1.0F - metal::smoothstep(T(0.25F), T(1.0F), span);
}

template <typename Near, typename Far>
[[gnu::always_inline]] static inline auto crossfade(const float weight, const Near near, const Far far) {
    return weight <= 0.0F ? far() : weight >= 1.0F ? near() : near() * weight + far() * (1.0F - weight);
}

static inline auto box_sinc(const float2 turns) -> float2 { return safe_div(metal::sinpi(turns), M_PI_F * turns, float2(1.0F)); }

static inline auto detail_sinc(const float2 turns) -> float2 {
    const float2 limited = metal::min(turns, 0.5F);
    return (1.0F - metal::smoothstep(float2(0.25F), float2(0.5F), limited)) * box_sinc(limited);
}

template <typename T>
static inline auto periodic_band(const T phase, const T span, const T fraction) -> T {
#pragma METAL fp math_mode(safe)
    const T offset = phase - metal::rint(phase);
    const T cycles = metal::floor(span);
    const T tail = metal::fract(span);
    const T residual = offset + metal::fract(0.5F * cycles);
    const T distance = metal::abs(residual - metal::rint(residual));
    const T width = 0.5F * fraction;
    const auto overlap = [&](const T separation) { return metal::clamp((width - separation) + 0.5F * tail, T(0.0F), metal::min(fraction, tail)); };
    const T area = metal::fma(cycles, fraction, overlap(distance) + overlap(1.0F - distance));
    return metal::saturate(safe_div(area, span, T(metal::fract(offset + width) < fraction)));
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

static inline auto harmonic(const Surface_location at, const float phase, const float3 frequency) -> float2 {
    const float2 window = detail_sinc(metal::abs(at.differential(frequency)));
    const float response = window.x * window.y;
    return float2(response * metal::cospi(2.0F * phase), response);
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
