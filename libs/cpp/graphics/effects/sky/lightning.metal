#include <metal_stdlib>

#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#include "lightning.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[host_name("effect_lightning")]] [[kernel]] void lightning(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> scene [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    const device uchar* const block [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Lightning bolt = Lightning::of(block);
    const shading_camera_view view = bolt.drawing.view;
    const float2 pixel = graphics::shading::sample_position(position) - float2(view.jitter);
    const Ray ray = world_ray(view.camera, pixel);
    const float3 light = bolt.light(ray, world_ray(view.camera, pixel + float2(1.0F, 0.0F)), graphics::shading::surface_distance(view, ray, depth, position));
    const float4 base = display_decoded(read_or(scene, position, float4(0.0F)), bolt.drawing.source);
    output.write(display_encoded(bolt.over(base, light), bolt.drawing.destination), position);
}

INSTANTIATE_EFFECT(effect_lightning_drawing);
