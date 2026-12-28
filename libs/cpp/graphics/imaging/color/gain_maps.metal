#include "gain_maps.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_gain_mapped(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> standard [[texture(1)]],
    metal::texture2d<float, metal::access::read> other [[texture(2)]],
    constant imaging_gain_map& settings [[buffer(0)]]) {
    const imaging_gain_map map = settings;
    const uint2 position = grid_position();
    const auto averaged = [&](const metal::texture2d<float, metal::access::read> picture) {
        const float2 cell = float2(texture_extent(picture)) / float2(texture_extent(output));
        return area_average(picture, shading::sample_position(position) * cell, metal::max(cell, 1.0F));
    };
    const float4 first = averaged(standard);
    const float4 second = averaged(other);
    output.write(map.applied != 0U ? map.shown(first, second) : map.measured(first, second), position);
}
