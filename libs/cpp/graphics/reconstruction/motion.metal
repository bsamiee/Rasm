#include <metal_stdlib>

#include "graphics/shading/camera.h"
#include "graphics/shading/geometry.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "motion.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool objects_stated [[function_constant(frame_motion_constant_objects)]];
constant bool objects_move = is_function_constant_defined(objects_stated) && objects_stated;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void frame_motion(metal::texture2d<float, metal::access::write> motion [[texture(0)]],
    metal::texture2d<float, metal::access::read> depth [[texture(1)]],
    metal::texture2d<uint, metal::access::read> identifiers [[texture(2), function_constant(objects_move)]],
    metal::texture2d<float, metal::access::write> reactive [[texture(3), function_constant(objects_move)]],
    const constant Frame_motion& record [[buffer(0)]],
    const device Object_motion* const objects [[buffer(1), function_constant(objects_move)]]) {
    const uint2 id = grid_position();
    const metal_camera_parameters camera = record.current.camera;
    const float2 steady = shading::sample_position(id) - float2(record.current.jitter);
    const metal_depth_coding meters = record.current.depth;
    const float distance = meters(clamped(depth, int2(id)).r);
    const bool surface = metal::isfinite(distance);
    const uint object = objects_move ? identifiers.read(id).r : UINT_MAX;
    const bool moves = objects_move && object < record.objects;
    const auto placed = [&] {
        const float4 world(world_point(camera, steady, surface ? distance : 1.0F), 1.0F);
        return camera_pixel(record.previous, moves ? transform(objects[object].previous_from_current) * world : world);
    };
    const bool near = surface || camera.lens.kind == metal_projection_code_orthographic;
    const Projected before = near ? placed() : distant(record.previous, world_ray(camera, steady).direction);
    const bool found = present(before.point);
    motion.write(found ? float4(before.point - steady, 1.0F, surface ? before.depth - distance : 0.0F) : float4(0.0F), id);
    const auto alert = [&] {
        const bool shown = found && shading::inside_extent(before.point, texture_extent(motion));
        reactive.write(float4(!shown ? 1.0F : moves ? metal::saturate(objects[object].reactivity) : 0.0F), id);
    };
    objects_move ? alert() : void();
}
