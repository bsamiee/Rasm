#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "metal/shaders/shared/iris.h"
#include "metal/shaders/shared/msl/color.h"
#include "metal/shaders/shared/msl/filter.h"
#include "metal/shaders/shared/msl/math.h"
#include "metal/shaders/shared/msl/optics.h"
#include "metal/shaders/shared/msl/sdf.h"
#include "metal/shaders/shared/msl/swiftui.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename T>
inline auto gaussian_weight(const T x, const float sigma) -> T {
    return metal::exp(-(x * x) / (2.0F * sigma * sigma));
}

} // namespace

[[stitchable]] half4 gaussian_blur(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float radius = uniforms.params0.x;
    const float sigma = metal::max(uniforms.params0.w, radius * 0.42F);
    const float pairs = metal::min(radius * 0.5F, 12.0F);
    const float2 direction = safe_normalize(uniforms.params0.yz);
    const float2 axis = metal::select(float2(1.0F, 0.0F), direction, bool2(metal::any(direction != 0.0F)));
    const auto tap = [&](const float2 offset) { return swiftui_sample_clamped(layer, position + offset, bounds); };
    const half4 center = tap(float2(0.0F));
    const auto gathered = [&](const auto& self, const metal::half2x4 sum, const float pair) -> half4 {
        const float2 offsets = 2.0F * pair + float2(-0.5F, 0.5F);
        const float2 weights = gaussian_weight(offsets, sigma);
        const float weight = weights.x + weights.y;
        const float2 delta = axis * metal::min(safe_div(metal::dot(offsets, weights), weight), radius);
        const metal::half2x4 next = sum + half(weight) * metal::half2x4(tap(delta) + tap(-delta), half4(2.0H));
        return pair < pairs ? self(self, next, pair + 1.0F) : next[0] / next[1];
    };
    return radius >= 0.25F ? gathered(gathered, metal::half2x4(center, half4(1.0H)), 1.0F) : center;
}

[[stitchable]] half4 dual_kawase_blur(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float radius = uniforms.params0.x;
    const auto tap = [&](const float2 offset) { return swiftui_sample_clamped(layer, position + offset, bounds); };
    const half4 center = tap(float2(0.0F));
    const auto weighed = [&](const half4 color, const half share) -> metal::half2x4 {
        const float karis = metal::select(karis_weight(float4(color)), 1.0F, (uniforms.flags & 1U) != 0U);
        return share * half(karis) * metal::half2x4(color, half4(1.0H));
    };
    const auto blurred = [&]() -> half4 {
        const float2 spread = radius * float2(0.45F, -0.45F);
        // A diagonal plus its quarter turn lands on an axis at twice the spread
        const auto corner = [&](const float2 diagonal) { return weighed(tap(diagonal), 2.0H) + weighed(tap(diagonal + float2(-diagonal.y, diagonal.x)), 1.0H); };
        const metal::half2x4 sum = weighed(center, 4.0H) + corner(spread.xx) + corner(spread.xy) + corner(spread.yx) + corner(spread.yy);
        return sum[0] / sum[1];
    };
    return radius >= 0.25F ? blurred() : center;
}

[[stitchable]] half4 variable_mask_blur(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    constexpr float taps = 12.0F;
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 local = position - bounds.xy - uniforms.params0.yz * bounds.zw;
    const float2 half_extent = metal::max(uniforms.params1.xy, 0.05F) * bounds.zw;
    const float feather = metal::max(uniforms.params1.w * metal::min(bounds.z, bounds.w), 1.0F);
    const float distance = sdf_continuous_squircle(local, half_extent, uniforms.params1.z) / feather;
    const float mask = metal::select(metal::smoothstep(-0.5F, 0.5F, distance), metal::saturate(1.0F - distance), (uniforms.flags & 1U) != 0U);
    const float radius = uniforms.params0.x * mask;
    const float seed = ign_dither(position) * math_tau;
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const auto gathered = [&](const auto& self, const metal::half2x4 sum, const float index) -> half4 {
        const float reach = metal::sqrt(index / taps);
        const float theta = seed + index * math_golden_angle;
        const float2 offset = float2(metal::cos(theta), metal::sin(theta)) * (radius * reach);
        const half4 color = swiftui_sample_clamped(layer, position + offset, bounds);
        const metal::half2x4 next = sum + half(gaussian_weight(reach, 0.5F)) * metal::half2x4(color, half4(1.0H));
        return index < taps ? self(self, next, index + 1.0F) : next[0] / next[1];
    };
    const auto dithered = [&](const half4 color) { return half4(metal::max(color.rgb + dither_8bit_offset(position) * color.a, 0.0H), color.a); };
    return radius >= 0.25F ? dithered(gathered(gathered, metal::half2x4(base, half4(1.0H)), 1.0F)) : base;
}

[[stitchable]] half4 backdrop_blur(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    constexpr float taps = 14.0F;
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float radius = uniforms.params0.x;
    const float seed = ign_dither(position) * math_tau;
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const auto gathered = [&](const auto& self, const metal::half2x4 sum, const float index) -> half4 {
        const float reach = metal::sqrt(index / taps);
        const float theta = seed + index * math_golden_angle;
        const float2 offset = float2(metal::cos(theta), metal::sin(theta)) * (radius * reach);
        const half4 color = swiftui_sample_clamped(layer, position + offset, bounds);
        const metal::half2x4 next = sum + half(gaussian_weight(reach, 0.55F)) * metal::half2x4(color, half4(1.0H));
        return index < taps ? self(self, next, index + 1.0F) : next[0] / next[1];
    };
    const auto tinted = [&](const half4 color) -> half4 {
        const half4 tint = half4(uniforms.primary);
        const half3 saturated = metal::mix(half3(swiftui_luma(color.rgb)), color.rgb, half(metal::min(uniforms.params0.y, 2.0F)));
        const half3 mixed = metal::mix(saturated, tint.rgb * color.a, tint.a);
        return half4(metal::max(mixed + dither_8bit_offset(position) * color.a, 0.0H), color.a);
    };
    return radius >= 0.25F ? tinted(gathered(gathered, 1.2H * metal::half2x4(base, half4(1.0H)), 1.0F)) : base;
}

[[stitchable]] half4 directional_radial_blur(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    constexpr float reach = 6.0F;
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float strength = uniforms.params0.x;
    const float2 heading = float2(metal::cos(uniforms.params0.w), metal::sin(uniforms.params0.w));
    const float2 from_center = position - bounds.xy - uniforms.params0.yz * bounds.zw;
    const float2 zoom = from_center / metal::max3(metal::length(from_center), metal::length(bounds.zw) * 0.5F, 1.0F);
    const float2 around = metal::select(float2(-zoom.y, zoom.x), zoom, bool2(uniforms.mode == 1U));
    const float2 span = strength * metal::select(around, heading, bool2(uniforms.mode == 0U));
    const float jitter = ign_dither(position) - 0.5F;
    const auto smeared = [&](const auto& self, const float4 sum, const float index) -> half4 {
        const float4 next = sum + float4(swiftui_sample_clamped(layer, position + span * ((index + jitter) / reach), bounds));
        return index < reach ? self(self, next, index + 1.0F) : half4(next / (2.0F * reach + 1.0F));
    };
    return strength >= 0.25F ? smeared(smeared, float4(0.0F), -reach) : swiftui_sample_clamped(layer, position, bounds);
}

[[stitchable]] half4 spectral_rainbow_blur(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float spread = uniforms.params0.x;
    const float2 axis = float2(metal::cos(uniforms.params0.y), metal::sin(uniforms.params0.y));
    const auto band = [&](const uint index) -> float4 {
        const float2 offset = axis * ((float(index) * 0.5F - 1.0F) * spread);
        return float4(swiftui_sample_clamped(layer, position + offset, bounds)) * float4(optical_cie_d65_weights[index], 0.2F);
    };
    const auto spectral = [&](const auto... index) { return half4((... + band(index))); };
    return spread >= 0.1F ? spectral(0U, 1U, 2U, 3U, 4U) : swiftui_sample_clamped(layer, position, bounds);
}

[[stitchable]] half4 optical_bokeh_dof(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    constexpr float taps = 17.0F;
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float confusion = uniforms.params0.x;
    const rasm_metal_iris_parameters iris = {int(uniforms.params1.x), uniforms.params1.y, uniforms.params1.z, uniforms.params1.w, uniforms.params2.x, 1.0F};
    const float seed = ign_dither(position) * math_tau;
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const auto gathered = [&](const auto& self, const metal::float2x4 sum, const float index) -> half4 {
        const float theta = seed + index * math_golden_angle;
        const float2 point = float2(metal::cos(theta), metal::sin(theta)) * metal::sqrt((index + 0.5F) / taps);
        const float4 color = float4(swiftui_sample_clamped(layer, position + point * confusion, bounds));
        const float highlight = 1.0F + uniforms.params0.z * metal::powr(metal::max(metal::dot(color.rgb, color_rec709_luma), 0.0F), 3.0F);
        const float4 weights = iris_tap(iris, uniforms.params0.y, iris_outline(iris, point), 1.0F) * float4(float3(highlight), 1.0F);
        const metal::float2x4 next = sum + metal::float2x4(color * weights, weights);
        return index + 1.0F < taps ? self(self, next, index + 1.0F) : half4(safe_div(next[0], next[1], float4(base)));
    };
    return confusion >= 0.25F ? gathered(gathered, metal::float2x4(0.0F), 0.0F) : base;
}

[[stitchable]] half4 velocity_motion_blur(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    constexpr float reach = 5.0F;
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 span = uniforms.params0.xy * (uniforms.params0.z * 0.5F);
    const float jitter = ign_dither(position) - 0.5F;
    const half4 center = swiftui_sample_clamped(layer, position, bounds);
    const auto smeared = [&](const auto& self, const metal::float2x4 sum, const float index) -> half4 {
        const float along = (index + jitter) / (reach + 0.5F);
        const float4 color = float4(swiftui_sample_clamped(layer, position + span * along, bounds));
        const metal::float2x4 next = sum + (1.0F - 0.45F * metal::abs(along)) * metal::float2x4(color, float4(1.0F));
        return index < reach ? self(self, next, index + 1.0F) : half4(next[0] / next[1]);
    };
    return metal::length(uniforms.params0.xy) >= 0.25F ? smeared(smeared, metal::float2x4(float4(center), float4(1.0F)), -reach) : center;
}

[[stitchable]] half4 anisotropic_kuwahara(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float radius = uniforms.params0.x;
    const auto tap = [&](const float2 offset) { return swiftui_sample_clamped(layer, position + offset, bounds); };
    const half4 center = tap(float2(0.0F));
    const auto filtered = [&](const auto... index) -> half4 {
        const auto slope = [&](const float2 side) { return float3(tap(side).rgb) - float3(tap(-side).rgb); };
        const float3 across = slope(float2(1.0F, 0.0F));
        const float3 down = slope(float2(0.0F, 1.0F));
        const float angle = 0.5F * metal::atan2(2.0F * metal::dot(across, down), metal::length_squared(across) - metal::length_squared(down));
        const float reach = metal::max(radius * 0.5F, 0.75F);
        const auto polar = [&](const float theta, const float ring) { return float4(tap(float2(metal::cos(theta), metal::sin(theta)) * (ring * reach))); };
        const auto sector = [&](const float turn) -> metal::float2x4 {
            const float theta = angle + turn * (math_tau / float(sizeof...(index)));
            const float4 inner = polar(theta - 0.11F, 1.0F);
            const float4 outer = polar(theta + 0.11F, 2.0F);
            // Two taps deviate from their mean by half their distance, so 10 deviations are 5 distances
            const float weight = 1.0F / (1.0F + metal::powr(5.0F * metal::distance(inner.rgb, outer.rgb), uniforms.params0.y));
            return weight * metal::float2x4((inner + outer) * 0.5F, float4(1.0F));
        };
        const metal::float2x4 sum = (... + sector(index));
        return half4(sum[0] / metal::max(sum[1], 1e-4F));
    };
    return radius >= 0.75F && center.a >= 1e-4H ? filtered(0.0F, 1.0F, 2.0F, 3.0F, 4.0F, 5.0F, 6.0F, 7.0F) : center;
}

[[stitchable]] half4 adaptive_sharpen(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const auto tap = [&](const float2 offset) { return swiftui_sample_clamped(layer, position + offset, bounds); };
    const half4 center = tap(float2(0.0F));
    const auto sharpened = [&]() -> half4 {
        const float2 reach = float2(uniforms.params0.y, 0.0F);
        const half3 north = tap(-reach.yx).rgb;
        const half3 south = tap(reach.yx).rgb;
        const half3 west = tap(-reach).rgb;
        const half3 east = tap(reach).rgb;
        const half3 low = metal::min3(center.rgb, metal::min(north, south), metal::min(west, east));
        const half3 high = metal::max3(center.rgb, metal::max(north, south), metal::max(west, east));
        const half3 range = high - low;
        const half contrast = metal::max3(range.r, range.g, range.b);
        const half gain = half(uniforms.params0.x) * (1.0H - metal::smoothstep(0.2H, 0.85H, contrast));
        const half3 detail = center.rgb - 0.25H * (north + south + west + east);
        const half3 least = metal::max(low - 0.05H * metal::abs(low), 0.0H);
        const half3 most = metal::min(high + 0.05H * metal::abs(high), center.a);
        return half4(metal::clamp(center.rgb + detail * gain, least, most), center.a);
    };
    return center.a >= 1e-4H ? sharpened() : center;
}

[[stitchable]] half4 non_local_means_denoise(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float sigma = uniforms.params0.x;
    const half4 center = swiftui_sample_clamped(layer, position, bounds);
    const auto similar = [&](const int index) -> metal::float2x4 {
        const float2 cell = float2(int2(index % 3, index / 3) - 1);
        const float4 color = float4(swiftui_sample_clamped(layer, position + cell * uniforms.params0.y, bounds));
        const float difference = metal::distance_squared(color.rgb, float3(center.rgb)) / (2.0F * sigma * sigma);
        return metal::exp(-difference - 0.1F * metal::length_squared(cell)) * metal::float2x4(color, float4(1.0F));
    };
    const auto denoised = [&](const auto... index) -> half4 {
        const metal::float2x4 sum = (metal::float2x4(float4(center), float4(1.0F)) + ... + similar(index));
        return half4(sum[0] / sum[1]);
    };
    return center.a >= 1e-4H ? denoised(0, 1, 2, 3, 5, 6, 7, 8) : center;
}

[[stitchable]] half4 diffraction_psf(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float radius = uniforms.params0.x;
    const float blades = uniforms.params0.y;
    const auto tap = [&](const float2 offset) { return swiftui_sample_clamped(layer, position + offset, bounds); };
    const half4 base = tap(float2(0.0F));
    const auto glare = [&](const float2 offset) -> float3 {
        const float3 color = float3(tap(offset).rgb);
        return color * metal::max(metal::dot(color, color_rec709_luma) - uniforms.params0.z, 0.0F);
    };
    const auto starred = [&](const auto& self, const float3 sum, const float blade) -> half4 {
        const float theta = uniforms.params1.x + blade * (math_pi / blades);
        const float2 outer = float2(metal::cos(theta), metal::sin(theta)) * radius;
        const float2 inner = outer * 0.5F;
        const float3 next = sum + (glare(inner) + glare(-inner)) / 2.0F + (glare(outer) + glare(-outer)) / 3.0F;
        return blade + 1.0F < blades ? self(self, next, blade + 1.0F) : base + half4(half3(next * (uniforms.params0.w / (4.0F * blades))), 0.0H) * base.a;
    };
    return radius >= 0.5F ? starred(starred, float3(0.0F), 0.0F) : base;
}

[[stitchable]] half4 chromatic_fringe(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 radial = swiftui_normalized_uv(position, bounds) * 2.0F - 1.0F;
    const float2 heading = float2(metal::cos(uniforms.params0.y), metal::sin(uniforms.params0.y));
    const float2 shift = uniforms.params0.x * metal::select(heading, radial, bool2(uniforms.mode == 0U));
    const auto tap = [&](const float2 offset) { return swiftui_sample_clamped(layer, position + offset, bounds); };
    const half4 base = tap(float2(0.0F));
    const auto fringed = [&](const half4 red, const half4 blue) { return half4(red.r, base.g, blue.b, metal::max3(base.a, red.a, blue.a)); };
    return metal::abs(uniforms.params0.x) >= 0.05F ? fringed(tap(shift), tap(-shift)) : base;
}
