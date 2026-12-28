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
    const pyramids::Tile tile{levels, memory, position, pyramids::Reduction{settings}};
    pyramids::pyramid(tile, pyramids::texels(tile, source), texture_extent(source), group, scratch);
}
