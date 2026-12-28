#include "graphics/materials/composition.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/texel.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "region.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Cut_step {
    float total;
    uint move;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CLOSING]

auto seam_coordinates(const constant Material_region& region, const uint2 pixel) -> uint2 { return region.axis == 0U ? pixel : pixel.yx; }

template <typename Cut>
auto seam_weight(const Cut cut, const constant Material_region& region, const uint2 pixel) -> Dual<2> {
    const uint2 place = seam_coordinates(region, continued_pixel(region, pixel));
    const uint last = region.cut.y - 1U;
    const uint along = metal::min(place.y, last);
    const uint2 ends(metal::max(along, 1U) - 1U, metal::min(along + 1U, last));
    const auto crossed = [&] {
        const float2 slope(1.0F, -safe_div(cut(ends.y) - cut(ends.x), float(ends.y - ends.x)));
        return saturate(Dual<2>(float(place.x) + 0.5F - cut(along), region.axis == 0U ? slope : slope.yx) * (1.0F / region.feather) + 0.5F);
    };
    return place.x < region.cut.x ? crossed() : Dual<2>(1.0F);
}

// --- [CUTTING]

[[gnu::always_inline]] inline auto seam_cost(const Surface_state own, const Surface_state continuation, const constant Material_region& region) -> float {
    const material_texel a = texel_of(own, 1.0F);
    const material_texel b = texel_of(continuation, 1.0F);
    const auto squared = [](const auto difference) { return metal::length_squared(float4(difference)); };
    const float step = (a.coat_height - b.coat_height) / (region.feather * (region.axis == 0U ? region.domain.texel_size.x : region.domain.texel_size.y));
    return squared(a.surface.base * a.surface.base.a - b.surface.base * b.surface.base.a) + squared(a.surface.conductor - b.surface.conductor)
           + squared(float4(float2(a.coat_slope) - float2(b.coat_slope), step, a.surface.roughness - b.surface.roughness));
}

template <typename Before>
auto cut_step(const constant Material_region& region, const uint row, const uint column, const float cost, const Before before) -> Cut_step {
    const uint width = region.cut.x;
    const uint last = region.cut.y - 1U;
    const uint middle = width / 2U;
    const float3 near(before(metal::max(column, 1U) - 1U), before(column), before(metal::min(column + 1U, width - 1U)));
    const float least = metal::min3(near.x, near.y, near.z);
    const uint reach = metal::min3(row, last - row, middle - region.margin);
    return {metal::absdiff(column, middle) > reach ? FLT_MAX : least + cost, near.y == least ? 1U : near.x == least ? 0U : 2U};
}

auto cut_column(const constant Material_region& region, const uint column, const uint move) -> uint { return metal::min(column + move - 1U, region.cut.x - 1U); }

}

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
