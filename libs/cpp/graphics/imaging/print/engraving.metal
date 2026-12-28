#include "engraving.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler picture_uv(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void engraving(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> source [[texture(1)]],
    const metal::texture2d<float, metal::access::read> palette [[texture(2)]],
    const metal::texture2d<float> relief [[texture(3)]],
    const constant Engraving& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const float2 point = shading::sample_position(pixel);
    const float2 texel = 1.0F / float2(texture_extent(output));
    const float4 color = source.read(pixel);
    const auto printed = [&] {
        const float2 bend = engraving_relief(point, settings, [&](const float2 at) { return relief.sample(picture_uv, at * texel); });
        return engraved(color, point, bend, 1.0F, palette.read(uint2(0U, 0U)), palette.read(uint2(1U, 0U)), settings);
    };
    output.write(color.a > 0.0F ? printed() : color, pixel);
}
