#include "graphics/shading/distance_transform.h"

[[kernel]] void atlas_rows(metal::texture2d<float, metal::access::read> properties [[texture(0)]], device ushort* offsets [[buffer(0)]], const uint2 line [[thread_position_in_grid]]) {
    edt_row(properties.get_width(), line.x, line.y, offsets, [&](const uint2 pixel) { return properties.read(pixel).w > 0.0F; });
}

[[kernel]] void atlas_nearest(metal::texture2d<float, metal::access::read> properties [[texture(0)]],
    const device packed_ushort2* offsets [[buffer(0)]],
    device packed_ushort2* sites [[buffer(1)]],
    device uint* donors [[buffer(2)]],
    constant uint& squared_radius [[buffer(3)]],
    const uint column [[thread_position_in_grid]]) {
    const uint2 extent(properties.get_width(), properties.get_height());
    const Edt_line<1U> held{offsets, sites, extent, column, true};
    held.nearest([&](const uint row, const int2 displacement, const uint slot) {
        const auto donor = [&]() {
            const int2 at = int2(uint2(column, row)) - displacement;
            return uint(at.y) * extent.x + uint(at.x);
        };
        const bool within = displacement.y != INT_MAX && uint(displacement.x * displacement.x + displacement.y * displacement.y) <= squared_radius;
        donors[row * extent.x + column] = within ? donor() : ~0U;
        return slot;
    });
}
