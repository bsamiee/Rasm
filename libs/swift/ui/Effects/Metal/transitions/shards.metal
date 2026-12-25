#include "coverage.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void shard_sites(device float4* const sites [[buffer(0)]],
    constant shader_scatter& placement [[buffer(1)]],
    constant metal_display_encoding& encoding [[buffer(2)]],
    const metal::texture2d<half> image [[texture(0)]],
    const uint index [[thread_position_in_grid]],
    const uint count [[threads_per_grid]]) {
    const metal_scatter_parameters scatter = placement.elements;
    const float spacing = scatter.spacing;
    const uint side = metal::max(1U, uint(metal::rint(1.0F / spacing)));
    const uint capacity = side * side;
    const uint selected = (2U * index + 1U) * capacity / (2U * metal::max(1U, count));
    const uint row = selected / side;
    const uint column = selected % side;
    const int2 cell = int2(uint2(count < capacity && (row & 1U) != 0U ? side - column - 1U : column, row));
    const Scatter_lattice lattice{float2(-0.5F), int2(0), spacing, 0.0F, 0.0F, 1.0F, 0};
    const auto read = scatter_reader(placement, {float4(0.0F, 0.0F, 1.0F, 1.0F), float2(0.0F), 0.0F, encoding, image}, [&](const float2 point) {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        return image.sample(linear, point);
    });
    const Scattered element = scatter_element(scatter, lattice, cell, 0.0F, read);
    sites[index] = element.share > 0.0F ? float4(element.site + 0.5F, element.draw.xy) : float4(-1.0F);
}
