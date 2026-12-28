#include <metal_stdlib>

#include "glitch.h"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_glitch(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> codes [[texture(1)]],
    metal::texture2d<float> motion [[texture(2)]],
    constant Glitch& parameters [[buffer(0)]]) {
    const Glitch record = parameters;
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(output));
    const float2 share = record.scale(extent) / extent;
    const Scatter_frame read{metal::float3x2(float2(share.x, 0.0F), float2(0.0F, share.y), float2(0.5F))};
    const auto field = shading::Motion_reader::over(motion, record.motion, extent);
    const auto tap = [&](const float2 at) { return bilinear(codes, at + 0.5F * extent, record.wrap, record.wrap); };
    const auto drag = [&](const float2 at) {
        const shading::Motion moved = field(at + 0.5F * extent, record.carried);
        return moved.confidence * moved.offset;
    };
    output.write(record(pixel_offset(position, extent), extent, read, tap, drag), position);
}
