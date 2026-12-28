#include <metal_stdlib>

#include "domain.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "padding.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_chart_sites(device packed_ushort2* sites [[buffer(0)]], const device imaging_continuation* rows [[buffer(1)]], constant uint2& extent [[buffer(2)]]) {
    const imaging_continuation row = rows[grid_position().x];
    const Covered_sites covered{sites, extent};
    const uint2 past(row.at.x, row.at.y);
    const Covered_texels there = covered.beyond(row);
    const bool goes_on = metal::all(past < extent) && !covered.covers(past) && there.total() > 0.0F;
    goes_on ? void(sites[past.y * extent.x + past.x] = ushort2(there.closest())) : void();
}

template <typename Channel>
[[kernel]] void chart_padding(metal::array<metal::texture2d<Channel, metal::access::write>, imaging_relief_planes> outputs [[texture(0)]],
    metal::array<metal::texture2d<Channel, metal::access::read>, imaging_relief_planes> sources [[texture(8)]],
    const device packed_ushort2* sites [[buffer(0)]],
    constant imaging_padding& settings [[buffer(1)]]) {
    const uint2 place = grid_position();
    const uint2 pixel = place + uint2(settings.first.x, settings.first.y);
    const uint2 site = Covered_sites{sites, texture_extent(sources[0])}.nearest(pixel);
    const uint2 reach = metal::absdiff(pixel, site);
    const uint2 donor = reach.x * reach.x + reach.y * reach.y <= settings.reach * settings.reach ? site : pixel;
    each(Steps<imaging_relief_planes>(), [&](const uint plane) {
        const bool bound = !metal::is_null_texture(outputs[plane]) && !metal::is_null_texture(sources[plane]);
        const auto kept = lanes_of<4, bool>([&](const int channel) { return settings.lanes[4U * plane + uint(channel)].turn == imaging_turn_kept; });
        bound ? outputs[plane].write(metal::select(sources[plane].read(donor), sources[plane].read(pixel), kept), place) : void();
    });
}

INSTANTIATE("chart_padding", kernel, chart_padding, float);
INSTANTIATE("chart_padding_integer", kernel, chart_padding, int);
INSTANTIATE("chart_padding_counts", kernel, chart_padding, uint);

template <typename Channel>
[[kernel]] void imaging_chart_continuation(metal::array<metal::texture2d<Channel, metal::access::write>, imaging_relief_planes> outputs [[texture(0)]],
    metal::array<metal::texture2d<Channel, metal::access::read>, imaging_relief_planes> sources [[texture(8)]],
    metal::texture2d<float, metal::access::read> coverage [[texture(16)]],
    metal::array<metal::texture2d<Channel, metal::access::read>, imaging_relief_planes> far_sources [[texture(17)]],
    const device packed_ushort2* sites [[buffer(0)]],
    constant imaging_padding& settings [[buffer(1)]],
    const device imaging_continuation* continuations [[buffer(2)]],
    const device packed_ushort2* far_sites [[buffer(3)]]) {
    const imaging_continuation held = continuations[grid_position().x];
    const Covered_sites near_side{sites, texture_extent(sources[0])};
    const Covered_sites far_side{far_sites, texture_extent(far_sources[0])};
    const uint2 pixel = uint2(held.at.x, held.at.y) - uint2(settings.corner.x, settings.corner.y);
    const uint2 place = pixel - uint2(settings.first.x, settings.first.y);
    const float2 right = float2(held.right);
    const float2 down = float2(held.down);
    const float2 grid = float2(held.texel) - float2(settings.beyond) - 0.5F;

    // --- [COVERAGE]

    const Covered_texels there = far_side.around(grid);
    const auto here = collected<4>([&](const uint index) {
        const float2 offset = float2(there.corner(int(index))) - grid;
        const float2 back = safe_div(float2(wedge(offset, down), wedge(right, offset)), float2(wedge(right, down)));
        return there.covered[index] || there.shares[index] == 0.0F ? Covered_texels{} : near_side.around(float2(pixel) + back);
    });
    const float4 returned = lanes_of<4, float>([&](const int index) { return safe_div(there.shares[index], here[uint(index)].total()); });
    const float across = there.total();
    const float whole = across + metal::dot(there.shares, float4(returned > 0.0F));
    const float own_share = near_side.covers(pixel) ? metal::saturate(read_or(coverage, pixel, float4(1.0F))[settings.channel & 3U]) : 0.0F;

    // --- [LANES]

    const Chart_turn turn = Chart_turn::of(right, down);
    const auto continued = [&](const uint plane) {
        const constant imaging_carried_lane* lanes = settings.lanes + 4U * plane;
        const auto source = sources[plane];
        const auto own = source.read(pixel);
        const auto closest = own_share >= 0.5F ? own : far_sources[plane].read(there.closest());
        if constexpr (metal::is_same_v<Channel, float>) {
            const float4 nearest = source.read(near_side.nearest(pixel));
            const float4 beyond = there.sum(far_sources[plane]) / across;
            const float4 beside = unrolled<0, 4>(float4(0.0F), [&](const int index, const float4 sum) { return returned[index] > 0.0F ? sum + returned[index] * here[uint(index)].sum(source) : sum; });
            return lanes_of<4, float>([&](const int channel) {
                const imaging_carried_lane lane = lanes[channel];
                const auto joined = [&](const float carried_value) { return metal::mix((across * carried_value + beside[channel]) / whole, own[channel], own_share); };
                const auto value = [&](const float4 stored, const uint from) { return (stored[from] - lanes[from].bias) / lanes[from].scale; };
                const auto turned = [&](const Chart_turn by, const float2 sense) {
                    const auto carried = [&] { return sense * by.vector(sense * float2(value(beyond, lane.lanes[0]), value(beyond, lane.lanes[1]))); };
                    return metal::max(lane.lanes[0], lane.lanes[1]) < 4U ? joined(carried()[uint(channel) == lane.lanes[1] ? 1 : 0] * lane.scale + lane.bias) : nearest[channel];
                };
                switch (lane.turn) {
                case imaging_turn_none:
                    return joined(beyond[channel]);
                case imaging_turn_kept:
                    return own[channel];
                case imaging_turn_name:
                    return closest[channel];
                case imaging_turn_vector_down:
                    return turned(turn, float2(1.0F));
                case imaging_turn_vector_up:
                    return turned(turn, float2(1.0F, -1.0F));
                case imaging_turn_moment:
                    return turned(turn.doubled(), float2(1.0F));
                case imaging_turn_axis:
                    return own_share >= 0.5F ? own[channel] : turn.axis(value(closest, uint(channel))) * lane.scale + lane.bias;
                }
            });
        } else {
            return lanes_of<4, Channel>([&](const int channel) { return lanes[channel].turn == imaging_turn_kept ? own[channel] : closest[channel]; });
        }
    };
    const bool reached = across > 0.0F && metal::all(pixel < near_side.extent);
    each(Steps<imaging_relief_planes>(), [&](const uint plane) {
        const bool bound = reached && !metal::is_null_texture(outputs[plane]) && !metal::is_null_texture(sources[plane]) && !metal::is_null_texture(far_sources[plane]);
        const bool inside = bound && metal::all(place < texture_extent(outputs[plane]));
        inside ? outputs[plane].write(continued(plane), place) : void();
    });
}

INSTANTIATE("imaging_chart_continuation", kernel, imaging_chart_continuation, float);
INSTANTIATE("imaging_chart_continuation_integer", kernel, imaging_chart_continuation, int);
INSTANTIATE("imaging_chart_continuation_counts", kernel, imaging_chart_continuation, uint);
