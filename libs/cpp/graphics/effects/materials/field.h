#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/material.h"
#include "graphics/effects/materials/footprint.h"
#include "graphics/shading/noise.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Surface_material {
    metal_surface_properties surface;
    float4 features;
    float3 height_gradient;
    float2 heights;
    float2 orientation;
    float coverage;
    uint element;

    auto color() const -> float4 { return float4(surface.base.rgb, coverage); }

    auto marked(const float4 fields) const -> Surface_material {
        auto result = *this;
        result.features = fields;
        return result;
    }

    auto identified(const uint identity) const -> Surface_material {
        auto result = *this;
        result.element = identity;
        return result;
    }

    auto sloped(const float3 gradient) const -> Surface_material {
        auto result = *this;
        result.height_gradient = gradient;
        return result;
    }

    auto oriented(const float2 moment, const float strength = 1.0F) const -> Surface_material {
        auto result = *this;
        result.orientation = moment;
        result.surface.anisotropy = strength * metal::length(surface.anisotropy) * moment;
        return result;
    }

    auto conducting(const float share) const -> Surface_material {
        auto result = *this;
        result.surface.conductor.a = metal::mix(surface.conductor.a, 1.0F, share);
        return result;
    }

    auto alloyed(const float metalness) const -> Surface_material {
        auto result = *this;
        result.surface.conductor.a = metalness;
        return result;
    }

    auto coated(const float share, const float roughness, const float height, const float4 transmission) const -> Surface_material {
        auto result = *this;
        result.surface.coat = surface.coat * float4(transmission.rgb, metal::saturate(share));
        result.surface.coat_roughness = metal::saturate(roughness);
        result.heights.y = height;
        result.surface.coat_thickness = transmission.a;
        return result;
    }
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

    auto untinted() const -> Material_field {
        auto result = *this;
        result.finish.surface.base.rgb = 1.0F;
        result.finish.surface.conductor.rgb = 1.0F;
        result.finish.surface.subsurface.rgb = 1.0F;
        return result;
    }

    auto built(const float4 color, const float height, const float roughness) const -> Surface_material {
        auto surface = finish.surface;
        surface.base.rgb *= color.rgb;
        surface.conductor.rgb *= color.rgb;
        surface.subsurface.rgb *= color.rgb;
        surface.roughness = metal::saturate(roughness);
        return {surface, float4(0.0F), float3(0.0F), float2(height), float2(1.0F, 0.0F), color.a, 0U};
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
        return Average{metal::mix(held.mean, signal, weight * safe_div(amplitude, total)), total};
    };
    return span < 1.0F ? octave_fold(Average{zero, 0.0F}, 1.0F, octaves, layer).mean : zero;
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
        return field.built(record.sourced != 0U ? float4(source.rgb, 1.0F) : record.base, record.relief * rec709_luma(source.rgb), field.finish.surface.roughness);
    }
};

struct Thin_film {
    shader_thin_film record;

    auto operator()(const Material_field field, const Surface_location, const float4 source) const -> Surface_material {
        auto result = field.built(record.sourced != 0U ? float4(source.rgb, 1.0F) : record.base, 0.0F, field.finish.surface.roughness);
        result.surface.film_thickness = metal::max(0.0F, result.surface.film_thickness + record.variation * rec709_luma(source.rgb));
        return result.marked(float4(result.surface.film_thickness, result.surface.film_ior, result.surface.ior, result.surface.film_weight));
    }
};

template <typename Pattern>
static inline auto material_source_coverage(const device Pattern&, const float4) -> float {
    return 1.0F;
}

static inline auto material_source_coverage(const device Lit& pattern, const float4 source) -> float { return pattern.record.sourced != 0U ? source.a : 1.0F; }

static inline auto material_source_coverage(const device Thin_film& pattern, const float4 source) -> float { return pattern.record.sourced != 0U ? source.a : 1.0F; }

#endif
