#include "domain.h"
#include "graphics/shading/distance_transform.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [DISTANCE_TRANSFORM]

[[kernel]] void atlas_rows(metal::texture2d<float, metal::access::read> properties [[texture(0)]], device ushort* offsets [[buffer(0)]]) {
    const uint2 line = grid_position();
    edt_row(properties.get_width(), line.x, line.y, offsets, [&](const uint2 pixel) { return properties.read(pixel).w > 0.0F; });
}

[[kernel]] void atlas_nearest(metal::texture2d<float, metal::access::read> properties [[texture(0)]],
    const device packed_ushort2* offsets [[buffer(0)]],
    device packed_ushort2* sites [[buffer(1)]],
    device uint* donors [[buffer(2)]],
    constant uint& squared_radius [[buffer(3)]]) {
    const uint column = grid_position().x;
    const uint2 extent(properties.get_width(), properties.get_height());
    const Edt_line<1U> distance_transform{offsets, sites, extent, column, true};
    distance_transform.nearest([&](const uint row, const int2 displacement, const uint slot) {
        const auto donor = [&] {
            const uint2 offset = uint2(metal::abs(displacement));
            const uint distance = offset.x * offset.x + offset.y * offset.y;
            const uint2 at = uint2(int2(uint2(column, row)) - displacement);
            return distance <= squared_radius ? at.y * extent.x + at.x : ~0U;
        };
        donors[row * extent.x + column] = displacement.y == INT_MAX ? ~0U : donor();
        return slot;
    });
}

// --- [TEXEL_PADDING]

template <typename Channel>
[[kernel]] void chart_padding(metal::array<metal::texture2d<Channel, metal::access::write>, relief_planes> outputs [[texture(0)]],
    metal::array<metal::texture2d<Channel, metal::access::read>, relief_planes> sources [[texture(8)]],
    const device uint* donors [[buffer(2)]]) {
    const uint2 pixel = grid_position();
    const uint width = sources[0].get_width();
    const uint donor = donors[pixel.y * width + pixel.x];
    const uint2 source_position = donor == UINT_MAX ? pixel : uint2(donor % width, donor / width);
    each(Steps<relief_planes>(), [&](const uint plane) {
        const bool bound = !metal::is_null_texture(outputs[plane]) && !metal::is_null_texture(sources[plane]);
        bound ? outputs[plane].write(sources[plane].read(source_position), pixel) : void();
    });
}

INSTANTIATE_KERNEL("chart_padding", chart_padding, float);
INSTANTIATE_KERNEL("chart_padding_integer", chart_padding, int);
INSTANTIATE_KERNEL("chart_padding_counts", chart_padding, uint);
