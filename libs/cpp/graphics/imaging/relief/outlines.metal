#include <metal_stdlib>

#include "domain.h"
#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "outlines.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float boundary_reach = 2.0F;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [DISTANCES]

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
    const auto across = [&](const int2 step) { return 2.0F * (inset(-step) - inset(step)) + inset(-step - step.yx) - inset(step - step.yx) + inset(step.yx - step) - inset(step + step.yx); };
    const float2 outward = safe_normalize(float2(across(int2(1, 0)), across(int2(0, 1))));
    const float own = inset(int2(0));
    const float4 beside(inset(int2(-1, 0)), inset(int2(1, 0)), inset(int2(0, -1)), inset(int2(0, 1)));
    const float4 partial = metal::select(float4(0.0F), float4(1.0F), metal::abs(beside) < 0.5F);
    const float seen = safe_div(metal::dot(partial, beside + float4(-outward, outward).xzyw), metal::dot(partial, float4(1.0F)), own);
    const float held = metal::abs(own) < 0.5F ? own : 2.0F * own * metal::clamp(2.0F * own * seen, 0.5F, 1.5F);
    edges[at.y * mask.get_width() + at.x] = metal::pack_float_to_snorm10a2(float4(outward, held / boundary_reach, 0.0F));
}

[[kernel]] void boundary_rows(metal::texture2d<float, metal::access::read> mask [[texture(0)]],
    constant Relief_boundary& boundary [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]],
    device short* offsets [[buffer(2)]]) {
    const uint2 line = grid_position();
    const uint width = mask.get_width();
    const auto marked = [&](const uint column) { return (mask.read(uint2(column, line.x))[boundary.channel] >= boundary.level) == (line.y == 0U); };
    site_offsets(width, imaging_distance_laps(domain.across), offsets + 2U * line.x * width + line.y, 2U, marked);
}

[[kernel]] void boundary_distances(metal::texture2d<float, metal::access::write> output [[texture(1)]],
    constant Relief_domain& domain [[buffer(1)]],
    const device short* offsets [[buffer(2)]],
    device packed_ushort2* sites [[buffer(3)]],
    const device uint* edges [[buffer(4)]]) {
    const uint across = grid_position().x;
    const uint2 extent = texture_extent(output);
    const float aspect = metal::precise::divide(domain.texel_size.x, domain.texel_size.y);
    const auto edge = [&](const int2 texel) {
        const uint2 at = uint2(texel_index(domain, texel, extent));
        return metal::unpack_snorm10a2_to_float(edges[at.y * extent.x + at.x]);
    };
    const auto closer = [](const float4 a, const float4 b) { return metal::abs(a.x) < metal::abs(b.x) ? a : b; };
    each(Steps<2U>(), [&](const uint side) {
        const Site_column column{offsets + 2U * across + side, sites + across, uint2(2U, 1U) * extent.x, extent.y, imaging_distance_laps(domain.down), aspect * aspect};
        const float sense = side == 0U ? 1.0F : -1.0F;
        const auto distance = [&](const int2 reach, const float4 stored) { return edge_distance(float2(reach), boundary_reach * stored.z, stored.xy, sense, domain.texel_size); };
        column.walk([&](const uint row, const uint held, const uint count) {
            const int2 at = int2(int(across), int(row));
            const auto sited = [&](const uint from) {
                const int2 reach = column.reach(row, from);
                return distance(reach, edge(at - reach));
            };
            const auto closest = [&] {
                const float4 own = edge(at);
                const float4 level = column.offset(row) != Site_column::absent ? sited(row) : float4(sense * INFINITY, 0.0F, 0.0F, 0.0F);
                const float4 crossed = boundary_reach * metal::abs(own.z) < 0.5F && metal::any(own.xy != 0.0F) ? closer(distance(int2(0), own), level) : level;
                return fold(Steps<3U>(), crossed, [&](const uint step, const float4 best) {
                    const uint candidate = held + step - 2U;
                    return candidate < count ? closer(sited(ushort2(column.site(candidate)).x), best) : best;
                });
            };
            column.offset(row) != 0 ? output.write(closest(), uint2(across, column.folded(row))) : void();
        });
    });
}

// --- [PADDING]

template <typename Channel>
[[kernel]] void chart_padding(metal::array<metal::texture2d<Channel, metal::access::write>, relief_planes> outputs [[texture(0)]],
    metal::array<metal::texture2d<Channel, metal::access::read>, relief_planes> sources [[texture(8)]],
    const device packed_ushort2* sites [[buffer(0)]],
    constant uint& squared_radius [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const uint2 site = uint2(ushort2(sites[pixel.y * sources[0].get_width() + pixel.x]));
    const uint2 reach = metal::absdiff(pixel, site);
    const uint2 donor = site.x != USHRT_MAX && reach.x * reach.x + reach.y * reach.y <= squared_radius ? site : pixel;
    each(Steps<relief_planes>(), [&](const uint plane) {
        const bool bound = !metal::is_null_texture(outputs[plane]) && !metal::is_null_texture(sources[plane]);
        bound ? outputs[plane].write(sources[plane].read(donor), pixel) : void();
    });
}

INSTANTIATE("chart_padding", kernel, chart_padding, float);
INSTANTIATE("chart_padding_integer", kernel, chart_padding, int);
INSTANTIATE("chart_padding_counts", kernel, chart_padding, uint);
