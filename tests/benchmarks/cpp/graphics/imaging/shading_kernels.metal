#include <metal_stdlib>

#include "graphics/shading/aperture.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
#include "graphics/shading/distortion.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/finishing.h"
#include "graphics/shading/gradient_noise.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/optics.h"
#include "graphics/shading/perceptual.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Shading_parameters {
    uint32_t param;
    uint32_t frame;
    float scale;
    float time;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void shading_aperture(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    rasm_metal_table_texture rule [[texture(1)]],
    constant Shading_parameters& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const rasm_metal_iris_parameters iris{int(parameters.param), 0.25F + 0.05F * float(parameters.frame), 0.55F, 0.1F, 1.0F, 1.0F};
    const float2 extent = float2(output.get_width(), output.get_height());
    const float2 point = (float2(position) - 0.5F * extent) / (0.25F * metal::min(extent.x, extent.y));
    const float2 outline = iris_outline(iris)(point);
    const float4 tap = iris_tap(iris, 0.08F)(outline, 1.0F);
    const float mass = iris_mass(iris, 1.0F, 0.05F, float4(point - 0.02F, point + 0.02F), rule);
    output.write(float4(tap.rgb * mass, tap.a), position);
}

[[kernel]] void shading_blend(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> backdrop [[texture(1)]],
    metal::texture2d<float, metal::access::read> layer [[texture(2)]],
    constant Shading_parameters& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const half4 dst = half4(backdrop.read(position));
    const half4 src = half4(layer.read(position));
    const uint mode = (parameters.param + (position.x & 15U)) % (uint(blending_mode_code_luminosity) + 1U);
    const half4 blended = blend_premultiplied(dst, src, static_cast<Blending_mode_code>(mode));
    const float2 factors = porter_duff_factors(Pixel_alpha_composition_mode_code((parameters.param + position.y) % (uint(pixel_alpha_composition_mode_code_plus) + 1U)), float(src.a), float(dst.a));
    output.write(float4(blended) * factors.x + float4(dst) * factors.y, position);
}

[[kernel]] void shading_color(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Shading_parameters& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float4 color = input.read(position);
    const float3 p3 = srgb_to_display_p3 * color.rgb;
    const float3 back = display_p3_to_srgb * p3;
    const float3 encoded = display_encoded(back, 2U);
    const float3 decoded = display_decoded(encoded, 2U);
    const float3 curved = power_curve_with_toe(metal::abs(decoded), float3(2.4F), float3(0.055F), true);
    const float knee = soft_knee(rec709_luma(curved), 0.75F, 0.25F);
    const float bayer = bayer_threshold(position, 4U);
    const half4 dither = dithered(half4(float4(decoded * (0.5F + 0.5F * knee) + 0.01F * bayer + 0.01F * float(parameters.frame), color.a)), float2(position));
    output.write(float4(dither), position);
}

[[kernel]] void shading_distortion(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Shading_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const rasm_metal_lens_distortion_parameters lens{-0.12F - 0.02F * float(parameters.frame), 0.03F, 0.004F, -0.003F, 0.005F, 2.0F};
    const float2 extent = float2(output.get_width(), output.get_height());
    const float2 uv = (float2(position) + 0.5F) / extent * 2.0F - 1.0F;
    const float2 fwd = distorted(lens, uv);
    const float2 forward = metal::all(metal::isfinite(fwd)) ? fwd : uv;
    const float2 inverse = undistorted(lens, forward);
    output.write(float4(forward, metal::all(metal::isfinite(inverse)) ? inverse : uv), position);
}

[[kernel]] void shading_fields(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const device uchar* const program [[buffer(0)]],
    constant Shading_parameters& parameters [[buffer(1)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float2 extent = float2(output.get_width(), output.get_height());
    const float2 local = float2(position) - 0.5F * extent + float2(float(parameters.frame) * 16.0F, 0.0F);
    const float squircle = sdf_continuous_squircle(local, 0.3F * extent, 24.0F);
    const float box = sdf_rounded_box(local + float2(40.0F, -20.0F), 0.25F * extent, 16.0F);
    const float merged = sdf_smin_cubic_blend(squircle, box, 18.0F).x;
    const float shadow = sdf_analytic_shadow(merged, 12.0F);
    const Field_sample vm = field_sample(program, rasm_metal_field_program_parameters{parameters.param, 2U}, float2(position));
    const float spot = spot_coverage(rasm_metal_spot_function_code_round, local * 0.05F, 0.5F, rasm_metal_packed_float3x2{{{0.1F, 0.0F}, {0.0F, 0.1F}, {0.0F, 0.0F}}}, 0.5F);
    output.write(float4(sdf_aa_fill(merged, 1.0F), shadow, field_coverage(vm.distance, 2.0F), spot), position);
}

[[kernel]] void shading_filter(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Shading_parameters& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const auto tap = [&](const float2 at, const float weight) { return metal::float2x4(clamped(input, int2(metal::rint(at))) * weight, float4(weight)); };
    const float2 at = float2(position);
    const float4 karis = blur_karis(tap, at, float2(1.0F), karis_weight);
    const float4 kawase_down = blur_kawase<false>(tap, at, float2(1.5F));
    const float4 kawase_up = blur_kawase<true>(tap, at, float2(1.5F));
    const float4 radial = radial_sum(float4(0.0F), float2(2.0F, 0.0F), math_tau / float(parameters.param), float(parameters.param), [&](const float2 spoke, const float idx) {
        return clamped(input, int2(metal::rint(at + spoke))) * gaussian_weight(idx * idx, 3.0F);
    });
    output.write(0.25F * (karis + kawase_down + kawase_up) + 0.05F * radial, position);
}

[[kernel]] void shading_finishing(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Shading_parameters& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const auto tap = [&](const float2 at) { return clamped(input, int2(metal::rint(at))); };
    const auto protect = [](const float2) { return 0.0F; };
    const float2 at = float2(position);
    const float4 aa = finishing::edge_antialiased(tap, protect, at, 1.0F, finishing::Edge_antialias{0.05F, parameters.param, false});
    const float4 deband = finishing::debanded(tap, at, finishing::Deband{8.0F, 0.04F, 0.5F, 1.0F});
    const finishing::Gain_map map{float3(-1.0F), float3(2.0F), float3(1.0F), float3(0.01F), float3(0.01F)};
    const float4 gain = finishing::gain_encoded(aa, deband * 1.4F, map, false);
    const float4 applied = finishing::gain_applied(aa, gain.rgb, map, 0.65F);
    const float4 engrave =
        finishing::engraved(applied, at, float2(0.5F, -0.5F), 1.0F, finishing::Engraving{float4(0.1F, 0.1F, 0.12F, 1.0F), float4(0.95F, 0.93F, 0.88F, 1.0F), float2(0.4F, -0.4F), 6.0F, 2.0F});
    const float2 uv = (at + 0.5F) / float2(output.get_width(), output.get_height());
    output.write(
        finishing::leaked(
            0.5F * (applied + engrave), uv, float(output.get_width()) / float(output.get_height()), float4(0.35F, parameters.time, 0.4F, 0.5F), float4(1.0F, 0.7F, 0.4F, 1.0F), parameters.frame + 7U),
        position);
}

[[kernel]] void shading_hash(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Shading_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const uint field = seeded(rasm_metal_seed_parameters{int(0x1234U ^ parameters.frame), 1024U, 1U});
    const float4 draws = unit_draws(int4(int2(position), int(parameters.param), 0), field);
    const float4 normals = normal_draws(int4(int2(position), int(parameters.param), 1), branch(field, 2U));
    const float quantile = normal_quantile(metal::clamp(draws.x, 1e-4F, 1.0F - 1e-4F));
    const float erf_inv = erfinv(metal::clamp(draws.y * 1.9F - 0.95F, -0.95F, 0.95F));
    output.write(float4(normals.xy + float2(quantile, erf_inv) * 0.25F, draws.zw), position);
}

[[kernel]] void shading_noise(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Shading_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 uv = float2(position) * 0.015F;
    const uint field = seeded(rasm_metal_seed_parameters{int(0x5A5AU ^ parameters.frame), 1024U, 3U});
    const rasm_metal_octaves_parameters octaves{float(parameters.param), 0.5F, 2.0F};
    const rasm_metal_noise_source_parameters perlin{4.0F, 4.0F, 0.1F, 0.1F, 0.2F, octaves, 0.1F, 0.5F, 2.0F, 0.25F, rasm_metal_noise_basis_code_perlin, 3, 0U, rasm_metal_wave_profile_code_sine};
    const rasm_metal_noise_source_parameters voronoi{4.0F, 4.0F, 0.1F, 0.1F, 0.2F, octaves, 0.1F, 0.5F, 2.0F, 0.25F, rasm_metal_noise_basis_code_voronoi, 2, 0U, rasm_metal_wave_profile_code_sine};
    const float p_val = noise_sample(perlin, float4(uv, 0.25F, 0.0F), field).value * rasm_metal_gradient_scale_three;
    const float v_val = noise_sample(voronoi, float4(uv, 0.0F, 0.0F), branch(field, 1U)).value;
    output.write(float4(p_val, v_val, 0.5F * (p_val + v_val), 1.0F), position);
}

[[kernel]] void shading_optics(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Shading_parameters& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float2 extent = float2(output.get_width(), output.get_height());
    const float2 at = float2(position);
    const float2 local = at - 0.5F * extent;
    const auto tap = [&](const float2 pt) { return clamped(input, int2(metal::rint(pt))); };
    const Rounded_lens lens{0.4F * extent, 24.0F, 18.0F, true};
    const float dist = lens.distance(local);
    const Optical_surface surface = convex_lens_surface(lens, local, float2(dist, 1.0F));
    const Optical_spectrum spectrum{Optical_material(parameters.param % 5U), sellmeier_ior(Optical_material(parameters.param % 5U), optical_reference_wavelength_um), 0.75F};
    const half4 base = half4(input.read(position));
    const half4 refracted = planar_lens_refraction(tap, at, base, surface, spectrum);
    const float4 frosted = optical_frost(tap, at, 3.0F);
    const float band = optical_diagonal_band(local, 0.4F * extent, float3(0.75F, 0.15F, 24.0F));
    const float3 foil = foil_interference(band * 2.0F, 0.1F * float(parameters.frame));
    const half4 lit = optical_highlight(refracted, half3(foil), 0.35F);
    output.write(0.5F * float4(optical_dither(lit, at)) + 0.5F * frosted, position);
}

[[kernel]] void shading_perceptual(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> first [[texture(1)]],
    metal::texture2d<float, metal::access::read> second [[texture(2)]],
    constant Shading_parameters& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float4 col_a = first.read(position);
    const float4 col_b = second.read(position);
    const float4 mixed = perceptual_mix(col_a, col_b, 0.35F + 0.15F * float(parameters.frame));
    const float3 roundtrip = oklab_to_rgb(rgb_to_oklab(mixed.rgb));
    output.write(float4(roundtrip, mixed.a), position);
}

[[kernel]] void shading_projections(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Shading_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const rasm_metal_projection_code kind = rasm_metal_projection_code(parameters.param % (uint(rasm_metal_projection_code_panini) + 1U));
    const rasm_metal_projection_parameters lens{
        kind,
        1U,
        output.get_width(),
        output.get_height(),
        rasm_metal_wrap_mode_code_clamp,
        rasm_metal_wrap_mode_code_clamp,
        {0.0F, 0.0F},
        {2.0F, 2.0F},
        0U,
        {-0.08F, 0.02F, 0.0F, 0.0F, 0.0F, 2.0F},
        2.2F,
        0.5F,
        {1.2F, 0.0F},
        0.5F,
    };
    const rasm_metal_projection_parameters target{
        rasm_metal_projection_code_rectilinear,
        1U,
        output.get_width(),
        output.get_height(),
        rasm_metal_wrap_mode_code_clamp,
        rasm_metal_wrap_mode_code_clamp,
        {0.0F, 0.0F},
        {2.0F, 2.0F},
        0U,
        {0.0F, 0.0F, 0.0F, 0.0F, 0.0F, 2.0F},
        2.0F,
        0.5F,
        {1.0F, 0.0F},
        0.5F,
    };
    const float2 pixel = float2(position) + 0.5F;
    const float angle = 0.08F * float(parameters.frame);
    const float2 moved = reprojected(lens, window_of(lens), target, window_of(target), rasm_metal_packed_quaternion{0.0F, metal::sin(angle), 0.0F, metal::cos(angle)}, pixel);
    const float illum = illumination(lens, pixel);
    output.write(float4(metal::all(metal::isfinite(moved)) ? moved / float2(output.get_width(), output.get_height()) : float2(0.0F), metal::isfinite(illum) ? illum : 0.0F, 1.0F), position);
}

[[kernel]] void shading_sampling(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    rasm_metal_table_texture ramp [[texture(2)]],
    constant Shading_parameters& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const rasm_metal_sampling_code mode = rasm_metal_sampling_code(parameters.param % (uint(rasm_metal_sampling_code_lanczos) + 1U));
    const float2 pt = float2(position) + float2(0.35F, 0.65F);
    const float4 sample = sampled_associated(input, pt, mode, 3, rasm_metal_wrap_mode_code_clamp, rasm_metal_wrap_mode_code_clamp);
    const float4 tinted = ramp_sample(ramp, 0U, ramp.get_width(), 0.0F, smootherstep(0.0F, 1.0F, sample.r));
    output.write(0.5F * (sample + tinted), position);
}
