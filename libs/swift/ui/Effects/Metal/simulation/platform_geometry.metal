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

[[mesh, max_total_threads_per_threadgroup(32)]] void ground_cover(metal::mesh<Cover_vertex, void, 128U, 64U, metal::topology::triangle> shape,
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
        const metal_scatter_parameters scatter{whole, whole, whole, {as_type<int>(cover.seed), 0U, 0U}, 1.0F,
            0.0F, 0.0F, 0.0F, 0.0F, 0.5F, 0.0F, 0.0F, 0.0F, 0.0F, 1U, 0U, packed_float2(0.0F)};
        const int2 cell = int2(patch * columns + uint2(lane % columns.x, lane / columns.x));
        return scatter_element(scatter, Scatter_lattice{float2(0.0F), int2(0), 1.0F, 0.0F, 0.0F, 1.0F, 0}, cell, 0.0F,
            [](const metal_varying_parameters number, const float2) { return number.value; });
    };
    const Scattered plant = lane < cover.blades ? place() : Scattered{};
    const float2 uv = plant.site / float2(extent);
    const float2 plane = cover.bounds.xy + uv * cover.bounds.zw;
    const float3 root(plane.x, terrain.sample(linear, uv, metal::level(0.0F)).r, plane.y);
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
    shape.set_primitive_count(2U * metal::simd_sum(kept));
    const auto blade = [&] {
        const float4 bounds = species[kind];
        const float height = metal::mix(bounds.x, bounds.y, plant.draw.z);
        const float2 across = bearing(math_tau * plant.draw.y) * (bounds.z * metal::mix(1.0F, 2.5F, lod));
        const float2 air = (plane - cover.wind.xz * cover.wind.w) / metal::max(height, cover.clump);
        const float gust = 0.5F + 0.5F * gradient_noise(air, branch(cover.seed, 2U));
        const float sway = metal::mix(cover.sway, 1.0F, gust);
        const float3 growth = height * (float3(0.0F, 1.0F, 0.0F) + sway * bounds.w * cover.wind.xyz);
        const float4 base = cover.clip * float4(root, 1.0F);
        const float4 breadth = cover.clip * float4(across.x, 0.0F, across.y, 0.0F);
        const float4 tip = base + cover.clip * float4(growth, 0.0F);
        const half3 ink = half3(tints[kind].rgb);
        const uint first = 4U * index;
        const auto vertices = [&](const auto... side) {
            (shape.set_vertex(first + uint(side > 0.0F), Cover_vertex{base + side * breadth, ink * 0.55H}), ...);
            (shape.set_vertex(first + 2U + uint(side > 0.0F), Cover_vertex{tip + side * 0.12F * breadth, ink}), ...);
        };
        const auto indices = [&](const auto... corner) { (shape.set_index(6U * index + corner, metal::uchar(first + ((0xDA4U >> (2U * corner)) & 3U))), ...); };
        vertices(-1.0F, 1.0F);
        indices(0U, 1U, 2U, 3U, 4U, 5U);
    };
    if (kept != 0U) {
        blade();
    }
}

[[fragment]] auto ground_cover_ink(const Cover_vertex in [[stage_in]]) -> half4 { return half4(in.ink, 1.0H); }
