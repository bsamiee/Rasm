#include <metal_mesh>
#include <metal_raytracing>
#include <metal_stdlib>

#include "graphics/effects/effect.h"
#include "graphics/effects/ground_cover.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant metal::array<float, 4> blade_spine = {{0.0F, 0.36F, 0.72F, 1.0F}};
constexpr constant uint blade_pairs = uint(blade_spine.size()) - 1U;
constexpr constant uint blade_vertices = 2U * blade_pairs + 1U;
constexpr constant uint blade_triangles = blade_vertices - 2U;
constexpr constant uint patch_gathers = 1024U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Cover_vertex {
    float4 position [[position]];
    float3 ink;
};

struct Cover_batch {
    uint2 patches[shader_ground_cover_capacity];
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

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

[[object, max_total_threads_per_threadgroup(shader_ground_cover_capacity), max_total_threadgroups_per_mesh_grid(shader_ground_cover_capacity)]] void ground_cover_cull(object_data Cover_batch& batch
    [[payload]],
    metal::mesh_grid_properties grid,
    metal::texture2d<float> terrain [[texture(0)]],
    constant shader_ground_cover& cover [[buffer(0)]],
    constant uint& first_row [[buffer(2)]],
    const uint2 local [[thread_position_in_grid]]) {
    constexpr metal::sampler nearest(metal::coord::normalized, metal::address::clamp_to_edge);
    const uint2 patch = local + uint2(0U, first_row);
    const float2 extent(terrain.get_width(), terrain.get_height());
    const float2 texels = extent / float2(cover.patches);
    const float2 first = metal::floor(float2(patch) * texels - 0.5F);
    const uint2 blocks = uint2(0.5F * (metal::floor(float2(patch + 1U) * texels + 0.5F) - first)) + 1U;
    const uint gathers = blocks.x * blocks.y;
    const auto seen = [&] {
        const float2 heights = fold(Steps<patch_gathers>(gathers), float2(INFINITY, -INFINITY), [&](const uint index, const float2 held) {
            const float4 block = terrain.gather(nearest, (first + 1.0F + 2.0F * float2(index % blocks.x, index / blocks.x)) / extent);
            return float2(metal::min(held.x, metal::min3(block.x, block.y, metal::min(block.z, block.w))), metal::max(held.y, metal::max3(block.x, block.y, metal::max(block.z, block.w))));
        });
        const float2 size = cover.area / float2(cover.patches);
        const float2 middle = cover.corner + (float2(patch) + 0.5F) * size;
        const float3 center(middle.x, 0.5F * (heights.x + heights.y), middle.y);
        const float3 half_size = 0.5F * float3(size.x, heights.y - heights.x, size.y) + cover.reach;
        const metal::float4x4 rows = metal::transpose(cover.clip);
        const auto within = [&](const auto... plane) { return (... && (metal::dot(plane, float4(center, 1.0F)) + metal::dot(metal::abs(plane.xyz), half_size) >= 0.0F)); };
        return within(rows[3] + rows[0], rows[3] - rows[0], rows[3] + rows[1], rows[3] - rows[1], rows[2], rows[3] - rows[2]);
    };
    const uint kept = uint(gathers > patch_gathers || seen());
    const uint rank = metal::simd_prefix_exclusive_sum(kept);
    const uint count = metal::simd_sum(kept);
    each(Steps<1U>(kept), [&](const uint) { batch.patches[rank] = patch; });
    each(Steps<1U>(uint(metal::simd_is_first())), [&](const uint) { grid.set_threadgroups_per_grid(uint3(count, 1U, 1U)); });
}

[[mesh, max_total_threads_per_threadgroup(shader_ground_cover_capacity)]] void ground_cover(
    metal::mesh<Cover_vertex, void, shader_ground_cover_capacity * blade_vertices, shader_ground_cover_capacity * blade_triangles, metal::topology::triangle> shape,
    const object_data Cover_batch& batch [[payload]],
    metal::texture2d<float> terrain [[texture(0)]],
    metal::texture2d<float> density [[texture(1)]],
    constant shader_ground_cover& cover [[buffer(0)]],
    const device shader_ground_species* const species [[buffer(1)]],
    const uint group [[threadgroup_position_in_grid]],
    const uint lane [[thread_position_in_threadgroup]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 patch = batch.patches[group];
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
    const float2 plane = cover.corner + uv * cover.area;
    const uint selected = partition_point(0U, cover.species - 1U, [&](const uint index) { return draw.w >= species[index].cumulative_weight; });
    const device shader_ground_species& plant = species[selected];
    const float2 dimensions = float2(density.get_width(), density.get_height());
    const float placed = covered(cover.cover, {float4(0.0F, 0.0F, dimensions), uv * dimensions, 1.0F, metal_display_encoding_linear_srgb, {}}, [&] { return plant.tint; });
    const float mass =
        cover.clump > 0.0F && cover.clustering > 0.0F ? metal::mix(1.0F, metal::smoothstep(-0.56F, 0.35F, gradient_noise(plane / cover.clump, branch(cover.seed, 1U))), cover.clustering) : 1.0F;
    const float share = metal::saturate(density.sample(linear, uv, metal::level(0.0F)).r) * placed * mass;
    const auto distant = [&](const float distance) { return metal::smoothstep(0.25F * cover.detail_distance, cover.detail_distance, distance); };
    const auto standing = [&](const float lod) { return draw.x < share * (1.0F - cover.thinning * lod); };
    const auto elevation = [&](const float2 at) { return terrain.sample(linear, at, metal::level(0.0F)).r; };
    const bool rooted = standing(distant(metal::distance(plane, float2(cover.eye[0], cover.eye[2]))));
    const float3 root(plane.x, rooted ? elevation(uv) : 0.0F, plane.y);
    const float lod = distant(metal::distance(root, float3(cover.eye)));
    const uint kept = uint(rooted && standing(lod));
    const uint rank = metal::simd_prefix_exclusive_sum(kept);
    const uint count = metal::simd_sum(kept);
    each(Steps<1U>(uint(metal::simd_is_first())), [&](const uint) { shape.set_primitive_count(blade_triangles * count); });
    each(Steps<1U>(kept), [&](const uint) {
        const float height = metal::mix(plant.height.x, plant.height.y, draw.z);
        constexpr float3 up(0.0F, 1.0F, 0.0F);
        const auto planted = [&] {
            const float2 texel = 1.0F / float2(terrain.get_width(), terrain.get_height());
            const float2 rise = central_difference([&](const float2 at) { return elevation(at * texel); }, uv / texel, 1.0F);
            const float2 span = metal::min(uv + texel, 1.0F - 0.5F * texel) - metal::max(uv - texel, 0.5F * texel);
            const float2 slope = safe_div(rise, span * cover.area);
            return safe_normalize(metal::mix(up, safe_normalize(float3(-slope.x, 1.0F, -slope.y)), cover.terrain_alignment));
        };
        const float3 axis = cover.terrain_alignment > 0.0F ? planted() : up;
        const float3 heading = float3(bearing(math_tau * draw.y), 0.0F).xzy;
        const float3 across = safe_normalize(heading - metal::dot(heading, axis) * axis);
        const float3 air((plane - cover.gust_origin) / cover.gust_wavelength, cover.gust_phase);
        const float sway = metal::mix(cover.sway, 1.0F, 0.5F + 0.5F * gradient_noise(air, branch(cover.seed, 2U)));
        const float3 wind = cover.wind - metal::dot(cover.wind, axis) * axis;
        const float3 bend = height * (sway * plant.flexibility * wind + metal::cross(across, axis) * metal::mix(plant.lean.x, plant.lean.y, draw.x));
        const float droop = metal::min(plant.droop * metal::length(bend.xz), plant.most_droop * height);
        const float4 base = cover.clip * float4(root, 1.0F);
        const float4 breadth = cover.clip * float4(across * (plant.half_width * metal::mix(1.0F, cover.distant_width, lod)), 0.0F);
        const float tint = metal::mix(1.0F - plant.tint_spread, 1.0F + plant.tint_spread, draw.x);
        const float3 width(1.0F, cover.taper);
        const uint start = blade_vertices * rank;
        each(Steps<blade_vertices>(), [&](const uint point) {
            const uint section = point / 2U;
            const float t = blade_spine[section];
            const float3 offset = axis * (height * t) + (bend - up * (droop * t)) * (t * t);
            const float span = section < blade_pairs ? width[section] * (2.0F * float(point & 1U) - 1.0F) : 0.0F;
            shape.set_vertex(start + point, Cover_vertex{base + cover.clip * float4(offset, 0.0F) + span * breadth, plant.ink[int(section)] * tint});
        });
        each(Steps<3U * blade_triangles>(), [&](const uint corner) { shape.set_index(3U * blade_triangles * rank + corner, metal::uchar(start + corner / 3U + corner % 3U)); });
    });
}

[[fragment]] auto ground_cover_ink(const Cover_vertex in [[stage_in]]) -> float4 { return float4(in.ink, 1.0F); }
