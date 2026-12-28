#include <metal_stdlib>

#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "lightning.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void effect_lightning(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> scene [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    const device uchar* const block [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Lightning bolt{block};
    const metal_depth_view view = bolt.drawing().view;
    const float2 pixel = shading::sample_position(position) - float2(view.jitter);
    const Ray ray = world_ray(view.camera, pixel);
    const auto surface = [&] {
        const float meters = view.depth(depth.read(position).r);
        return metal::isfinite(meters) ? metal::dot(world_point(view.camera, pixel, meters) - ray.origin, ray.direction) : INFINITY;
    };
    const float3 light = bolt.light(ray, world_ray(view.camera, pixel + float2(1.0F, 0.0F)), metal::is_null_texture(depth) ? INFINITY : surface());
    const float4 base = metal::is_null_texture(scene) ? float4(0.0F) : display_decoded_premultiplied(scene.read(position), bolt.drawing().source);
    output.write(display_encoded_premultiplied(bolt.over(base, light), bolt.drawing().destination), position);
}
