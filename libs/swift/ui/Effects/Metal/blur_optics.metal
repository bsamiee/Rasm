#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "effects.h"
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

static inline auto variable_radius(const SwiftUI::Layer layer, const float2 position, const float4 bounds, const float4 options, const float coverage) -> half4 {
    const float radius = options.x * coverage;
    const half4 center = swiftui_sample_inside(layer, position, bounds);
    const float2 inset = metal::min(0.5F * metal::fwidth(position), 0.5F * bounds.zw);
    const auto blurred = [&]() {
        const float taps = metal::clamp(options.y, 1.0F, 24.0F);
        const auto gather = [&](const float2 ray, const float index) {
            const float area = (index + 1.0F) / taps;
            const float2 point = position + ray * metal::fast::sqrt(area);
            const bool inside = swiftui_contains(point, bounds);
            const auto sample = [&]() { return layer.sample(metal::clamp(point, bounds.xy + inset, bounds.xy + bounds.zw - inset)); };
            const half4 color = options.z == 1.0F ? sample() : inside ? layer.sample(point) : half4(0.0H);
            const float weight = inside || options.z != 2.0F ? gaussian_weight(area, 0.5F) : 0.0F;
            return weighed(color, weight);
        };
        return averaged(radial_sum(weighed(center, 1.0F), radius * dithered_bearing(position), math_golden_angle, taps, gather));
    };
    return radius >= 0.25F ? blurred() : center;
}

template <typename Tap>
static inline auto spiral_blur(const Tap tap, const metal::float2x4 center, const float2 edge, const float taps, const float sigma) -> half4 {
    return averaged(radial_sum(center, edge, math_golden_angle, taps, [&](const float2 spoke, const float index) {
        const float area = (index + 1.0F) / taps;
        return weighed(tap(spoke * metal::fast::sqrt(area)), gaussian_weight(area, sigma));
    }));
}

}

[[stitchable]] half4 gaussian_blur(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float radius = uniforms.params0.x;
    const auto tap = tapped(layer, position, bounds);
    const half4 center = tap(float2(0.0F));
    const float limit = metal::clamp(uniforms.params1.x, 1.0F, 24.0F);
    const float resolution = metal::min(metal::ceil(radius), limit);
    const auto gathered = [&](const auto& self, const metal::float2x4 sum, const float2 indices) -> half4 {
        const float2 positions = radius * (indices / metal::max(resolution, 1.0F));
        const float2 weights = metal::select(float2(0.0F), gaussian_weight(positions * positions, uniforms.params0.w), indices <= resolution);
        const float weight = weights.x + weights.y;
        const float shift = positions.x + (positions.y - positions.x) * safe_div(weights.y, weight, 0.0F);
        return indices.x <= resolution && weight > FLT_MIN ? self(self, sum + weighed(tap(uniforms.params0.yz * shift), weight) + weighed(tap(-uniforms.params0.yz * shift), weight), indices + 2.0F)
                                                           : averaged(sum);
    };
    return radius < 0.25F                            ? center
           : metal::all(uniforms.params0.yz == 0.0F) ? spiral_blur(tap, weighed(center, 1.0F), radius * dithered_bearing(position), limit, uniforms.params0.w / radius)
                                                     : gathered(gathered, weighed(center, 1.0F), float2(1.0F, 2.0F));
}

[[stitchable]] half4 dual_kawase_blur(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float radius = uniforms.params0.x;
    const bool flat = (uniforms.flags & shader_blur_flags_no_karis) != 0U;
    const auto tap = tapped(layer, position, bounds);
    const half4 center = tap(float2(0.0F));
    const auto shared = [=](const half4 color, const float share) __attribute__((always_inline)) { return weighed(color, share * metal::select(karis_weight(float4(color)), 1.0F, flat)); };
    const auto ring = [&](const float2 corner, const float) { return shared(tap(corner), 2.0F) + shared(tap(corner + float2(-corner.y, corner.x)), 1.0F); };
    const auto pyramid = [&](const auto& self, const float stage, const metal::float2x4 sum) -> half4 {
        if (stage <= uniforms.params0.y) {
            const float footprint = radius * metal::exp2(1.0F - stage);
            [[clang::musttail]] return self(self, stage + 1.0F, radial_sum(sum, float2(0.45F * footprint), M_PI_2_F, 4.0F, ring));
        }
        return averaged(sum);
    };
    return radius >= 0.25F ? pyramid(pyramid, 1.0F, shared(center, 4.0F)) : center;
}

[[stitchable]] half4 variable_mask_blur(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float2 local = position - bounds.xy - uniforms.params0.yz * bounds.zw;
    const float feather = metal::max(uniforms.params1.w * metal::min(bounds.z, bounds.w), 1.0F);
    const float distance = sdf_continuous_squircle(local, metal::max(uniforms.params1.xy, 0.05F) * bounds.zw, uniforms.params1.z) / feather;
    const float radius = uniforms.params0.x * metal::select(metal::smoothstep(-0.5F, 0.5F, distance), metal::saturate(1.0F - distance), uniforms.flags != 0U);
    const auto tap = tapped(layer, position, bounds);
    const half4 center = tap(float2(0.0F));
    return radius >= 0.25F ? dithered(spiral_blur(tap, weighed(center, 1.0F), radius * dithered_bearing(position), uniforms.params0.w, 0.5F), position) : center;
}

[[stitchable]] half4 field_radius_blur(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const float4 options, const float4 shape, const float4 control) {
    return variable_radius(layer, position, bounds, options, analytic_coverage(position, bounds, shape, control));
}

[[stitchable]] half4 image_radius_blur(
    const float2 position, const SwiftUI::Layer layer, const float4 bounds, const float4 options, const float4, const float4 control, const metal::texture2d<half> image) {
    return variable_radius(layer, position, bounds, options, texture_coverage(swiftui_normalized_uv(position, bounds), bounds.zw, control, image));
}

[[stitchable]] half4 backdrop_blur(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size, const half4 arg_primary) {
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float4 primary = unpremultiply(float4(arg_primary));
    const float radius = uniforms.params0.x;
    const auto tap = tapped(layer, position, bounds);
    const half4 center = tap(float2(0.0F));
    const auto tinted = [&](const half4 color) {
        const half4 tint = half4(primary);
        const half3 saturated = metal::mix(half3(rec709_luma(color.rgb)), color.rgb, half(metal::min(uniforms.params0.y, 2.0F)));
        return dithered(half4(metal::mix(saturated, tint.rgb * color.a, tint.a), color.a), position);
    };
    return tinted(radius >= 0.25F ? spiral_blur(tap, weighed(center, 1.2F), radius * dithered_bearing(position), uniforms.params0.z, 0.55F) : center);
}

[[stitchable]] half4 directional_radial_blur(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float strength = uniforms.params0.x;
    const float2 local = position - bounds.xy - uniforms.params0.yz * bounds.zw;
    const float2 zoom = local / metal::max3(metal::fast::length(local), metal::fast::length(bounds.zw) * 0.5F, 1.0F);
    const float2 axis = metal::float3x2(bearing(uniforms.params0.w), zoom, float2(-zoom.y, zoom.x)) * float3(uniforms.mode == uint3(0U, 1U, 2U));
    const float jitter = ign_dither(position) - 0.5F;
    const auto tap = tapped(layer, position, bounds);
    const float count = metal::max(1.0F, uniforms.params1.x);
    const auto smeared = [&](const auto& self, const float index, const float4 sum) -> half4 {
        const float progress = 2.0F * (index + 0.5F + jitter) / count - 1.0F;
        return index < count ? self(self, index + 1.0F, sum + float4(tap(strength * progress * axis))) : half4(sum / count);
    };
    return strength >= 0.25F ? smeared(smeared, 0.0F, float4(0.0F)) : tap(float2(0.0F));
}

[[stitchable]] half4 spectral_rainbow_blur(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float spread = uniforms.params0.x;
    const float2 axis = spread * bearing(uniforms.params0.y);
    const auto tap = tapped(layer, position, bounds);
    const auto dispersed = [&](const auto... band) { return covered(half4((... + (float4(tap(axis * (float(band) * 0.5F - 1.0F))) * float4(optical_cie_d65_weights[band], 0.2F))))); };
    return spread >= 0.1F ? dispersed(0U, 1U, 2U, 3U, 4U) : tap(float2(0.0F));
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
