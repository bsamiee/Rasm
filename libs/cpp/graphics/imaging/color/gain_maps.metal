#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"

#include "gain_maps.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_gain_mapped(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> standard [[texture(1)]],
    metal::texture2d<float, metal::access::read> other [[texture(2)]],
    constant imaging_gain_map& settings [[buffer(0)]]) {
    const imaging_gain_map map = settings;
    const uint2 position = grid_position();
    const auto averaged = [](const metal::texture2d<float, metal::access::read> picture, const uint2 at, const uint2 extent) {
        const float2 cell = float2(texture_extent(picture)) / float2(extent);
        return area_average(picture, graphics::shading::sample_position(at) * cell, metal::max(cell, 1.0F));
    };
    const uint2 extent = texture_extent(output);
    const uint2 whole = map.applied != 0U ? metal::max(uint2(map.whole.x, map.whole.y), extent) : extent;
    const uint2 origin = map.applied != 0U ? uint2(map.origin.x, map.origin.y) : uint2(0U);
    const float4 first = averaged(standard, position, extent);
    const float4 second = averaged(other, position + origin, whole);
    output.write(map.applied != 0U ? map.shown(first, second) : map.measured(first, second), position);
}
