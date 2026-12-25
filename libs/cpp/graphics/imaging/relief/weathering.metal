#include <metal_stdlib>

#include "graphics/imaging/relief/weathering.h"
#include "graphics/shading/grid.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

struct Ground {
    metal::texture2d<float, metal::access::read> states;
    Relief_weathering settings;
    uint2 pixel;
    float3 center;

    template <typename State, typename Step>
    auto around(const State initial, const Step step) const -> State {
        const uint2 extent = texture_extent(states);
        const bool2 closed = !wraps(settings.domain, metal_wrap_mode_code_periodic) && !wraps(settings.domain, metal_wrap_mode_code_black);
        return each_neighbor(initial, [&](const int2 offset, const State held) {
            const int2 raw = int2(pixel) + offset;
            const int2 at = texel_index(settings.domain, raw, extent);
            const bool open = metal::all(at >= 0);
            return metal::any(closed && at != raw) ? held : step(offset, uint2(at), open, open ? Weathered::from(states.read(uint2(at))).levels() : center.xxx, held);
        });
    }

    auto leaving(const int2 offset, const float3 levels) const -> float3 { return phase_excess(settings, center, levels, offset); }

    auto arriving(const int2 offset, const float3 levels) const -> float3 { return phase_excess(settings, levels, center, -offset); }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void weathering_begin(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(1)]],
    metal::texture2d<float, metal::access::sample> coarse [[texture(2)]],
    constant Relief_weathering& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const float2 place = shading::sample_position(pixel) / float2(texture_extent(output));
    const auto depth = [&](const auto image) { return metal::rint(metal::log2(float(heights.get_width()) / float(image.get_width()))); };
    const auto sampled = [&](const auto image, const float level) { return domain_sample(image, settings.domain, place * float2(texture_extent(image)), level); };
    const auto refined = [&] { return sampled(coarse, 0.0F) - float4(sampled(heights, depth(coarse)).r, 0.0F, 0.0F, 0.0F); };
    output.write(float4(heights.read(pixel, uint(depth(output))).r, 0.0F, 0.0F, 0.0F) + (metal::is_null_texture(coarse) ? float4(0.0F) : refined()), pixel);
}

[[kernel]] void weathering_shares(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> states [[texture(1)]],
    constant Relief_weathering& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const Weathered center = Weathered::from(states.read(pixel));
    const Ground ground{states, settings, pixel, center.levels()};
    const float3 excess =
        ground.around(float3(0.0F), [&](const int2 offset, const uint2, const bool, const float3 levels, const float3 sum) { return sum + ground.leaving(offset, levels); });
    const float limit = phase_mobility(settings.mobility);
    const float2 shares = metal::min(limit, safe_div(float2(center.loose, center.water), excess.yz));
    output.write(float4(shares, safe_div(center.load, center.water), limit * excess.x), pixel);
}

[[kernel]] void weathering_step(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> states [[texture(1)]],
    metal::texture2d<float, metal::access::read> shares [[texture(2)]],
    metal::texture2d<float, metal::access::sample> hardness [[texture(3)]],
    metal::texture2d<float, metal::access::sample> supply [[texture(4)]],
    metal::texture2d<float, metal::access::sample> exposures [[texture(5)]],
    metal::texture2d<float, metal::access::write> runoff [[texture(6)]],
    constant Relief_weathering& settings [[buffer(0)]]) {
    struct Exchange {
        float3 gain;
        float power;
        float2 runoff;
    };

    const uint2 pixel = grid_position();
    const Weathered center = Weathered::from(states.read(pixel));
    const Ground ground{states, settings, pixel, center.levels()};
    const float4 share = shares.read(pixel);
    const Exchange exchange = ground.around(Exchange{}, [&](const int2 offset, const uint2 at, const bool open, const float3 levels, const Exchange sum) {
        const float2 reach = float2(offset) * float2(settings.domain.texel_size);
        const float grade = metal::max(0.0F, ground.center.z - levels.z + metal::dot(reach, float2(settings.drift))) / metal::length(reach);
        const float2 left = share.xy * ground.leaving(offset, levels).yz;
        const float4 other = open ? shares.read(at) : float4(0.0F);
        const float2 received = other.xy * ground.arriving(offset, levels).yz;
        const float3 change = float3(received, received.y * other.z) - float3(left, left.y * share.z);
        return Exchange{sum.gain + change, sum.power + left.y * grade, sum.runoff + left.y * metal::normalize(float2(offset))};
    });
    const auto control = [&](const auto image, const float4 absent) {
        const auto pooled = [&] {
            const float2 scale = float2(texture_extent(image)) / float2(texture_extent(states));
            return domain_sample(image, settings.domain, shading::sample_position(pixel) * scale, span_level(metal::max(scale.x, scale.y)));
        };
        return metal::is_null_texture(image) ? absent : pooled();
    };
    const float sky = control(exposures, float4(1.0F)).a;
    const float travel = metal::sqrt(settings.domain.texel_size.x * settings.domain.texel_size.y);
    const auto decayed = [&](const float rate) { return 1.0F - metal::fast::exp(-rate * travel); };
    const float2 source = travel * sky * float2(settings.rain, settings.fall) * control(supply, float4(1.0F)).xy;
    const float resistance = control(hardness, float4(0.0F)).r;
    const float3 carried = metal::max(float3(center.loose, center.water, center.load) + exchange.gain, 0.0F);
    const float missing = settings.capacity * exchange.power - carried.z;
    const Weathered moved{center.bed, carried.x + source.y, (carried.y + source.x) * (1.0F - decayed(settings.evaporation)), carried.z};
    output.write(moved.exchanged(missing * decayed(missing > 0.0F ? settings.abrasion : settings.settling), resistance).crumbled(share.w * (1.0F - resistance)).stored(), pixel);
    metal::is_null_texture(runoff) ? void() : runoff.write(float4(exchange.runoff, 0.0F, 1.0F), pixel);
}
