#pragma once

#include <metal_stdlib>

#include "graphics/effects/coverage.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/scatter.h"
#include "graphics/shading/varying.h"
#include "surface.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Coverage_place {
    float4 bounds;
    float2 position;
    float pixel;
    metal_display_encoding encoding;
    metal::texture2d<half> image;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COVERAGE]

static inline auto coverage_value(const shader_coverage field, const float value) -> float { return field.inverted != 0U ? 1.0F - metal::saturate(value) : metal::saturate(value); }

static inline auto fitted_coverage_uv(const shader_coverage_kind fit, const float2 uv, const float2 extent, const float2 size) -> float2 {
    const float2 target = metal::max(extent, float2(1e-4F));
    const float2 scales = target / metal::max(size, 1.0F);
    const float2 filled = fit == shader_coverage_kind_stretched ? target : size * (fit == shader_coverage_kind_contained ? metal::min(scales.x, scales.y) : metal::max(scales.x, scales.y));
    return 0.5F + (uv - 0.5F) * target / metal::max(filled, 1e-4F);
}

template <typename Value>
static inline auto raster_corners(const metal::texture2d<Value> image, const float2 uv, const shader_texture_channel channel) -> float4 {
    constexpr metal::sampler corner_clamp(metal::coord::normalized, metal::address::clamp_to_edge);
    switch (channel) {
    case shader_texture_channel_red:
        return float4(image.gather(corner_clamp, uv, int2(0), metal::component::x));
    case shader_texture_channel_green:
        return float4(image.gather(corner_clamp, uv, int2(0), metal::component::y));
    case shader_texture_channel_blue:
        return float4(image.gather(corner_clamp, uv, int2(0), metal::component::z));
    case shader_texture_channel_alpha:
        return float4(image.gather(corner_clamp, uv, int2(0), metal::component::w));
    }
}

template <typename Value>
static inline auto raster_coverage(const metal::texture2d<Value> image, const float2 uv, const float2 extent, const shader_coverage_raster field) -> float {
    const float2 size = field.extent.zw;
    const float2 local = fitted_coverage_uv(field.fit, uv, extent, size) * size - 0.5F;
    const auto interpolated = [&]() {
        const float2 corner = metal::floor(local);
        const float2 share = local - corner;
        const float2 low = (1.0F - share) * float2(corner >= 0.0F);
        const float2 high = share * float2(corner + 1.0F < size);
        const float4 weights = float4(low.x, high.x, high.x, low.x) * float4(high.y, high.y, low.y, low.y);
        const float4 corners = raster_corners(image, (field.extent.xy + corner + 1.0F) / float2(texture_extent(image)), field.channel);
        const float value = metal::dot(corners, weights);
        const float covered = metal::dot(weights, float4(1.0F));
        const float edge = field.feather * 0.5F;
        return edge > 0.0F ? covered * metal::smoothstep(-edge, edge, -value / metal::max(covered, FLT_MIN)) : metal::saturate(value);
    };
    return metal::all(local > -1.0F) && metal::all(local < size) ? interpolated() : 0.0F;
}

template <typename Color>
static inline auto covered(const shader_coverage field, const Coverage_place at, const Color color) -> float {
    const float2 uv = swiftui_normalized_uv(at.position, at.bounds);
    const float2 local = at.position - at.bounds.xy;
    const float side = metal::max(metal::min(at.bounds.z, at.bounds.w), 1e-4F);
    const float2 point = (local - 0.5F * at.bounds.zw) / side;
    const auto ramped = [&] {
        const float2 axis = field.shape.zw - field.shape.xy;
        return safe_div(metal::dot(uv - field.shape.xy, axis), metal::length_squared(axis), 0.0F);
    };
    const auto rounded = [&] {
        const float distance = sdf_continuous_squircle(local - field.shape.xy * at.bounds.zw, field.shape.zw * at.bounds.zw, field.radius * side);
        return 1.0F - metal::smoothstep(-0.5F, 0.5F, distance / metal::max(field.feather * side, 1e-4F));
    };
    const auto clouded = [&] { return metal::smoothstep(-0.16F, 0.16F, fbm((point - field.shape.zw) / field.shape.x, {field.shape.y - 1.0F, 0.5F, 2.0F}, field.seed)); };
    const auto clustered = [&] {
        const auto plain = [](const float value) { return metal_varying_parameters{{}, value, 1.0F}; };
        const metal_scatter_parameters scatter{
            plain(field.shape.z),
            plain(field.shape.y),
            plain(1.0F),
            {as_type<int>(field.seed), 0U, 0U},
            field.shape.x,
            0.0F,
            1.0F,
            0.0F,
            0.0F,
            0.5F,
            0.0F,
            0.0F,
            0.0F,
            0.0F,
            1U,
            0U,
            packed_float2(0.0F)
        };
        return scatter_covered(scatter, 1.0F, point, at.pixel / side, [](const metal_varying_parameters number, const float2) __attribute__((always_inline)) { return number.value; });
    };
    const auto lit = [&] {
        const float level = srgb_encoded(float3(straight_luma(display_decoded_premultiplied(float4(color()), at.encoding)))).x;
        const float2 inside = metal::saturate(1.0F + float2(level - field.shape.x, field.shape.y - level) / metal::max(field.feather, 1e-4F));
        const float2 eased = inside * inside * (3.0F - 2.0F * inside);
        return eased.x * eased.y;
    };
    const auto imaged = [&] {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_zero, metal::filter::linear);
        return float(at.image.sample(linear, fitted_coverage_uv(field.kind, uv, at.bounds.zw, float2(at.image.get_width(), at.image.get_height()))).a);
    };
    const auto shared = [&]() -> float {
        switch (field.kind) {
        case shader_coverage_kind_constant:
            return field.shape.x;
        case shader_coverage_kind_linear:
            return ramped();
        case shader_coverage_kind_focal: {
            const float2 offset = (local - field.shape.xy * at.bounds.zw) / side;
            const float distance = field.shape.z > 0.0F && field.radius > 0.0F ? superellipse(offset, float2(field.radius / field.shape.z, field.radius), 2.0F) : metal::abs(offset.y) - field.radius;
            return defocus_fraction(distance, field.feather, field.shape.w);
        }
        case shader_coverage_kind_rounded:
            return rounded();
        case shader_coverage_kind_clouds:
            return clouded();
        case shader_coverage_kind_clusters:
            return clustered();
        case shader_coverage_kind_light:
            return lit();
        case shader_coverage_kind_stretched:
        case shader_coverage_kind_contained:
        case shader_coverage_kind_covering:
            return imaged();
        }
    };
    return coverage_value(field, shared());
}

template <typename Color>
static inline auto varied(const shader_varying number, const Coverage_place at, const Color color) -> float {
    return varied(number.value, number.least, covered(number.coverage, at, color));
}

// --- [SCATTER]

template <typename Color>
struct Scatter_reader {
    Coverage_place frame;
    shader_scatter placement;
    packed_float2 center;
    packed_float2 scale;
    [[no_unique_address]] Color color;

    [[gnu::always_inline]] auto at(const shader_coverage coverage, const metal_varying_parameters number, const float2 site) const -> float {
        const float2 position = metal::fma(site, float2(scale), float2(center));
        const Coverage_place place{frame.bounds, position, frame.pixel, frame.encoding, frame.image};
        return number.least == 1.0F ? number.value : varied(number.value, number.least, covered(coverage, place, [sample = color, position] { return sample(position); }));
    }
};

template <typename Color>
static inline auto scatter_reader(const shader_scatter placement, const Coverage_place frame, const Color color, const float2 center, const float2 scale) -> Scatter_reader<Color> {
    return {frame, placement, packed_float2(center), packed_float2(scale), color};
}

template <typename Color>
static inline auto scatter_reader(const shader_scatter placement, const Coverage_place frame, const Color color) -> Scatter_reader<Color> {
    return scatter_reader(placement, frame, color, swiftui_rect_center(frame.bounds), float2(metal::min(frame.bounds.z, frame.bounds.w)));
}

struct Sampled_scatter_reader {
    metal::texture2d<half> coverage;
    float2 extent;
    float side;
    float2 margin;

    [[gnu::always_inline]] auto sample(const float2 site) const -> float3 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        const float2 uv = 0.5F + site * (side / metal::max(extent, float2(1e-4F)));
        const float2 mapped = (uv + margin) / (1.0F + 2.0F * margin);
        return float3(coverage.sample(linear, mapped).xyz);
    }
};

template <typename Color, typename Keep>
[[gnu::always_inline]] static inline auto scatter_element_when(const metal_scatter_parameters scatter,
    const Scatter_lattice lattice,
    const int2 cell,
    const float finest,
    const Scatter_reader<Color> read,
    const Keep keep,
    const Scatter_population population,
    const float2 variation = float2(0.0F)) -> Scattered {
    const auto density_at = [&](const float2 site) __attribute__((always_inline)) { return read.at(read.placement.density, scatter.density, site); };
    const auto attributes_at = [&](const float2 site)
                                   __attribute__((always_inline)) { return float2(read.at(read.placement.size, scatter.size, site), read.at(read.placement.gain, scatter.gain, site)); };
    return scatter_element_evaluated(scatter, lattice, cell, finest, keep, density_at, attributes_at, population, variation);
}

template <typename Color>
[[gnu::always_inline]] static inline auto scatter_element(const metal_scatter_parameters scatter, const Scatter_lattice lattice, const int2 cell, const float finest, const Scatter_reader<Color> read)
    -> Scattered {
    return scatter_element_when(scatter, lattice, cell, finest, read, [](const float2) __attribute__((always_inline)) { return true; }, scatter_population(scatter));
}

template <typename Keep>
[[gnu::always_inline]] static inline auto scatter_element_when(const metal_scatter_parameters scatter,
    const Scatter_lattice lattice,
    const int2 cell,
    const float finest,
    const Sampled_scatter_reader read,
    const Keep keep,
    const Scatter_population population,
    const float2 variation = float2(0.0F)) -> Scattered {
    const bool fixed = scatter.density.least == 1.0F && scatter.size.least == 1.0F && scatter.gain.least == 1.0F;
    const auto plain = [](const metal_varying_parameters number, const float2) __attribute__((always_inline)) { return number.value; };
    const auto sampled = [&]() __attribute__((always_inline)) {
        const auto density_at = [&](const float2 site) __attribute__((always_inline)) {
            return scatter.density.least == 1.0F ? scatter.density.value : varied(scatter.density.value, scatter.density.least, read.sample(site).x);
        };
        const auto attributes_at = [&](const float2 site) __attribute__((always_inline)) {
            const bool reads_attrs = scatter.size.least != 1.0F || scatter.gain.least != 1.0F;
            const float3 values = reads_attrs ? read.sample(site) : float3(1.0F);
            return float2(scatter.size.least == 1.0F ? scatter.size.value : varied(scatter.size.value, scatter.size.least, values.y),
                scatter.gain.least == 1.0F ? scatter.gain.value : varied(scatter.gain.value, scatter.gain.least, values.z));
        };
        return scatter_element_evaluated(scatter, lattice, cell, finest, keep, density_at, attributes_at, population, variation);
    };
    return fixed ? scatter_element_when(scatter, lattice, cell, finest, plain, keep, population, variation) : sampled();
}

[[gnu::always_inline]] static inline auto scatter_element(const metal_scatter_parameters scatter, const Scatter_lattice lattice, const int2 cell, const float finest, const Sampled_scatter_reader read)
    -> Scattered {
    return scatter_element_when(scatter, lattice, cell, finest, read, [](const float2) __attribute__((always_inline)) { return true; }, scatter_population(scatter));
}
