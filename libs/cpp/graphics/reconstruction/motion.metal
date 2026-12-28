#include <metal_stdlib>

#include "graphics/shading/camera.h"
#include "graphics/shading/geometry.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "motion.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool objects_stated [[function_constant(frame_motion_constant_objects)]];
constant bool objects_move = is_function_constant_defined(objects_stated) && objects_stated;

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto mirrored(const float3 point, const float3 place, const float3 axis) -> float3 { return point - (2.0F * metal::dot(axis, point - place)) * axis; }

static inline auto plane_depth(const metal_camera_parameters camera, const float2 pixel, const float3 place, const float3 axis) -> float {
    const metal::float4x4 placed = transform(camera.view_to_world);
    const metal::float3x3 turn(placed[0].xyz, placed[1].xyz, placed[2].xyz);
    const Ray sight = ray(camera.lens, window_of(camera.lens), pixel);
    const float3 onto = (place - placed[3].xyz) * turn;
    const float3 upright = axis * turn;
    const float along = safe_div(metal::dot(upright, onto - sight.origin), metal::dot(upright, sight.direction), metal::length(onto));
    return view_depth(camera.lens, sight.origin + along * sight.direction);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void frame_motion(metal::texture2d<float, metal::access::write> motion [[texture(0)]],
    metal::texture2d<float, metal::access::read> depth [[texture(1)]],
    metal::texture2d<uint, metal::access::read> identifiers [[texture(2), function_constant(objects_move)]],
    metal::texture2d<float, metal::access::write> reactive [[texture(3)]],
    metal::texture2d<float, metal::access::read> normal [[texture(4)]],
    metal::texture2d<float, metal::access::read> roughness [[texture(5)]],
    metal::texture2d<float, metal::access::read> reflections [[texture(6)]],
    metal::texture2d<float, metal::access::read> changes [[texture(7)]],
    metal::texture2d<float, metal::access::read> diffuse [[texture(8)]],
    metal::texture2d<float, metal::access::read> specular [[texture(9)]],
    const constant Frame_motion& record [[buffer(0)]],
    const device Object_motion* const objects [[buffer(1), function_constant(objects_move)]]) {
    const uint2 id = grid_position();
    const metal_camera_parameters camera = record.current.camera;
    const metal_camera_parameters earlier = record.previous;
    const metal_depth_coding meters = record.current.depth;
    const float2 steady = shading::sample_position(id) - float2(record.current.jitter);
    const auto distance = [&](const int2 step) { return meters(clamped(depth, int2(id), step).r); };
    const auto facing = [&](const int2 step) { return metal::is_null_texture(normal) ? float3(0.0F) : safe_normalize(clamped(normal, int2(id), step).xyz); };
    const float away = distance(int2(0));
    const bool surface = metal::isfinite(away);
    const bool near = surface || camera.lens.kind == metal_projection_code_orthographic;
    const float3 toward = world_ray(camera, steady).direction;
    const float3 world = world_point(camera, steady, surface ? away : 1.0F);

    // --- [OBJECT]

    const uint number = objects_move ? identifiers.read(id).r : 0U;
    const uint object = (objects_move ? partition_point(0U, record.objects, [&](const uint row) { return objects[row].first <= number; }) : 0U) - 1U;
    const bool moves = objects_move && object < record.objects && number - objects[object].first < objects[object].count;
    const metal::float4x4 carried = moves ? transform(objects[object].previous_from_current) : metal::float4x4(1.0F);
    const auto stood = [&](const float3 point) { return moves ? (carried * float4(point, 1.0F)).xyz : point; };
    const auto turned = [&](const float3 axis) { return moves ? safe_normalize((carried * float4(axis, 0.0F)).xyz) : axis; };

    // --- [REFLECTION]

    const float3 axis = facing(int2(0));
    const float rough = metal::saturate(read_or(roughness, id, float4(0.0F)).r);
    const float follows = (1.0F - rough) * (metal::sqrt(1.0F - rough) + rough);
    const auto strength = [&](const metal::texture2d<float, metal::access::read> albedo) { return metal::dot(read_or(albedo, id, float4(0.0F)).rgb, float3(1.0F)); };
    const bool mirrors = surface && !metal::is_null_texture(reflections) && follows * strength(specular) >= strength(diffuse);
    const auto image_distance = [&] {
        constexpr metal::array<int2, 4> steps{{int2(1, 0), int2(0, 1), int2(-1, 0), int2(0, -1)}};
        const float4 bends = fold(Steps<4U>(), float4(0.0F), [&](const uint tap, const float4 held) {
            const float3 along = world_point(camera, steady + float2(steps[tap]), metal::min(distance(steps[tap]), depth_background_limit)) - world;
            return metal::select(held, float4(safe_div(metal::dot(facing(steps[tap]) - axis, along), metal::length_squared(along))), uint4(0U, 1U, 2U, 3U) == tap);
        });
        const float2 bend = metal::select(bends.xy, bends.zw, metal::abs(bends.zw) < metal::abs(bends.xy));
        const float reach = reflections.read(id).r;
        return follows * metal::clamp(safe_div(reach, 1.0F + (bend.x + bend.y) * reach, reach), -float(HALF_MAX), float(HALF_MAX));
    };
    const float3 image = mirrors ? world + image_distance() * toward : world;

    // --- [PLACES]

    const Projected now = camera_pixel(camera, near ? float4(image, 1.0F) : float4(toward, 0.0F));
    const float3 led = mirrors && moves ? mirrored(mirrored(image, world, axis), stood(world), turned(axis)) : stood(image);
    const Projected before = camera_pixel(earlier, near ? float4(led, 1.0F) : float4(toward, 0.0F));
    const float2 offset = before.point * (extent_of(camera.lens) / extent_of(earlier.lens)) - now.point;
    const bool found = present(offset) && (near || earlier.lens.kind != metal_projection_code_orthographic);
    const auto receded = [&] { return mirrors ? plane_depth(earlier, before.point, stood(world), turned(axis)) - plane_depth(camera, now.point, world, axis) : before.depth - now.depth; };
    const float kept = (1.0F - metal::saturate(moves ? objects[object].reactivity : 0.0F)) * (1.0F - metal::saturate(read_or(changes, id, float4(0.0F)).r));
    motion.write(found ? float4(offset, kept, surface ? receded() : 0.0F) : float4(0.0F), id);
    write_bound(reactive, float4(found && shading::inside_extent(steady + offset, texture_extent(motion)) ? 1.0F - kept : 1.0F), id);
}
