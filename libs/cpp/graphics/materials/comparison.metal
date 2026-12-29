#include "bake.h"
#include "graphics/materials/baking/region.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/properties.h"
#include "stage.h"
#include "texel.h"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MEASURES]

auto relative(const float a, const float b) -> float { return safe_div(metal::abs(a - b), metal::max(metal::abs(a), metal::abs(b))); }

auto color_step(const float3 a, const float3 b) -> float { return metal::distance(rgb_to_oklab(a), rgb_to_oklab(b)); }

template <auto... Layer>
auto layer_steps(const thread shading_surface_properties& a, const thread shading_surface_properties& b) -> float {
    return (... + color_step((a.*Layer).a * (a.*Layer).rgb, (b.*Layer).a * (b.*Layer).rgb));
}

template <auto Layer, auto... Depth>
auto depth_steps(const thread shading_surface_properties& a, const thread shading_surface_properties& b) -> float {
    return metal::min((a.*Layer).a, (b.*Layer).a) * (... + relative(a.*Depth, b.*Depth));
}

auto lobe_step(const float weight, const float2 roughness, const float2 a, const float2 b) -> float { return weight * (metal::abs(roughness.x - roughness.y) + metal::distance(a, b)); }

// --- [APPEARANCE]

auto body_color(const thread shading_surface_properties& held) -> float3 { return held.opacity * shading_surface_color(held) * metal::mix(float3(1.0F), held.coat.rgb, held.coat.a); }

auto mirror_color(const thread shading_surface_properties& held) -> float3 {
    return held.specular.a * held.specular.rgb * shading_surface_index_reflect(held.ior) + held.coat.a * shading_surface_index_reflect(held.coat_ior);
}

auto shine(const thread shading_surface_properties& held) -> float { return metal::max(held.specular.a, held.conductor.a); }

auto color_steps(const thread shading_surface_properties& a, const thread shading_surface_properties& b) -> float {
    return color_step(body_color(a), body_color(b)) + color_step(mirror_color(a), mirror_color(b)) + color_step(a.conductor.a * float3(a.edge), b.conductor.a * float3(b.edge))
           + color_step(a.transmission.a * a.scattering.rgb, b.transmission.a * b.scattering.rgb)
           + layer_steps<&shading_surface_properties::transmission,
               &shading_surface_properties::subsurface,
               &shading_surface_properties::fuzz,
               &shading_surface_properties::emission,
               &shading_surface_properties::haze,
               &shading_surface_properties::fluorescence>(a, b);
}

auto gloss_steps(const thread shading_surface_properties& a, const thread shading_surface_properties& b) -> float {
    const float shining = metal::min(shine(a), shine(b));
    return lobe_step(shining, float2(a.roughness, b.roughness), a.anisotropy, b.anisotropy)
           + lobe_step(metal::min(a.coat.a, b.coat.a), float2(a.coat_roughness, b.coat_roughness), a.coat_anisotropy, b.coat_anisotropy)
           + lobe_step(metal::min(a.haze.a, b.haze.a), float2(a.haze_roughness, b.haze_roughness), a.haze_anisotropy, b.haze_anisotropy)
           + metal::min(a.haze.a * a.haze_within, b.haze.a * b.haze_within) * metal::distance(a.haze_lean, b.haze_lean)
           + lobe_step(metal::min(a.fuzz.a, b.fuzz.a), float2(a.fuzz_roughness, b.fuzz_roughness), a.fuzz_lean, b.fuzz_lean) + shining * metal::abs(a.retroreflection - b.retroreflection)
           + metal::abs(a.diffuse_roughness - b.diffuse_roughness);
}

auto slope_steps(const thread material_texel& a, const thread material_texel& b, const float width) -> float {
    const float moved = metal::abs(a.coat_height - b.coat_height) + metal::distance(float2(a.displacement), float2(b.displacement));
    return safe_div(moved, width) + metal::distance(float2(a.coat_slope), float2(b.coat_slope));
}

auto share_steps(const thread shading_surface_properties& a, const thread shading_surface_properties& b) -> float {
    const float3 spread(a.subsurface_radius.rgb);
    const float3 other(b.subsurface_radius.rgb);
    const float widest = metal::max(metal::length(spread), metal::length(other));
    return metal::abs(a.opacity - b.opacity) + metal::abs(a.film_weight - b.film_weight) + metal::abs(a.thin_wall - b.thin_wall)
           + metal::min(a.film_weight, b.film_weight) * (relative(a.film_thickness, b.film_thickness) + relative(a.film_ior, b.film_ior))
           + metal::min(a.subsurface.a, b.subsurface.a) * safe_div(metal::distance(spread, other), widest)
           + depth_steps<&shading_surface_properties::transmission, &shading_surface_properties::transmission_depth, &shading_surface_properties::thickness, &shading_surface_properties::dispersion>(
               a, b)
           + depth_steps<&shading_surface_properties::coat, &shading_surface_properties::coat_thickness, &shading_surface_properties::coat_darkening>(a, b);
}

auto glint_steps(const thread material_texel& a, const thread material_texel& b) -> float {
    const auto first = flakes_of(a);
    const auto second = flakes_of(b);
    const auto kind = [&](const uint index) {
        const bool flashing = metal::min(first.density[index], second.density[index]) > 0.0F;
        return relative(first.density[index], second.density[index]) + float(flashing) * relative(first.roughness[index], second.roughness[index]);
    };
    return kind(0U) + metal::max(first.coarse, second.coarse) * kind(1U) + metal::abs(first.coarse - second.coarse);
}

auto steps_between(const thread material_texel& a, const thread material_texel& b, const material_threshold least, const float width) -> float {
    const float4 found(color_steps(a.surface, b.surface), gloss_steps(a.surface, b.surface), slope_steps(a, b, width), share_steps(a.surface, b.surface) + glint_steps(a, b));
    return metal::dot(safe_div(found, float4(least.color, least.gloss, least.slope, least.share)), float4(least.gain));
}

template <typename Value>
auto counter(device Value& value) -> device metal::atomic_uint* {
    return reinterpret_cast<device metal::atomic_uint*>(&value);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void material_compared(metal::texture2d<float, metal::access::write> difference [[texture(0)]],
    metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    metal::texture2d<uint, metal::access::read> slots [[texture(2)]],
    device material_difference& found [[buffer(0)]],
    constant material_threshold& least [[buffer(1)]],
    constant material_region& region [[buffer(2)]],
    const device Surface_state* state [[buffer(3)]],
    const device Surface_state* other [[buffer(4)]],
    constant uint& stride [[buffer(5)]]) {
    const Bake_pixel texel{region};
    const uint2 local = texel.pixel - uint2(region.first.x, region.first.y);
    const float coverage = coverage_at(positions, slots, region, texel.pixel);
    const bool covered = coverage > 0.0F;
    const auto compared = [&] {
        const material_texel own = texel_of(state[texel.index], coverage);
        const material_texel moved = texel_of(other[local.y * stride + local.x], coverage);
        const Surface_location site = state[texel.index].site;
        return steps_between(own, moved, least, metal::max(metal::length(site.dx), metal::length(site.dy)));
    };
    const float steps = covered ? compared() : 0.0F;
    const bool marked = steps >= 1.0F;
    difference.write(float4(steps, 0.0F, 0.0F, 1.0F), texel.pixel);
    const uint2 counts = metal::simd_sum(uint2(marked, covered));
    const uint2 low = metal::simd_min(marked ? texel.pixel : uint2(~0U));
    const uint2 high = metal::simd_max(marked ? texel.pixel + 1U : uint2(0U));
    const uint greatest = as_type<uint>(metal::simd_max(steps));
    const auto gathered = [&] {
        metal::atomic_fetch_max_explicit(counter(found.greatest), greatest, metal::memory_order_relaxed);
        metal::atomic_fetch_add_explicit(counter(found.marked), counts.x, metal::memory_order_relaxed);
        metal::atomic_fetch_add_explicit(counter(found.covered), counts.y, metal::memory_order_relaxed);
        metal::atomic_fetch_min_explicit(counter(found.low.x), low.x, metal::memory_order_relaxed);
        metal::atomic_fetch_min_explicit(counter(found.low.y), low.y, metal::memory_order_relaxed);
        metal::atomic_fetch_max_explicit(counter(found.high.x), high.x, metal::memory_order_relaxed);
        metal::atomic_fetch_max_explicit(counter(found.high.y), high.y, metal::memory_order_relaxed);
    };
    metal::simd_is_first() ? gathered() : void();
}
