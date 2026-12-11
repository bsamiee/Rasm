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

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename T>
inline auto gaussian_weight(const T squared, const float sigma) -> T {
    return metal::fast::exp2(squared * (-0.5F * M_LOG2E_F / (sigma * sigma)));
}

inline auto bearing(const float angle) -> float2 { return float2(metal::cos(angle), metal::sin(angle)); }

inline auto rotation(const float angle) -> metal::float2x2 {
    const float2 turn = bearing(angle);
    return metal::float2x2(turn, float2(-turn.y, turn.x));
}

inline auto tapped(const SwiftUI::Layer layer, const float2 position, const float4 bounds) {
#pragma METAL fp math_mode(fast)
    return [=](const float2 offset) { return swiftui_sample_clamped(layer, position + offset, bounds); };
}

inline auto spiral_blur(const float taps, const float sigma) {
#pragma METAL fp math_mode(fast)
    return [=](const auto tap, const metal::half2x4 start, const float2 edge) -> half4 {
        const metal::float2x2 golden = rotation(math_golden_angle);
        const auto gathered = [&](const auto& self, const metal::half2x4 sum, const float2 spoke, const float index) -> half4 {
            const float area = index / taps;
            const metal::half2x4 next = sum + half(gaussian_weight(area, sigma)) * metal::half2x4(tap(spoke * metal::fast::sqrt(area)), half4(1.0H));
            return index < taps ? self(self, next, golden * spoke, index + 1.0F) : next[0] / next[1];
        };
        return gathered(gathered, start, golden * edge, 1.0F);
    };
}

}

[[stitchable]] half4 gaussian_blur(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const rasm_effect_uniforms uniforms = load_uniforms<rasm_effect_uniforms>(ptr, size);
    const float radius = uniforms.params0.x;
    const float sigma = metal::max(uniforms.params0.w, radius * 0.42F);
    const float pairs = metal::min(radius * 0.5F, 12.0F);
    const float2 direction = safe_normalize(uniforms.params0.yz);
    const float2 axis = metal::select(float2(1.0F, 0.0F), direction, bool2(metal::any(direction != 0.0F)));
    const auto tap = tapped(layer, position, bounds);
    const half4 center = tap(float2(0.0F));
    const auto gathered = [&](const auto& self, const metal::half2x4 sum, const float pair) -> half4 {
        const float2 offsets = 2.0F * pair + float2(-0.5F, 0.5F);
        const float2 weights = gaussian_weight(offsets * offsets, sigma);
        const float weight = weights.x + weights.y;
        const float2 delta = axis * metal::min(safe_div(metal::dot(offsets, weights), weight), radius);
        const metal::half2x4 next = sum + half(weight) * metal::half2x4(tap(delta) + tap(-delta), half4(2.0H));
        return pair < pairs ? self(self, next, pair + 1.0F) : next[0] / next[1];
    };
    return radius >= 0.25F ? gathered(gathered, metal::half2x4(center, half4(1.0H)), 1.0F) : center;
}

[[stitchable]] half4 dual_kawase_blur(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const rasm_effect_uniforms uniforms = load_uniforms<rasm_effect_uniforms>(ptr, size);
    const float radius = uniforms.params0.x;
    const auto tap = tapped(layer, position, bounds);
    const half4 center = tap(float2(0.0F));
    const auto blurred = [&](const auto weight) -> half4 {
        const auto weighed = [&](const half4 color, const half share) -> metal::half2x4 { return share * half(weight(float4(color))) * metal::half2x4(color, half4(1.0H)); };
        const float2 spread = radius * float2(0.45F, -0.45F);
        const auto ring = [&](const auto... diagonal) { return (weighed(center, 4.0H) + ... + (weighed(tap(diagonal), 2.0H) + weighed(tap(diagonal + float2(-diagonal.y, diagonal.x)), 1.0H))); };
        const metal::half2x4 sum = ring(spread.xx, spread.xy, spread.yx, spread.yy);
        return sum[0] / sum[1];
    };
    const auto flat = [](const float4) { return 1.0F; };
    const auto karis = [](const float4 color) { return karis_weight(color); };
    return radius >= 0.25F ? ((uniforms.flags & 1U) != 0U ? blurred(flat) : blurred(karis)) : center;
}

[[stitchable]] half4 variable_mask_blur(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const rasm_effect_uniforms uniforms = load_uniforms<rasm_effect_uniforms>(ptr, size);
    const float2 local = position - bounds.xy - uniforms.params0.yz * bounds.zw;
    const float2 half_extent = metal::max(uniforms.params1.xy, 0.05F) * bounds.zw;
    const float feather = metal::max(uniforms.params1.w * metal::min(bounds.z, bounds.w), 1.0F);
    const float distance = sdf_continuous_squircle(local, half_extent, uniforms.params1.z) / feather;
    const float mask = metal::select(metal::smoothstep(-0.5F, 0.5F, distance), metal::saturate(1.0F - distance), (uniforms.flags & 1U) != 0U);
    const float radius = uniforms.params0.x * mask;
    const auto tap = tapped(layer, position, bounds);
    const half4 base = tap(float2(0.0F));
    const auto dithered = [&](const half4 color) { return half4(metal::clamp(color.rgb + dither_8bit_offset(position) * color.a, 0.0H, color.a), color.a); };
    return radius >= 0.25F ? dithered(spiral_blur(12.0F, 0.5F)(tap, metal::half2x4(base, half4(1.0H)), radius * bearing(ign_dither(position) * math_tau))) : base;
}

[[stitchable]] half4 backdrop_blur(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const rasm_effect_uniforms uniforms = load_uniforms<rasm_effect_uniforms>(ptr, size);
    const float radius = uniforms.params0.x;
    const auto tap = tapped(layer, position, bounds);
    const half4 base = tap(float2(0.0F));
    const auto tinted = [&](const half4 color) -> half4 {
        const half4 tint = half4(uniforms.primary);
        const half3 saturated = metal::mix(half3(rec709_luma(color.rgb)), color.rgb, half(metal::min(uniforms.params0.y, 2.0F)));
        const half3 mixed = metal::mix(saturated, tint.rgb * color.a, tint.a);
        return half4(metal::clamp(mixed + dither_8bit_offset(position) * color.a, 0.0H, color.a), color.a);
    };
    return radius >= 0.25F ? tinted(spiral_blur(14.0F, 0.55F)(tap, 1.2H * metal::half2x4(base, half4(1.0H)), radius * bearing(ign_dither(position) * math_tau))) : base;
}

[[stitchable]] half4 directional_radial_blur(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    constexpr float reach = 6.0F;
    const rasm_effect_uniforms uniforms = load_uniforms<rasm_effect_uniforms>(ptr, size);
    const float strength = uniforms.params0.x;
    const float2 heading = bearing(uniforms.params0.w);
    const float2 from_center = position - bounds.xy - uniforms.params0.yz * bounds.zw;
    const float2 zoom = from_center / metal::max3(metal::fast::length(from_center), metal::fast::length(bounds.zw) * 0.5F, 1.0F);
    const float2 around = metal::select(float2(-zoom.y, zoom.x), zoom, bool2(uniforms.mode == 1U));
    const float2 span = strength * metal::select(around, heading, bool2(uniforms.mode == 0U));
    const float jitter = ign_dither(position) - 0.5F;
    const auto tap = tapped(layer, position, bounds);
    const auto smeared = [&](const auto& self, const float4 sum, const float index) -> half4 {
        const float4 next = sum + float4(tap(span * ((index + jitter) / reach)));
        return index < reach ? self(self, next, index + 1.0F) : half4(next / (2.0F * reach + 1.0F));
    };
    return strength >= 0.25F ? smeared(smeared, float4(0.0F), -reach) : tap(float2(0.0F));
}

[[stitchable]] half4 spectral_rainbow_blur(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const rasm_effect_uniforms uniforms = load_uniforms<rasm_effect_uniforms>(ptr, size);
    const float spread = uniforms.params0.x;
    const float2 axis = bearing(uniforms.params0.y);
    const auto tap = tapped(layer, position, bounds);
    const auto band = [&](const uint index) -> float4 {
        const float2 offset = axis * ((float(index) * 0.5F - 1.0F) * spread);
        return float4(tap(offset)) * float4(optical_cie_d65_weights[index], 0.2F);
    };
    const auto spectral = [&](const auto... index) {
        const half4 raw = half4((... + band(index)));
        const half3 rgb = metal::saturate(raw.rgb);
        return half4(rgb, metal::max(metal::saturate(raw.a), metal::max3(rgb.r, rgb.g, rgb.b)));
    };
    return spread >= 0.1F ? spectral(0U, 1U, 2U, 3U, 4U) : tap(float2(0.0F));
}

[[stitchable]] half4 optical_bokeh_dof(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    constexpr float taps = 17.0F;
    const rasm_effect_uniforms uniforms = load_uniforms<rasm_effect_uniforms>(ptr, size);
    const float confusion = uniforms.params0.x;
    const auto tap = tapped(layer, position, bounds);
    const half4 base = tap(float2(0.0F));
    const auto blurred = [&]() -> half4 {
        const rasm_metal_iris_parameters iris = {int(uniforms.params1.x), uniforms.params1.y, uniforms.params1.z, uniforms.params1.w, uniforms.params2.x, 1.0F};
        const auto outline = iris_outline(iris);
        const auto aperture = iris_tap(iris, uniforms.params0.y);
        const auto gathered = [&](const auto& self, const metal::float2x4 sum, const float2 heading, const float index) -> half4 {
            const float2 point = heading * metal::fast::sqrt((index + 0.5F) / taps);
            const float4 color = float4(tap(point * confusion));
            const float luma = metal::max(metal::dot(color.rgb, color_rec709_luma), 0.0F);
            const float4 weights = aperture(outline(point), 1.0F) * float4(float3(1.0F + uniforms.params0.z * luma * luma * luma), 1.0F);
            const metal::float2x4 next = sum + metal::float2x4(color * weights, weights);
            const auto resolved = [&] {
                const half4 out = half4(safe_div(next[0], next[1], float4(base)));
                const half3 rgb = metal::saturate(out.rgb);
                return half4(rgb, metal::max(metal::saturate(out.a), metal::max3(rgb.r, rgb.g, rgb.b)));
            };
            return index + 1.0F < taps ? self(self, next, rotation(math_golden_angle) * heading, index + 1.0F) : resolved();
        };
        return gathered(gathered, metal::float2x4(0.0F), bearing(ign_dither(position) * math_tau), 0.0F);
    };
    return confusion >= 0.25F ? blurred() : base;
}

[[stitchable]] half4 velocity_motion_blur(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    constexpr float reach = 5.0F;
    const rasm_effect_uniforms uniforms = load_uniforms<rasm_effect_uniforms>(ptr, size);
    const float2 span = uniforms.params0.xy * (uniforms.params0.z * 0.5F);
    const float jitter = ign_dither(position) - 0.5F;
    const auto tap = tapped(layer, position, bounds);
    const half4 center = tap(float2(0.0F));
    const auto smeared = [&](const auto& self, const metal::float2x4 sum, const float index) -> half4 {
        const float along = (index + jitter) / (reach + 0.5F);
        const float4 color = float4(tap(span * along));
        const metal::float2x4 next = sum + (1.0F - 0.45F * metal::abs(along)) * metal::float2x4(color, float4(1.0F));
        return index < reach ? self(self, next, index + 1.0F) : half4(next[0] / next[1]);
    };
    return metal::length(uniforms.params0.xy) >= 0.25F ? smeared(smeared, metal::float2x4(float4(center), float4(1.0F)), -reach) : center;
}

[[stitchable]] half4 anisotropic_kuwahara(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const rasm_effect_uniforms uniforms = load_uniforms<rasm_effect_uniforms>(ptr, size);
    const float radius = uniforms.params0.x;
    const auto tap = tapped(layer, position, bounds);
    const half4 center = tap(float2(0.0F));
    const auto filtered = [&]() -> half4 {
        constexpr float sectors = 8.0F;
        const auto slope = [&](const float2 side) { return float3(tap(side).rgb) - float3(tap(-side).rgb); };
        const float3 across = slope(float2(1.0F, 0.0F));
        const float3 down = slope(float2(0.0F, 1.0F));
        const float angle = 0.5F * metal::atan2(2.0F * metal::dot(across, down), metal::length_squared(across) - metal::length_squared(down));
        const float reach = metal::max(radius * 0.5F, 0.75F);
        const auto summed = [&](const auto& self, const metal::float2x4 sum, const metal::float2x2 spokes, const float turn) -> half4 {
            const float4 inner = float4(tap(spokes[0]));
            const float4 outer = float4(tap(spokes[1]));
            const float weight = 1.0F / (1.0F + metal::powr(5.0F * metal::fast::distance(inner.rgb, outer.rgb), uniforms.params0.y));
            const metal::float2x4 next = sum + weight * metal::float2x4((inner + outer) * 0.5F, float4(1.0F));
            return turn + 1.0F < sectors ? self(self, next, rotation(math_tau / sectors) * spokes, turn + 1.0F) : half4(next[0] / metal::max(next[1], 1e-4F));
        };
        return summed(summed, metal::float2x4(0.0F), metal::float2x2(bearing(angle - 0.11F) * reach, bearing(angle + 0.11F) * (2.0F * reach)), 0.0F);
    };
    return radius >= 0.75F && center.a >= 1e-4H ? filtered() : center;
}

[[stitchable]] half4 adaptive_sharpen(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const rasm_effect_uniforms uniforms = load_uniforms<rasm_effect_uniforms>(ptr, size);
    const auto tap = tapped(layer, position, bounds);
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
    const rasm_effect_uniforms uniforms = load_uniforms<rasm_effect_uniforms>(ptr, size);
    const float falloff = -0.5F / (uniforms.params0.x * uniforms.params0.x);
    const auto tap = tapped(layer, position, bounds);
    const half4 center = tap(float2(0.0F));
    const auto similar = [&](const int index) -> metal::float2x4 {
        const float2 cell = float2(int2(index % 3, index / 3) - 1);
        const float4 color = float4(tap(cell * uniforms.params0.y));
        const float similarity = metal::distance_squared(color.rgb, float3(center.rgb)) * falloff - 0.1F * metal::length_squared(cell);
        return metal::fast::exp(similarity) * metal::float2x4(color, float4(1.0F));
    };
    const auto denoised = [&](const auto... index) -> half4 {
        const metal::float2x4 sum = (metal::float2x4(float4(center), float4(1.0F)) + ... + similar(index));
        return half4(sum[0] / sum[1]);
    };
    return center.a >= 1e-4H ? denoised(0, 1, 2, 3, 5, 6, 7, 8) : center;
}

[[stitchable]] half4 diffraction_psf(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const rasm_effect_uniforms uniforms = load_uniforms<rasm_effect_uniforms>(ptr, size);
    const float radius = uniforms.params0.x;
    const float blades = uniforms.params0.y;
    const auto tap = tapped(layer, position, bounds);
    const half4 base = tap(float2(0.0F));
    const auto glare = [&](const float2 offset) -> float3 {
        const float3 color = float3(tap(offset).rgb);
        return color * metal::max(metal::dot(color, color_rec709_luma) - uniforms.params0.z, 0.0F);
    };
    const auto starred = [&]() -> half4 {
        const metal::float2x2 spin = rotation(M_PI_F / blades);
        const auto summed = [&](const auto& self, const float3 sum, const float2 outer, const float blade) -> half4 {
            const float2 inner = outer * 0.5F;
            const float3 next = sum + (glare(inner) + glare(-inner)) / 2.0F + (glare(outer) + glare(-outer)) / 3.0F;
            return blade + 1.0F < blades ? self(self, next, spin * outer, blade + 1.0F) : screen_surface(base, half3(next * (uniforms.params0.w / (4.0F * blades))));
        };
        return summed(summed, float3(0.0F), radius * bearing(uniforms.params1.x), 0.0F);
    };
    return radius >= 0.5F ? starred() : base;
}

[[stitchable]] half4 chromatic_fringe(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const rasm_effect_uniforms uniforms = load_uniforms<rasm_effect_uniforms>(ptr, size);
    const float2 radial = swiftui_normalized_uv(position, bounds) * 2.0F - 1.0F;
    const float2 heading = bearing(uniforms.params0.y);
    const float2 shift = uniforms.params0.x * metal::select(heading, radial, bool2(uniforms.mode == 0U));
    const auto tap = tapped(layer, position, bounds);
    const half4 base = tap(float2(0.0F));
    const auto fringed = [&](const half4 red, const half4 blue) { return half4(red.r, base.g, blue.b, metal::max3(base.a, red.a, blue.a)); };
    return metal::abs(uniforms.params0.x) >= 0.05F ? fringed(tap(shift), tap(-shift)) : base;
}
