#include <metal_stdlib>

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"

#include "glitch.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[host_name("imaging_glitch")]] [[kernel]] void glitch(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float> motion [[texture(2)]],
    metal::texture2d<float, metal::access::write> moves [[texture(3)]],
    constant imaging_glitch_settings& parameters [[buffer(0)]],
    const device uchar* const fields [[buffer(1)]],
    constant shading_color_pixel& pixels [[buffer(2)]]) {
    const imaging_glitch_settings record = parameters;
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(picture));
    const float2 center = 0.5F * extent;
    const float2 point = pixel_offset(position, extent);
    const float2 scale = record.scale(extent);
    const Field_site middle(Surface_location{float3(center, 0.0F), float3(1.0F, 0.0F, 0.0F), float3(0.0F, 1.0F, 0.0F)}, record.blocks.time);
    const Scatter_fields read{
        static_cast<const device void*>(fields),
        shared_fields(fields_form),
        Field_textures::behind(fields, extent),
        middle,
        metal::float2x3(float3(scale.x, 0.0F, 0.0F), float3(0.0F, scale.y, 0.0F)),
        uint(__builtin_offsetof(imaging_glitch_settings, blocks))
    };
    const auto field = graphics::shading::Motion_reader::over(motion, record.motion, extent);
    const auto drag = [&](const float2 at) { return field(at + center, 1.0F); };
    const auto coded = [&](const float4 texel) { return display_codes(texel, pixels); };
    const auto tap = [&](const float2 at) { return bilinear(picture, at + center, record.wrap, record.wrap, float2(0.0F), coded); };
    const Glitch_place moved = record.place(point, extent, read, drag);
    metal::is_null_texture(output) ? void() : output.write(from_display_codes(record.shown(point, extent, moved, tap), pixels), position);
    write_bound(moves, float4(-record.stepped(moved.block + moved.line, metal::min(extent.x, extent.y)), 1.0F, 0.0F), position);
}
