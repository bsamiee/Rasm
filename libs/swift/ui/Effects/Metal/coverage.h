#pragma once

#include <metal_stdlib>

#include "graphics/effects/blur.h"
#include "graphics/effects/coverage.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"
#include "graphics/shading/scatter.h"
#include "graphics/shading/varying.h"
#include "surface.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Site {
    float4 bounds;
    float2 position;
    float pixel;
    metal_display_encoding encoding;
    metal::texture2d<half> image;
    half4 color = half4(0.0H);
    const device half4* colors = nullptr;
    const device uchar* payload = nullptr;

    auto extent() const -> float2 { return metal::max(bounds.zw, float2(1e-4F)); }

    auto uv() const -> float2 { return (position - bounds.xy) / extent(); }

    auto centered() const -> float2 { return position - bounds.xy - 0.5F * bounds.zw; }

    auto half_size() const -> float2 { return 0.5F * extent(); }

    auto side() const -> float { return metal::min(extent().x, extent().y); }

    auto texel() const -> float2 { return (position - bounds.xy) / pixel; }

    auto center() const -> half4 { return color; }

    auto straight(const uint index) const -> float4 { return unpremultiply(float4(colors[index])); }

    auto light(const uint index) const -> float3 { return display_decoded(straight(index).rgb, encoding); }

    auto ink(const uint index) const -> float4 { return unpremultiply(linear(colors[index])); }

    auto linear(const half4 stored) const -> float4 { return display_decoded_premultiplied(float4(stored), encoding); }

    auto shown(const float4 light) const -> half4 { return half4(display_encoded_premultiplied(light, encoding)); }

    template <typename T>
    auto items() const -> const device T* {
        return reinterpret_cast<const device T*>(payload);
    }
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

static inline auto blur_raster_coverage(const metal::texture2d<float> image, const float2 uv, const float2 extent, const shader_blur_raster field) -> float {
    const float2 size = field.extent.zw;
    const float2 local = fitted_coverage_uv(field.fit, uv, extent, size) * size - 0.5F;
    const auto interpolated = [&]() {
        const float2 corner = metal::floor(local);
        const float2 share = local - corner;
        const float2 low = (1.0F - share) * float2(corner >= 0.0F);
        const float2 high = share * float2(corner + 1.0F < size);
        const auto pair = [&, at = int2(field.extent.xy + corner)](const int row) {
            const auto texels = image.block_read<2, 1>(edge_texels, at, int2(0, row));
            return float2(texels.value<0, 0>()[field.channel], texels.value<1, 0>()[field.channel]);
        };
        const float4 weights = float4(low.x, high.x, low.x, high.x) * float4(low.yy, high.yy);
        const float4 corners(pair(0), pair(1));
        const float value = metal::dot(corners, weights);
        const float covered = metal::dot(weights, float4(1.0F));
        const float edge = field.feather * 0.5F;
        return edge > 0.0F ? covered * metal::smoothstep(-edge, edge, -value / metal::max(covered, FLT_MIN)) : metal::saturate(value);
    };
    return metal::all(local > -1.0F) && metal::all(local < size) ? interpolated() : 0.0F;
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
static inline auto covered(const shader_coverage field, const Site at, const Color color) -> float {
    const float2 uv = at.uv();
    const float2 local = at.position - at.bounds.xy;
    const float side = metal::max(metal::min(at.bounds.z, at.bounds.w), 1e-4F);
    const float2 point = (local - 0.5F * at.bounds.zw) / side;
    const auto ramped = [&] {
        const float2 axis = field.shape.zw - field.shape.xy;
        return safe_div(metal::dot(uv - field.shape.xy, axis), metal::length_squared(axis), 0.0F);
    };
    const auto rounded = [&] {
        const float2 offset = local - field.shape.xy * at.bounds.zw;
        const float distance = rounded_rectangle(offset.x, offset.y, field.shape.zw * at.bounds.zw, field.radius * side, true);
        return 1.0F - metal::smoothstep(-0.5F, 0.5F, distance / metal::max(field.feather * side, 1e-4F));
    };
    const auto clouded = [&] { return metal::smoothstep(-0.16F, 0.16F, fbm((point - field.shape.zw) / field.shape.x, {.detail = field.shape.y - 1.0F, .roughness = 0.5F, .lacunarity = 2.0F}, field.seed)); };
    const auto clustered = [&] {
        const auto plain = [](const float value) { return metal_varying_parameters{{}, value, 1.0F}; };
        const auto law = [](const float most) { return metal_distribution_parameters{{}, metal_distribution_code_power, 0.0F, 2.0F, 1.0F, most, 0U}; };
        const metal_distribution_parameters fixed{{}, metal_distribution_code_fixed, 0.0F, 0.0F, 0.0F, 1.0F, 0U};
        const metal_scatter_parameters scatter{
            .density = plain(field.shape.z),
            .size = plain(field.shape.y),
            .gain = plain(1.0F),
            .size_spread = law(2.0F),
            .gain_spread = fixed,
            .ranks = packed_float4(1.0F, 1.0F, 0.0F, 0.0F),
            .seed = {as_type<int>(field.seed), 0U, 0U},
            .spacing = field.shape.x,
            .onset = 0.5F,
            .recession = 1.0F,
            .levels = 1U,
            .layers = 1U
        };
        return scatter_covered(scatter, 1.0F, point, at.pixel / side, [](const metal_varying_parameters number, const float2) __attribute__((always_inline)) { return number.value; });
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
            const float distance =
                field.shape.z > 0.0F && field.radius > 0.0F ? superellipse(float2(field.radius / field.shape.z, field.radius), 2.0F)(offset.x, offset.y).distance : metal::abs(offset.y) - field.radius;
            return defocus_fraction(distance, field.feather, field.shape.w);
        }
        case shader_coverage_kind_rounded:
            return rounded();
        case shader_coverage_kind_clouds:
            return clouded();
        case shader_coverage_kind_clusters:
            return clustered();
        case shader_coverage_kind_light:
            return light_coverage(field, display_decoded_premultiplied(float4(color()), at.encoding));
        case shader_coverage_kind_stretched:
        case shader_coverage_kind_contained:
        case shader_coverage_kind_covering:
            return imaged();
        }
    };
    return coverage_value(field, shared());
}

template <typename Color>
static inline auto varied(const shader_varying number, const Site at, const Color color) -> float {
    return varied(number.value, number.least, covered(number.coverage, at, color));
}

// --- [SCATTER]

template <typename Color>
struct Scatter_reader {
    Site frame;
    shader_scatter placement;
    packed_float2 center;
    packed_float2 scale;
    [[no_unique_address]] Color color;

    [[gnu::always_inline]] auto at(const shader_coverage coverage, const metal_varying_parameters number, const float2 site) const -> float {
        const float2 position = metal::fma(site, float2(scale), float2(center));
        return number.least == 1.0F ? number.value
                                    : varied(number.value, number.least, covered(coverage, with<&Site::position>(frame, position), [sample = color, position] { return sample(position); }));
    }
};

template <typename Color>
static inline auto scatter_reader(const shader_scatter placement, const Site frame, const Color color, const float2 center, const float2 scale) -> Scatter_reader<Color> {
    return {frame, placement, packed_float2(center), packed_float2(scale), color};
}

template <typename Color>
static inline auto scatter_reader(const shader_scatter placement, const Site frame, const Color color) -> Scatter_reader<Color> {
    return scatter_reader(placement, frame, color, swiftui_rect_center(frame.bounds), float2(metal::min(frame.bounds.z, frame.bounds.w)));
}

template <typename Color>
[[gnu::always_inline]] static inline auto scatter_density(const metal_scatter_parameters scatter, const Scatter_reader<Color> read, const float2 site) -> float {
    return read.at(read.placement.density, scatter.density, site);
}

template <typename Color>
[[gnu::always_inline]] static inline auto scatter_values(const metal_scatter_parameters scatter, const Scatter_reader<Color> read, const float2 site) -> float2 {
    return float2(read.at(read.placement.size, scatter.size, site), read.at(read.placement.gain, scatter.gain, site));
}

template <typename Color>
[[gnu::always_inline]] static inline auto scatter_drive(const metal_scatter_parameters scatter, const Scatter_reader<Color> read, const float2 site) -> metal::float2x2 {
    const auto attractor = [&](const metal_varying_parameters number, const float2 at) { return read.at(read.placement.attractor, number, at); };
    return metal::float2x2(scatter_pull(scatter, attractor, site), scatter_stream(scatter, read, site));
}
