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

// --- [TYPES] ---------------------------------------------------------------------------

struct Covered_texels {
    int2 base;
    float4 shares;
    bool4 covered;

    auto corner(const int index) const -> int2 { return base + int2(index & 1, index >> 1); }

    auto weights() const -> float4 { return metal::select(float4(0.0F), shares, covered); }

    auto total() const -> float { return metal::dot(weights(), float4(1.0F)); }

    auto sum(const metal::texture2d<float, metal::access::read> source) const -> float4 {
        const float4 held = weights();
        return unrolled<0, 4>(float4(0.0F), [&](const int index, const float4 sum) { return held[index] > 0.0F ? sum + held[index] * source.read(uint2(corner(index))) : sum; });
    }
};

struct Seam_side {
    const device packed_ushort2* sites;
    uint2 extent;

    auto site(const uint2 texel) const -> uint2 { return uint2(ushort2(sites[texel.y * extent.x + texel.x])); }

    auto covers(const uint2 texel) const -> bool { return metal::all(texel < extent) && metal::all(site(texel) == texel); }

    auto around(const float2 point) const -> Covered_texels {
        const bool near = metal::all(point > -1.0F && point < float2(extent));
        const int2 base = int2(metal::floor(near ? point : float2(-2.0F)));
        const float2 share = metal::fract(point);
        const float2 along(1.0F - share.x, share.x);
        const auto covered = lanes_of<4, bool>([&](const int index) { return covers(uint2(base + int2(index & 1, index >> 1))); });
        return {base, float4(along * (1.0F - share.y), along * share.y), covered};
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [DISTANCES]

[[kernel]] void boundary_edges(metal::texture2d<float, metal::access::read> mask [[texture(0)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(2)]],
    constant Relief_boundary& boundary [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]],
    device uint* edges [[buffer(4)]],
    const device packed_ushort2* sites [[buffer(5)]]) {
    const uint2 at = grid_position();
    const Chart_texels texels{charts, {sites, mask.get_width()}};
    const uint chart = texels.chart(at);
    const auto beside_or_own = [&](const uint2 near) { return int2(texels.covered(texels.chart(near) == chart ? near : at)); };
    const auto inset = [&](const int2 offset) {
        const int2 near = texel_index(domain, int2(at) + offset, texture_extent(mask));
        const float excess = fetched(mask, metal::all(near >= 0) ? beside_or_own(uint2(near)) : near)[boundary.channel] - boundary.level;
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
    metal::texture2d<uint, metal::access::read> charts [[texture(2)]],
    constant Relief_boundary& boundary [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]],
    device short* offsets [[buffer(2)]],
    const device packed_ushort2* sites [[buffer(5)]]) {
    const uint2 line = grid_position();
    const uint width = mask.get_width();
    const Chart_texels texels{charts, {sites, width}};
    texels.each_run(uint2(0U, line.x), uint2(1U, 0U), width, [&](const uint start, const uint count) {
        const uint laps = count == width ? imaging_distance_laps(domain.across) : 1U;
        const auto marked = [&](const uint column) { return (mask.read(texels.covered(uint2(start + column, line.x)))[boundary.channel] >= boundary.level) == (line.y == 0U); };
        site_offsets(count, laps, offsets + 2U * (line.x * width + start) + line.y, 2U, marked);
    });
}

[[kernel]] void boundary_distances(metal::texture2d<float, metal::access::write> output [[texture(1)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(2)]],
    constant Relief_domain& domain [[buffer(1)]],
    const device short* offsets [[buffer(2)]],
    device packed_ushort2* stack [[buffer(3)]],
    const device uint* edges [[buffer(4)]],
    const device packed_ushort2* sites [[buffer(5)]]) {
    const uint across = grid_position().x;
    const uint2 extent = texture_extent(output);
    const float aspect = metal::precise::divide(domain.texel_size.x, domain.texel_size.y);
    const Chart_texels texels{charts, {sites, extent.x}};
    const auto edge = [&](const int2 texel) {
        const uint2 at = uint2(texel_index(domain, texel, extent));
        return metal::unpack_snorm10a2_to_float(edges[at.y * extent.x + at.x]);
    };
    const auto closer = [](const float4 a, const float4 b) { return metal::abs(a.x) < metal::abs(b.x) ? a : b; };
    const auto measured = [&](const uint side, const uint start, const uint length) {
        const uint first = start * extent.x + across;
        const uint laps = length == extent.y ? imaging_distance_laps(domain.down) : 1U;
        const Site_column column{offsets + 2U * first + side, stack + first, uint2(2U, 1U) * extent.x, length, laps, aspect * aspect};
        const float sense = side == 0U ? 1.0F : -1.0F;
        const auto distance = [&](const int2 reach, const float4 stored) { return edge_distance(float2(reach), boundary_reach * stored.z, stored.xy, sense, domain.texel_size); };
        column.walk([&](const uint row, const uint held, const uint count) {
            const int2 at = int2(int(across), int(start + row));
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
            column.offset(row) != 0 ? output.write(closest(), uint2(across, start + column.folded(row))) : void();
        });
    };
    texels.each_run(uint2(across, 0U), uint2(0U, 1U), extent.y, [&](const uint start, const uint length) { each(Steps<2U>(), [&](const uint side) { measured(side, start, length); }); });
}

// --- [PADDING]

template <typename Channel>
[[kernel]] void chart_padding(metal::array<metal::texture2d<Channel, metal::access::write>, relief_planes> outputs [[texture(0)]],
    metal::array<metal::texture2d<Channel, metal::access::read>, relief_planes> sources [[texture(8)]],
    const device packed_ushort2* sites [[buffer(0)]],
    constant Chart_padding& settings [[buffer(1)]]) {
    const uint2 place = grid_position();
    const uint2 pixel = place + uint2(settings.first.x, settings.first.y);
    const uint2 site = uint2(ushort2(sites[pixel.y * sources[0].get_width() + pixel.x]));
    const uint2 reach = metal::absdiff(pixel, site);
    const uint2 donor = site.x != USHRT_MAX && reach.x * reach.x + reach.y * reach.y <= settings.squared_radius ? site : pixel;
    each(Steps<relief_planes>(), [&](const uint plane) {
        const bool bound = !metal::is_null_texture(outputs[plane]) && !metal::is_null_texture(sources[plane]);
        const auto kept = (settings.kept >> (4U * plane + uint4(0U, 1U, 2U, 3U)) & 1U) != 0U;
        bound ? outputs[plane].write(metal::select(sources[plane].read(donor), sources[plane].read(pixel), kept), place) : void();
    });
}

INSTANTIATE("chart_padding", kernel, chart_padding, float);
INSTANTIATE("chart_padding_integer", kernel, chart_padding, int);
INSTANTIATE("chart_padding_counts", kernel, chart_padding, uint);

template <typename Channel>
[[kernel]] void imaging_chart_continuation(metal::array<metal::texture2d<Channel, metal::access::write>, relief_planes> outputs [[texture(0)]],
    metal::array<metal::texture2d<Channel, metal::access::read>, relief_planes> sources [[texture(8)]],
    metal::texture2d<float, metal::access::read> coverage [[texture(16)]],
    metal::array<metal::texture2d<Channel, metal::access::read>, relief_planes> far_sources [[texture(17)]],
    const device packed_ushort2* sites [[buffer(0)]],
    constant imaging_carried_planes& carried [[buffer(1)]],
    const device imaging_continuation* continuations [[buffer(2)]],
    const device packed_ushort2* far_sites [[buffer(3)]]) {
    const imaging_continuation held = continuations[grid_position().x];
    const Seam_side near_side{sites, texture_extent(sources[0])};
    const Seam_side far_side{far_sites, texture_extent(far_sources[0])};
    const uint2 at = uint2(held.at.x, held.at.y);
    const uint2 origin = uint2(carried.source.x, carried.source.y);
    const uint2 pixel = at - origin;
    const uint2 place = at - uint2(carried.output.x, carried.output.y);
    const float2 right = float2(held.right);
    const float2 down = float2(held.down);
    const float2 grid = float2(held.texel) - float2(carried.beyond) - 0.5F;

    // --- [COVERAGE]

    const Covered_texels there = far_side.around(grid);
    const auto here = collected<4>([&](const uint index) {
        const float2 offset = float2(there.corner(int(index))) - grid;
        const float2 back = safe_div(float2(wedge(offset, down), wedge(right, offset)), float2(wedge(right, down)));
        return there.covered[index] || there.shares[index] == 0.0F ? Covered_texels{} : near_side.around(float2(pixel) + back);
    });
    const float4 returned = lanes_of<4, float>([&](const int index) { return safe_div(there.shares[index], here[index].total()); });
    const float across = there.total();
    const float whole = across + metal::dot(there.shares, float4(returned > 0.0F));
    const float own_share = near_side.covers(pixel) ? metal::saturate(read_or(coverage, pixel, float4(1.0F))[carried.coverage & 3U]) : 0.0F;

    // --- [LANES]

    const Chart_turn turn = Chart_turn::of(right, down);
    const auto continued = [&](const uint plane) {
        const constant imaging_carried_lane* lanes = carried.lanes + 4U * plane;
        const auto source = sources[plane];
        const auto own = source.read(pixel);
        const auto closest = own_share >= 0.5F ? own : far_sources[plane].read(uint2(there.corner(highest_lane(there.weights()))));
        if constexpr (metal::is_same_v<Channel, float>) {
            const uint2 donor = near_side.site(pixel);
            const float4 nearest = source.read(donor.x != USHRT_MAX ? donor : pixel);
            const float4 beyond = there.sum(far_sources[plane]) / across;
            const float4 beside = unrolled<0, 4>(float4(0.0F), [&](const int index, const float4 sum) { return returned[index] > 0.0F ? sum + returned[index] * here[index].sum(source) : sum; });
            return lanes_of<4, float>([&](const int channel) {
                const imaging_carried_lane lane = lanes[channel];
                const auto joined = [&](const float carried_value) { return metal::mix((across * carried_value + beside[channel]) / whole, own[channel], own_share); };
                const auto value = [&](const float4 stored, const uint from) { return (stored[from] - lanes[from].bias) / lanes[from].scale; };
                const auto vector = [&] {
                    const float2 turned = turn.carried(lane.turn, float2(value(beyond, lane.lanes[0]), value(beyond, lane.lanes[1])));
                    return joined(turned[uint(channel) == lane.lanes[1] ? 1 : 0] * lane.scale + lane.bias);
                };
                switch (lane.turn) {
                case imaging_turn_none:
                    return joined(beyond[channel]);
                case imaging_turn_kept:
                    return own[channel];
                case imaging_turn_name:
                    return closest[channel];
                case imaging_turn_vector_down:
                case imaging_turn_vector_up:
                case imaging_turn_moment:
                    return metal::max(lane.lanes[0], lane.lanes[1]) < 4U ? vector() : nearest[channel];
                case imaging_turn_axis:
                    return own_share >= 0.5F ? own[channel] : turn.axis(value(closest, uint(channel))) * lane.scale + lane.bias;
                }
            });
        } else {
            return lanes_of<4, Channel>([&](const int channel) { return lanes[channel].turn == imaging_turn_kept ? own[channel] : closest[channel]; });
        }
    };
    const bool reached = across > 0.0F && metal::all(pixel < near_side.extent);
    each(Steps<relief_planes>(), [&](const uint plane) {
        const bool bound = reached && !metal::is_null_texture(outputs[plane]) && !metal::is_null_texture(sources[plane]) && !metal::is_null_texture(far_sources[plane]);
        const bool inside = bound && metal::all(place < texture_extent(outputs[plane]));
        inside ? outputs[plane].write(continued(plane), place) : void();
    });
}

INSTANTIATE("imaging_chart_continuation", kernel, imaging_chart_continuation, float);
INSTANTIATE("imaging_chart_continuation_integer", kernel, imaging_chart_continuation, int);
INSTANTIATE("imaging_chart_continuation_counts", kernel, imaging_chart_continuation, uint);
