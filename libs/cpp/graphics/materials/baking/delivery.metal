#include "graphics/materials/program.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/texel.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto coverage_at(metal::texture2d<float, metal::access::read> positions, const constant Material_region& region, const uint2 local) -> float {
    return metal::is_null_texture(positions) ? 1.0F : positions.read(uint2(region.continued.x, region.continued.y) + local).a;
}

auto write_rows(metal::texture2d_array<float, metal::access::write> rows, const constant Material_region& region, const Bake_pixel texel, const thread material_texel& held) -> void {
    each_row(held, [&](const uint row, const float4 value) {
        (region.rows >> row & 1UL) != 0UL ? rows.write(value, texel.stored, material_row_slice(region.rows, row)) : void();
        return 0;
    });
}

auto encode_channels(const float4 value, const constant Material_region& region, const float4) -> float4 {
    return metal::select(float4(0.0F, 0.0F, 0.0F, 1.0F), value * region.scale + region.bias, uint4(0U, 1U, 2U, 3U) < region.lanes);
}

auto encode_channels(const float4 value, const constant Material_region& region, const uint4) -> uint4 {
    const uint4 counts = uint4(metal::clamp(encode_channels(value, region, float4(0.0F)), 0.0F, 0x1.FFFFFEp+31F));
    return material_property_is_split(region.property) ? uint4(counts.x | (counts.y << 16U), 0U, 0U, 1U) : counts;
}

auto encode_channels(const float4 value, const constant Material_region& region, const int4) -> int4 {
    const int4 counts = int4(metal::clamp(encode_channels(value, region, float4(0.0F)), -0x1p+31F, 0x1.FFFFFEp+30F));
    return material_property_is_split(region.property) ? as_type<int4>(encode_channels(value, region, uint4(0U))) : counts;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void material_rows_compared(device material_survey& survey [[buffer(0)]], constant Material_region& region [[buffer(2)]], const device Surface_state* state [[buffer(3)]]) {
    const Bake_pixel texel{region};
    const material_texel held = texel_of(state[texel.index], 1.0F);
    const material_texel reference = region.first.x == 0U && region.first.y == 0U ? texel_of(state[0], 1.0F) : survey.texel;
    const auto differing = [&](const uint first) {
        return each_row(held, [&](const uint row, const float4 value) {
            const bool within = row >= first && row - first < 32U;
            return within ? uint(metal::any(value != reinterpret_cast<const thread float4*>(&reference)[row])) << (row - first) : 0U;
        });
    };
    const uint2 varying = metal::simd_or(uint2(differing(0U), differing(32U)) & uint2(uint(region.rows), uint(region.rows >> 32U)));
    metal::all(texel.pixel == 0U) ? void(survey.texel = held) : void();
    const auto noted = [&](const uint half) {
        const auto address = reinterpret_cast<device metal::atomic_uint*>(&survey.varying[half]);
        varying[half] != 0U && metal::simd_is_first() ? void(metal::atomic_fetch_or_explicit(address, varying[half], metal::memory_order_relaxed)) : void();
    };
    noted(0U);
    noted(1U);
}

[[kernel]] void material_rows(metal::texture2d_array<float, metal::access::write> rows [[texture(0)]],
    metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    constant Material_region& region [[buffer(2)]],
    const device Surface_state* state [[buffer(3)]]) {
    const Bake_pixel texel{region};
    const float coverage = coverage_at(positions, region, texel.pixel - uint2(region.first.x, region.first.y));
    const material_texel held = coverage > 0.0F ? texel_of(state[texel.index], coverage) : material_texel{};
    write_rows(rows, region, texel, held);
}

[[kernel]] void material_reduce(metal::texture2d_array<float, metal::access::write> rows [[texture(0)]],
    metal::texture2d<float, metal::access::read> positions [[texture(1)]],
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
        const float coverage = coverage_at(positions, region, local);
        return coverage > 0.0F ? held.joined(texel_of(state[local.y * region.stride + local.x], coverage)) : held;
    });
    remaining > material_reduction_texels ? void(partials[slot] = area) : write_rows(rows, region, texel, with<&material_texel::coverage>(area.mean, area.mean.coverage / float(samples)));
}

template <typename Channel>
[[kernel]] void material_export(
    metal::texture2d<Channel, metal::access::write> output [[texture(0)]], metal::texture2d_array<float, metal::access::read> rows [[texture(1)]], constant Material_region& region [[buffer(2)]]) {
    const Bake_pixel texel{region};
    const float4 value = property_value([&](const uint row) { return rows.read(texel.stored, material_row_slice(region.rows, row)); }, region.property);
    output.write(encode_channels(value, region, metal::vec<Channel, 4>(0)), texel.pixel);
}

INSTANTIATE_KERNEL("material_export", material_export, float);
INSTANTIATE_KERNEL("material_export_integer", material_export, int);
INSTANTIATE_KERNEL("material_export_counts", material_export, uint);
