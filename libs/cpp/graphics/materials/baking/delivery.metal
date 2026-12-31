#include "graphics/materials/sampling/pages.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/texel.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#include "delivery.h"
#include "region.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool partials_stated [[function_constant(material_partials_constant)]];

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto source_pixel(const constant material_region& region, const uint2 local) -> uint2 { return uint2(region.continued.x, region.continued.y) + local; }

[[gnu::always_inline]] auto write_rows(
    metal::texture2d_array<float, metal::access::write> rows, const constant material_region& region, const uint2 stored, const material_texel formed, const float stated) -> void {
    const auto held = with<&material_texel::coverage>(formed, region.whole != 0U ? metal::max(stated, 0.0F) : stated);
    each_row(held, [&](const uint row, const float4 value) { (region.rows >> row & 1UL) != 0UL ? rows.write(value, stored, material_row_slice(region.rows, row)) : void(); });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void material_rows_measured(metal::texture2d<float, metal::access::read> positions [[texture(0)]],
    metal::texture2d<uint, metal::access::read> slots [[texture(1)]],
    device material_texel_range& range [[buffer(0)]],
    constant material_region& region [[buffer(2)]],
    const device Surface_state* state [[buffer(3)]],
    const device material_point* points [[buffer(material_points_buffer), function_constant(material_points_stated)]]) {
    const Bake_pixel texel{region};
    const float coverage = material_has_points() ? points[texel.index].coverage : coverage_at(positions, slots, region, texel.pixel);
    const bool covered = coverage > 0.0F;
    const material_texel held = covered ? texel_of(state[texel.index], coverage) : material_texel{};
    note_range(range, held, covered);
}

[[host_name("material_rows")]] [[kernel]] void rows_kernel(metal::texture2d_array<float, metal::access::write> rows [[texture(0)]],
    metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    metal::texture2d<uint, metal::access::read> slots [[texture(2)]],
    constant material_region& region [[buffer(2)]],
    const device Surface_state* state [[buffer(3)]],
    const device material_point* points [[buffer(material_points_buffer), function_constant(material_points_stated)]]) {
    const Bake_pixel texel{region};
    const float stated = material_has_points() ? points[texel.index].coverage : coverage_at(positions, slots, region, source_pixel(region, texel.pixel - uint2(region.first.x, region.first.y)));
    const uint2 stored = material_has_points() && region.whole != 0U ? unpacked_texel(points[texel.index].target) : texel.stored;
    write_rows(rows, region, stored, stated != 0.0F ? texel_of(state[texel.index], metal::abs(stated)) : material_texel{}, stated);
}

[[kernel]] void material_reduce(metal::texture2d_array<float, metal::access::write> rows [[texture(0)]],
    metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    metal::texture2d<uint, metal::access::read> slots [[texture(2)]],
    constant material_region& region [[buffer(2)]],
    const device Surface_state* state [[buffer(3)]],
    device Reduced_area* partials [[buffer(4), function_constant(partials_stated)]]) {
    const Bake_pixel texel{region};
    const uint factor = region.words;
    const uint samples = factor * factor;
    const uint remaining = samples - region.word;
    const uint2 output = texel.pixel - uint2(region.first.x, region.first.y);
    const uint slot = output.y * (region.stride / factor) + output.x;
    const bool split = is_function_constant_defined(partials_stated) && partials_stated;
    const Reduced_area previous = split && region.word != 0U ? partials[slot] : Reduced_area{};
    const auto found = fold(Steps<material_reduction_texels>(remaining), previous, [&](const uint offset, const Reduced_area& held) __attribute__((always_inline)) {
        const uint child = region.word + offset;
        const uint2 local = output * factor + uint2(child % factor, child / factor);
        const float stated = coverage_at(positions, slots, region, source_pixel(region, local));
        return stated != 0.0F ? Reduced_area{held.area.joined(texel_of(state[local.y * region.stride + local.x], 1.0F)), held.covered + metal::max(stated, 0.0F)} : held;
    });
    const float stated = found.covered > 0.0F ? found.covered / float(samples) : -float(found.area.mean.coverage > 0.0F);
    split&& remaining > material_reduction_texels ? void(partials[slot] = found) : write_rows(rows, region, texel.stored, found.area.mean, stated);
}

template <typename Channel>
[[kernel]] void material_export(metal::texture2d<Channel, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> rows [[texture(1)]],
    constant material_delivery_lanes& lanes [[buffer(0)]],
    constant material_region& region [[buffer(2)]],
    const device material_point* points [[buffer(material_points_buffer), function_constant(material_points_stated)]]) {
    const Bake_pixel texel{region};
    const uint2 target = material_has_points() ? unpacked_texel(points[texel.index].target) : texel.pixel;
    output.write(delivered<Channel>(lanes, [&](const uint row) { return rows.read(texel.stored, material_row_slice(region.rows, row)); }), target);
}

INSTANTIATE("material_export", kernel, material_export, float);
INSTANTIATE("material_export_integer", kernel, material_export, int);
INSTANTIATE("material_export_counts", kernel, material_export, uint);
