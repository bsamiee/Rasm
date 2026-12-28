#include "downsampling.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_downsample(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::sample> finer [[texture(1)]],
    constant Imaging_downsample& settings [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(downsampled(finer, position, texture_extent(output), settings), position);
}
