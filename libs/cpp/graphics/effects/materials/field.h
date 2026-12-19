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
        const float coat_weight = 1.0F,
        const float4 height_gradient = float4(0.0F)) const -> Surface_material {
        return {
            color,
            features,
            height,
            orientation,
            metal::saturate(roughness),
            metal::mix(finish.metalness, 1.0F, conductor_coverage),
            finish.sheen,
            anisotropy_weight,
            finish.clear_coat * coat_weight,
            finish.coat_roughness,
            height,
            height_gradient
        };
    }
};

template <typename Pattern>
static inline auto material_payload(const device Pattern& pattern) -> const device uchar* {
    return step_after<Pattern>(reinterpret_cast<const device uchar*>(&pattern));
}

// --- [FILTERING] --------------------------------------------------------------------------

static inline auto cell_index(const float cell, const uint period) -> uint { return uint(wrapped_index(metal_wrap_mode_code_periodic, int(cell), int(period))); }

static inline auto axial_moment(const float2 direction) -> float2 { return float2(direction.x * direction.x - direction.y * direction.y, 2.0F * direction.x * direction.y); }

template <typename Pattern>
static inline auto material_orientation(const Pattern, const float2 moment, const metal::float3x3 axes) -> float2 {
    return chart_moment(moment, axes);
}

static inline auto planar_width(const Surface_location at, const float2 scale = float2(1.0F)) -> float {
    return Surface_location{at.point, float3(at.dx.xy * scale, 0.0F), float3(at.dy.xy * scale, 0.0F)}.footprint();
}

static inline auto planar_span(const Surface_location at) -> float2 { return metal::abs(at.dx.xy) + metal::abs(at.dy.xy); }

static inline auto detail_weight(const float span) -> float { return 1.0F - metal::smoothstep(0.25F, 1.0F, span); }

template <typename T, typename Primitive>
static inline auto periodic_average(const T phase, const T span, const T mean, const T sample, const Primitive integral) -> T {
    const T start = metal::fract(metal::fract(phase) - metal::fract(0.5F * span));
    const T end = start + metal::fract(span);
    const T area = integral(metal::min(end, 1.0F)) - integral(start) + integral(metal::max(end - 1.0F, 0.0F));
    const auto integrated = span > 0x1p-10F;
    return metal::select(sample, (mean * metal::floor(span) + area) / metal::select(T(1.0F), span, integrated), integrated);
}

template <typename T>
static inline auto periodic_band(const T phase, const T span, const T fraction) -> T {
    const T shifted = phase + 0.5F * fraction;
    const T inside = T(metal::fract(shifted) < fraction);
    return metal::saturate(periodic_average(shifted, span, fraction, inside, [&](const T x) { return metal::min(x, fraction); }));
}

template <typename T>
static inline auto filtered_gradient(const T point, const float span, const uint seed) -> float {
    const float resolved = detail_weight(span);
    return resolved > 0.0F ? resolved * gradient_noise(point, seed) : 0.0F;
}

template <typename Value, typename Sample>
static inline auto filtered_octaves(const Value zero, const float span, const metal_octaves_parameters octaves, const Sample sample) -> Value {
    struct Moments {
        Value value;
        Value sum;
        float total;
    };

    const auto layer = [&](const Moments held, const float2 scale, const float amplitude, const float weight) {
        const float visible = detail_weight(scale.y);
        const Value signal = visible > 0.0F ? visible * sample(scale.x) : zero;
        const Value sum = held.sum + amplitude * signal;
        const float total = held.total + amplitude;
        return Moments{metal::mix(held.value, sum / total, weight), sum, total};
    };
    return span < 1.0F ? octave_fold(Moments{zero, zero, 0.0F}, float2(1.0F, span), octaves, layer, [](const Moments held) { return held.value; }) : zero;
}

template <typename T>
static inline auto filtered_fbm(const T point, const float span, const metal_octaves_parameters octaves, const uint seed) -> float {
    return filtered_octaves(0.0F, span, octaves, [&](const float frequency) { return gradient_noise(point * frequency, seed); });
}

static inline auto noise_steps(const Surface_location at, const float frequency, const uint seed) -> float3 {
    const float4 sample = gradient_noise_slope(at.point * frequency, seed);
    return float3(sample.w, at.differential(sample.xyz * frequency));
}

static inline auto filtered_fbm(const Surface_location at, const metal_octaves_parameters octaves, const uint seed) -> float3 {
    return filtered_octaves(float3(0.0F), at.footprint(), octaves, [&](const float frequency) { return noise_steps(at, frequency, seed); });
}

static inline auto harmonic(const Surface_location at, const float phase, const float3 frequency) -> float2 {
    const float2 span = metal::min(metal::abs(at.differential(frequency)), 0.5F);
    const float2 window = (1.0F - metal::smoothstep(float2(0.25F), float2(0.5F), span)) * safe_div(metal::sinpi(span), M_PI_F * span, float2(1.0F));
    const float response = window.x * window.y;
    return float2(response * metal::cospi(2.0F * phase), response);
}

static inline auto variance_roughness(const float roughness, const float variance) -> float {
    const float alpha = roughness * roughness;
    return metal::fast::sqrt(metal::fast::sqrt(alpha * alpha + variance));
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
