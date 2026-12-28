#include <metal_stdlib>

#include "graphics/viewport/view.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Scene_depth {
    float value [[depth(any)]];
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[vertex]] float4 viewport_fullscreen_vertex(const uint vertex_number [[vertex_id]]) {
    const float2 corner = float2(float((vertex_number << 1U) & 2U), float(vertex_number & 2U));
    return float4(corner * 2.0F - 1.0F, 0.0F, 1.0F);
}

[[fragment]] Scene_depth viewport_scene_depth(
    const float4 pixel [[position]], const constant metal_depth_view& camera [[buffer(0)]], const metal::texture2d<float, metal::access::read> positions [[texture(0)]]) {
    const float4 stored = positions.read(uint2(pixel.xy));
    const float4 clip = viewport::View::from(camera).projection * float4(stored.xyz, 1.0F);
    const float depth = clip.z / clip.w;
    return {metal::select(camera.depth.empty, metal::saturate(depth), stored.w > 0.0F && clip.w > 0.0F && metal::isfinite(depth))};
}
