#pragma once

#include <metal_stdlib>

#include "graphics/effects/blur.h"
#include "graphics/effects/coverage.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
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

template <typename Color>
[[gnu::always_inline]] static inline auto covered(const shader_coverage field, const Site at, const Color color) -> float {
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
        const float distance = Rounded_rectangle{field.shape.zw * at.bounds.zw, float4(field.radius * side), 1.0F}(offset.x, offset.y).distance;
        return 1.0F - metal::smoothstep(-0.5F, 0.5F, distance / metal::max(field.feather * side, 1e-4F));
    };
    const auto clouded = [&] {
        constexpr uint most_octaves = 8U;
        const float2 place = (point - field.shape.zw) / field.shape.x;
        const float2 level = octave_fold<most_octaves>(float2(0.0F), {.detail = field.shape.y - 1.0F, .roughness = 0.5F, .lacunarity = 2.0F}, [&](const float2 sum, const Octave octave) {
            return sum + octave.weight * octave.amplitude * float2(gradient_noise(place * octave.frequency, branch(branch(0U, octave.index), field.seed)), 1.0F);
        });
        return metal::smoothstep(-0.16F, 0.16F, safe_div(level.x, level.y));
    };
    const auto clustered = [&] {
        constexpr uint across = 4U;
        constexpr float smallest_share = 0.25F;
        const uint seed = seeded({as_type<int>(field.seed), 0U, 0U});
        const float2 place = point / field.shape.x + unit_draws(int4(0), branch(seed, 0U)).xy;
        const float2 finest_widest = float2(2.0F * at.pixel / side, field.shape.y * metal::rsqrt(smallest_share)) / field.shape.x;
        const int2 first = int2(metal::floor(place - metal::max(finest_widest.x, finest_widest.y)));
        const uint4 columns = as_type<uint>(first.x) + uint4(0U, 1U, 2U, 3U);
        const uint4 seeds = mixed_word(cell_root(branch(seed, 1U)) + columns);
        return fold(Steps<across>(), 0.0F, [&](const uint index, const float held) {
            const uint row = as_type<uint>(first.y) + index;
            const uint4 mixed = mixed_word(mixed_word(mixed_word(seeds + row)));
            const auto draw = [&](const int axis) { return unit_draws(cell_word(mixed, axis)); };
            const float4 x = place.x - (float4(as_type<int4>(columns)) + draw(0));
            const float4 y = place.y - (float(as_type<int>(row)) + draw(1));
            const float4 radius = finest_widest.y * metal::sqrt(smallest_share / metal::mix(float4(smallest_share), float4(1.0F), draw(3)));
            const float4 seen = metal::max(radius, finest_widest.x);
            const float4 cover = (radius * radius) / (seen * seen) * (1.0F - metal::smoothstep(float4(0.0F), seen, metal::sqrt(x * x + y * y)));
            const float4 shares = metal::select(float4(0.0F), cover, draw(2) < field.shape.z);
            return unrolled<0, 4>(held, [&](const int lane, const float sum) { return sum + (1.0F - sum) * shares[lane]; });
        });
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
[[gnu::always_inline]] static inline auto varied(const shader_varying number, const Site at, const Color color) -> float {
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
[[gnu::always_inline]] static inline auto scatter_reader(const shader_scatter placement, const Site frame, const Color color, const float2 center, const float2 scale) -> Scatter_reader<Color> {
    return {frame, placement, packed_float2(center), packed_float2(scale), color};
}

template <typename Color>
[[gnu::always_inline]] static inline auto scatter_reader(const shader_scatter placement, const Site frame, const Color color) -> Scatter_reader<Color> {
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
