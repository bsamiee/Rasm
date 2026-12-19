#include <metal_mesh>
#include <metal_raytracing>
#include <metal_stdlib>

#include "coverage.h"
#include "graphics/effects/background.h"
#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "simulation/packs.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant metal::array<float, 4> blade_spine = {{0.0F, 0.36F, 0.72F, 1.0F}};
constexpr constant uint blade_pairs = uint(blade_spine.size()) - 1U;
constexpr constant uint blade_vertices = 2U * blade_pairs + 1U;
constexpr constant uint blade_triangles = blade_vertices - 2U;

// --- [MODELS] --------------------------------------------------------------------------

struct Cover_vertex {
    float4 position [[position]];
    float3 ink;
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

[[mesh, max_total_threads_per_threadgroup(shader_ground_cover_capacity)]] void ground_cover(
    metal::mesh<Cover_vertex, void, shader_ground_cover_capacity * blade_vertices, shader_ground_cover_capacity * blade_triangles, metal::topology::triangle> shape,
    metal::texture2d<float> terrain [[texture(0)]],
    metal::texture2d<float> density [[texture(1)]],
    constant shader_ground_cover& cover [[buffer(0)]],
    const device shader_ground_species* const species [[buffer(1)]],
    const uint2 patch [[threadgroup_position_in_grid]],
    const uint lane [[thread_position_in_threadgroup]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const uint4 words = hashed(int4(as_type<int2>(patch), int(lane), 0), cover.seed);
    const float2 jitter = unit_draws(words).xy;
    const float4 draw = unit_draws(pcg(words));
    const uint base_width = cover.blades / cover.rows;
    const uint wider_rows = cover.blades % cover.rows;
    const uint wider_blades = wider_rows * (base_width + 1U);
    const uint row = lane < wider_blades ? lane / (base_width + 1U) : wider_rows + (lane - wider_blades) / base_width;
    const uint first = row * base_width + metal::min(row, wider_rows);
    const uint columns = base_width + uint(row < wider_rows);
    const float2 position((float(lane - first) + jitter.x) / float(columns), (float(first) + jitter.y * float(columns)) / float(cover.blades));
    const float2 uv = (float2(patch) + position) / float2(cover.patches);
    const float2 plane = cover.bounds.xy + uv * cover.bounds.zw;
    const auto elevation = [&](const float2 at) { return terrain.sample(linear, at, metal::level(0.0F)).r; };
    const float3 root(plane.x, elevation(uv), plane.y);
    const float lod = metal::smoothstep(0.25F * cover.viewer.w, cover.viewer.w, metal::distance(root, cover.viewer.xyz));
    const auto select_species = [&](const auto& self, const uint low, const uint high) -> uint {
        const uint middle = low + (high - low) / 2U;
        const bool before = draw.w < species[middle].cumulative_weight;
        return low == high ? low : self(self, before ? low : middle + 1U, before ? middle : high);
    };
    const shader_ground_species plant = species[select_species(select_species, 0U, cover.species - 1U)];
    const auto present = [&] {
        const float2 dimensions = float2(density.get_width(), density.get_height());
        const float placed = covered(cover.cover, {float4(0.0F, 0.0F, dimensions), uv * dimensions, 1.0F, metal_display_encoding_linear_srgb, {}}, [&] { return plant.tint; });
        const float mass =
            cover.clump > 0.0F && cover.clustering > 0.0F ? metal::mix(1.0F, metal::smoothstep(-0.56F, 0.35F, gradient_noise(plane / cover.clump, branch(cover.seed, 1U))), cover.clustering) : 1.0F;
        return draw.x < metal::saturate(density.sample(linear, uv, metal::level(0.0F)).r) * placed * mass * (1.0F - cover.thinning * lod);
    };
    const uint kept = uint(present());
    const uint index = metal::simd_prefix_exclusive_sum(kept);
    shape.set_primitive_count(blade_triangles * metal::simd_sum(kept));
    const auto blade = [&] {
        const float height = metal::mix(plant.height.x, plant.height.y, draw.z);
        const float2 facing = bearing(math_tau * draw.y);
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
        const float3 bend = height * (sway * plant.flexibility * wind + lean * (0.26F * (0.4F + 0.6F * draw.x)));
        const float droop = metal::min(height * 0.28F, 0.32F * metal::length(bend.xz));
        const float4 base = cover.clip * float4(root, 1.0F);
        const float4 breadth = cover.clip * float4(across * (plant.half_width * metal::mix(1.0F, cover.distant_width, lod)), 0.0F);
        const auto spine = [&](const float t) {
            const float3 offset = axis * (height * t) + (bend - up * (droop * t)) * (t * t);
            return base + cover.clip * float4(offset, 0.0F);
        };
        constexpr metal::array<float3, blade_spine.size()> lighting = {{float3(0.32F, 0.36F, 0.28F), float3(0.64F, 0.68F, 0.58F), float3(0.94F, 0.96F, 0.84F), float3(1.18F, 1.14F, 0.78F)}};
        const auto shade = [&](const uint section, const float t) {
            const float3 base_ink = plant.tint.rgb * lighting[section];
            const float3 low = plant.root.a > 0.0F ? plant.root.rgb : plant.tint.rgb * lighting[0U];
            const float3 high = plant.tip.a > 0.0F ? plant.tip.rgb : plant.tint.rgb * lighting[blade_pairs];
            const float3 ink = plant.root.a > 0.0F || plant.tip.a > 0.0F ? t < 0.5F ? metal::mix(low, plant.tint.rgb, 2.0F * t) : metal::mix(plant.tint.rgb, high, 2.0F * t - 1.0F) : base_ink;
            return ink * (0.84F + 0.32F * draw.x);
        };
        const uint start = blade_vertices * index;
        const float3 width(1.0F, cover.taper);
        each(
            [&](const uint point) {
                const uint section = point / 2U;
                const float t = blade_spine[section];
                const float span = section < blade_pairs ? width[section] * (2.0F * float(point & 1U) - 1.0F) : 0.0F;
                shape.set_vertex(start + point, Cover_vertex{spine(t) + span * breadth, shade(section, t)});
            },
            metal::make_integer_sequence<uint, blade_vertices>{});
        each(
            [&](const uint corner) {
                const uint triangle = corner / 3U;
                const uint3 winding = (triangle & 1U) != 0U ? uint3(2U, 1U, 3U) : uint3(0U, 1U, 2U);
                shape.set_index(3U * blade_triangles * index + corner, metal::uchar(start + (triangle & ~1U) + winding[corner % 3U]));
            },
            metal::make_integer_sequence<uint, 3U * blade_triangles>{});
        return 0;
    };
    static_cast<void>(kept != 0U ? blade() : 0);
}

[[fragment]] auto ground_cover_ink(const Cover_vertex in [[stage_in]]) -> float4 { return float4(in.ink, 1.0F); }
