#include "graphics/materials/composition.h"
#include "graphics/materials/sampling/pages.h"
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

auto seam_coordinates(const constant material_region& region, const uint2 pixel) -> uint2 { return region.axis == 0U ? pixel : pixel.yx; }

template <typename Cut>
auto seam_weight(const Cut cut, const constant material_region& region, const Raster_place seat) -> Dual<2> {
    const float2 step(region.domain.texel_size);
    const float2 place = seat.at * step + float2(uint2(region.continued.x, region.continued.y)) * size_of(region);
    const float2 at = region.axis == 0U ? place : place.yx;
    const float along = metal::clamp(at.y / region.spacing - 0.5F, 0.0F, float(region.cut.y - 1U));
    const uint before = metal::min(uint(along), region.cut.y - 2U);
    const float change = cut(before + 1U) - cut(before);
    const float2 slope(1.0F, -change / region.spacing);
    const Dual<2> past(at.x - cut(before) - (along - float(before)) * change, (region.axis == 0U ? slope : slope.yx) * step);
    return seat.seen(saturate(past * (1.0F / region.feather) + 0.5F));
}

// --- [CUTTING]

[[gnu::always_inline]] inline auto seam_cost(const Surface_state own, const Surface_state continuation, const constant material_region& region) -> float {
    const material_texel a = texel_of(own, 1.0F);
    const material_texel b = texel_of(continuation, 1.0F);
    const auto squared = [](const auto difference) { return metal::length_squared(float4(difference)); };
    const float step = (a.coat_height - b.coat_height) / region.feather;
    return squared(a.surface.base * a.surface.base.a - b.surface.base * b.surface.base.a) + squared(a.surface.conductor - b.surface.conductor)
           + squared(float4(float2(a.coat_slope) - float2(b.coat_slope), step, a.surface.roughness - b.surface.roughness));
}

template <typename Before>
auto cut_step(const constant material_region& region, const uint row, const uint column, const float cost, const Before before) -> Cut_step {
    const uint width = region.cut.x;
    const uint last = region.cut.y - 1U;
    const uint middle = width / 2U;
    const float3 near(before(metal::max(column, 1U) - 1U), before(column), before(metal::min(column + 1U, width - 1U)));
    const float least = metal::min3(near.x, near.y, near.z);
    const uint reach = metal::min3(row, last - row, middle - region.margin);
    return {metal::absdiff(column, middle) > reach ? FLT_MAX : least + cost, near.y == least ? 1U : near.x == least ? 0U : 2U};
}

auto cut_column(const constant material_region& region, const uint column, const uint move) -> uint { return metal::min(column + move - 1U, region.cut.x - 1U); }

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void material_closed(const device float* cuts [[buffer(0)]],
    constant material_region& region [[buffer(2)]],
    device Surface_state* own [[buffer(4)]],
    const device Surface_state* continuation [[buffer(5)]],
    const device material_point* points [[buffer(material_points_buffer), function_constant(material_points_stated)]]) {
    const Bake_pixel texel{region};
    const auto listed = [&] { return Raster_place::over(place_of(points[texel.index]), region); };
    const Dual<2> share = seam_weight([&](const uint along) { return cuts[along]; }, region, material_has_points() ? listed() : Raster_place{graphics::shading::sample_position(texel.pixel)});
    const auto continued = [&]() __attribute__((always_inline)) -> Surface_state {
        const Surface_state next = continuation[texel.index];
        const auto joined = [&]() __attribute__((always_inline)) {
            const Surface_state here = own[texel.index];
            return blended(next, here, share);
        };
        return share.value > 0.0F ? joined() : next;
    };
    share.value < 1.0F ? void(own[texel.index] = continued()) : void();
}

[[host_name("material_difference")]] [[kernel]] void difference_kernel(
    constant material_region& region [[buffer(2)]], const device Surface_state* own [[buffer(3)]], const device Surface_state* continuation [[buffer(4)]], device float* costs [[buffer(5)]]) {
    const Bake_pixel texel{region};
    const uint2 place = seam_coordinates(region, texel.pixel);
    costs[place.y * region.cut.x + place.x] = seam_cost(own[texel.index], continuation[texel.index], region);
}

[[host_name("material_cut")]] [[kernel, max_total_threads_per_threadgroup(material_cut_columns)]] void cut_kernel(constant material_region& region [[buffer(2)]],
    device float* totals [[buffer(3)]],
    device uchar* moves [[buffer(4)]],
    const device float* costs [[buffer(5)]],
    const uint lane [[thread_position_in_threadgroup]],
    const uint lanes [[threads_per_threadgroup]]) {
    const uint width = region.cut.x;
    const auto place = [&](const uint row, const uint across) { return (row & 1U) * width + across; };
    each(Steps<material_cut_rows>(region.extent.y), [&](const uint index) {
        const uint row = metal::min(region.first.y + index, region.cut.y - 1U);
        const auto before = [&](const uint across) { return row == 0U ? 0.0F : totals[place(row + 1U, across)]; };
        each(Steps<material_cut_columns>((width + lanes - 1U - lane) / lanes), [&](const uint block) {
            const uint column = block * lanes + lane;
            const Cut_step step = cut_step(region, row, column, costs[row * width + column], before);
            totals[place(row, column)] = step.total;
            moves[row * width + column] = uchar(step.move);
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_device);
    });
}

[[kernel]] void material_cut_traced(device float* cuts [[buffer(0)]], constant material_region& region [[buffer(2)]], device uint& place [[buffer(3)]], const device uchar* moves [[buffer(4)]]) {
    const uint width = region.cut.x;
    const uint last = region.cut.y - 1U;
    place = fold(Steps<material_cut_rows>(region.extent.y), region.first.y == 0U ? width / 2U : place, [&](const uint index, const uint across) {
        const uint row = last - metal::min(region.first.y + index, last);
        cuts[row] = (float(across) + 0.5F) * (region.axis == 0U ? region.domain.texel_size.x : region.domain.texel_size.y);
        return cut_column(region, across, moves[row * width + across]);
    });
}
