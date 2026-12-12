#include <SwiftUI/SwiftUI_Metal.h>
#include <interface_effects.h>
#include <pair.h>

#include <metal_stdlib>

#include "graphics/shading/noise.h"
#include "graphics/shading/optics.h"
#include "surface.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto interface_region(const float2 point, const float4 rectangle, const float4 radii) -> float {
    return metal::all(rectangle.zw > 0.0F) ? sdf_shape_distance(point - (rectangle.xy + 0.5F * rectangle.zw), 0.5F * rectangle.zw, radii, true) : INFINITY;
}

static inline auto interface_region(const float2 point, const device float* const fields, const uint index) -> float {
    const uint base = index * 8U;
    const float4 rectangle = float4(fields[base], fields[base + 1U], fields[base + 2U], fields[base + 3U]);
    const float4 radii = float4(fields[base + 4U], fields[base + 5U], fields[base + 6U], fields[base + 7U]);
    return interface_region(point, rectangle, radii);
}

template <typename T, typename Step>
static inline auto interface_regions(const uint count, const T initial, const Step step) -> T {
    const auto fold = [&](const auto& self, const uint index, const T held) -> T {
        if (index < count) {
            [[clang::musttail]] return self(self, index + 1U, step(index, held));
        }
        return held;
    };
    return fold(fold, 0U, initial);
}

struct Interface_palette {
    shader_interface_effect_uniforms uniforms;
    bool encoded;
};

static inline auto interface_palette(const shader_interface_effect_uniforms uniform, const device half4* const colors, const int count) -> Interface_palette {
    const bool encoded = count < 4 || pair_encoded_working_space(colors[0]);
    const auto decoded = [&](const uint index) { return unpremultiply(pair_linearize(float4(colors[index]), encoded)); };
    const auto adjusted = [&]() -> shader_interface_effect_uniforms { return {uniform.parameters, uniform.timing, uniform.region, uniform.radii, decoded(1U), decoded(2U), decoded(3U)}; };
    return Interface_palette{count < 4 ? uniform : adjusted(), encoded};
}

static inline auto interface_screen(const half4 current, const float4 overlay, const bool encoded) -> half4 {
    return half4(pair_encode_srgb(pair_over(overlay, pair_linearize(float4(current), encoded)), encoded));
}

struct Merge_sample {
    float4 material;
    float2 gradient;
    float weight;
};

template <typename Material>
static inline auto interface_control_body(const float2 point, const shader_interface_effect_uniforms u, const device float* const fields, const uint regions, const Material material) -> float4 {
    const float reach = u.parameters.x;
    const float pixel = u.parameters.w;
    const float nearest = interface_regions(regions, 1e10F, [&](const uint index, const float held) {
        const uint base = index * 8U;
        const float2 origin = float2(fields[base], fields[base + 1U]);
        const float2 extent = float2(fields[base + 2U], fields[base + 3U]);
        const float2 outside = metal::max(metal::max(origin - point, point - origin - extent), 0.0F);
        return metal::max(outside.x, outside.y) <= metal::max(0.0F, held) + 8.0F * reach ? metal::min(held, interface_region(point, fields, index)) : held;
    });
    const auto merge = [&] {
        const float radius = metal::max(reach, 1e-4F);
        const float epsilon = metal::max(0.25F, pixel * 0.5F);
        const Merge_sample blended = interface_regions(regions, Merge_sample{float4(0.0F), float2(0.0F), 0.0F}, [&](const uint index, const Merge_sample held) {
            const float d = interface_region(point, fields, index);
            const float weight = reach > 0.0F ? metal::exp((nearest - d) / radius) : float(d <= nearest + 1e-4F);
            const auto contribution = [&] {
                const float2 grad = float2(interface_region(point + float2(epsilon, 0.0F), fields, index) - interface_region(point - float2(epsilon, 0.0F), fields, index),
                                        interface_region(point + float2(0.0F, epsilon), fields, index) - interface_region(point - float2(0.0F, epsilon), fields, index))
                                    / (2.0F * epsilon);
                return Merge_sample{held.material + weight * material(index, d, grad), held.gradient + weight * grad, held.weight + weight};
            };
            return weight > 0.00025F ? contribution() : held;
        });
        const float weight = metal::max(blended.weight, 1.0F);
        const float4 color = blended.material / weight;
        const float distance = nearest - reach * metal::log(weight);
        const float coverage = sdf_aa_fill(distance, pixel);
        const float2 gradient = blended.gradient / weight;
        const float3 shaded = color.rgb * (1.0F + 0.12F * metal::dot(gradient, float2(0.6F, 0.8F)));
        const float rim = sdf_aa_stroke(distance, u.parameters.y, pixel);
        return pair_over(premultiply(u.secondary, rim), float4(shaded, color.a) * coverage);
    };
    return nearest > metal::max(u.parameters.y, pixel) + 3.0F * reach ? float4(0.0F) : merge();
}

[[stitchable]] half4 interface_control_merge(const float2 at,
    const half4 current,
    const float4 bounds,
    const device void* const ptr,
    const int bytes,
    const device half4* const colors,
    const int color_count,
    const device float* const fields,
    const int count,
    const device half4* const materials,
    const int material_count) {
    const Interface_palette working = interface_palette(load_uniforms<shader_interface_effect_uniforms>(ptr, bytes), colors, color_count);
    const shader_interface_effect_uniforms u = working.uniforms;
    const bool encoded = working.encoded;
    const auto material = [&](const uint index, const float, const float2) {
        return index < uint(metal::max(material_count, 0)) ? pair_linearize(float4(materials[index]), encoded) : premultiply(u.primary);
    };
    const float4 merged = interface_control_body(at - bounds.xy, u, fields, uint(metal::clamp(count / 8, 0, 16)), material);
    return interface_screen(current, merged, encoded);
}

[[stitchable]] half4 interface_control_merge_layer(const float2 at,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const device void* const ptr,
    const int bytes,
    const device half4* const colors,
    const int color_count,
    const device float* const fields,
    const int count) {
    const Interface_palette working = interface_palette(load_uniforms<shader_interface_effect_uniforms>(ptr, bytes), colors, color_count);
    const shader_interface_effect_uniforms u = working.uniforms;
    const bool encoded = working.encoded;
    const auto material = [&](const uint index, const float distance, const float2 gradient) {
        const float2 local = at - bounds.xy;
        const uint offset = index * 8U;
        const float2 origin = float2(fields[offset], fields[offset + 1U]);
        const float2 extent = float2(fields[offset + 2U], fields[offset + 3U]);
        const float2 limited = metal::clamp(local, origin, origin + extent);
        const float2 normal = gradient * metal::fast::rsqrt(metal::max(1e-5F, metal::dot(gradient, gradient)));
        const float2 anchor = distance > 0.0F ? metal::clamp(local - normal * (distance + u.parameters.w), origin, origin + extent) : limited;
        const float2 reachable = local + metal::clamp(anchor - local, -u.parameters.z, u.parameters.z);
        return pair_linearize(float4(layer.sample(bounds.xy + metal::clamp(reachable, float2(0.0F), bounds.zw))), encoded);
    };
    const float4 merged = interface_control_body(at - bounds.xy, u, fields, uint(metal::clamp(count / 8, 0, 16)), material);
    const float2 uv = swiftui_normalized_uv(at, bounds);
    return metal::all(uv == metal::saturate(uv)) ? half4(pair_encode_srgb(merged, encoded)) : half4(0.0H);
}

[[stitchable]] half4 interface_pointer_light(
    const float2 at, const half4 current, const float4 bounds, const device void* const ptr, const int bytes, const device half4* const colors, const int color_count) {
    const auto [u, encoded] = interface_palette(load_uniforms<shader_interface_effect_uniforms>(ptr, bytes), colors, color_count);
    const float2 point = at - bounds.xy;
    const float2 pointer = u.timing.xy;
    const float radius = metal::max(u.parameters.x, 0.5F);
    const float presence = metal::smoothstep(0.0F, 1.0F, u.parameters.y);
    const float distance = interface_region(point, float4(0.0F, 0.0F, bounds.zw), u.radii);
    const float border = sdf_aa_stroke(distance, u.parameters.z, u.parameters.w);
    const float fill = sdf_aa_fill(distance, u.parameters.w);
    const float intensity = presence * (1.0F - metal::smoothstep(0.0F, radius, metal::length(point - pointer)));
    return interface_screen(current, premultiply(u.primary, intensity * metal::mix(fill * u.timing.z, 1.0F, border)), encoded);
}

static inline auto interface_contrast_veil(const half4 current, const float luminance, const shader_interface_effect_uniforms u, const bool encoded) -> half4 {
    const float background = metal::max(luminance, 0.0F);
    const float text = metal::max(rec709_luma(u.primary.rgb), 0.0F);
    const float contrast = metal::max(u.parameters.x, 1.0F);
    const bool darken = (text + 0.05F) * (text + 0.05F) >= 0.05F * 1.05F;
    const float desired = darken ? (text + 0.05F) / contrast - 0.05F : (text + 0.05F) * contrast - 0.05F;
    const float polarity = float(!darken);
    const float factor = metal::saturate((desired - background) / (polarity - background + (darken ? -1e-5F : 1e-5F)));
    const float needed = darken ? background - desired : desired - background;
    const float softness = u.parameters.z;
    const float fade = softness > 0.0F ? metal::smoothstep(0.0F, softness, needed) : float(needed > 0.0F);
    return interface_screen(current, premultiply(float4(float3(polarity), 1.0F), metal::min(u.parameters.y, factor) * fade), encoded);
}

[[stitchable]] half4 interface_contrast_veil_layer(
    const float2 at, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int bytes, const device half4* const colors, const int color_count) {
    const Interface_palette working = interface_palette(load_uniforms<shader_interface_effect_uniforms>(ptr, bytes), colors, color_count);
    const shader_interface_effect_uniforms u = working.uniforms;
    const bool encoded = working.encoded;
    const half4 current = layer.sample(at);
    const float2 blur = float2(u.parameters.w, 0.0F);
    const auto luma = [&](const float2 p) { return rec709_luma(unpremultiply(pair_linearize(float4(layer.sample(p)), encoded)).rgb); };
    const float luminance = 0.4F * rec709_luma(unpremultiply(pair_linearize(float4(current), encoded)).rgb) + 0.15F * (luma(at - blur) + luma(at + blur) + luma(at - blur.yx) + luma(at + blur.yx));
    const float2 uv = swiftui_normalized_uv(at, bounds);
    return metal::all(uv == metal::saturate(uv)) ? interface_contrast_veil(current, luminance, u, encoded) : half4(0.0H);
}

[[stitchable]] half4 interface_contrast_veil_map(const float2 at,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const device void* const ptr,
    const int bytes,
    const device half4* const colors,
    const int color_count,
    const metal::texture2d<half> luminance) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const auto [u, encoded] = interface_palette(load_uniforms<shader_interface_effect_uniforms>(ptr, bytes), colors, color_count);
    const float2 uv = swiftui_normalized_uv(at, bounds);
    const float4 samples = float4(luminance.sample(linear, uv));
    return metal::all(uv == metal::saturate(uv)) ? interface_contrast_veil(layer.sample(at), metal::mix(samples.r, samples.g, u.timing.x), u, encoded) : half4(0.0H);
}

static inline auto interface_spotlight_overlay(const float2 point, const float4 current, const shader_interface_effect_uniforms u, const device float* const fields, const int count) -> float4 {
    const uint regions = uint(metal::max(count / 8, 0));
    const float distance = interface_regions(regions, 1e10F, [&](const uint index, const float held) { return metal::min(held, interface_region(point, fields, index)); });
    const float outside = metal::smoothstep(0.0F, metal::max(u.parameters.x, u.parameters.w), distance);
    const float luminance = rec709_luma(current.rgb);
    const float3 resting = metal::mix(current.rgb, float3(luminance), u.parameters.z * outside);
    const float rim = float(distance > 0.0F && regions > 0U) * (1.0F - metal::smoothstep(0.0F, metal::max(u.parameters.y, 1e-4F), distance));
    return pair_over(premultiply(u.secondary, rim), pair_over(premultiply(u.primary, outside), float4(resting, current.a)));
}

[[stitchable]] half4 interface_spotlight_dim(const float2 at,
    const half4 current,
    const float4 bounds,
    const device void* const ptr,
    const int bytes,
    const device half4* const colors,
    const int color_count,
    const device float* const fields,
    const int count) {
    const auto [u, encoded] = interface_palette(load_uniforms<shader_interface_effect_uniforms>(ptr, bytes), colors, color_count);
    return half4(pair_encode_srgb(interface_spotlight_overlay(at - bounds.xy, pair_linearize(float4(current), encoded), u, fields, count), encoded));
}

[[stitchable]] half4 interface_spotlight_dim_layer(const float2 at,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const device void* const ptr,
    const int bytes,
    const device half4* const colors,
    const int color_count,
    const device float* const fields,
    const int count) {
    const float2 uv = swiftui_normalized_uv(at, bounds);
    const auto [u, encoded] = interface_palette(load_uniforms<shader_interface_effect_uniforms>(ptr, bytes), colors, color_count);
    return metal::all(uv == metal::saturate(uv)) ? half4(pair_encode_srgb(interface_spotlight_overlay(at - bounds.xy, pair_linearize(float4(layer.sample(at)), encoded), u, fields, count), encoded))
                                                 : half4(0.0H);
}

[[stitchable]] half4 interface_selection_ants(const float2 at,
    const half4 current,
    const float4 bounds,
    const device void* const ptr,
    const int bytes,
    const device half4* const colors,
    const int color_count,
    const metal::texture2d<half> distance) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const auto [u, encoded] = interface_palette(load_uniforms<shader_interface_effect_uniforms>(ptr, bytes), colors, color_count);
    const float value = float(distance.sample(linear, swiftui_normalized_uv(at, bounds)).r);
    const float mapped = (2.0F * value - 1.0F) * u.timing.x;
    return interface_screen(current, interface_selection_edge(at, mapped, u), encoded);
}

[[stitchable]] half4 interface_voice_orb(
    const float2 at, const half4 current, const float4 bounds, const device void* const ptr, const int bytes, const device half4* const colors, const int color_count) {
    const auto [u, encoded] = interface_palette(load_uniforms<shader_interface_effect_uniforms>(ptr, bytes), colors, color_count);
    const float radius = metal::max(1.0F, metal::min(bounds.z, bounds.w) * 0.5F - u.parameters.z);
    const float2 position = (at - swiftui_rect_center(bounds)) / radius;
    const float sq = metal::dot(position, position);
    const float level = u.parameters.y;
    const float pixel = u.parameters.w;
    const float distance = (metal::fast::sqrt(sq) - 1.0F) * radius;
    const float coverage = sdf_aa_fill(distance, pixel);
    const float facing = metal::fast::sqrt(metal::max(0.0F, 1.0F - sq));
    const float3 normal = float3(position, facing);
    const float phase = u.parameters.x;
    const float3 bands = u.region.xyz;
    const float3 mixing = u.timing.xyz;
    const float4 palette = u.primary * mixing.x + u.secondary * mixing.y + u.tertiary * mixing.z;
    const float4 sample = float4(normal * (2.0F + 3.0F * mixing.y) + float3(0.0F, -phase, 0.5F * phase), 0.0F);
    const float turbulence = 0.68F * gradient_noise(3, sample, 71U, gradient_shift(71U)) + 0.32F * gradient_noise(3, sample * 2.1F + 0.17F, 79U, gradient_shift(79U));
    const float ripples = metal::sinpi(3.0F * normal.y + phase + turbulence) * (bands.y + 0.25F * bands.x);
    const float bloom = 0.45F + 0.48F * level + 0.22F * turbulence + 0.18F * ripples;
    const float rim = fresnel_schlick(facing, 0.04F) * (0.24F + 0.45F * level + 0.20F * bands.z);
    const float halo = sdf_analytic_shadow(metal::max(0.0F, distance), u.parameters.z) * (1.0F - coverage) * (0.3F + 0.7F * level);
    return interface_screen(current, premultiply(float4(palette.rgb * (bloom + rim) + float3(rim * 0.25F), palette.a), coverage + halo), encoded);
}

[[stitchable]] half4 interface_pixel_loupe(
    const float2 at, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int bytes, const device half4* const colors, const int color_count) {
    const auto [u, encoded] = interface_palette(load_uniforms<shader_interface_effect_uniforms>(ptr, bytes), colors, color_count);
    const float2 local = at - bounds.xy;
    const float2 center = u.timing.xy;
    const float pixel = u.parameters.w;
    const float zoom = u.parameters.x;
    const float2 anchor = u.timing.zw;
    const float2 source = center + (local - anchor) / zoom;
    const float2 grid = source / pixel;
    const float2 cell = metal::floor(grid);
    const float2 middle = (cell + 0.5F) * pixel;
    const float2 low = metal::min(float2(pixel * 0.5F), bounds.zw * 0.5F);
    const half4 color = layer.sample(bounds.xy + metal::clamp(middle, low, bounds.zw - low));
    const float cell_size = pixel * zoom;
    const float2 edge = metal::min(metal::fract(grid), 1.0F - metal::fract(grid)) * cell_size;
    const float border = 1.0F - metal::smoothstep(0.0F, pixel, metal::min(edge.x, edge.y));
    const float grid_weight = metal::smoothstep(5.0F, 7.0F, cell_size);
    const bool marked = metal::all(cell == metal::floor(center / pixel) + u.parameters.yz);
    const float distance = interface_region(local, u.region, u.radii);
    const float coverage = sdf_aa_fill(distance, pixel);
    const float4 grid_line = premultiply(marked ? u.secondary : u.primary, border * grid_weight);
    const float4 inside = pair_over(grid_line, pair_linearize(float4(color), encoded));
    const float2 uv = swiftui_normalized_uv(at, bounds);
    return metal::all(uv == metal::saturate(uv)) ? half4(pair_encode_srgb(metal::mix(pair_linearize(float4(layer.sample(at)), encoded), inside, coverage), encoded)) : half4(0.0H);
}

[[stitchable]] half4 interface_liquid_level(
    const float2 at, const half4 current, const float4 bounds, const device void* const ptr, const int bytes, const device half4* const colors, const int color_count) {
    const auto [u, encoded] = interface_palette(load_uniforms<shader_interface_effect_uniforms>(ptr, bytes), colors, color_count);
    const float2 local = at - bounds.xy - u.region.xy;
    const float2 extent = metal::max(u.region.zw, 1e-4F);
    const float2 uv = local / extent;
    const float amount = u.parameters.x;
    const float pixel = u.parameters.w;
    const float attenuate = 4.0F * amount * (1.0F - amount);
    const float2 ripple = float2(wave_level(rasm_metal_wave_profile_code_sine, 1.65F * uv.x + u.timing.x), wave_level(rasm_metal_wave_profile_code_sine, 2.8F * uv.x - 0.7F * u.timing.x + 0.23F));
    const float tilt = (uv.x - 0.5F) * u.parameters.y;
    const float wave = metal::dot(2.0F * ripple - 1.0F, float2(0.67F, 0.33F)) * u.parameters.z;
    const float wall = metal::min(uv.x, 1.0F - uv.x) * extent.x;
    const float meniscus = attenuate * u.timing.y * metal::exp(-metal::max(wall, 0.0F) / metal::max(2.0F * pixel, 0.5F));
    const float wet = (1.0F - amount) * extent.y + attenuate * (tilt + wave) - meniscus - local.y;
    const float fluid = amount <= 0.0F ? 0.0F : amount >= 1.0F ? 1.0F : sdf_aa_fill(wet, pixel);
    const float distance = interface_region(at - bounds.xy, u.region, u.radii);
    const float mask = sdf_aa_fill(distance, pixel);
    const float lip = float(amount > 0.0F && amount < 1.0F) * sdf_aa_stroke(wet, u.timing.z, pixel);
    const float4 fill = metal::mix(u.primary, u.secondary, metal::smoothstep(1.0F - amount, 1.0F + pixel, uv.y));
    return interface_screen(current, pair_over(premultiply(u.tertiary, mask * lip), premultiply(fill, mask * fluid)), encoded);
}

[[stitchable]] half4 interface_hold_fill(
    const float2 at, const half4 current, const float4 bounds, const device void* const ptr, const int bytes, const device half4* const colors, const int color_count) {
    const auto [u, encoded] = interface_palette(load_uniforms<shader_interface_effect_uniforms>(ptr, bytes), colors, color_count);
    const float2 local = at - bounds.xy;
    const float distance = interface_region(local, u.region, u.radii);
    const float radial = metal::length(local - u.timing.xy) - u.parameters.y;
    const float pixel = u.parameters.w;
    const float progress = u.parameters.x;
    const float mask = sdf_aa_fill(distance, pixel);
    const float fill = progress <= 0.0F ? 0.0F : progress >= 1.0F ? mask : sdf_aa_fill(metal::max(distance, radial), pixel);
    const float rim = float(progress > 0.0F && progress < 1.0F) * sdf_aa_stroke(radial, u.parameters.z, pixel) * mask;
    return interface_screen(current, pair_over(premultiply(u.secondary, rim), premultiply(u.primary, fill)), encoded);
}

[[stitchable]] half4 interface_scan_reveal(const float2 at,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const device void* const ptr,
    const int bytes,
    const device half4* const colors,
    const int color_count,
    const metal::texture2d<half> analysis) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    constexpr metal::sampler nearest(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::nearest);
    const auto [u, encoded] = interface_palette(load_uniforms<shader_interface_effect_uniforms>(ptr, bytes), colors, color_count);
    const float2 uv = swiftui_normalized_uv(at, bounds);
    const float2 axis = bearing(u.parameters.y);
    const float span = metal::dot(metal::abs(axis), bounds.zw);
    const float width = u.parameters.z;
    const float progress = u.parameters.x;
    const float wave = metal::mix(-width, span + width, progress);
    const float distance = wave - (metal::dot(at - swiftui_rect_center(bounds), axis) + 0.5F * span);
    const float band = 1.0F - metal::smoothstep(width * 0.25F, width, metal::abs(distance));
    const float edge = float(analysis.sample(linear, uv).r);
    const float region = float(analysis.sample(nearest, uv).g);
    const float2 coordinate = (at - bounds.xy) / u.timing.x;
    const float2 grid = metal::min(metal::fract(coordinate), 1.0F - metal::fract(coordinate)) * u.timing.x;
    const float guide = 1.0F - metal::smoothstep(0.0F, u.parameters.w, metal::min(grid.x, grid.y));
    const float decay = metal::exp(-metal::max(distance, 0.0F) / u.timing.y) * metal::smoothstep(0.0F, width, distance);
    const float tint = 0.35F * metal::fract(region * 77.0F) + 0.30F * guide;
    const float active = float(progress > 0.0F) * (1.0F - metal::smoothstep(0.92F, 1.0F, progress));
    return metal::all(uv == metal::saturate(uv)) ? interface_screen(layer.sample(at), premultiply(u.primary, active * metal::saturate(band * (0.2F + edge) + decay * tint)), encoded) : half4(0.0H);
}
