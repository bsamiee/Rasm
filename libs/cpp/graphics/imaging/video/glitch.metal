#include <metal_stdlib>

#include "glitch.h"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_glitch(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> codes [[texture(1)]],
    metal::texture2d<float> motion [[texture(2)]],
    metal::texture2d<float, metal::access::write> moves [[texture(3)]],
    constant Glitch& parameters [[buffer(0)]]) {
    const Glitch record = parameters;
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(codes));
    const float2 point = pixel_offset(position, extent);
    const float2 share = record.scale(extent) / extent;
    const Scatter_frame read{metal::float3x2(float2(share.x, 0.0F), float2(0.0F, share.y), float2(0.5F))};
    const auto field = shading::Motion_reader::over(motion, record.motion, extent);
    const auto drag = [&](const float2 at) { return field(at + 0.5F * extent, 1.0F); };
    const auto tap = [&](const float2 at) { return bilinear(codes, at + 0.5F * extent, record.wrap, record.wrap); };
    const Glitch_place moved = record.place(point, extent, read, drag);
    output.write(record.shown(point, extent, moved, tap), position);
    write_bound(moves, float4(-record.stepped(moved.block + moved.line, metal::min(extent.x, extent.y)), 1.0F, 0.0F), position);
}
