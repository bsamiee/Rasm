#include <metal_stdlib>

#include "coverage.hpp"
#include "drawings.h"
#include "drawings.hpp"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "tiles.hpp"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void vector_dense_areas(const device uchar* const drawing [[buffer(0)]],
    const device vector_placed* const placed [[buffer(1)]],
    const device vector_tile* const tiles [[buffer(2)]],
    const device vector_segment* const segments [[buffer(3)]],
    const device vector_crowded_tile* const crowded [[buffer(4)]],
    device uint* const areas [[buffer(5)]],
    device int* const checkpoints [[buffer(6)]],
    constant vector_window& window [[buffer(7)]],
    constant vector_dense_request& request [[buffer(8)]]) {
    const uint3 position = grid_index();
    const bool partitioned = request.tail != 0U;
    const vector_crowded_tile own = crowded[partitioned ? request.tail - 1U - position.y : position.y];
    const uint2 pixel = uint2(own.place & 0xFFFFU, own.place >> 16U) * vector_tile_side + uint2(position.x % vector_tile_side, position.x / vector_tile_side);
    const Tile_outlines outlines{window, tiles, segments, areas};
    const vector_tile held = tiles[own.tile];
    const vector_fill_rule rule = Drawing_block{drawing}.items()[placed[own.placed].item].fill_rule;
    device uint* const destination = areas + Tile_outlines::stored(held, pixel);
    const auto regular = [&] { *destination = as_type<uint>(outlines.exact_area<vector_dense_window>(held, rule, pixel)); };
    const auto sampled = [&] {
        const uint first = request.chunk * vector_dense_segments;
        const auto computed = [&] {
            const bool last = held.count - first <= vector_dense_segments;
            const Pixel_winding before = first == 0U ? Pixel_winding::initial(held.backdrop) : Pixel_winding::read(destination);
            const Pixel_winding sum = outlines.winding<vector_dense_segments>(held, float2(pixel), before, first);
            const int least = int(metal::floor(sum.mean));
            const size_t texel = size_t(position.y) * vector_tile_pixels + position.x;
            const uint2 samples = fold(Steps<vector_sample_rows>(), uint2(0U), [&](const uint row, const uint2 prior) {
                device int* const changes = partitioned ? checkpoints + (texel * vector_sample_rows + row) * vector_sample_columns : checkpoints;
                const uint2 seen = outlines.sample_chunk(held, rule, float2(pixel), row, first, least, changes);
                last ? void(destination[row + 1U] = seen.x) : void();
                return prior + uint2(metal::popcount(seen.x), seen.y);
            });
            const bool exact = rule == vector_fill_rule_nonoverlapping || sum.divided_once() || samples.y == 0U;
            const float area = exact ? sum.area(rule) : float(samples.x) / float(vector_sample_rows * vector_sample_columns);
            last ? void(*destination = as_type<uint>(area)) : sum.write(destination);
        };
        first < held.count ? computed() : void();
    };
    held.count > vector_dense_window ? sampled() : regular();
}
