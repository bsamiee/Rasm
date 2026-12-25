#include <metal_stdlib>

#include "graphics/imaging/relief/exposure.h"
#include "graphics/imaging/relief/weathering.h"
#include "graphics/shading/grid.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Neighbor {
    uint2 at;
    bool inside;
    float2 reach;
    float climb;
    float2 toward;
    float grade;
    float3 leaving;
    float3 arriving;
};

struct Exchange {
    float3 gain;
    float drop;
    float power;
    float2 runoff;
    float2 climb;
};

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint neighborhood = 3U;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto levels(const float4 state) -> float3 {
#pragma METAL fp math_mode(safe)
    return state.x + float3(0.0F, state.y, state.y + state.z + state.w);
}

auto stable_share(const Relief_weathering settings, const Relief_domain domain) -> float {
    constexpr float sides = 4.0F;
    constexpr float corners = 4.0F;
    const float2 texel(domain.texel_size);
    const float widest = metal::max(safe_div(texel.x, texel.y), safe_div(texel.y, texel.x));
    return settings.mobility / (1.0F + widest * (sides + corners / 2.0F));
}

template <typename State, typename Step>
auto around(const metal::texture2d<float, metal::access::read> states,
    const metal::texture2d<float, metal::access::read> winds,
    const Relief_weathering settings,
    const Relief_domain domain,
    const uint2 pixel,
    const float3 center,
    const State start,
    const Step step) -> State {
    const uint2 extent = texture_extent(states);
    const bool2 closed = !wraps(domain, metal_wrap_mode_code_periodic) && !wraps(domain, metal_wrap_mode_code_black);
    const bool windy = metal::any(float2(settings.wind) != 0.0F);
    const auto felt = [&](const uint2 at) { return windy ? read_or(winds, at, float4(1.0F)).r : 0.0F; };
    const float own = felt(pixel);
    return fold(Steps<neighborhood * neighborhood - 1U>(), start, [&](const uint index, const State held) {
        const uint place = index + index / (neighborhood + 1U);
        const int2 offset = int2(uint2(place % neighborhood, place / neighborhood)) - 1;
        const int2 raw = int2(pixel) + offset;
        const int2 at = texel_index(domain, raw, extent);
        const auto met = [&] {
#pragma METAL fp math_mode(safe)
            const bool inside = metal::all(at >= 0);
            const float2 reach = float2(offset) * float2(domain.texel_size);
            const float distance = metal::length(reach);
            const float width = safe_div(domain.texel_size.x * domain.texel_size.y, distance * distance);
            const float3 beside = inside ? levels(states.read(uint2(at))) : center.xxx;
            const float push = metal::dot(reach, float2(settings.wind)) * (0.5F * (own + (inside ? felt(uint2(at)) : own)));
            const float3 drop = center - beside.yyz + metal::dot(reach, float2(settings.drift)) + float3(0.0F, push, push);
            const float3 rest = distance * float3(settings.strength, settings.repose, 0.0F);
            return Neighbor{
                uint2(at),
                inside,
                reach,
                inside ? beside.y - center.y : 0.0F,
                safe_div(reach, float2(distance)),
                safe_div(metal::max(drop.z, 0.0F), distance),
                width * metal::max(drop - rest, 0.0F),
                width * metal::max(-drop - rest, 0.0F)
            };
        };
        return metal::any(closed && at != raw) ? held : step(met(), held);
    });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void weathering_begin(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(1)]],
    metal::texture2d<float, metal::access::sample> coarse [[texture(2)]],
    constant Relief_domain& domain [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const float2 place = shading::sample_position(pixel) / float2(texture_extent(output));
    const auto depth = [&](const auto image) { return metal::rint(metal::log2(float(heights.get_width()) / float(image.get_width()))); };
    const auto sampled = [&](const auto image, const float level) { return domain_sample(image, domain, place * float2(texture_extent(image)), level); };
    const auto refined = [&] { return sampled(coarse, 0.0F) - float4(sampled(heights, depth(coarse)).r, 0.0F, 0.0F, 0.0F); };
    output.write(float4(heights.read(pixel, uint(depth(output))).r, 0.0F, 0.0F, 0.0F) + (metal::is_null_texture(coarse) ? float4(0.0F) : refined()), pixel);
}

[[kernel]] void weathering_wind(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(1)]],
    constant Relief_weathering& settings [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const float2 extent = float2(texture_extent(heights));
    const float2 size = extent * float2(domain.texel_size);
    const Relief_exposure upwind{.radius = metal::max(size.x, size.y), .steps = 1U + uint(metal::ceil(metal::log2(metal::max(extent.x, extent.y))))};
    const float shelter = horizon_slope(heights, domain, upwind, shading::sample_position(pixel), heights.read(pixel).r, -safe_normalize(float2(settings.wind)), 0.0F);
    output.write(float4(1.0F - metal::saturate(safe_div(shelter, settings.wake)), float3(0.0F)), pixel);
}

[[kernel]] void weathering_shares(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> states [[texture(1)]],
    metal::texture2d<float, metal::access::read> winds [[texture(2)]],
    constant Relief_weathering& settings [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const float4 state = states.read(pixel);
    const float3 excess = around(states, winds, settings, domain, pixel, levels(state), float3(0.0F), [](const Neighbor neighbor, const float3 sum) { return sum + neighbor.leaving; });
    const float limit = stable_share(settings, domain);
    const float2 rates = metal::min(safe_div(float2(limit), float2(state.y, state.z + state.w)), safe_div(float2(1.0F), excess.yz, float2(INFINITY)));
    const float3 shares = state.yzw * rates.xyy * (1.0F - float(metal::numeric_limits<half>::epsilon())) - float(metal::numeric_limits<half>::denorm_min());
    output.write(float4(metal::max(shares, 0.0F), limit * excess.x), pixel);
}

[[kernel]] void weathering_step(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> states [[texture(1)]],
    metal::texture2d<float, metal::access::read> shares [[texture(2)]],
    metal::texture2d<float, metal::access::sample> hardness [[texture(3)]],
    metal::texture2d<float, metal::access::sample> supply [[texture(4)]],
    metal::texture2d<float, metal::access::sample> exposures [[texture(5)]],
    metal::texture2d<float, metal::access::write> runoff [[texture(6)]],
    metal::texture2d<float, metal::access::read> winds [[texture(7)]],
    constant Relief_weathering& settings [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]]) {
    constexpr float ends = 2.0F;
    const uint2 pixel = grid_position();
    const float4 state = states.read(pixel);
    const float4 share = shares.read(pixel);
    const auto exchange = around(states, winds, settings, domain, pixel, levels(state), Exchange{}, [&](const Neighbor neighbor, const Exchange sum) {
        const float3 sent = share.xyz * neighbor.leaving.yzz;
        const float3 received = neighbor.inside ? shares.read(neighbor.at).xyz * neighbor.arriving.yzz : float3(0.0F);
        return Exchange{
            sum.gain + (received - sent), sum.drop + neighbor.leaving.z, sum.power + sent.y * neighbor.grade, sum.runoff + sent.y * neighbor.toward, sum.climb + neighbor.reach * neighbor.climb
        };
    });
    const auto control = [&](const auto image, const float4 absent) {
        const auto pooled = [&] {
            const float2 scale = float2(texture_extent(image)) / float2(texture_extent(states));
            return domain_sample(image, domain, shading::sample_position(pixel) * scale, span_level(metal::max(scale.x, scale.y)));
        };
        return metal::is_null_texture(image) ? absent : pooled();
    };
    const float travel = metal::sqrt(domain.texel_size.x * domain.texel_size.y);
    const auto spent = [&](const float rate) {
        const float turn = metal::precise::tanh(0.5F * rate * travel);
        return 2.0F * turn / (1.0F + turn);
    };
    constexpr float aside = float(neighborhood * (neighborhood - 1U));
    const float2 texel_size(domain.texel_size);
    const float struck = metal::max(1.0F + metal::dot(float2(settings.slant), exchange.climb / (aside * texel_size * texel_size)), 0.0F);
    const float2 source = travel * struck * control(exposures, float4(1.0F)).a * float2(settings.fall, settings.rain) * control(supply, float4(1.0F)).yx;
    const float softness = 1.0F - control(hardness, float4(0.0F)).r;
    const float3 carried = state.yzw + exchange.gain + float3(source, 0.0F);
    const float missing = settings.capacity * exchange.power - carried.z;
    const float lifted = metal::min(missing * spent(missing > 0.0F ? settings.abrasion : settings.settling), stable_share(settings, domain) * exchange.drop / ends);
    const float swept = metal::min(carried.x, lifted);
    const float worn = softness * metal::max(lifted - swept, 0.0F);
    const float crumbled = softness * share.w;
    output.write(float4(state.x - worn - crumbled, carried.x - swept + crumbled, carried.y * (1.0F - spent(settings.evaporation)), carried.z + swept + worn), pixel);
    write_bound(runoff, float4(exchange.runoff, 0.0F, 1.0F), pixel);
}
