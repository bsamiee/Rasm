#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/iris.h"
#include "metal/shaders/shared/msl/color.h"
#include "metal/shaders/shared/msl/math.h"
#include "metal/shaders/shared/msl/optics.h"
#include "metal/shaders/shared/msl/sdf.h"
#include "metal/shaders/shared/msl/swiftui.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constexpr constant uint blur_max_taps = 12U;
constexpr constant half dual_kawase_weights[8] = {2.0H, 2.0H, 2.0H, 2.0H, 1.0H, 1.0H, 1.0H, 1.0H};
constexpr constant float2 dual_kawase_offsets[8] = {
    float2(-1.0F, -1.0F),
    float2(1.0F, -1.0F),
    float2(1.0F, 1.0F),
    float2(-1.0F, 1.0F),
    float2(-2.0F, 0.0F),
    float2(0.0F, -2.0F),
    float2(2.0F, 0.0F),
    float2(0.0F, 2.0F),
};

} // namespace

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto gaussian_weight(const float x, const float sigma) -> float {
    const float denom = 2.0F * sigma * sigma;
    return denom > 1e-6F ? metal::exp(-(x * x) / denom) : 1.0F;
}

inline auto karis_weight_half(const half4 c) -> float {
    const float luma = metal::max(float(swiftui_luma(c.rgb)), 0.0F);
    return 1.0F / (1.0F + luma);
}

} // namespace

[[stitchable]] half4 gaussian_blur(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 center = swiftui_sample_clamped(layer, position, bounds);
    const float radius = metal::max(uniforms.params0.x, 0.0F);
    if (radius < 0.25F) {
        return center;
    }
    const float2 dir = safe_normalize(float2(uniforms.params0.y, uniforms.params0.z));
    const float2 axis = metal::length_squared(dir) > 0.01F ? dir : float2(1.0F, 0.0F);
    const float sigma = metal::max(uniforms.params0.w, radius * 0.42F);
    const int taps = metal::clamp(int(metal::ceil(radius * 0.5F)), 1, int(blur_max_taps));

    half weight_sum = 1.0H;
    half4 accum = center;
    for (int i = 1; i <= taps; ++i) {
        const float o0 = float(i) * 2.0F - 0.5F;
        const float o1 = float(i) * 2.0F + 0.5F;
        const float w0 = gaussian_weight(o0, sigma);
        const float w1 = gaussian_weight(o1, sigma);
        const float w = w0 + w1;
        const float offset = safe_div(o0 * w0 + o1 * w1, w, o0);
        const float2 delta = axis * metal::min(offset, radius);
        const half4 s0 = swiftui_sample_clamped(layer, position + delta, bounds);
        const half4 s1 = swiftui_sample_clamped(layer, position - delta, bounds);
        const half hw = half(w);
        accum += (s0 + s1) * hw;
        weight_sum += 2.0H * hw;
    }
    return accum / weight_sum;
}

[[stitchable]] half4 dual_kawase_blur(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 center = swiftui_sample_clamped(layer, position, bounds);
    const float radius = metal::max(uniforms.params0.x, 0.0F);
    if (radius < 0.25F) {
        return center;
    }
    const float spread = radius * 0.45F;
    const bool apply_karis = (uniforms.flags & 1U) == 0U;

    half w_sum = apply_karis ? 4.0H * half(karis_weight_half(center)) : 4.0H;
    half4 accum = center * w_sum;
    for (uint i = 0U; i < 8U; ++i) {
        const half4 tap = swiftui_sample_clamped(layer, position + dual_kawase_offsets[i] * spread, bounds);
        const half w = dual_kawase_weights[i] * (apply_karis ? half(karis_weight_half(tap)) : 1.0H);
        accum += tap * w;
        w_sum += w;
    }
    return accum / metal::max(w_sum, 1e-4H);
}

[[stitchable]] half4 variable_mask_blur(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const float max_radius = metal::max(uniforms.params0.x, 0.0F);
    if (max_radius < 0.25F) {
        return base;
    }
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float2 center_uv = float2(uniforms.params0.y, uniforms.params0.z);
    const float2 half_extent = metal::max(float2(uniforms.params1.x, uniforms.params1.y), float2(0.05F));
    const float corner_radius = metal::max(uniforms.params1.z, 0.0F);
    const float feather = metal::max(uniforms.params1.w, 0.02F);
    const float squircle_d = sdf_continuous_squircle((uv - center_uv) * bounds.zw, half_extent * bounds.zw, corner_radius);
    const float norm_d = squircle_d / metal::max(feather * metal::min(bounds.z, bounds.w), 1.0F);
    const float mask = (uniforms.flags & 1U) != 0U ? metal::saturate(1.0F - norm_d) : metal::smoothstep(-0.5F, 0.5F, norm_d);
    const float local_radius = max_radius * mask;
    if (local_radius < 0.25F) {
        return base;
    }

    const float angle_seed = ign_dither(position) * math_tau;
    half4 accum = base;
    half w_sum = 1.0H;
    for (uint i = 1U; i <= 12U; ++i) {
        const float t = float(i) / 12.0F;
        const float r = local_radius * metal::sqrt(t);
        const float theta = angle_seed + float(i) * math_golden_angle;
        float cos_t = 0.0F;
        const float sin_t = metal::sincos(theta, cos_t);
        const half w = half(gaussian_weight(r, local_radius * 0.5F));
        accum += swiftui_sample_clamped(layer, position + float2(cos_t, sin_t) * r, bounds) * w;
        w_sum += w;
    }
    half4 result = accum / w_sum;
    result.rgb = metal::max(result.rgb + dither_8bit_offset(position) * result.a, 0.0H);
    return result;
}

[[stitchable]] half4 backdrop_blur(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const float radius = metal::max(uniforms.params0.x, 0.0F);
    const float sat = metal::clamp(uniforms.params0.y, 0.0F, 2.0F);
    if (radius < 0.25F) {
        return base;
    }
    const float angle_seed = ign_dither(position) * math_tau;
    half4 accum = base * 1.2H;
    half w_sum = 1.2H;
    for (uint i = 1U; i <= 14U; ++i) {
        const float frac = float(i) / 14.0F;
        const float r = radius * metal::sqrt(frac);
        const float theta = angle_seed + float(i) * math_golden_angle;
        float cos_t = 0.0F;
        const float sin_t = metal::sincos(theta, cos_t);
        const half w = half(gaussian_weight(r, radius * 0.55F));
        accum += swiftui_sample_clamped(layer, position + float2(cos_t, sin_t) * r, bounds) * w;
        w_sum += w;
    }
    half4 blurred = accum / w_sum;
    const half luma = swiftui_luma(blurred.rgb);
    blurred.rgb = metal::mix(half3(luma), blurred.rgb, half(sat));
    const half4 tint = half4(uniforms.primary);
    blurred.rgb = metal::mix(blurred.rgb, tint.rgb * blurred.a, tint.a);
    blurred.rgb = metal::max(blurred.rgb + dither_8bit_offset(position) * blurred.a, 0.0H);
    return blurred;
}

[[stitchable]] half4 directional_radial_blur(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const float strength = metal::max(uniforms.params0.x, 0.0F);
    if (strength < 0.25F) {
        return base;
    }
    const float2 center = bounds.xy + bounds.zw * float2(uniforms.params0.y, uniforms.params0.z);
    const float2 from_center = position - center;
    const float dist = metal::length(from_center);
    const float angle = uniforms.params0.w;
    float cos_a = 0.0F;
    const float sin_a = metal::sincos(angle, cos_a);
    const float2 step_dir = uniforms.mode == 0U   ? float2(cos_a, sin_a) * strength
                            : uniforms.mode == 1U ? safe_normalize(from_center) * (strength * metal::saturate(dist / metal::max(metal::length(bounds.zw) * 0.5F, 1.0F)))
                                                  : safe_normalize(float2(-from_center.y, from_center.x)) * (strength * metal::saturate(dist / metal::max(metal::length(bounds.zw) * 0.5F, 1.0F)));
    const float jitter = ign_dither(position) - 0.5F;
    float4 accum = float4(0.0F);
    for (int i = -6; i <= 6; ++i) {
        const float t = (float(i) + jitter) / 6.0F;
        accum += float4(swiftui_sample_clamped(layer, position + step_dir * t, bounds));
    }
    return half4(accum / 13.0F);
}

[[stitchable]] half4 spectral_rainbow_blur(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const float spread = metal::max(uniforms.params0.x, 0.0F);
    if (spread < 0.1F) {
        return base;
    }
    float cos_a = 0.0F;
    const float sin_a = metal::sincos(uniforms.params0.y, cos_a);
    const float2 axis = float2(cos_a, sin_a);
    float3 rgb = float3(0.0F);
    float alpha = 0.0F;
    for (uint band = 0U; band < 5U; ++band) {
        const float shift = (float(band) - 2.0F) * 0.5F * spread;
        const float4 s = float4(swiftui_sample_clamped(layer, position + axis * shift, bounds));
        rgb += s.rgb * optical_cie_d65_weights[band];
        alpha += s.a * 0.2F;
    }
    return half4(half3(rgb), half(alpha));
}

[[stitchable]] half4 optical_bokeh_dof(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const float coc = metal::max(uniforms.params0.x, 0.0F);
    if (coc < 0.25F) {
        return base;
    }
    rasm_metal_iris_parameters iris;
    iris.blades = metal::clamp(int(uniforms.params1.x), 3, 12);
    iris.rotation = uniforms.params1.y;
    iris.roundness = metal::saturate(uniforms.params1.z);
    iris.obstruction = metal::clamp(uniforms.params1.w, 0.0F, 0.85F);
    iris.squeeze = metal::clamp(uniforms.params2.x, 0.5F, 2.0F);
    iris.circumradius = 1.0F;
    const float fringe = metal::clamp(uniforms.params0.y, -0.5F, 0.5F);
    const float highlight_boost = metal::max(uniforms.params0.z, 0.0F);

    float3 sum_rgb = float3(0.0F);
    float3 sum_w = float3(0.0F);
    float sum_a = 0.0F;
    float weight_a = 0.0F;
    const float jitter = ign_dither(position) * math_tau;
    for (uint i = 0U; i < 17U; ++i) {
        const float frac = (float(i) + 0.5F) / 17.0F;
        const float r = metal::sqrt(frac);
        const float theta = jitter + float(i) * math_golden_angle;
        float cos_t = 0.0F;
        const float sin_t = metal::sincos(theta, cos_t);
        const float2 unit = float2(cos_t, sin_t) * r;
        const float2 outline = iris_outline(iris, unit);
        const float4 tap_w = iris_tap(iris, fringe, outline, 1.0F);
        const float4 sample = float4(swiftui_sample_clamped(layer, position + unit * coc, bounds));
        const float spec = 1.0F + highlight_boost * metal::powr(metal::max(metal::dot(sample.rgb, color_rec709_luma), 0.0F), 3.0F);
        sum_rgb += sample.rgb * tap_w.rgb * spec;
        sum_w += tap_w.rgb * spec;
        sum_a += sample.a * tap_w.w;
        weight_a += tap_w.w;
    }
    return half4(half3(safe_div(sum_rgb, sum_w, float3(base.rgb))), half(safe_div(sum_a, weight_a, float(base.a))));
}

[[stitchable]] half4 velocity_motion_blur(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 center = swiftui_sample_clamped(layer, position, bounds);
    const float2 velocity = float2(uniforms.params0.x, uniforms.params0.y);
    const float speed = metal::length(velocity);
    if (speed < 0.25F) {
        return center;
    }
    const float shutter = metal::clamp(uniforms.params0.z, 0.1F, 2.0F);
    const float2 span = velocity * (shutter * 0.5F);
    const float jitter = ign_dither(position) - 0.5F;
    float4 accum = float4(center);
    float w_sum = 1.0F;
    for (int i = -5; i <= 5; ++i) {
        const float t = (float(i) + jitter) / 5.5F;
        const float w = 1.0F - 0.45F * metal::abs(t);
        accum += float4(swiftui_sample_clamped(layer, position + span * t, bounds)) * w;
        w_sum += w;
    }
    return half4(accum / w_sum);
}

[[stitchable]] half4 anisotropic_kuwahara(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 center = swiftui_sample_clamped(layer, position, bounds);
    const float radius = metal::clamp(uniforms.params0.x, 0.0F, 12.0F);
    if (radius < 0.75F || center.a < 1e-4H) {
        return center;
    }
    const float sharpness = metal::clamp(uniforms.params0.y, 1.0F, 16.0F);
    const float3 gx = (float3(swiftui_sample_clamped(layer, position + float2(1.0F, 0.0F), bounds).rgb) - float3(swiftui_sample_clamped(layer, position - float2(1.0F, 0.0F), bounds).rgb)) * 0.5F;
    const float3 gy = (float3(swiftui_sample_clamped(layer, position + float2(0.0F, 1.0F), bounds).rgb) - float3(swiftui_sample_clamped(layer, position - float2(0.0F, 1.0F), bounds).rgb)) * 0.5F;
    const float jxx = metal::dot(gx, gx);
    const float jyy = metal::dot(gy, gy);
    const float jxy = metal::dot(gx, gy);
    const float angle = 0.5F * metal::atan2(2.0F * jxy, jxx - jyy);
    float cos_a = 0.0F;
    const float sin_a = metal::sincos(angle, cos_a);

    float4 means[8] = {};
    float3 sq_means[8] = {};
    const float step_len = metal::max(radius * 0.5F, 0.75F);
    for (uint s = 0U; s < 8U; ++s) {
        const float sector_angle = float(s) * (math_tau / 8.0F);
        for (uint ring = 1U; ring <= 2U; ++ring) {
            const float a = sector_angle + (float(ring) - 1.5F) * 0.22F;
            float cs = 0.0F;
            const float sn = metal::sincos(a, cs);
            const float2 local = float2(cs, sn) * (float(ring) * step_len);
            const float2 rotated = float2(local.x * cos_a - local.y * sin_a, local.x * sin_a + local.y * cos_a);
            const float4 c = float4(swiftui_sample_clamped(layer, position + rotated, bounds));
            means[s] += c;
            sq_means[s] += c.rgb * c.rgb;
        }
    }

    float4 final_color = float4(0.0F);
    float total_w = 0.0F;
    for (uint s = 0U; s < 8U; ++s) {
        const float4 mean = means[s] * 0.5F;
        const float3 sigma2 = metal::max(sq_means[s] * 0.5F - mean.rgb * mean.rgb, float3(0.0F));
        const float variance = sigma2.r + sigma2.g + sigma2.b;
        const float w = 1.0F / (1.0F + metal::powr(variance * 100.0F, sharpness * 0.5F));
        final_color += mean * w;
        total_w += w;
    }
    return half4(final_color / metal::max(total_w, 1e-4F));
}

[[stitchable]] half4 adaptive_sharpen(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 center = swiftui_sample_clamped(layer, position, bounds);
    if (center.a < 1e-4H) {
        return center;
    }
    const float strength = metal::clamp(uniforms.params0.x, 0.0F, 2.0F);
    const float radius = metal::clamp(uniforms.params0.y, 0.5F, 3.0F);
    const half3 n = swiftui_sample_clamped(layer, position + float2(0.0F, -radius), bounds).rgb;
    const half3 s = swiftui_sample_clamped(layer, position + float2(0.0F, radius), bounds).rgb;
    const half3 w = swiftui_sample_clamped(layer, position + float2(-radius, 0.0F), bounds).rgb;
    const half3 e = swiftui_sample_clamped(layer, position + float2(radius, 0.0F), bounds).rgb;

    const half3 lo = metal::min(center.rgb, metal::min(metal::min(n, s), metal::min(w, e)));
    const half3 hi = metal::max(center.rgb, metal::max(metal::max(n, s), metal::max(w, e)));
    const half3 avg = half(0.25H) * (n + s + w + e);
    const half3 high_pass = center.rgb - avg;
    const half contrast = metal::max3(hi.r - lo.r, hi.g - lo.g, hi.b - lo.b);
    const half local_gain = half(strength) * (half(1.0H) - metal::smoothstep(half(0.2H), half(0.85H), contrast));
    const half3 min_bound = metal::max(lo - half(0.05H) * metal::abs(lo), half3(0.0H));
    const half3 max_bound = metal::min(hi + half(0.05H) * metal::abs(hi), half3(center.a));
    const half3 sharpened = metal::clamp(center.rgb + high_pass * local_gain, min_bound, max_bound);
    return half4(sharpened, center.a);
}

[[stitchable]] half4 non_local_means_denoise(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 center = swiftui_sample_clamped(layer, position, bounds);
    if (center.a < 1e-4H) {
        return center;
    }
    const float sigma = metal::max(uniforms.params0.x, 0.02F);
    const float step_px = metal::clamp(uniforms.params0.y, 0.5F, 3.0F);
    const float inv_sigma2 = 1.0F / (2.0F * sigma * sigma);
    float4 accum = float4(center);
    float w_sum = 1.0F;
    for (int dy = -1; dy <= 1; ++dy) {
        for (int dx = -1; dx <= 1; ++dx) {
            if (dx == 0 && dy == 0) {
                continue;
            }
            const float2 offset = float2(float(dx), float(dy)) * step_px;
            const float4 tap = float4(swiftui_sample_clamped(layer, position + offset, bounds));
            const float3 diff = tap.rgb - float3(center.rgb);
            const float w = metal::exp(-metal::dot(diff, diff) * inv_sigma2 - 0.1F * float(dx * dx + dy * dy));
            accum += tap * w;
            w_sum += w;
        }
    }
    return half4(accum / w_sum);
}

[[stitchable]] half4 diffraction_psf(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const float radius = metal::max(uniforms.params0.x, 0.0F);
    if (radius < 0.5F) {
        return base;
    }
    const int blades = metal::clamp(int(uniforms.params0.y), 4, 8);
    const float threshold = metal::clamp(uniforms.params0.z, 0.1F, 1.5F);
    const float intensity = metal::max(uniforms.params0.w, 0.0F);
    const float rot = uniforms.params1.x;

    float3 spike_accum = float3(0.0F);
    for (int b = 0; b < blades; ++b) {
        const float angle = rot + float(b) * (math_pi / float(blades));
        float cs = 0.0F;
        const float sn = metal::sincos(angle, cs);
        const float2 dir = float2(cs, sn);
        for (int s = -2; s <= 2; ++s) {
            if (s == 0) {
                continue;
            }
            const float d = float(s) * (radius * 0.5F);
            const float4 tap = float4(swiftui_sample_clamped(layer, position + dir * d, bounds));
            const float luma = metal::dot(tap.rgb, color_rec709_luma);
            const float excess = metal::max(luma - threshold, 0.0F);
            const float falloff = 1.0F / (1.0F + metal::abs(float(s)));
            spike_accum += tap.rgb * (excess * falloff);
        }
    }
    const half3 added = half3(spike_accum * (intensity / float(blades * 4)));
    return half4(base.rgb + added * base.a, base.a);
}

[[stitchable]] half4 chromatic_fringe(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const float separation = uniforms.params0.x;
    if (metal::abs(separation) < 0.05F) {
        return base;
    }
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float2 radial = (uv - float2(0.5F)) * 2.0F;
    const float angle = uniforms.params0.y;
    float cs = 0.0F;
    const float sn = metal::sincos(angle, cs);
    const float2 shift = uniforms.mode == 0U ? radial * separation : float2(cs, sn) * separation;
    const half4 r_tap = swiftui_sample_clamped(layer, position + shift, bounds);
    const half4 b_tap = swiftui_sample_clamped(layer, position - shift, bounds);
    const half alpha = metal::max(base.a, metal::max(r_tap.a, b_tap.a));
    return half4(r_tap.r, base.g, b_tap.b, alpha);
}
