#include "delivery.h"
#include "graphics/materials/program.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/texel.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "region.h"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto coverage_at(metal::texture2d<float, metal::access::read> positions, metal::texture2d<uint, metal::access::read> slots, const constant Material_region& region, const uint2 pixel) -> float {
    return read_or(slots, pixel, uint4(region.slot)).x == region.slot ? read_or(positions, pixel, float4(1.0F)).a : 0.0F;
}

auto source_pixel(const constant Material_region& region, const uint2 local) -> uint2 { return uint2(region.continued.x, region.continued.y) + local; }

auto write_rows(metal::texture2d_array<float, metal::access::write> rows, const constant Material_region& region, const Bake_pixel texel, const thread material_texel& held) -> void {
    each_row(held, [&](const uint row, const float4 value) {
        (region.rows >> row & 1UL) != 0UL ? rows.write(value, texel.stored, material_row_slice(region.rows, row)) : void();
        return 0;
    });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void material_rows_measured(metal::texture2d<float, metal::access::read> positions [[texture(0)]],
    metal::texture2d<uint, metal::access::read> slots [[texture(1)]],
    device Texel_range& range [[buffer(0)]],
    constant Material_region& region [[buffer(2)]],
    const device Surface_state* state [[buffer(3)]]) {
    const Bake_pixel texel{region};
    const float coverage = coverage_at(positions, slots, region, texel.pixel);
    const bool covered = coverage > 0.0F;
    const material_texel held = covered ? texel_of(state[texel.index], coverage) : material_texel{};
    const bool noting = metal::simd_is_first();
    each(Steps<material_texel_lanes>(), [&](const uint lane) {
        const uint rank = ranked(reinterpret_cast<const thread uint*>(&held)[lane]);
        const uint least = metal::simd_min(covered ? rank : ~0U);
        const uint most = metal::simd_max(covered ? rank : 0U);
        const auto lowest = reinterpret_cast<device metal::atomic_uint*>(&range.least[lane]);
        const auto highest = reinterpret_cast<device metal::atomic_uint*>(&range.most[lane]);
        noting&& least < metal::atomic_load_explicit(lowest, metal::memory_order_relaxed) ? void(metal::atomic_fetch_min_explicit(lowest, least, metal::memory_order_relaxed)) : void();
        noting&& most > metal::atomic_load_explicit(highest, metal::memory_order_relaxed) ? void(metal::atomic_fetch_max_explicit(highest, most, metal::memory_order_relaxed)) : void();
    });
}

[[kernel]] void material_rows(metal::texture2d_array<float, metal::access::write> rows [[texture(0)]],
    metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    metal::texture2d<uint, metal::access::read> slots [[texture(2)]],
    constant Material_region& region [[buffer(2)]],
    const device Surface_state* state [[buffer(3)]]) {
    const Bake_pixel texel{region};
    const float coverage = coverage_at(positions, slots, region, source_pixel(region, texel.pixel - uint2(region.first.x, region.first.y)));
    const material_texel held = coverage > 0.0F ? texel_of(state[texel.index], coverage) : material_texel{};
    write_rows(rows, region, texel, held);
}

[[kernel]] void material_reduce(metal::texture2d_array<float, metal::access::write> rows [[texture(0)]],
    metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    metal::texture2d<uint, metal::access::read> slots [[texture(2)]],
    constant Material_region& region [[buffer(2)]],
    const device Surface_state* state [[buffer(3)]],
    device Material_area* partials [[buffer(4)]]) {
    const Bake_pixel texel{region};
    const uint factor = region.words;
    const uint samples = factor * factor;
    const uint remaining = samples - region.word;
    const uint2 output = texel.pixel - uint2(region.first.x, region.first.y);
    const uint slot = output.y * (region.stride / factor) + output.x;
    const Material_area previous = partials != nullptr && region.word != 0U ? partials[slot] : Material_area{};
    const auto area = fold(Steps<material_reduction_texels>(remaining), previous, [&](const uint offset, const Material_area& held) __attribute__((always_inline)) {
        const uint child = region.word + offset;
        const uint2 local = output * factor + uint2(child % factor, child / factor);
        const float coverage = coverage_at(positions, slots, region, source_pixel(region, local));
        return coverage > 0.0F ? held.joined(texel_of(state[local.y * region.stride + local.x], coverage)) : held;
    });
    remaining > material_reduction_texels ? void(partials[slot] = area) : write_rows(rows, region, texel, with<&material_texel::coverage>(area.mean, area.mean.coverage / float(samples)));
}

template <typename Channel>
[[kernel]] void material_export(metal::texture2d<Channel, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> rows [[texture(1)]],
    constant Delivery_lanes& lanes [[buffer(0)]],
    constant Material_region& region [[buffer(2)]]) {
    const Bake_pixel texel{region};
    output.write(delivered<Channel>(lanes, [&](const uint row) { return rows.read(texel.stored, material_row_slice(region.rows, row)); }), texel.pixel);
}

INSTANTIATE_KERNEL("material_export", material_export, float);
INSTANTIATE_KERNEL("material_export_integer", material_export, int);
INSTANTIATE_KERNEL("material_export_counts", material_export, uint);
