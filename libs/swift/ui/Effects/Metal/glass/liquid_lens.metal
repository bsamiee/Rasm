#include <metal_stdlib>

#include "glass/glass_optics.h"
#include "graphics/effects/effects.h"

#pragma METAL fp math_mode(relaxed)

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void liquid_lens_effect(metal::texture2d<half, metal::access::write> output [[texture(0)]],
    metal::texture2d<half, metal::access::sample> backdrop [[texture(1)]],
    constant shader_liquid_lens_uniforms& uniforms [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float2 position = float2(gid) + 0.5F;
    const bool placed = metal::all(uniforms.extent > 0.0F);
    const float2 half_size = placed ? uniforms.extent : 0.5F * uniforms.bounds.zw;
    const float2 center = placed ? uniforms.center : uniforms.bounds.xy + half_size;
    const float2 local = position - center;
    const Rounded_lens lens{half_size, uniforms.corner_radius, uniforms.thickness, (uniforms.flags & shader_clear_glass_flags_continuous) != 0U};
    const float distance = lens.distance(local);
    const float coverage = sdf_aa_fill(distance, 1.0F);
    const half4 base = backdrop.read(gid);
    const auto sample = [&](const float2 at) { return backdrop.sample(glass_sampler, at); };
    const auto glazed = [&] {
        const Optical_surface surface = convex_lens_surface(lens, local, float2(distance, 1.0F));
        const Optical_material medium = glass_optical_material();
        const float index = optical_reference_ior(medium, uniforms.refractive_index);
        const bool enabled = !is_function_constant_defined(glass_refraction_enabled) || glass_refraction_enabled;
        const half4 refracted = enabled ? planar_lens_refraction(sample, position, base, surface, {medium, index, glass_dispersion(uniforms.dispersion)}) : base;
        const float fresnel = dielectric_fresnel(surface.normal.z, index) * uniforms.fresnel_strength;
        const float glow = optical_diagonal_band(local, half_size, float3(uniforms.band_angle, uniforms.band_width, uniforms.corner_radius));
        const half4 authored_rim = premultiply(half4(uniforms.rim_color));
        const half4 rim = authored_rim * half(metal::saturate(sdf_aa_stroke(distance, 1.5F, 1.0F) * fresnel));
        const half4 glass = glass_composite(refracted, premultiply(half4(uniforms.tint_color)), rim);
        return glass_light(glass, authored_rim.rgb, glow * fresnel * 0.5F);
    };
    output.write(coverage > 0.0F ? metal::mix(base, glazed(), half(coverage)) : base, gid);
}
