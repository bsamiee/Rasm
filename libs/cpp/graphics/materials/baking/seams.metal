#include "graphics/materials/composition.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "region.h"
#include "seams.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void material_closed(
    const device float* cuts [[buffer(0)]], constant Material_region& region [[buffer(2)]], device Surface_state* own [[buffer(4)]], const device Surface_state* continuation [[buffer(5)]]) {
    const Bake_pixel texel{region};
    const Dual<2> share = seam_weight([&](const uint along) { return cuts[along]; }, region, texel.pixel);
    const auto continued = [&]()
                               __attribute__((always_inline)) -> Surface_state { return share.value > 0.0F ? blended(continuation[texel.index], own[texel.index], share) : continuation[texel.index]; };
    share.value < 1.0F ? void(own[texel.index] = continued()) : void();
}

[[kernel]] void material_difference(
    constant Material_region& region [[buffer(2)]], const device Surface_state* own [[buffer(3)]], const device Surface_state* continuation [[buffer(4)]], device float* costs [[buffer(5)]]) {
    const Bake_pixel texel{region};
    const uint2 place = seam_coordinates(region, texel.pixel);
    costs[place.y * region.cut.x + place.x] = seam_cost(own[texel.index], continuation[texel.index], region);
}

[[kernel, max_total_threads_per_threadgroup(material_cut_columns)]] void material_cut(constant Material_region& region [[buffer(2)]],
    device float* totals [[buffer(3)]],
    device uchar* moves [[buffer(4)]],
    const device float* costs [[buffer(5)]],
    const uint column [[thread_position_in_threadgroup]]) {
    const uint width = region.cut.x;
    const auto place = [&](const uint row, const uint across) { return (row & 1U) * width + across; };
    each(Steps<material_cut_rows>(region.extent.y), [&](const uint index) {
        const uint row = metal::min(region.first.y + index, region.cut.y - 1U);
        const auto before = [&](const uint across) { return row == 0U ? 0.0F : totals[place(row + 1U, across)]; };
        const Cut_step step = cut_step(region, row, column, costs[row * width + column], before);
        totals[place(row, column)] = step.total;
        moves[row * width + column] = step.move;
        metal::threadgroup_barrier(metal::mem_flags::mem_device);
    });
}

[[kernel]] void material_cut_traced(device float* cuts [[buffer(0)]], constant Material_region& region [[buffer(2)]], device uint& place [[buffer(3)]], const device uchar* moves [[buffer(4)]]) {
    const uint width = region.cut.x;
    const uint last = region.cut.y - 1U;
    place = fold(Steps<material_cut_rows>(region.extent.y), region.first.y == 0U ? width / 2U : place, [&](const uint index, const uint across) {
        const uint row = last - metal::min(region.first.y + index, last);
        cuts[row] = float(across) + 0.5F;
        return cut_column(region, across, moves[row * width + across]);
    });
}

[[kernel]] void material_cut_coarsened(device float* cuts [[buffer(0)]], constant Material_region& region [[buffer(2)]], const device float* finer [[buffer(3)]]) {
    const uint row = grid_index().x;
    const uint ratio = region.words;
    const float sum = fold(Steps<material_cut_columns>(ratio), 0.0F, [&](const uint step, const float held) { return held + finer[metal::min(row * ratio + step, region.extent.y - 1U)]; });
    cuts[row] = sum / float(ratio * ratio);
}
