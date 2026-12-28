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
constexpr constant float thinnest_film = 0x1p-10F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Neighbor_flux {
    uint2 at;
    bool inside;
    float4 held;
    float2 toward;
    float grade;
    float rise;
    float3 outflow;
    float3 inflow;
};

struct Transport_balance {
    float3 gain;
    float crumbling;
    float drop;
    float power;
    float2 runoff;
    float2 dissolved;
    float4 matter;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto film_share(const constant Relief_erosion& settings) -> float { return metal::max(settings.storm.film, thinnest_film); }

auto layer_heights(const constant Relief_erosion& settings, const float4 state) -> float3 {
#pragma METAL fp math_mode(safe)
    return state.x + float3(0.0F, state.y, state.y + film_share(settings) * state.z);
}

auto stable_share(const Relief_domain domain) -> float {
    constexpr float sides = 4.0F;
    constexpr float corners = 4.0F;
    const float2 texel(domain.texel_size);
    const float widest = metal::max(safe_div(texel.x, texel.y), safe_div(texel.y, texel.x));
    return 1.0F / (1.0F + widest * (sides + corners / 2.0F));
}

auto gathered(const constant Relief_erosion& settings, const float grade, const float steepest) -> float {
    return settings.ground.gathering > 0.0F ? metal::powr(safe_div(grade, steepest), settings.ground.gathering) : 1.0F;
}

template <typename State, typename Step>
auto fold_neighbors(const metal::texture2d<float, metal::access::read> states,
    const metal::texture2d<float, metal::access::read> arrivals,
    const constant Relief_erosion& settings,
    const Relief_domain domain,
    const uint2 pixel,
    const State start,
    const Step step) -> State {
    const uint2 extent = texture_extent(states);
    const float3 center = layer_heights(settings, states.read(pixel));
    const bool2 closed = !wraps(domain, metal_wrap_mode_code_periodic) && !wraps(domain, metal_wrap_mode_code_black);
    const bool windy = metal::any(float2(settings.storm.push) != 0.0F);
    const auto wind_at = [&](const uint2 at) { return windy ? read_or(arrivals, at, float4(1.0F)).b : 0.0F; };
    const float own = wind_at(pixel);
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
            const float4 beside = inside ? states.read(uint2(at)) : float4(0.0F);
            const float3 heights = inside ? layer_heights(settings, beside) : center.xxx;
            const float push = metal::dot(reach, float2(settings.storm.push)) * (0.5F * (own + (inside ? wind_at(uint2(at)) : own)));
            const float3 drop = center - heights.yyz + metal::dot(reach, float2(settings.storm.drift)) + float3(0.0F, push, push);
            const float3 threshold = distance * float3(settings.ground.strength, settings.ground.repose, 0.0F);
            return Neighbor_flux{
                uint2(at),
                inside,
                beside,
                safe_div(reach, float2(distance)),
                safe_div(metal::max(drop.z, 0.0F), distance),
                safe_div(metal::max(-drop.z, 0.0F), distance),
                width * metal::max(drop - threshold, 0.0F),
                width * metal::max(-drop - threshold, 0.0F)
            };
        };
        return metal::any(closed && at != raw) ? held : step(estimate_flux(), held);
    });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [ARRIVAL]

[[kernel]] void imaging_erosion_arrival(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(1)]],
    metal::texture2d<float, metal::access::sample> sky [[texture(2)]],
    metal::texture2d<float, metal::access::sample> finer [[texture(3)]],
    constant Relief_erosion& settings [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const float2 at = shading::sample_position(pixel);
    const float2 extent = float2(texture_extent(output));
    const auto measured = [&] {
        const constant imaging_erosion_storm& storm = settings.storm;
        const float2 size = extent * float2(domain.texel_size);
        const Relief_sky_view whole{.radius = metal::max(size.x, size.y), .steps = 1U + uint(metal::ceil(metal::log2(metal::max(extent.x, extent.y))))};
        const auto horizon = [&](const float2 heading) { return horizon_slope(heights, domain, whole, at, heights.read(pixel).r, -safe_normalize(heading), 0.0F); };
        const float slanted = metal::length(float2(storm.slant));
        const float faced = metal::max(1.0F + metal::dot(float2(storm.slant), surface_slope(heights, domain, pixel)), 0.0F);
        const float shaded = slanted > 0.0F ? smootherstep(1.0F - storm.scatter, 1.0F + storm.scatter, horizon(float2(storm.slant)) * slanted) : 0.0F;
        const float stilled = storm.wake > 0.0F && metal::any(float2(storm.push) != 0.0F) ? metal::saturate(horizon(float2(storm.push)) / storm.wake) : 0.0F;
        const auto seen = [&] {
            const float2 scale = float2(texture_extent(sky)) / extent;
            return domain_sample(sky, domain, at * scale, span_level(metal::max(scale.x, scale.y))).a;
        };
        const float open = metal::is_null_texture(sky) ? 1.0F : seen();
        return float4(faced * (1.0F - shaded), faced * open, 1.0F - stilled, 0.0F);
    };
    output.write(metal::is_null_texture(finer) ? measured() : domain_sample(finer, domain, at / extent * float2(texture_extent(finer)), 0.0F), pixel);
}

// --- [INITIALIZATION]

[[kernel]] void imaging_erosion_begin(metal::texture2d<float, metal::access::write> ground [[texture(0)]],
    metal::texture2d<float, metal::access::write> matter [[texture(1)]],
    metal::texture2d<float, metal::access::write> crust [[texture(2)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(3)]],
    metal::texture2d<float, metal::access::sample> coarse [[texture(4)]],
    metal::texture2d<float, metal::access::sample> loose [[texture(5)]],
    metal::texture2d<float, metal::access::sample> coarse_matter [[texture(6)]],
    metal::texture2d<float, metal::access::sample> colors [[texture(7)]],
    metal::texture2d<float, metal::access::sample> damp [[texture(8)]],
    metal::texture2d<float, metal::access::sample> coarse_crust [[texture(9)]],
    constant Relief_erosion& settings [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const float2 extent = float2(texture_extent(ground));
    const float2 place = shading::sample_position(pixel) / extent;
    const auto mip_level = [&](const auto image) {
        const uint2 full = texture_extent(heights);
        const uint2 size = texture_extent(image);
        return metal::clz(metal::max(size.x, size.y)) - metal::clz(metal::max(full.x, full.y));
    };
    const auto sampled = [&](const auto image, const float level) { return domain_sample(image, domain, place * float2(texture_extent(image)), level); };
    const auto averaged = [&](const auto image, const float4 absent) {
        const auto found = [&] {
            const float2 scale = float2(texture_extent(image)) / extent;
            return sampled(image, span_level(metal::max(scale.x, scale.y)));
        };
        return metal::is_null_texture(image) ? absent : found();
    };
    const float top = heights.read(pixel, mip_level(ground)).r;
    const auto started = [&] {
        const float lying = averaged(loose, float4(0.0F)).r;
        return float4(top - lying, lying, 0.0F, 0.0F);
    };
    const auto refined = [&] { return sampled(coarse, 0.0F) + float4(top - sampled(heights, float(mip_level(coarse))).r, 0.0F, 0.0F, 0.0F); };
    ground.write(metal::is_null_texture(coarse) ? started() : refined(), pixel);
    const auto stained = [&] { return float4(averaged(colors, float4(float3(settings.storm.dust), 0.0F)).rgb, averaged(damp, float4(0.0F)).r); };
    write_bound(matter, metal::is_null_texture(coarse_matter) ? stained() : sampled(coarse_matter, 0.0F), pixel);
    write_bound(crust, averaged(coarse_crust, float4(0.0F)), pixel);
}

// --- [TRANSPORT]

[[kernel]] void imaging_erosion_shares(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> states [[texture(1)]],
    metal::texture2d<float, metal::access::read> arrivals [[texture(2)]],
    constant Relief_erosion& settings [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const float4 state = states.read(pixel);
    const float steepest =
        float(half(fold_neighbors(states, arrivals, settings, domain, pixel, 0.0F, [](const Neighbor_flux neighbor, const float most) { return metal::max(most, neighbor.grade); })));
    const float2 leaving = fold_neighbors(states, arrivals, settings, domain, pixel, float2(0.0F), [&](const Neighbor_flux neighbor, const float2 sum) {
        return sum + neighbor.outflow.yz * float2(1.0F, gathered(settings, neighbor.grade, steepest));
    });
    const float2 depth = float2(state.y, film_share(settings) * state.z);
    const float2 rates = metal::min(safe_div(float2(stable_share(domain)), depth, float2(INFINITY)), safe_div(float2(1.0F), leaving));
    const float3 shares = state.yzw * rates.xyy * (1.0F - float(metal::numeric_limits<half>::epsilon())) - float(metal::numeric_limits<half>::denorm_min());
    output.write(float4(metal::max(shares, 0.0F), steepest), pixel);
}

[[kernel]] void imaging_erosion_step(metal::texture2d<float, metal::access::write> ground [[texture(0)]],
    metal::texture2d<float, metal::access::write> matter [[texture(1)]],
    metal::texture2d<float, metal::access::write> crust [[texture(2)]],
    metal::texture2d<float, metal::access::write> runoff [[texture(3)]],
    metal::texture2d<float, metal::access::read> states [[texture(4)]],
    metal::texture2d<float, metal::access::read> shares [[texture(5)]],
    metal::texture2d<float, metal::access::read> arrivals [[texture(6)]],
    metal::texture2d<float, metal::access::sample> hardness [[texture(7)]],
    metal::texture2d<float, metal::access::sample> pores [[texture(8)]],
    metal::texture2d<float, metal::access::sample> supply [[texture(9)]],
    metal::texture2d<float, metal::access::read> matters [[texture(10)]],
    metal::texture2d<float, metal::access::sample> colors [[texture(11)]],
    metal::texture2d<float, metal::access::read> crusts [[texture(12)]],
    metal::texture2d<float, metal::access::sample> sources [[texture(13)]],
    constant Relief_erosion& settings [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]],
    constant float& dose [[buffer(2)]]) {
    constexpr float ends = 2.0F;
    const uint2 pixel = grid_position();
    const imaging_erosion_storm storm = settings.storm;
    const imaging_erosion_ground bed = settings.ground;
    const float4 state = states.read(pixel);
    const float4 share = shares.read(pixel);
    const float4 lying = read_or(matters, pixel, float4(0.0F));
    const float4 salts = read_or(crusts, pixel, float4(0.0F));
    const auto exchange = fold_neighbors(states, arrivals, settings, domain, pixel, Transport_balance{}, [&](const Neighbor_flux neighbor, const Transport_balance sum) {
        const auto moved = [&](const float4 rates, const float3 flux, const float grade) { return rates.xyz * float3(flux.y, float2(flux.z * gathered(settings, grade, rates.w))); };
        const float3 sent = moved(share, neighbor.outflow, neighbor.grade);
        const float3 received = neighbor.inside ? moved(shares.read(neighbor.at), neighbor.inflow, neighbor.rise) : float3(0.0F);
        const float grains = received.x + dose * received.z;
        const auto beside = [&](const auto image) { return neighbor.inside ? read_or(image, neighbor.at, float4(0.0F)) : float4(0.0F); };
        return Transport_balance{
            sum.gain + (received - sent),
            sum.crumbling + neighbor.outflow.x,
            sum.drop + neighbor.outflow.z,
            sum.power + sent.y * neighbor.grade,
            sum.runoff + sent.y * neighbor.toward,
            sum.dissolved + beside(crusts).xy * safe_div(received.y, neighbor.held.z) - salts.xy * safe_div(sent.y, state.z),
            sum.matter + grains * float4(beside(matters).rgb, 1.0F)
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
    const auto run_share = [&](const float rate) { return -expm1(-rate * travel); };
    const float limit = stable_share(domain);
    const float4 arrival = read_or(arrivals, pixel, float4(1.0F));
    const float2 supplied = control(supply, float4(1.0F)).xy * arrival.xy * travel;
    const float rained = supplied.x * storm.rain;
    const float dusted = supplied.y * storm.fall * dose;
    const float softness = 1.0F - control(hardness, float4(0.0F)).r;
    const float3 carried = state.yzw + exchange.gain + float3(dusted, rained, 0.0F);
    const float missing = bed.capacity * exchange.power - carried.z;
    const float lifted = metal::min(dose * missing * run_share(missing > 0.0F ? bed.abrasion : bed.settling), limit * exchange.drop / ends);
    const float swept = metal::min(carried.x, lifted);
    const float worn = softness * metal::max(lifted - swept, 0.0F);
    const float crumbled = softness * limit * exchange.crumbling * metal::min(dose * travel, 1.0F);
    const float absorbing = bed.soaking * control(pores, float4(1.0F)).r;
    const float filled = lying.a;
    const float left = metal::max(carried.y * (1.0F - run_share(absorbing * (1.0F - filled))) - bed.drying * travel, 0.0F);
    const float kept = safe_div(left, carried.y);
    const float load = (carried.z + safe_div(swept + worn, dose)) * (1.0F - run_share(bed.shedding));
    ground.write(float4(state.x - worn - crumbled, carried.x - swept + crumbled + dose * load * (1.0F - kept), left, load * kept), pixel);
    write_bound(runoff, float4(exchange.runoff, 0.0F, 1.0F), pixel);
    const float wet = safe_div(carried.y, carried.y + storm.rain * travel);
    const auto recolored = [&] {
        const float fresh = worn + crumbled;
        const float own = metal::max(carried.x + dose * carried.z - exchange.matter.a - dusted, 0.0F);
        const float3 sum = own * lying.rgb + exchange.matter.rgb + dusted * float3(storm.dust) + fresh * control(colors, float4(lying.rgb, 0.0F)).rgb;
        const float weight = own + exchange.matter.a + dusted + fresh;
        return float4(weight > FLT_MIN ? sum / weight : lying.rgb, filled + (1.0F - filled) * wet * run_share(absorbing));
    };
    const auto crusted = [&] {
        const float2 dissolved = metal::max(salts.xy + exchange.dissolved, 0.0F) + float2(bed.dissolving) * control(sources, float4(0.0F)).xy * (travel * wet);
        return float4(dissolved * kept, salts.zw + dose * dissolved * (1.0F - kept));
    };
    metal::is_null_texture(matter) ? void() : matter.write(recolored(), pixel);
    metal::is_null_texture(crust) ? void() : crust.write(crusted(), pixel);
}

// --- [REST]

[[kernel]] void imaging_erosion_settled(metal::texture2d<float, metal::access::write> ground [[texture(0)]],
    metal::texture2d<float, metal::access::write> crust [[texture(1)]],
    metal::texture2d<float, metal::access::read> states [[texture(2)]],
    metal::texture2d<float, metal::access::read> crusts [[texture(3)]],
    constant Relief_erosion& settings [[buffer(0)]],
    constant float& dose [[buffer(2)]]) {
    const uint2 pixel = grid_position();
    const float4 state = states.read(pixel);
    const float4 salts = read_or(crusts, pixel, float4(0.0F));
    ground.write(float4(state.x, state.y + dose * state.w, film_share(settings) * state.z, 0.0F), pixel);
    write_bound(crust, float4(salts.zw + dose * salts.xy, 0.0F, 0.0F), pixel);
}
