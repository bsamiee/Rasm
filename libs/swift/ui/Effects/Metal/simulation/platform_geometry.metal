#include <metal_mesh>
#include <metal_raytracing>
#include <metal_stdlib>

#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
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
    constant metal::float4x4& clip_from_world [[buffer(0)]],
    constant float4& patch_bounds [[buffer(1)]],
    constant float4& viewer_lod [[buffer(2)]],
    constant float4& wind_time [[buffer(3)]],
    const device float4* const species [[buffer(4)]],
    const device float4* const tints [[buffer(5)]],
    constant uint4& counts [[buffer(6)]],
    constant uint2& patches [[buffer(7)]],
    const uint2 patch [[threadgroup_position_in_grid]],
    const uint lane [[thread_position_in_threadgroup]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const float2 center = (float2(patch) + 0.5F) / float2(patches.x, patches.y);
    const float2 base = patch_bounds.xy + center * patch_bounds.zw;
    const float3 approximate(base.x, terrain.sample(linear, center).r, base.y);
    const float lod = metal::smoothstep(viewer_lod.w * 0.25F, viewer_lod.w, metal::distance(approximate, viewer_lod.xyz));
    const float cover = metal::saturate(density.sample(linear, center).r);
    const uint blades = uint(metal::round(float(counts.x) * cover * (1.0F - 0.875F * lod)));
    const auto blade = [&] {
        const uint id = lane + 32U * (patch.y * patches.x + patch.x);
        const float4 draws = unit_draws(int4(int(id), 0, 0, 0), counts.z);
        const float2 uv = (float2(patch) + draws.xy) / float2(patches.x, patches.y);
        const float2 plane = patch_bounds.xy + uv * patch_bounds.zw;
        const uint kind = metal::min(uint(draws.w * float(counts.y)), counts.y - 1U);
        const float4 bounds = species[kind];
        const float blade_height = metal::mix(bounds.x, bounds.y, draws.z);
        const float2 across = bearing(math_tau * draws.w) * (bounds.z * metal::mix(1.0F, 2.5F, lod));
        const float sway = 0.4F + 0.6F * metal::fast::sinpi(2.0F * metal::fract(wind_time.w + metal::dot(plane, float2(0.17F, 0.24F))));
        const float3 growth = blade_height * (float3(0.0F, 1.0F, 0.0F) + sway * bounds.w * wind_time.xyz);
        const float4 root = clip_from_world * float4(plane.x, terrain.sample(linear, uv).r, plane.y, 1.0F);
        const float4 breadth = clip_from_world * float4(across.x, 0.0F, across.y, 0.0F);
        const float4 tip = root + clip_from_world * float4(growth, 0.0F);
        const half3 ink = half3(tints[kind].rgb);
        const uint first = 4U * lane;
        const auto vertices = [&](const auto... side) {
            (shape.set_vertex(first + uint(side > 0.0F), Cover_vertex{root + side * breadth, ink * 0.55H}), ...);
            (shape.set_vertex(first + 2U + uint(side > 0.0F), Cover_vertex{tip + side * 0.12F * breadth, ink}), ...);
        };
        const auto indices = [&](const auto... corner) { (shape.set_index(6U * lane + corner, metal::uchar(first + ((0xDA4U >> (2U * corner)) & 3U))), ...); };
        vertices(-1.0F, 1.0F);
        indices(0U, 1U, 2U, 3U, 4U, 5U);
    };
    lane == 0U ? shape.set_primitive_count(2U * blades) : static_cast<void>(0);
    lane < blades ? blade() : static_cast<void>(0);
}

[[fragment]] auto ground_cover_ink(const Cover_vertex in [[stage_in]]) -> half4 { return half4(in.ink, 1.0H); }
