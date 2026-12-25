#include <metal_stdlib>

#include "graphics/imaging/relief/profiles.h"
#include "graphics/shading/distance_transform.h"
#include "graphics/shading/grid.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint boundary_followed = 1U << 15U;
constexpr constant ushort boundary_bare = USHRT_MAX;

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto boundary_line(const Relief_domain domain, const device packed_ushort2* const offsets, device packed_ushort2* const sites, const uint2 extent, const uint column, const bool outer)
    -> Edt_line<2U> {
    const float aspect = metal::precise::divide(domain.texel_size.x, domain.texel_size.y);
    return {offsets, sites, extent, column, outer, 1U + uint(wraps(domain, metal_wrap_mode_code_periodic).y), aspect * aspect};
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void boundary_edges(metal::texture2d<float, metal::access::read> mask [[texture(0)]],
    constant Relief_boundary& boundary [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]],
    device uint* edges [[buffer(4)]]) {
    const uint2 at = grid_position();
    const auto inset = [&](const int2 offset) {
        const float excess = texel(mask, int2(at) + offset, domain.across, domain.down)[boundary.channel] - boundary.level;
        const float span = metal::max(excess < 0.0F ? boundary.level : 1.0F - boundary.level, FLT_MIN);
        return metal::clamp(0.5F * excess / span, -0.5F, 0.5F);
    };
    const float2 fall(inset(int2(-1, 0)) - inset(int2(1, 0)), inset(int2(0, -1)) - inset(int2(0, 1)));
    edges[at.y * mask.get_width() + at.x] = metal::pack_float_to_snorm10a2(float4(safe_normalize(fall), 2.0F * inset(int2(0)), 0.0F));
}

[[kernel]] void boundary_rows(metal::texture2d<float, metal::access::read> mask [[texture(0)]],
    constant Relief_boundary& boundary [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]],
    device ushort* offsets [[buffer(2)]]) {
    const uint2 line = grid_position();
    const auto inside = [&](const uint2 at) { return mask.read(at)[boundary.channel] >= boundary.level; };
    edt_row(mask.get_width(), line.x, line.y, offsets, inside, 1U + uint(wraps(domain, metal_wrap_mode_code_periodic).x));
}

[[kernel]] void boundary_columns(metal::texture2d<float, metal::access::read> mask [[texture(0)]],
    constant Relief_boundary& boundary [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]],
    const device packed_ushort2* offsets [[buffer(2)]],
    device packed_ushort2* sites [[buffer(3)]],
    device ushort* nearest [[buffer(5)]]) {
    const uint2 line = grid_position();
    const auto column = boundary_line(domain, offsets, sites, texture_extent(mask), line.x, line.y != 0U);
    column.rows([&](const uint row, const uint slot, const uint count) {
        nearest[column.folded(row) * column.extent.x + line.x] = count == 0U ? boundary_bare : ushort(slot | (boundary_followed * uint(slot + 1U < count)));
        return slot;
    });
}

[[kernel]] void boundary_distances(metal::texture2d<float, metal::access::write> output [[texture(1)]],
    constant Relief_boundary& boundary [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]],
    const device packed_ushort2* offsets [[buffer(2)]],
    device packed_ushort2* sites [[buffer(3)]],
    const device uint* edges [[buffer(4)]],
    const device ushort* nearest [[buffer(5)]]) {
    const uint2 pixel = grid_position();
    const uint2 extent = texture_extent(output);
    const uint index = pixel.y * extent.x + pixel.x;
    const bool outer = (ushort2(offsets[index]).x & edt_inside) == 0U;
    const float sense = outer ? 1.0F : -1.0F;
    const auto column = boundary_line(domain, offsets, sites, extent, pixel.x, outer);
    const uint row = pixel.y + extent.y * uint(pixel.y < (column.laps - 1U) * extent.y / 2U);
    const auto edge = [&](const uint2 at) { return metal::unpack_snorm10a2_to_float(edges[at.y * extent.x + at.x]); };
    const auto distance = [&](const int2 reach, const float4 stored) { return edge_distance(float2(reach), 0.5F * stored.z, stored.xy, sense, domain.texel_size); };
    const auto closer = [](const float4 a, const float4 b) { return metal::abs(a.x) < metal::abs(b.x) ? a : b; };
    const auto sited = [&](const uint from) {
        const int2 reach = column.reach(row, from);
        return distance(reach, edge(uint2(texel_index(domain, int2(uint2(pixel.x, row)) - reach, extent))));
    };
    const float4 own = edge(pixel);
    const float4 level = column.offset(row) < INT_MAX ? sited(row) : float4(sense * INFINITY, 0.0F, 0.0F, 0.0F);
    const float4 crossed = metal::abs(own.z) < 1.0F && metal::any(own.xy != 0.0F) ? closer(distance(int2(0), own), level) : level;
    const uint found = nearest[index];
    const uint slot = found % boundary_followed;
    const uint count = found == boundary_bare ? 0U : slot + 1U + found / boundary_followed;
    const float4 closest = fold(Steps<3U>(), crossed, [&](const uint step, const float4 best) {
        const uint candidate = slot + step;
        return candidate > 0U && candidate <= count ? closer(sited(uint(ushort2(column.site(candidate - 1U)).x)), best) : best;
    });
    output.write(closest, pixel);
}
