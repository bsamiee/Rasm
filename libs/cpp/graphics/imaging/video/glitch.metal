#include <metal_stdlib>

#include "glitch.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_glitch(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> codes [[texture(1)]],
    metal::texture2d<float> motion [[texture(2)]],
    metal::texture2d<float, metal::access::write> moves [[texture(3)]],
    constant Glitch& parameters [[buffer(0)]],
    const device uchar* const fields [[buffer(1)]]) {
    const Glitch record = parameters;
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(codes));
    const float2 point = pixel_offset(position, extent);
    const float2 scale = record.scale(extent);
    const Field_site middle(Surface_location{float3(0.5F * extent, 0.0F), float3(1.0F, 0.0F, 0.0F), float3(0.0F, 1.0F, 0.0F)}, record.blocks.time);
    const Scatter_fields read{
        static_cast<const device void*>(fields),
        shared_fields(fields_form),
        Field_textures::behind(fields, extent),
        middle,
        metal::float2x3(float3(scale.x, 0.0F, 0.0F), float3(0.0F, scale.y, 0.0F)),
        uint(__builtin_offsetof(Glitch, blocks))
    };
    const auto field = shading::Motion_reader::over(motion, record.motion, extent);
    const auto drag = [&](const float2 at) { return field(at + 0.5F * extent, 1.0F); };
    const auto tap = [&](const float2 at) { return bilinear(codes, at + 0.5F * extent, record.wrap, record.wrap); };
    const Glitch_place moved = record.place(point, extent, read, drag);
    metal::is_null_texture(output) ? void() : output.write(record.shown(point, extent, moved, tap), position);
    write_bound(moves, float4(-record.stepped(moved.block + moved.line, metal::min(extent.x, extent.y)), 1.0F, 0.0F), position);
}
