#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "effects.h"
#include "effects/blur.h"
#include "graphics/shading/aperture.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/optics.h"
#include "graphics/shading/primitives.h"
#include "surface.h"

#pragma METAL fp math_mode(fast)

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

static inline auto weighed(const half4 color, const float weight) -> metal::float2x4 { return weight * metal::float2x4(float4(color), float4(1.0F)); }

static inline auto averaged(const metal::float2x4 sum) -> half4 { return half4(sum[0] / sum[1]); }

static inline auto covered(const half4 light) -> half4 { return half4(light.rgb, metal::saturate(light.a)); }

static inline auto blur_layer_linear(const float4 color, const uint encoding) -> float4 {
    return encoding >= 2U ? premultiply(float4(display_decoded(unpremultiply(color).rgb, encoding), color.a))
         : encoding == 1U ? float4(display_p3_to_srgb * color.rgb, color.a)
                          : color;
}

static inline auto blur_layer_display(const float4 color, const uint encoding) -> half4 {
    return half4(encoding >= 2U ? premultiply(float4(display_encoded(unpremultiply(color).rgb, encoding), color.a))
               : encoding == 1U ? float4(srgb_to_display_p3 * color.rgb, color.a)
                                : color);
}

static inline auto blur_layer_dither(const half4 color, const float2 position, const uint encoding) -> half4 {
    const bool sdr = encoding >= 2U && metal::all(color.rgb >= 0.0H) && metal::all(color.rgb <= color.a);
    return sdr ? dithered(color, position) : color;
}

static inline auto blur_layer_sample(const SwiftUI::Layer layer, const float2 position, const float4 bounds, const uint encoding) {
    const float2 inset = metal::min(0.5F * metal::fwidth(position), 0.5F * bounds.zw);
    return [=](const float2 point) __attribute__((always_inline)) {
        const float2 bounded = metal::clamp(point, bounds.xy + inset, bounds.xy + bounds.zw - inset);
        return blur_layer_linear(float4(layer.sample(bounded)), encoding);
    };
}

static inline auto variable_radius(const SwiftUI::Layer layer, const float2 position, const float4 bounds, const float4 options, const float coverage, const uint encoding) -> half4 {
    const float radius = options.x * coverage;
    const auto tap = blur_taps(blur_layer_sample(layer, position, bounds, encoding), Blur_domain{bounds, Blur_edge(uint(options.z))});
    const Blur_footprint footprint{position, radius, metal::clamp(options.y, 1.0F, 24.0F), 0.5F, 1.0F};
    return radius >= 0.25F ? blur_layer_display(blur_spiral(tap, footprint), encoding) : swiftui_sample_inside(layer, position, bounds);
}

}

[[stitchable]] half4 gaussian_blur(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size, const half4 gray, const half4 red) {
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float radius = uniforms.params0.x;
    const uint encoding = swiftui_display_encoding(gray, red);
    const auto tap = blur_taps(blur_layer_sample(layer, position, bounds, encoding), Blur_domain{bounds, Blur_edge(uint(uniforms.params1.y))});
    const float2 pixel = metal::fwidth(position);
    const float pixel_length = metal::max(metal::fast::length(pixel) * M_SQRT1_2_F, FLT_MIN);
    const half4 center = swiftui_sample_inside(layer, position, bounds);
    const float limit = metal::clamp(uniforms.params1.x, 1.0F, 24.0F);
    const auto filtered = [&]() {
        return metal::all(uniforms.params0.yz == 0.0F) ? blur_spiral(tap, Blur_footprint{position, radius, limit, uniforms.params0.w / radius, 1.0F})
                                                     : blur_gaussian(tap, Blur_footprint{position, radius, limit, uniforms.params0.w, 1.0F}, float3(uniforms.params0.yz, pixel_length));
    };
    return radius >= 0.25F ? blur_layer_display(filtered(), encoding) : center;
}

[[stitchable]] half4 dual_kawase_blur(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size, const half4 gray, const half4 red) {
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float radius = uniforms.params0.x;
    const bool flat = (uniforms.flags & shader_blur_flags_no_karis) != 0U;
    const uint encoding = swiftui_display_encoding(gray, red);
    const auto tap = blur_taps(blur_layer_sample(layer, position, bounds, encoding), Blur_domain{bounds, Blur_edge(uint(uniforms.params0.z))});
    const auto shared = [&](const float2 offset, const float share) __attribute__((always_inline)) {
        const auto sample = tap(position + offset, share);
        return sample * (flat ? 1.0F : karis_weight(blur_average(sample)));
    };
    const auto ring = [&](const float2 corner, const float) { return shared(corner, 2.0F) + shared(corner + float2(-corner.y, corner.x), 1.0F); };
    const auto pyramid = [&](const auto& self, const float stage, const metal::float2x4 sum) -> float4 {
        if (stage <= uniforms.params0.y) {
            const float footprint = radius * metal::exp2(1.0F - stage);
            [[clang::musttail]] return self(self, stage + 1.0F, radial_sum(sum, float2(0.45F * footprint), M_PI_2_F, 4.0F, ring));
        }
        return blur_average(sum);
    };
    return radius >= 0.25F ? blur_layer_display(pyramid(pyramid, 1.0F, shared(float2(0.0F), 4.0F)), encoding) : swiftui_sample_inside(layer, position, bounds);
}

[[stitchable]] half4 variable_mask_blur(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size, const half4 gray, const half4 red) {
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float2 local = position - bounds.xy - uniforms.params0.yz * bounds.zw;
    const float radius = uniforms.params0.x * blur_mask_coverage(local, bounds.zw, uniforms.params1, uniforms.flags != 0U);
    const uint encoding = swiftui_display_encoding(gray, red);
    const auto tap = blur_taps(blur_layer_sample(layer, position, bounds, encoding), Blur_domain{bounds, Blur_edge::transparent});
    const Blur_footprint footprint{position, radius, metal::max(uniforms.params0.w, 1.0F), 0.5F, 1.0F};
    return radius >= 0.25F ? blur_layer_dither(blur_layer_display(blur_spiral(tap, footprint), encoding), position, encoding) : swiftui_sample_inside(layer, position, bounds);
}

[[stitchable]] half4 field_radius_blur(
    const float2 position, const SwiftUI::Layer layer, const float4 bounds, const float4 options, const float4 shape, const float4 control, const half4 gray, const half4 red) {
    return variable_radius(layer, position, bounds, options, analytic_coverage(position, bounds, shape, control), swiftui_display_encoding(gray, red));
}

[[stitchable]] half4 image_radius_blur(const float2 position,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const float4 options,
    const float4,
    const float4 control,
    const half4 gray,
    const half4 red,
    const metal::texture2d<half> image) {
    return variable_radius(layer, position, bounds, options, texture_coverage(swiftui_normalized_uv(position, bounds), bounds.zw, control, image), swiftui_display_encoding(gray, red));
}

[[stitchable]] half4 backdrop_blur(
    const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size, const half4 arg_primary, const half4 gray, const half4 red) {
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const uint encoding = swiftui_display_encoding(gray, red);
    const float4 primary = unpremultiply(blur_layer_linear(float4(arg_primary), encoding));
    const float radius = uniforms.params0.x;
    const auto tap = blur_taps(blur_layer_sample(layer, position, bounds, encoding), Blur_domain{bounds, Blur_edge::transparent});
    const Blur_footprint footprint{position, radius, metal::max(uniforms.params0.z, 1.0F), 0.55F, 1.2F};
    const float4 sampled = radius >= 0.25F ? blur_spiral(tap, footprint) : blur_layer_linear(float4(swiftui_sample_inside(layer, position, bounds)), encoding);
    return blur_layer_dither(blur_layer_display(blur_tint(sampled, metal::min(uniforms.params0.y, 2.0F), primary), encoding), position, encoding);
}

[[stitchable]] half4 directional_radial_blur(
    const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size, const half4 gray, const half4 red) {
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float strength = uniforms.params0.x;
    const uint encoding = swiftui_display_encoding(gray, red);
    const auto sample = blur_taps(blur_layer_sample(layer, position, bounds, encoding), Blur_domain{bounds, Blur_edge::transparent});
    const auto tap = [&](const float2 point) { return sample(point, 1.0F)[0]; };
    const float count = metal::max(1.0F, uniforms.params1.x);
    return strength >= 0.25F ? blur_layer_display(blur_directional(tap, position, bounds, uniforms.params0, uniforms.mode, count), encoding) : swiftui_sample_inside(layer, position, bounds);
}

[[stitchable]] half4 spectral_rainbow_blur(
    const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size, const half4 gray, const half4 red) {
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float spread = uniforms.params0.x;
    const float2 axis = spread * bearing(uniforms.params0.y);
    const uint encoding = swiftui_display_encoding(gray, red);
    const auto sample = blur_taps(blur_layer_sample(layer, position, bounds, encoding), Blur_domain{bounds, Blur_edge::transparent});
    const auto tap = [&](const float2 point) { return sample(point, 1.0F)[0]; };
    return spread >= 0.1F ? blur_layer_display(blur_spectral(tap, position, axis), encoding) : swiftui_sample_inside(layer, position, bounds);
}

[[stitchable]] half4 optical_bokeh_dof(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float confusion = uniforms.params0.x;
    const auto tap = tapped(layer, position, bounds);
    const half4 center = tap(float2(0.0F));
    const auto blurred = [&]() {
        const float taps = metal::max(1.0F, uniforms.params2.y);
        const rasm_metal_iris_parameters iris = {int(uniforms.params1.x), uniforms.params1.y, uniforms.params1.z, uniforms.params1.w, uniforms.params2.x, 1.0F};
        const auto outline = iris_outline(iris);
        const auto aperture = iris_tap(iris, uniforms.params0.y);
        const metal::float2x4 sum = radial_sum(metal::float2x4(0.0F), dithered_bearing(position), math_golden_angle, taps, [&](const float2 heading, const float index) {
            const float2 point = heading * metal::fast::sqrt((index + 0.5F) / taps);
            const float4 color = float4(tap(point * confusion));
            const float luma = metal::max(rec709_luma(color.rgb), 0.0F);
            const float4 weights = aperture(outline(point), 1.0F) * float4(float3(1.0F + uniforms.params0.z * luma * luma * luma), 1.0F);
            return metal::float2x4(color * weights, weights);
        });
        return covered(half4(safe_div(sum[0], sum[1], float4(center))));
    };
    return confusion >= 0.25F ? blurred() : center;
}

[[stitchable]] half4 velocity_motion_blur(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float2 velocity = uniforms.params0.xy;
    const float jitter = ign_dither(position) - 0.5F;
    const auto tap = tapped(layer, position, bounds);
    const half4 center = tap(float2(0.0F));
    const auto exposed = [&](const float time) { return weighed(tap(velocity * (uniforms.params0.z * 0.5F * time)), 1.0F - 0.45F * metal::abs(time)); };
    const auto smeared = [&](const auto... step) { return averaged((weighed(center, 1.0F) + ... + exposed((float(step) + jitter) / 5.5F))); };
    return metal::fast::length(velocity) >= 0.25F ? smeared(-5, -4, -3, -2, -1, 0, 1, 2, 3, 4, 5) : center;
}

[[stitchable]] half4 anisotropic_kuwahara(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float radius = uniforms.params0.x;
    const auto tap = tapped(layer, position, bounds);
    const half4 center = tap(float2(0.0F));
    const auto filtered = [&]() {
        const auto slope = [&](const float2 side) { return float3(tap(side).rgb) - float3(tap(-side).rgb); };
        const float3 across = slope(float2(1.0F, 0.0F));
        const float3 down = slope(float2(0.0F, 1.0F));
        const float2 tensor = float2(metal::length_squared(across) - metal::length_squared(down), 2.0F * metal::dot(across, down));
        const float2 turn = metal::fast::sqrt(metal::saturate(0.5F + float2(0.5F, -0.5F) * safe_div(tensor.x, metal::fast::length(tensor), 1.0F)));
        const metal::float2x2 sector = metal::max(radius * 0.5F, 0.75F) * metal::float2x2(bearing(-0.11F), 2.0F * bearing(0.11F));
        const metal::float2x2 first = rotation(float2(turn.x, metal::copysign(turn.y, tensor.y))) * sector;
        const metal::float2x4 sum = radial_sum(metal::float2x4(0.0F), first, M_PI_4_F, 8.0F, [&](const metal::float2x2 spokes, const float) {
            const half4 inner = tap(spokes[0]);
            const half4 outer = tap(spokes[1]);
            const float contrast = metal::fast::powr(5.0F * metal::fast::distance(float3(inner.rgb), float3(outer.rgb)), uniforms.params0.y);
            return weighed((inner + outer) * 0.5H, 1.0F / (1.0F + contrast));
        });
        return half4(safe_div(sum[0], sum[1], float4(center)));
    };
    return radius >= 0.75F && center.a >= 1e-4H ? filtered() : center;
}

[[stitchable]] half4 adaptive_sharpen(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float2 reach = float2(uniforms.params0.y, 0.0F);
    const auto tap = tapped(layer, position, bounds);
    const half4 center = tap(float2(0.0F));
    const auto sharpened = [&](const half3 north, const half3 south, const half3 west, const half3 east) {
        const half3 low = metal::min3(center.rgb, metal::min(north, south), metal::min(west, east));
        const half3 high = metal::max3(center.rgb, metal::max(north, south), metal::max(west, east));
        const half3 range = high - low;
        const half gain = half(uniforms.params0.x) * (1.0H - metal::smoothstep(0.2H, 0.85H, metal::max3(range.r, range.g, range.b)));
        const half3 detail = center.rgb - 0.25H * (north + south + west + east);
        const half3 least = low - 0.05H * metal::abs(low);
        const half3 most = high + 0.05H * metal::abs(high);
        return half4(metal::clamp(center.rgb + detail * gain, least, most), center.a);
    };
    return center.a >= 1e-4H ? sharpened(tap(-reach.yx).rgb, tap(reach.yx).rgb, tap(-reach).rgb, tap(reach).rgb) : center;
}

[[stitchable]] half4 non_local_means_denoise(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float sigma = uniforms.params0.x;
    const auto tap = tapped(layer, position, bounds);
    const half4 center = tap(float2(0.0F));
    const auto similar = [&](const int index) {
        const float2 cell = float2(int2(index % 3, index / 3) - 1);
        const half4 color = tap(cell * uniforms.params0.y);
        const float difference = metal::distance_squared(float3(color.rgb), float3(center.rgb));
        return weighed(color, gaussian_weight(difference + 0.2F * sigma * sigma * metal::length_squared(cell), sigma));
    };
    const auto denoised = [&](const auto... index) { return averaged((weighed(center, 1.0F) + ... + similar(index))); };
    return center.a >= 1e-4H ? denoised(0, 1, 2, 3, 5, 6, 7, 8) : center;
}

[[stitchable]] half4 diffraction_psf(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float radius = uniforms.params0.x;
    const float blades = uniforms.params0.y;
    const auto tap = tapped(layer, position, bounds);
    const half4 center = tap(float2(0.0F));
    const auto glare = [&](const float2 offset) __attribute__((always_inline)) {
        const float3 color = float3(tap(offset).rgb);
        return color * metal::max(rec709_luma(color) - uniforms.params0.z, 0.0F);
    };
    const auto starred = [&]() {
        const float3 sum = radial_sum(
            float3(0.0F), radius * bearing(uniforms.params1.x), M_PI_F / blades, 2.0F * blades, [&](const float2 spoke, const float) { return glare(0.5F * spoke) / 2.0F + glare(spoke) / 3.0F; });
        return screen_surface(center, half3(sum * (uniforms.params0.w / (4.0F * blades))));
    };
    return radius >= 0.5F ? starred() : center;
}

[[stitchable]] half4 chromatic_fringe(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float separation = uniforms.params0.x;
    const float2 radial = swiftui_normalized_uv(position, bounds) * 2.0F - 1.0F;
    const float2 shift = separation * metal::select(bearing(uniforms.params0.y), radial, bool2(uniforms.mode == 0U));
    const auto tap = tapped(layer, position, bounds);
    const half4 center = tap(float2(0.0F));
    const auto fringed = [&](const half4 red, const half4 blue) { return half4(red.r, center.g, blue.b, metal::max3(center.a, red.a, blue.a)); };
    return metal::abs(separation) >= 0.05F ? fringed(tap(shift), tap(-shift)) : center;
}
