#include <metal_mesh>
#include <metal_raytracing>
#include <metal_stdlib>

#include "coverage.h"
#include "graphics/effects/background.h"
#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"

#pragma METAL fp math_mode(relaxed)

// --- [MODELS] --------------------------------------------------------------------------

struct Cover_vertex {
    float4 position [[position]];
    half3 ink;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void curve_tubes(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> origins [[texture(1)]],
    metal::texture2d<float, metal::access::read> directions [[texture(2)]],
    metal::raytracing::primitive_acceleration_structure curves [[buffer(0)]],
    const device metal::packed_float3* const points [[buffer(1)]],
    const device float4* const tints [[buffer(2)]],
    constant float4& light [[buffer(3)]],
    constant float2& limits [[buffer(4)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float3 origin = origins.read(gid).xyz;
    const float3 direction = safe_normalize(directions.read(gid).xyz);
    const auto shade_ray = [&] {
        const metal::raytracing::ray ray(origin, direction, limits.x, limits.y);
        metal::raytracing::intersector<metal::raytracing::curve_data> tracer;
        tracer.assume_geometry_type(metal::raytracing::geometry_type::curve);
        const auto hit = tracer.intersect(ray, curves);
        const auto shade_hit = [&] {
            const device metal::packed_float3* const cp = points + 4U * hit.primitive_id;
            const float t = hit.curve_parameter;
            const float3 a = metal::mix(float3(cp[0]), float3(cp[1]), t);
            const float3 b = metal::mix(float3(cp[1]), float3(cp[2]), t);
            const float3 c = metal::mix(float3(cp[2]), float3(cp[3]), t);
            const float3 spine = metal::mix(metal::mix(a, b, t), metal::mix(b, c, t), t);
            const float3 normal = safe_normalize(origin + hit.distance * direction - spine);
            const float illumination = metal::mix(light.w, 1.0F, metal::saturate(metal::dot(light.xyz, normal)));
            const float4 tint = tints[hit.primitive_id];
            return premultiply(float4(tint.rgb * illumination, tint.a));
        };
        return hit.type == metal::raytracing::intersection_type::curve ? shade_hit() : float4(0.0F);
    };
    const bool valid = metal::all(metal::isfinite(origin)) && metal::length_squared(direction) > 0.5F;
    output.write(valid ? shade_ray() : float4(0.0F), gid);
}

[[mesh, max_total_threads_per_threadgroup(32)]] void ground_cover(metal::mesh<Cover_vertex, void, 224U, 160U, metal::topology::triangle> shape,
    metal::texture2d<float> terrain [[texture(0)]],
    metal::texture2d<float> density [[texture(1)]],
    constant shader_ground_cover& cover [[buffer(0)]],
    const device float4* const species [[buffer(1)]],
    const device float4* const tints [[buffer(2)]],
    const uint2 patch [[threadgroup_position_in_grid]],
    const uint lane [[thread_position_in_threadgroup]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 columns(cover.columns, cover.blades / cover.columns);
    const uint2 extent = cover.patches * columns;
    const auto place = [&] {
        const metal_varying_parameters whole{{}, 1.0F, 1.0F};
        const metal_scatter_parameters scatter{whole, whole, whole, {as_type<int>(cover.seed), 0U, 0U}, 1.0F, 0.0F, 0.0F, 0.0F, 0.0F, 0.5F, 0.0F, 0.0F, 0.0F, 0.0F, 1U, 0U, packed_float2(0.0F)};
        const int2 cell = int2(patch * columns + uint2(lane % columns.x, lane / columns.x));
        return scatter_element(
            scatter, Scatter_lattice{float2(0.0F), int2(0), 1.0F, 0.0F, 0.0F, 1.0F, 0}, cell, 0.0F, [](const metal_varying_parameters number, const float2) __attribute__((always_inline)) {
                return number.value;
            });
    };
    const Scattered plant = lane < cover.blades ? place() : Scattered{};
    const float2 uv = plant.site / float2(extent);
    const float2 plane = cover.bounds.xy + uv * cover.bounds.zw;
    const auto elevation = [&](const float2 at) { return terrain.sample(linear, at, metal::level(0.0F)).r; };
    const float3 root(plane.x, elevation(uv), plane.y);
    const float lod = metal::smoothstep(0.25F * cover.viewer.w, cover.viewer.w, metal::distance(root, cover.viewer.xyz));
    const uint kind = metal::min(uint(plant.draw.w * float(cover.species)), cover.species - 1U);
    const auto present = [&] {
        const float2 dimensions = float2(density.get_width(), density.get_height());
        const float placed = covered(cover.cover, {float4(0.0F, 0.0F, dimensions), uv * dimensions, 1.0F, metal_display_encoding_linear_srgb, {}}, [&] { return tints[kind]; });
        const float mass = cover.clump > 0.0F ? metal::smoothstep(-0.56F, 0.35F, gradient_noise(plane / cover.clump, branch(cover.seed, 1U))) : 1.0F;
        return plant.draw.x < metal::saturate(density.sample(linear, uv, metal::level(0.0F)).r) * placed * mass * (1.0F - cover.thinning * lod);
    };
    const uint kept = uint(plant.share > 0.0F && present());
    const uint index = metal::simd_prefix_exclusive_sum(kept);
    shape.set_primitive_count(5U * metal::simd_sum(kept));
    const auto blade = [&] {
        const float4 bounds = species[kind];
        const float height = metal::mix(bounds.x, bounds.y, plant.draw.z);
        const float2 facing = bearing(math_tau * plant.draw.y);
        constexpr float3 up(0.0F, 1.0F, 0.0F);
        const auto planted = [&] {
            const float2 texel = 1.0F / float2(terrain.get_width(), terrain.get_height());
            const float2 low = metal::clamp(uv - texel, 0.5F * texel, 1.0F - 0.5F * texel);
            const float2 high = metal::clamp(uv + texel, 0.5F * texel, 1.0F - 0.5F * texel);
            const float2 rise(elevation(float2(high.x, uv.y)) - elevation(float2(low.x, uv.y)), elevation(float2(uv.x, high.y)) - elevation(float2(uv.x, low.y)));
            const float2 slope = safe_div(rise, (high - low) * cover.bounds.zw);
            const float3 normal = safe_normalize(float3(-slope.x, 1.0F, -slope.y));
            return safe_normalize(metal::mix(up, normal, cover.terrain_alignment));
        };
        const float3 axis = cover.terrain_alignment > 0.0F ? planted() : up;
        const float3 heading(facing.x, 0.0F, facing.y);
        const float3 across = safe_normalize(heading - metal::dot(heading, axis) * axis);
        const float3 lean = metal::cross(across, axis);
        const float3 air((plane - cover.gust_origin) / cover.gust_wavelength, cover.gust_phase);
        const float gust = 0.5F + 0.5F * gradient_noise(air, branch(cover.seed, 2U));
        const float sway = metal::mix(cover.sway, 1.0F, gust);
        const float3 wind = cover.wind - metal::dot(cover.wind, axis) * axis;
        const float3 bend = height * (sway * bounds.w * wind + lean * (0.26F * (0.4F + 0.6F * plant.draw.x)));
        const float droop = metal::min(height * 0.28F, 0.32F * metal::length(bend.xz));
        const float4 base = cover.clip * float4(root, 1.0F);
        const float4 breadth = cover.clip * float4(across * (bounds.z * metal::mix(1.0F, 2.2F, lod)), 0.0F);
        const auto spine = [&](const float t) {
            const float3 offset = axis * (height * t) + (bend - up * (droop * t)) * (t * t);
            return base + cover.clip * float4(offset, 0.0F);
        };
        const float hue_shift = 0.84F + 0.32F * plant.draw.x;
        const half3 tint = half3(tints[kind].rgb * hue_shift);
        const half3 root_ink = tint * half3(0.32H, 0.36H, 0.28H);
        const half3 mid_low_ink = tint * half3(0.64H, 0.68H, 0.58H);
        const half3 mid_high_ink = tint * half3(0.94H, 0.96H, 0.84H);
        const half3 tip_ink = tint * half3(1.18H, 1.14H, 0.78H);
        const float4 p1 = spine(0.36F);
        const float4 p2 = spine(0.72F);
        const float4 p3 = spine(1.0F);
        const uint first = 7U * index;
        const auto pair = [&](const uint offset, const float4 center, const float width, const half3 color) {
            shape.set_vertex(first + offset, Cover_vertex{center - width * breadth, color});
            shape.set_vertex(first + offset + 1U, Cover_vertex{center + width * breadth, color});
        };
        pair(0U, base, 1.0F, root_ink);
        pair(2U, p1, 0.76F, mid_low_ink);
        pair(4U, p2, 0.40F, mid_high_ink);
        shape.set_vertex(first + 6U, Cover_vertex{p3, tip_ink});
        constexpr metal::uchar tris[15] = {0U, 1U, 2U, 2U, 1U, 3U, 2U, 3U, 4U, 4U, 3U, 5U, 4U, 5U, 6U};
        const auto emit = [&](const auto... k) { (shape.set_index(15U * index + k, metal::uchar(first + tris[k])), ...); };
        emit(0U, 1U, 2U, 3U, 4U, 5U, 6U, 7U, 8U, 9U, 10U, 11U, 12U, 13U, 14U);
        return 0;
    };
    static_cast<void>(kept != 0U ? blade() : 0);
}

[[fragment]] auto ground_cover_ink(const Cover_vertex in [[stage_in]]) -> half4 { return half4(in.ink, 1.0H); }
