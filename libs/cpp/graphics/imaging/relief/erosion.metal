#include <metal_stdlib>

#include "domain.h"
#include "erosion.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "sky_view.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint stencil_width = 3U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Neighbor_flux {
    uint2 at;
    bool inside;
    float2 reach;
    float climb;
    float2 toward;
    float grade;
    float3 outflow;
    float3 inflow;
};

struct Transport_balance {
    float3 gain;
    float drop;
    float power;
    float2 runoff;
    float2 climb;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto layer_heights(const float4 state) -> float3 {
#pragma METAL fp math_mode(safe)
    return state.x + float3(0.0F, state.y, state.y + state.z + state.w);
}

auto stable_mobility(const Relief_erosion settings, const Relief_domain domain) -> float {
    constexpr float sides = 4.0F;
    constexpr float corners = 4.0F;
    const float2 texel(domain.texel_size);
    const float widest = metal::max(safe_div(texel.x, texel.y), safe_div(texel.y, texel.x));
    return settings.mobility / (1.0F + widest * (sides + corners / 2.0F));
}

template <typename State, typename Step>
auto fold_neighbors(const metal::texture2d<float, metal::access::read> states,
    const metal::texture2d<float, metal::access::read> winds,
    const Relief_erosion settings,
    const Relief_domain domain,
    const uint2 pixel,
    const float3 center,
    const State start,
    const Step step) -> State {
    const uint2 extent = texture_extent(states);
    const bool2 closed = !wraps(domain, metal_wrap_mode_code_periodic) && !wraps(domain, metal_wrap_mode_code_black);
    const bool windy = metal::any(float2(settings.wind) != 0.0F);
    const auto wind_exposure_at = [&](const uint2 at) { return windy ? read_or(winds, at, float4(1.0F)).r : 0.0F; };
    const float own = wind_exposure_at(pixel);
    return fold(Steps<stencil_width * stencil_width - 1U>(), start, [&](const uint index, const State held) {
        const uint place = index + index / (stencil_width + 1U);
        const int2 offset = int2(uint2(place % stencil_width, place / stencil_width)) - 1;
        const int2 raw = int2(pixel) + offset;
        const int2 at = texel_index(domain, raw, extent);
        const auto estimate_flux = [&] {
#pragma METAL fp math_mode(safe)
            const bool inside = metal::all(at >= 0);
            const float2 reach = float2(offset) * float2(domain.texel_size);
            const float distance = metal::length(reach);
            const float width = safe_div(domain.texel_size.x * domain.texel_size.y, distance * distance);
            const float3 neighbor_heights = inside ? layer_heights(states.read(uint2(at))) : center.xxx;
            const float push = metal::dot(reach, float2(settings.wind)) * (0.5F * (own + (inside ? wind_exposure_at(uint2(at)) : own)));
            const float3 drop = center - neighbor_heights.yyz + metal::dot(reach, float2(settings.drift)) + float3(0.0F, push, push);
            const float3 threshold = distance * float3(settings.strength, settings.repose, 0.0F);
            return Neighbor_flux{
                uint2(at),
                inside,
                reach,
                inside ? neighbor_heights.y - center.y : 0.0F,
                safe_div(reach, float2(distance)),
                safe_div(metal::max(drop.z, 0.0F), distance),
                width * metal::max(drop - threshold, 0.0F),
                width * metal::max(-drop - threshold, 0.0F)
            };
        };
        return metal::any(closed && at != raw) ? held : step(estimate_flux(), held);
    });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [INITIALIZATION]

[[kernel]] void erosion_begin(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(1)]],
    metal::texture2d<float, metal::access::sample> coarse [[texture(2)]],
    constant Relief_domain& domain [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const float2 place = shading::sample_position(pixel) / float2(texture_extent(output));
    const auto mip_level = [&](const auto image) {
        const uint2 full = texture_extent(heights);
        const uint2 size = texture_extent(image);
        return metal::clz(metal::max(size.x, size.y)) - metal::clz(metal::max(full.x, full.y));
    };
    const auto sampled = [&](const auto image, const float level) { return domain_sample(image, domain, place * float2(texture_extent(image)), level); };
    const auto refined = [&] { return sampled(coarse, 0.0F) - float4(sampled(heights, float(mip_level(coarse))).r, 0.0F, 0.0F, 0.0F); };
    output.write(float4(heights.read(pixel, mip_level(output)).r, 0.0F, 0.0F, 0.0F) + (metal::is_null_texture(coarse) ? float4(0.0F) : refined()), pixel);
}

// --- [WIND_EXPOSURE]

[[kernel]] void erosion_wind(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(1)]],
    constant Relief_erosion& settings [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const float2 extent = float2(texture_extent(heights));
    const float2 size = extent * float2(domain.texel_size);
    const Relief_sky_view upwind{.radius = metal::max(size.x, size.y), .steps = 1U + uint(metal::ceil(metal::log2(metal::max(extent.x, extent.y))))};
    const auto shelter = [&] { return horizon_slope(heights, domain, upwind, shading::sample_position(pixel), heights.read(pixel).r, -safe_normalize(float2(settings.wind)), 0.0F); };
    const float blocked = settings.wake > 0.0F && metal::any(float2(settings.wind) != 0.0F) ? metal::saturate(shelter() / settings.wake) : 0.0F;
    output.write(float4(1.0F - blocked, float3(0.0F)), pixel);
}

// --- [TRANSPORT]

[[kernel]] void erosion_shares(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> states [[texture(1)]],
    metal::texture2d<float, metal::access::read> winds [[texture(2)]],
    constant Relief_erosion& settings [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const float4 state = states.read(pixel);
    const float3 excess =
        fold_neighbors(states, winds, settings, domain, pixel, layer_heights(state), float3(0.0F), [](const Neighbor_flux neighbor, const float3 sum) { return sum + neighbor.outflow; });
    const float limit = stable_mobility(settings, domain);
    const float2 rates = metal::min(safe_div(float2(limit), float2(state.y, state.z + state.w)), safe_div(float2(1.0F), excess.yz, float2(INFINITY)));
    const float3 shares = state.yzw * rates.xyy * (1.0F - float(metal::numeric_limits<half>::epsilon())) - float(metal::numeric_limits<half>::denorm_min());
    output.write(float4(metal::max(shares, 0.0F), limit * excess.x), pixel);
}

[[kernel]] void erosion_step(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> states [[texture(1)]],
    metal::texture2d<float, metal::access::read> shares [[texture(2)]],
    metal::texture2d<float, metal::access::sample> hardness [[texture(3)]],
    metal::texture2d<float, metal::access::sample> supply [[texture(4)]],
    metal::texture2d<float, metal::access::sample> exposures [[texture(5)]],
    metal::texture2d<float, metal::access::write> runoff [[texture(6)]],
    metal::texture2d<float, metal::access::read> winds [[texture(7)]],
    constant Relief_erosion& settings [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]]) {
    constexpr float ends = 2.0F;
    const uint2 pixel = grid_position();
    const float4 state = states.read(pixel);
    const float4 share = shares.read(pixel);
    const auto exchange = fold_neighbors(states, winds, settings, domain, pixel, layer_heights(state), Transport_balance{}, [&](const Neighbor_flux neighbor, const Transport_balance sum) {
        const float3 sent = share.xyz * neighbor.outflow.yzz;
        const float3 received = neighbor.inside ? shares.read(neighbor.at).xyz * neighbor.inflow.yzz : float3(0.0F);
        return Transport_balance{
            sum.gain + (received - sent), sum.drop + neighbor.outflow.z, sum.power + sent.y * neighbor.grade, sum.runoff + sent.y * neighbor.toward, sum.climb + neighbor.reach * neighbor.climb
        };
    });
    const auto control = [&](const auto image, const float4 absent) {
        const auto sample_control = [&] {
            const float2 scale = float2(texture_extent(image)) / float2(texture_extent(states));
            return domain_sample(image, domain, shading::sample_position(pixel) * scale, span_level(metal::max(scale.x, scale.y)));
        };
        return metal::is_null_texture(image) ? absent : sample_control();
    };
    const float travel = metal::sqrt(domain.texel_size.x * domain.texel_size.y);
    const auto distance_fraction = [&](const float rate) { return -expm1(-rate * travel); };
    constexpr float aside = float(stencil_width * (stencil_width - 1U));
    const float2 texel_size(domain.texel_size);
    const float slope_exposure = metal::max(1.0F + metal::dot(float2(settings.slant), exchange.climb / (aside * texel_size * texel_size)), 0.0F);
    const float2 source = travel * slope_exposure * control(exposures, float4(1.0F)).a * float2(settings.fall, settings.rain) * control(supply, float4(1.0F)).yx;
    const float softness = 1.0F - control(hardness, float4(0.0F)).r;
    const float3 carried = state.yzw + exchange.gain + float3(source, 0.0F);
    const float capacity_delta = settings.capacity * exchange.power - carried.z;
    const float lifted = metal::min(capacity_delta * distance_fraction(capacity_delta > 0.0F ? settings.abrasion : settings.settling), stable_mobility(settings, domain) * exchange.drop / ends);
    const float swept = metal::min(carried.x, lifted);
    const float worn = softness * metal::max(lifted - swept, 0.0F);
    const float disintegrated = softness * share.w;
    output.write(float4(state.x - worn - disintegrated, carried.x - swept + disintegrated, carried.y * (1.0F - distance_fraction(settings.evaporation)), carried.z + swept + worn), pixel);
    write_bound(runoff, float4(exchange.runoff, 0.0F, 1.0F), pixel);
}
