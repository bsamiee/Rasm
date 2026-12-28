#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/blur.h"
#include "graphics/effects/coverage.h"
#include "graphics/effects/light.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/distance_transform.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/filter.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float edt_unbounded = float(HALF_MAX);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto cast_share(const float distance, const float radius) -> float {
    return radius > 0.0F ? sdf_analytic_shadow(distance, radius / shader_shadow_deviations) : metal::saturate(0.5F - distance);
}

static inline auto glow_share(const float distance, const float radius) -> float {
    return radius > 0.0F ? gaussian_weight(metal::max(distance, 0.0F) * metal::max(distance, 0.0F), radius / shader_shadow_deviations) : 0.0F;
}

template <typename Shape, typename Ink>
[[gnu::always_inline]] static inline auto styled(const shader_layer_styles styles, const float4 base, const Shape shape, const Ink ink) -> float4 {
    const auto enabled = [&](const uint flags) { return (uint(styles.flags) & flags) != 0U; };
    const auto layer = [&](const shader_layer_effect_flags flag, const uint color, const float power, const auto share) {
        return enabled(flag) ? ink(color) * coverage_falloff(metal::saturate(share()), power) : float4(0.0F);
    };
    const float inside = base.a;
    const auto behind = [&] {
        const float4 shadow = layer(shader_layer_effect_flags_drop_shadow, 0U, styles.drop_shadow_falloff, [&] { return shape.cast(styles.drop_shadow_offset, styles.drop_shadow_radius); });
        const float4 glow = layer(shader_layer_effect_flags_outer_glow, 2U, styles.outer_glow_falloff, [&] { return shape.glow(styles.outer_glow_radius); });
        return blend_normal_premul(shadow, glow * (1.0F - inside));
    };
    const auto within = [&] {
        const bool inset = enabled(shader_layer_effect_flags_inner_shadow | shader_layer_effect_flags_satin);
        const float lit = inset ? shape.cast(styles.inner_shadow_offset, styles.inner_shadow_radius) : 0.0F;
        const float facing = enabled(shader_layer_effect_flags_bevel) ? shape.bevel(styles.facing, styles.bevel_depth) : 0.0F;
        const float4 shadow = layer(shader_layer_effect_flags_inner_shadow, 1U, styles.inner_shadow_falloff, [&] { return 1.0F - lit; });
        const float4 glow = layer(shader_layer_effect_flags_inner_glow, 3U, styles.inner_glow_falloff, [&] { return shape.core(styles.inner_glow_radius); });
        const float4 satin =
            layer(shader_layer_effect_flags_satin, 1U, styles.inner_shadow_falloff, [&] { return metal::abs(lit - shape.cast(-styles.inner_shadow_offset, styles.inner_shadow_radius)); });
        const float4 bevel = layer(shader_layer_effect_flags_bevel, facing >= 0.0F ? 5U : 6U, styles.bevel_falloff, [&] { return metal::abs(facing); });
        const float4 details = blend_normal_premul(blend_normal_premul(blend_normal_premul(shadow, glow), satin), bevel);
        return float4(details.rgb * inside + base.rgb * (1.0F - details.a), inside);
    };
    const float4 whole = blend_normal_premul(inside < 1.0F ? behind() : float4(0.0F), inside > 0.0F ? within() : base);
    return blend_normal_premul(whole, layer(shader_layer_effect_flags_stroke, 4U, 1.0F, [&] { return shape.stroke(styles.stroke_width, styles.stroke_position); }));
}

struct Measured_shape {
    metal::texture2d<float> field;
    float2 pixel;
    float3 nearest;

    auto distance(const float2 offset) const -> float {
        constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
        const float2 extent = float2(texture_extent(field));
        const float2 at = pixel - offset;
        const float2 held = metal::clamp(at, 0.5F, extent - 0.5F);
        return field.sample(linear, held).x + metal::length(at - held);
    }

    auto cast(const float2 offset, const float radius) const -> float { return cast_share(distance(offset), radius); }

    auto glow(const float radius) const -> float { return glow_share(nearest.x, radius); }

    auto core(const float radius) const -> float { return glow_share(-nearest.x, radius); }

    auto bevel(const float2 facing, const float depth) const -> float { return metal::dot(nearest.yz, facing) * glow_share(-nearest.x, depth); }

    auto stroke(const float width, const shader_stroke_position position) const -> float { return outline_coverage(nearest.x - 0.5F * width * (float(position) - 1.0F), width, 1.0F); }
};

struct Sampled_shape {
    Layer_site at;
    float taps;

    auto cast(const float2 offset, const float radius) const -> float {
        const auto tap = [&](const float2 point, const float weight) { return metal::float2x4(float4(float(at.sample(point).a) * weight), float4(weight)); };
        const float2 place = at.site.position - offset;
        return radius > 0.0F ? blur_disc(tap, Blur_footprint{place, radius, taps, 1.0F / shader_shadow_deviations}, at.site.pixel).x : float(at.sample(place).a);
    }

    auto inside() const -> float { return float(at.center().a); }

    auto glow(const float radius) const -> float { return 2.0F * (cast(float2(0.0F), radius) - inside()); }

    auto core(const float radius) const -> float { return 2.0F * (inside() - cast(float2(0.0F), radius)); }

    auto bevel(const float2 facing, const float depth) const -> float { return float(at.tap(facing * depth).a - at.tap(-facing * depth).a); }

    auto stroke(const float width, const shader_stroke_position position) const -> float {
        const auto [least, most] = fold(Steps<shader_outline_taps>(), float2(inside()), [&](const uint index, const float2 held) {
            const float near = float(at.tap((position == shader_stroke_position_center ? 0.5F : 1.0F) * width * bearing(math_tau * float(index) / float(shader_outline_taps))).a);
            return float2(metal::min(held.x, near), metal::max(held.y, near));
        });
        return (position == shader_stroke_position_inside ? inside() : most) - (position == shader_stroke_position_outside ? inside() : least);
    }
};

struct Layer_styles {
    shader_layer_styles record;

    [[gnu::always_inline]] auto operator()(const Layer_site at) const -> half4 {
        return at.site.shown(styled(record, at.site.linear(at.center()), Sampled_shape{at, record.taps}, [&](const uint name) { return at.site.linear(at.site.colors[name]); }));
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void edt_row_pass(metal::texture2d<half, metal::access::read> source [[texture(0)]],
    constant shader_edt& uniforms [[buffer(0)]],
    device ushort* offsets [[buffer(1)]],
    const uint2 line [[thread_position_in_grid]]) {
    edt_row(uniforms.width, line.x, line.y, offsets, [&](const uint2 pixel) { return (float(source.read(pixel).a) >= uniforms.alpha_threshold) != (uniforms.invert_mask != 0U); });
}

[[kernel]] void edt_col_pass(metal::texture2d<float, metal::access::write> field [[texture(0)]],
    constant shader_edt& uniforms [[buffer(0)]],
    const device packed_ushort2* offsets [[buffer(1)]],
    device packed_ushort2* sites [[buffer(2)]],
    const uint2 line [[thread_position_in_grid]]) {
    const Edt_line<2U> held{offsets, sites, uint2(uniforms.width, uniforms.height), line.x, line.y != 0U};
    held.nearest([&](const uint row, const int2 displacement, const uint slot) {
        const float2 reach = float2(displacement);
        const float side = held.polarity ? 1.0F : -1.0F;
        const float distance = metal::length(reach);
        field.write(displacement.y == INT_MAX ? float4(side * edt_unbounded, float3(0.0F)) : float4(side * (distance - 0.5F), side * reach / distance, 0.0F), uint2(line.x, row));
        return slot;
    });
}

[[kernel]] void image_layer_styles(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float> field [[texture(2)]],
    constant shader_layer_styles& styles [[buffer(0)]],
    const device float4* const colors [[buffer(1)]],
    constant metal_display_encoding& stored [[buffer(2)]],
    constant metal_display_encoding& shown [[buffer(3)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float4 base = display_decoded_premultiplied(source.read(gid), stored);
    const Measured_shape shape{field, shading::sample_position(gid), field.read(gid).xyz};
    output.write(display_encoded_premultiplied(styled(styles, base, shape, [&](const uint name) { return premultiply(colors[name]); }), shown), gid);
}

INSTANTIATE_EFFECT("layer_styles", SwiftUI::Layer, Layer_styles);
