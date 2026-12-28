#include <metal_mesh>

#include "cover.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint blade_pairs = 3U;
constexpr constant uint blade_vertices = 2U * blade_pairs + 1U;
constexpr constant uint blade_triangles = blade_vertices - 2U;
constexpr constant uint patch_gathers = 1024U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Blade_point {
    float4 position [[position]];
    float3 point;
    half3 normal;
    half3 color;
    half3 passed;
    half2 open_and_gloss;
};

struct Patch_batch {
    uint2 patches[effect_ground_cover_group];
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[object, max_total_threads_per_threadgroup(effect_ground_cover_group), max_total_threadgroups_per_mesh_grid(effect_ground_cover_group)]] void effect_ground_cover_patches(
    object_data Patch_batch& batch [[payload]],
    metal::mesh_grid_properties grid,
    metal::texture2d<float> terrain [[texture(0)]],
    constant effect_ground_cover_frame& frame [[buffer(0)]],
    const uint group [[threadgroup_position_in_grid]],
    const uint lane [[thread_position_in_threadgroup]]) {
    constexpr metal::sampler nearest(metal::coord::normalized, metal::address::clamp_to_edge);
    const uint index = frame.first + group * effect_ground_cover_group + lane;
    const uint2 patch(index % frame.across, index / frame.across);
    const uint2 patches(frame.across, frame.down);
    const float2 size = float2(frame.scene.cover.area) / float2(patches);
    const auto levels = [&] {
        const float2 extent = float2(texture_extent(terrain));
        const float2 texels = extent / float2(patches);
        const float2 first = metal::floor(float2(patch) * texels - 0.5F);
        const uint2 blocks = uint2(0.5F * (metal::floor(float2(patch + 1U) * texels + 0.5F) - first)) + 1U;
        const uint gathers = blocks.x * blocks.y;
        const auto found = [&] {
            return fold(Steps<patch_gathers>(gathers), float2(INFINITY, -INFINITY), [&](const uint at, const float2 held) {
                const float4 block = terrain.gather(nearest, (first + 1.0F + 2.0F * float2(at % blocks.x, at / blocks.x)) / extent);
                return float2(metal::min(held.x, metal::min3(block.x, block.y, metal::min(block.z, block.w))), metal::max(held.y, metal::max3(block.x, block.y, metal::max(block.z, block.w))));
            });
        };
        return gathers > patch_gathers ? float2(-FLT_MAX, FLT_MAX) : found();
    };
    const auto seen = [&] {
        const float2 heights = metal::is_null_texture(terrain) ? float2(0.0F) : levels();
        const float2 middle = float2(frame.scene.cover.corner) + (float2(patch) + 0.5F) * size;
        const float3 center(middle.x, 0.5F * heights.x + 0.5F * heights.y, middle.y);
        const float3 half_size = float3(0.5F * size.x, 0.5F * heights.y - 0.5F * heights.x, 0.5F * size.y) + frame.reach;
        const metal::float4x4 rows = metal::transpose(transform(frame.scene.clip));
        const auto within = [&](const auto... plane) { return (... && (metal::dot(plane, float4(center, 1.0F)) + metal::dot(metal::abs(plane.xyz), half_size) >= 0.0F)); };
        return !present(half_size.y) || half_size.y > 1e9F || within(rows[3] + rows[0], rows[3] - rows[0], rows[3] + rows[1], rows[3] - rows[1], rows[2], rows[3] - rows[2]);
    };
    const uint kept = uint(index < frame.end && seen());
    const uint rank = metal::simd_prefix_exclusive_sum(kept);
    const uint count = metal::simd_sum(kept);
    each(Steps<1U>(kept), [&](const uint) { batch.patches[rank] = patch; });
    each(Steps<1U>(uint(metal::simd_is_first())), [&](const uint) { grid.set_threadgroups_per_grid(uint3(count, 1U, 1U)); });
}

[[mesh, max_total_threads_per_threadgroup(effect_ground_cover_group)]] void effect_ground_cover_blades(
    metal::mesh<Blade_point, void, effect_ground_cover_group * blade_vertices, effect_ground_cover_group * blade_triangles, metal::topology::triangle> shape,
    const object_data Patch_batch& batch [[payload]],
    metal::texture2d<float> terrain [[texture(0)]],
    metal::texture2d<float> density [[texture(1)]],
    constant effect_ground_cover_frame& frame [[buffer(0)]],
    constant effect_ground_plant* const plants [[buffer(1)]],
    const uint group [[threadgroup_position_in_grid]],
    const uint lane [[thread_position_in_threadgroup]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    constexpr float3 up(0.0F, 1.0F, 0.0F);
    const constant effect_ground_cover& cover = frame.scene.cover;
    const uint2 patch = batch.patches[group];
    const uint4 words = hashed(int4(as_type<int2>(patch), int(lane), 0), cover.seed);
    const float2 jitter = unit_draws(words).xy;
    const float4 draw = unit_draws(pcg(words));
    const float4 second = unit_draws(pcg(words ^ golden_ratio));
    const uint base_width = frame.blades / frame.rows;
    const uint wider_rows = frame.blades % frame.rows;
    const uint wider_blades = wider_rows * (base_width + 1U);
    const uint row = lane < wider_blades ? lane / (base_width + 1U) : wider_rows + (lane - wider_blades) / metal::max(base_width, 1U);
    const uint first = row * base_width + metal::min(row, wider_rows);
    const uint columns = base_width + uint(row < wider_rows);
    const float2 position((float(lane - first) + jitter.x) / float(columns), (float(first) + jitter.y * float(columns)) / float(frame.blades));
    const float2 uv = (float2(patch) + position) / float2(frame.across, frame.down);
    const float2 plane = float2(cover.corner) + uv * float2(cover.area);
    const uint selected = partition_point(0U, frame.scene.plant_count - 1U, [&](const uint index) { return draw.w >= plants[index].share; });
    const constant effect_ground_plant& plant = plants[selected];
    const float gathered =
        cover.clump > 0.0F && cover.clustering > 0.0F ? metal::mix(1.0F, metal::smoothstep(-0.56F, 0.35F, perlin_noise(plane / cover.clump, branch(cover.seed, 1U))), cover.clustering) : 1.0F;
    const float share = gathered * (metal::is_null_texture(density) ? 1.0F : metal::saturate(density.sample(linear, uv, metal::level(0.0F)).r));
    const auto distant = [&](const float distance) { return metal::smoothstep(0.25F * cover.distance, cover.distance, distance); };
    const auto standing = [&](const float away) { return lane < frame.blades && draw.x < share * (1.0F - cover.thinning * away); };
    const auto elevation = [&](const float2 at) { return metal::is_null_texture(terrain) ? 0.0F : terrain.sample(linear, at, metal::level(0.0F)).r; };
    const float3 eye(frame.scene.eye);
    const bool rooted = standing(distant(metal::distance(plane, eye.xz)));
    const float3 root(plane.x, rooted ? elevation(uv) : 0.0F, plane.y);
    const float away = distant(metal::distance(root, eye));
    const uint kept = uint(rooted && standing(away));
    const uint rank = metal::simd_prefix_exclusive_sum(kept);
    const uint count = metal::simd_sum(kept);
    each(Steps<1U>(uint(metal::simd_is_first())), [&](const uint) { shape.set_primitive_count(blade_triangles * count); });
    each(Steps<1U>(kept), [&](const uint) {
        const float height = metal::mix(plant.height.x, plant.height.y, draw.z);
        const auto planted = [&] {
            const float2 texel = 1.0F / float2(texture_extent(terrain));
            const float2 rise = central_difference([&](const float2 at) { return elevation(at * texel); }, uv / texel, 1.0F);
            const float2 span = metal::min(uv + texel, 1.0F - 0.5F * texel) - metal::max(uv - texel, 0.5F * texel);
            const float2 slope = safe_div(rise, span * float2(cover.area));
            return safe_normalize(metal::mix(up, safe_normalize(float3(-slope.x, 1.0F, -slope.y)), cover.alignment));
        };
        const float3 axis = cover.alignment > 0.0F && !metal::is_null_texture(terrain) ? planted() : up;
        const float3 heading = float3(bearing(math_tau * draw.y), 0.0F).xzy;
        const float3 across = safe_normalize(heading - metal::dot(heading, axis) * axis);

        constexpr float stated_wind = 10.0F;
        constexpr float yielding = 0.35F;
        const effect_storm_wind wind = frame.wind;
        const float3 blown = wind(float3(root.x, 0.7F * height, root.z)) * (plant.flexibility / stated_wind);
        const float3 along_ground = blown - metal::dot(blown, axis) * axis;
        const float pushed = metal::length(along_ground);
        const float turns = metal::round(float(effect_ground_cover_cycle) * metal::rsqrt(height) * metal::mix(0.5F, 0.9F, second.x));
        const float flutter = 1.0F + 0.1F * metal::sinpi(2.0F * metal::fract(turns * frame.moment / float(effect_ground_cover_cycle) + second.y));
        const float burden = plant.yielding * frame.load * metal::mix(0.6F, 1.4F, second.z);
        const float3 bend = height * (along_ground * (flutter / (1.0F + yielding * pushed)) + metal::cross(across, axis) * (metal::mix(plant.lean.x, plant.lean.y, draw.x) + burden));
        const float droop = metal::min(plant.droop * metal::length(bend), metal::saturate(plant.most_droop + 0.5F * burden) * height);

        const bool headed = plant.head > 0.0F;
        const float left = metal::saturate(cover.cut / height);
        const float4 spine = headed ? float4(0.0F, 1.0F - plant.head, 1.0F - 0.45F * plant.head, 1.0F) : float4(0.0F, 0.36F, 0.72F, 1.0F);
        const float3 widths = headed ? float3(1.0F, 0.7F, plant.head_width / plant.half_width) : float3(1.0F, float2(cover.taper));
        const float broad = plant.half_width * metal::mix(1.0F, cover.widening, away);
        const float bright = metal::mix(1.0F - plant.variation, 1.0F + plant.variation, second.w);
        const metal::float4x4 clip = transform(frame.scene.clip);
        const uint start = blade_vertices * rank;
        each(Steps<blade_vertices>(), [&](const uint index) {
            const uint section = index / 2U;
            const bool tip = section == blade_pairs;
            const float t = spine[section] * left;
            const float side = tip ? (left < 1.0F ? -1.0F : 0.0F) : 2.0F * float(index & 1U) - 1.0F;
            const float width = broad * widths[metal::min(section, blade_pairs - 1U)];
            const float3 offset = axis * (height * t) + (bend - up * (droop * t)) * (t * t);
            const float3 tangent = axis * height + bend * (2.0F * t) - up * (3.0F * droop * t * t);
            const float3 point = root + offset + across * (side * width);
            const float3 facing = safe_normalize(metal::cross(across, tangent)) + 0.45F * side * across;
            const bool seeded_part = headed && section >= 2U;
            const float3 color = seeded_part ? float3(plant.head_color) : float3(plant.colors[section]);
            const float open = metal::mix(1.0F - cover.shade, 1.0F, metal::smoothstep(0.0F, 0.8F, t));
            shape.set_vertex(start + index,
                Blade_point{clip * float4(point, 1.0F), point, half3(facing), half3(color * bright), half3(seeded_part ? float3(0.0F) : float3(plant.passed)), half2(float2(open, plant.gloss))});
        });
        each(Steps<3U * blade_triangles>(), [&](const uint corner) { shape.set_index(3U * blade_triangles * rank + corner, metal::uchar(start + corner / 3U + corner % 3U)); });
    });
}

[[fragment]] auto effect_ground_cover_lit(
    const Blade_point in [[stage_in]], metal::texture2d<float, metal::access::read> sunlight [[texture(0)]], constant effect_ground_cover_frame& frame [[buffer(0)]]) -> float4 {
    constexpr float darkened = 0.7F;
    constexpr float mirrored = 0.02F;
    constexpr float sharpness = 48.0F;
    const effect_ground_light light = frame.scene.light;
    const float3 sun(light.direction);
    const float3 toward = metal::normalize(float3(frame.scene.eye) - in.point);
    const float3 turned = metal::normalize(float3(in.normal));
    const float3 normal = metal::dot(turned, toward) < 0.0F ? -turned : turned;
    const float3 sunny = float3(light.sun) * metal::saturate(read_or(sunlight, uint2(in.position.xy), float4(1.0F)).r);
    const auto lit = [&](const float3 facing) { return metal::max(metal::dot(facing, sun), 0.0F) * sunny + (0.5F + 0.5F * facing.y) * float3(light.sky); };
    const float3 color = float3(in.color) * metal::mix(1.0F, darkened, frame.wet);
    const float open = float(in.open_and_gloss.x);
    const float shine = metal::max(metal::dot(normal, metal::normalize(sun + toward)), 0.0F);
    const float gloss = metal::max(float(in.open_and_gloss.y), mirrored * frame.wet) * (sharpness + 8.0F) / 8.0F * metal::powr(shine, sharpness);
    const float3 grown = color * (lit(normal) + float3(in.passed) * lit(-normal)) + gloss * sunny * metal::max(metal::dot(normal, sun), 0.0F);
    const float snowy = frame.snowed * metal::saturate(1.5F * metal::abs(normal.y)) * open;
    const float3 seen = snowy > 0.0F ? metal::mix(grown, float3(frame.scene.snow.color) * lit(normal.y < 0.0F ? -normal : normal), snowy) : grown;
    return float4(open * seen, 1.0F);
}
