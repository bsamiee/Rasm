#include <metal_stdlib>

#include "glass/glass_optics.h"
#include "graphics/effects/effects.h"
#include "graphics/shading/color.h"
#include "graphics/shading/optics.h"

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constant uint glass_material [[function_constant(0)]];
constant bool glass_dispersed [[function_constant(1)]];
constant bool glass_frosted [[function_constant(2)]];

constexpr metal::sampler glass_sampler(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);
constexpr metal::sampler glass_pyramid(metal::coord::normalized, metal::filter::linear, metal::mip_filter::linear, metal::address::clamp_to_edge);

}

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto glass_site(const float4 frame, const metal::texture2d<half> backdrop, const metal::half2x4 tint_rim, const uint2 gid) -> Glass_site {
    return {frame,
        backdrop.read(gid),
        premultiply(tint_rim[0]),
        premultiply(tint_rim[1]),
        float2(gid) + 0.5F,
        1.0F,
        Optical_material(is_function_constant_defined(glass_material) ? glass_material : uint(Optical_material::bk7)),
        !is_function_constant_defined(glass_dispersed) || glass_dispersed};
}

static inline auto glass_backdrop(const metal::texture2d<half> backdrop) {
    return [=](const float2 at) { return backdrop.sample(glass_sampler, at); };
}

static inline auto glass_frost(const metal::texture2d<half> backdrop, const float2 position, const float radius) -> half4 {
    const float lod = metal::min(metal::log2(metal::max(radius, 1.0F)), float(backdrop.get_num_mip_levels() - 1U));
    const float scale = metal::exp2(lod);
    const float2 inv_extent = scale / float2(backdrop.get_width(), backdrop.get_height());
    const auto sample = [&](const float2 at) { return backdrop.sample(glass_pyramid, at * inv_extent, metal::level(lod)); };
    return half4(optical_frost(sample, position / scale, radius / scale));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void clear_glass_effect(metal::texture2d<half, metal::access::write> output [[texture(0)]],
    metal::texture2d<half> backdrop [[texture(1)]],
    constant shader_clear_glass_uniforms& uniforms [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const bool frosted = (!is_function_constant_defined(glass_frosted) || glass_frosted) && uniforms.frost > 0.0F;
    const float2 half_size = 0.5F * uniforms.bounds.zw;
    const Glass_site site = glass_site(float4(uniforms.bounds.xy + half_size, half_size), backdrop, metal::half2x4(half4(uniforms.tint_color), half4(uniforms.rim_color)), gid);
    const auto scattered = [&](const half4 refracted, const float2 source) {
        return frosted ? metal::mix(refracted, glass_frost(backdrop, source, uniforms.frost), half(metal::saturate(0.32F * uniforms.frost))) : refracted;
    };
    output.write(clear_glass(site, uniforms, glass_backdrop(backdrop), scattered), gid);
}

[[kernel]] void liquid_lens_effect(metal::texture2d<half, metal::access::write> output [[texture(0)]],
    metal::texture2d<half> backdrop [[texture(1)]],
    constant shader_liquid_lens_uniforms& uniforms [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const bool placed = metal::all(uniforms.extent > 0.0F);
    const float4 frame = placed ? float4(uniforms.center, uniforms.extent) : float4(uniforms.bounds.xy + 0.5F * uniforms.bounds.zw, 0.5F * uniforms.bounds.zw);
    const Glass_site site = glass_site(frame, backdrop, metal::half2x4(half4(uniforms.tint_color), half4(uniforms.rim_color)), gid);
    output.write(liquid_lens(site, uniforms, glass_backdrop(backdrop)), gid);
}
