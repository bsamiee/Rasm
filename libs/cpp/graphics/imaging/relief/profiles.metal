#include <metal_stdlib>

#include "graphics/shading/grid.h"
#include "graphics/imaging/relief/profiles.h"
#include "graphics/shading/distance_transform.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto laps(const bool periodic) -> uint { return periodic ? 2U : 1U; }

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void boundary_rows(metal::texture2d<float, metal::access::read> mask [[texture(0)]],
    constant Relief_boundary& boundary [[buffer(0)]],
    device ushort* offsets [[buffer(2)]]) {
    const uint2 line = grid_position();
    const auto inside = [&](const uint2 at) { return mask.read(at)[boundary.channel] >= boundary.level; };
    edt_row(mask.get_width(), line.x, line.y, offsets, inside, laps(wraps(boundary.domain, metal_wrap_mode_code_periodic).x));
}

[[kernel]] void boundary_distances(metal::texture2d<float, metal::access::read> mask [[texture(0)]],
    metal::texture2d<float, metal::access::write> output [[texture(1)]],
    constant Relief_boundary& boundary [[buffer(0)]],
    const device packed_ushort2* offsets [[buffer(2)]],
    device packed_ushort2* sites [[buffer(3)]]) {
    const uint2 line = grid_position();
    const uint2 extent = texture_extent(mask);
    const float2 texel_size = boundary.domain.texel_size;
    const bool inner = line.y == 0U;
    const uint turns = laps(wraps(boundary.domain, metal_wrap_mode_code_periodic).y);
    const float sense = inner ? -1.0F : 1.0F;
    const Edt_line<2U> held{offsets, sites, extent, line.x, !inner, turns};
    const uint count = held.envelope();
    const uint opening = (turns - 1U) * extent.y / 2U;
    const auto coverage = [&](const int2 at) {
        const int2 index = texel_index(boundary.domain, at, extent);
        return metal::all(index >= 0) ? metal::saturate(0.5F * mask.read(uint2(index))[boundary.channel] / boundary.level) : 0.0F;
    };
    const auto falling = [&](const int2 at) {
        const auto fall = [&](const int2 step) { return coverage(at - step) - coverage(at + step); };
        return float2(fall(int2(1, 0)), fall(int2(0, 1)));
    };
    const auto edge = [&](const uint row, const uint from) {
        const int2 reach(held.offset(from), int(row) - int(from));
        const int2 site = int2(int(line.x), int(row)) - reach;
        return edge_distance(float2(reach), coverage(site) - 0.5F, falling(site), sense, texel_size);
    };
    fold(0U, opening + extent.y, 1U, 0U, [&](const uint row, const uint slot) {
        const uint nearest = slot + 1U < count && uint(held.site(slot + 1U).y) <= row ? slot + 1U : slot;
        const uint folded = row % extent.y;
        const auto closer = [](const float4 a, const float4 b) { return metal::abs(a.x) < metal::abs(b.x) ? a : b; };
        const auto measured = [&] {
            const float4 level = held.offset(row) < INT_MAX ? edge(row, row) : float4(sense * INFINITY, 0.0F, 0.0F, 0.0F);
            const float own = coverage(int2(int(line.x), int(folded)));
            const float4 crossed = own > 0.0F && own < 1.0F ? closer(edge_distance(float2(0.0F), own - 0.5F, falling(int2(int(line.x), int(folded))), sense, texel_size), level) : level;
            return fold(nearest - uint(nearest > 0U), metal::min(nearest + 2U, count), 1U, crossed, [&](const uint candidate, const float4 best) {
                return closer(edge(row, uint(held.site(candidate).x)), best);
            });
        };
        const bool own = row >= opening && !held.belongs(offsets[folded * extent.x + line.x].x);
        own ? output.write(measured(), uint2(line.x, folded)) : void();
        return nearest;
    });
}

[[kernel]] void relief_profile(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> distances [[texture(1)]],
    metal::texture2d<float, metal::access::read> properties [[texture(2)]],
    metal_table_texture curve [[texture(3)]],
    constant Relief_profile& profile [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const float4 held = metal::is_null_texture(properties) ? float4(0.0F) : properties.read(pixel);
    output.write(float4(held.r + profile_height(curve, profile, distances.read(pixel).r), held.gba), pixel);
}
