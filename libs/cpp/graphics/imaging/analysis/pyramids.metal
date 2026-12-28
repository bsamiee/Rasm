#include "graphics/imaging/pixel_format.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"
#include "pyramids.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel, required_threads_per_threadgroup(pyramid_tile_threads, pyramid_tile_threads, 1)]] void imaging_pyramid(
    const metal::array<metal::texture2d<float, metal::access::write>, pyramid_level_slots> levels [[texture(0)]],
    const metal::texture2d<float, metal::access::read> source [[texture(pyramid_level_slots)]],
    constant Imaging_pyramid& settings [[buffer(0)]],
    coherent(device) device Pyramid_scratch* const scratch [[buffer(2)]],
    threadgroup pyramids::Tile_memory& memory [[threadgroup(0)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint2 position [[thread_position_in_threadgroup]]) {
    const Imaging_pyramid record = settings;
    const uint2 origin(record.origin.x, record.origin.y);
    const uint2 stated(record.extent.x, record.extent.y);
    const pyramids::Tile tile{levels, memory, position, pyramids::Reduction{record}};
    pyramids::pyramid(tile, pyramids::texels(tile, source, Sample_identity{}, origin), metal::select(texture_extent(source) - origin, stated, stated > 0U), group, scratch);
}

[[kernel]] void imaging_area_mean(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> source [[texture(1)]]) {
    const uint2 position = grid_position();
    const bool across = output.get_width() != source.get_width();
    const uint2 along(uint(across), uint(!across));
    const uint axis = along.y;
    const uint pixels = texture_extent(source)[axis];
    const uint cells = texture_extent(output)[axis];
    const uint low = position[axis] * pixels;
    const uint high = low + pixels;
    const uint first = low / cells;
    const uint2 start = position * along.yx + first * along;
    const float4 sum = fold(Steps<pixel_maximum_texture_side>((high - 1U) / cells + 1U - first), float4(0.0F), [&](const uint index, const float4 held) {
        const uint at = (first + index) * cells;
        const uint overlap = metal::min(at + cells, high) - metal::max(at, low);
        const float4 stored = source.read(start + index * along);
        return stored.a > 0.0F ? metal::fma(float4(stored.rgb, metal::saturate(stored.a)), float4(float(overlap)), held) : held;
    });
    output.write(sum / float(pixels), position);
}
