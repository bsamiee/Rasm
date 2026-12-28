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
constexpr constant float ends = 2.0F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Neighbor_flux {
    uint2 at;
    bool inside;
    float4 held;
    float2 toward;
    float bend;
    float grade;
    float rise;
    float3 outflow;
    float3 inflow;
};

struct Transport_balance {
    float3 gain;
    float crumbling;
    float drop;
    float climb;
    float bend;
    float power;
    float2 runoff;
    float2 dissolved;
    float4 matter;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto layer_heights(const constant Relief_erosion& settings, const float4 state) -> float3 {
#pragma METAL fp math_mode(safe)
    return state.x + float3(0.0F, state.y, state.y + settings.storm.film * state.z);
}

auto stable_share(const Relief_domain domain) -> float {
    constexpr float coupling = 6.0F;
    const float ratio = safe_div(domain.texel_size.x, domain.texel_size.y);
    return 1.0F / (1.0F + coupling * metal::max(ratio, safe_div(1.0F, ratio)));
}

auto step_length(const Relief_domain domain) -> float { return metal::sqrt(domain.texel_size.x * domain.texel_size.y); }

auto run_share(const float rate, const float length) -> float { return -expm1(-rate * length); }

auto drawn(const constant Relief_erosion& settings, const float grade) -> float { return grade > 0.0F ? metal::powr(grade, settings.ground.gathering) : 0.0F; }

auto mip_level(const metal::texture2d<float, metal::access::sample> levels, const uint2 size) -> uint {
    const uint2 full = texture_extent(levels);
    return metal::clz(metal::max(size.x, size.y)) - metal::clz(metal::max(full.x, full.y));
}

auto continued(const Relief_domain domain) -> Relief_domain {
    const auto kept = [](const metal_wrap_mode_code wrap) { return wrap == metal_wrap_mode_code_black ? metal_wrap_mode_code_clamp : wrap; };
    return {domain.texel_size, kept(domain.across), kept(domain.down)};
}

template <typename Image>
auto averaged(const Image image, const Relief_domain domain, const float2 place, const float2 extent, const float4 absent) -> float4 {
    const auto found = [&] {
        const float2 scale = float2(texture_extent(image)) / extent;
        return domain_sample(image, continued(domain), place * scale, span_level(metal::max(scale.x, scale.y)));
    };
    return metal::is_null_texture(image) ? absent : found();
}

template <typename State, typename Step>
auto fold_neighbors(
    const metal::texture2d<float, metal::access::read> states, const constant Relief_erosion& settings, const Relief_domain domain, const uint2 pixel, const State start, const Step step) -> State {
    const uint2 extent = texture_extent(states);
    const float3 center = layer_heights(settings, states.read(pixel));
    const bool2 closed = !wraps(domain, metal_wrap_mode_code_periodic) && !wraps(domain, metal_wrap_mode_code_black);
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
            const float3 drop = center - heights.yyz + metal::dot(reach, float2(settings.storm.drift));
            const float3 threshold = distance * float3(settings.ground.strength, settings.ground.repose, 0.0F);
            return Neighbor_flux{
                uint2(at),
                inside,
                beside,
                safe_div(reach, float2(distance)),
                width * (heights.x - center.x),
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
    constant Relief_erosion& settings [[buffer(0)]],
    constant Relief_domain& stated [[buffer(1)]]) {
    constexpr float speedup = 16.0F;
    const Relief_domain domain = continued(stated);
    const imaging_erosion_storm storm = settings.storm;
    const uint2 pixel = grid_position();
    const float2 at = shading::sample_position(pixel);
    const float2 extent = float2(texture_extent(output));
    const float2 size = extent * float2(domain.texel_size);
    const float2 scale = float2(texture_extent(heights)) / extent;
    const Texture_level seen{heights, mip_level(heights, texture_extent(output))};
    const float height = seen.read(pixel).r;
    const auto sampled = [&](const float2 offset, const float level) { return domain_sample(heights, domain, (at + offset) * scale, level + float(seen.level)).r; };
    const Relief_sky_view whole{.radius = metal::max(size.x, size.y), .steps = 1U + uint(metal::ceil(metal::log2(metal::max(extent.x, extent.y))))};
    const auto horizon = [&](const float2 heading) { return metal::any(heading != 0.0F) ? horizon_slope(sampled, float2(domain.texel_size), whole, height, -safe_normalize(heading), 0.0F) : 0.0F; };
    const float faced = metal::max(1.0F + metal::dot(float2(storm.slant), surface_slope(seen, domain, pixel)), 0.0F);
    const float shaded = smootherstep(1.0F - storm.scatter, 1.0F + storm.scatter, horizon(float2(storm.slant)) * metal::length(float2(storm.slant)));
    const float stilled = metal::saturate(safe_div(horizon(float2(storm.push)), storm.wake));
    const float raised = (height - sampled(float2(0.0F), span_level(texels(domain, settings.ground.travel)))) / settings.ground.travel;
    output.write(float4(faced * float2(1.0F - shaded, averaged(sky, domain, at, extent, float4(1.0F)).a), (1.0F - stilled) * metal::max(1.0F + speedup * raised, 0.0F), 0.0F), pixel);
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
    constant Relief_erosion& settings [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const uint2 extent = texture_extent(ground);
    const float2 at = shading::sample_position(pixel);
    const auto given = [&](const auto image, const float4 absent) { return averaged(image, domain, at, float2(extent), absent); };
    const auto before = [&](const float2 place, const uint2 size) {
        const float lying = averaged(loose, domain, place, float2(size), float4(0.0F)).r;
        const float top = domain_sample(heights, continued(domain), place * float2(texture_extent(heights)) / float2(size), float(mip_level(heights, size))).r;
        return float4(top - lying, lying, 0.0F, 0.0F);
    };
    const auto changed = [&] {
        const uint2 size = texture_extent(coarse);
        const auto change = [&](const float2 place, const float weight) { return weight * (domain_sample(coarse, continued(domain), place, 0.0F) - before(place, size)); };
        return cubic_bspline_taps(change, at * float2(size) / float2(extent) - 0.5F, bool2(true));
    };
    const float4 state = before(at, extent) + (metal::is_null_texture(coarse) ? float4(0.0F) : changed());
    ground.write(float4(state.x + metal::min(state.y, 0.0F), metal::max(state.yzw, 0.0F)), pixel);
    write_bound(
        matter, metal::is_null_texture(coarse_matter) ? float4(given(colors, float4(float3(settings.storm.dust), 0.0F)).rgb, given(damp, float4(0.0F)).r) : given(coarse_matter, float4(0.0F)), pixel);
    write_bound(crust, float4(0.0F), pixel);
}

// --- [WIND]

[[kernel]] void imaging_erosion_saltation(metal::texture2d<float, metal::access::write> ground [[texture(0)]],
    metal::texture2d<float, metal::access::write> airborne [[texture(1)]],
    metal::texture2d<float, metal::access::read> states [[texture(2)]],
    metal::texture2d<float, metal::access::sample> upwind [[texture(3)]],
    metal::texture2d<float, metal::access::read> arrivals [[texture(4)]],
    constant Relief_erosion& settings [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]],
    constant float2& dose [[buffer(2)]]) {
    constexpr float steadying = 0.25F;
    const uint2 pixel = grid_position();
    const float4 state = states.read(pixel);
    const float length = step_length(domain);
    const float2 push(settings.storm.push);
    const float2 before = shading::sample_position(pixel) - safe_normalize(push) * length / float2(domain.texel_size);
    const float most = metal::length(push) * arrivals.read(pixel).b;
    const float carried = averaged(upwind, domain, before, float2(texture_extent(states)), float4(most)).r;
    const float limit = steadying * stable_share(domain) * settings.ground.repose * length;
    const float lifted = metal::clamp(dose.x * (most - carried) * run_share(settings.ground.settling, length), -limit, metal::min(limit, state.y));
    ground.write(state - float4(0.0F, lifted, 0.0F, 0.0F), pixel);
    airborne.write(float4(carried + safe_div(lifted, dose.x)), pixel);
}

// --- [WATER]

[[kernel]] void imaging_erosion_shares(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> states [[texture(1)]],
    constant Relief_erosion& settings [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const float4 state = states.read(pixel);
    const float3 found = fold_neighbors(states, settings, domain, pixel, float3(0.0F), [&](const Neighbor_flux neighbor, const float3 sum) {
        return float3(sum.xy + float2(neighbor.outflow.y, neighbor.outflow.z * drawn(settings, neighbor.grade)), metal::max(sum.z, neighbor.grade));
    });
    const float steepest = float(half(found.z));
    const float2 leaving(found.x, safe_div(found.y, drawn(settings, steepest)));
    const float2 depth(state.y, settings.storm.film * state.z);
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
    constant float2& dose [[buffer(2)]]) {
    constexpr float armoring = 0.0005F;
    constexpr float densest = 0.5F;
    const uint2 pixel = grid_position();
    const imaging_erosion_storm storm = settings.storm;
    const imaging_erosion_ground bed = settings.ground;
    const float4 state = states.read(pixel);
    const float4 share = shares.read(pixel);
    const float4 lying = read_or(matters, pixel, float4(0.0F));
    const float4 salts = read_or(crusts, pixel, float4(0.0F));
    const auto exchange = fold_neighbors(states, settings, domain, pixel, Transport_balance{}, [&](const Neighbor_flux neighbor, const Transport_balance sum) {
        const auto moved = [&](const float4 rates, const float3 flux, const float grade) {
            return rates.xyz * float3(flux.y, float2(flux.z * safe_div(drawn(settings, grade), drawn(settings, rates.w))));
        };
        const auto beside = [&](const auto image) { return neighbor.inside ? read_or(image, neighbor.at, float4(0.0F)) : float4(0.0F); };
        const float3 sent = moved(share, neighbor.outflow, neighbor.grade);
        const float3 received = moved(beside(shares), neighbor.inflow, neighbor.rise);
        const float grains = received.x + dose.x * received.z;
        const float inner = float(neighbor.inside);
        return Transport_balance{
            sum.gain + (received - sent),
            sum.crumbling + neighbor.outflow.x,
            sum.drop + inner * neighbor.outflow.z,
            sum.climb + neighbor.inflow.z,
            sum.bend + neighbor.bend,
            sum.power + inner * sent.y * neighbor.grade,
            sum.runoff + sent.y * neighbor.toward,
            sum.dissolved + beside(crusts).xy * safe_div(received.y, neighbor.held.z) - salts.xy * safe_div(sent.y, state.z),
            sum.matter + grains * float4(beside(matters).rgb, 1.0F)
        };
    });
    const auto control = [&](const auto image, const float4 absent) { return averaged(image, domain, shading::sample_position(pixel), float2(texture_extent(states)), absent); };
    const float travel = step_length(domain);
    const float limit = stable_share(domain);
    const float yielding = bed.yielding(control(hardness, float4(0.0F)).r);
    const float2 arriving = control(supply, float4(1.0F)).xy * arrivals.read(pixel).xy * float2(storm.rain, storm.fall);
    const float dusted = dose.x * travel * arriving.y;
    const float3 carried = state.yzw + exchange.gain + float3(dusted, arriving.x * travel, 0.0F);

    const float channeled = exchange.power > 0.0F ? metal::powr(exchange.power / storm.rain, bed.gathering / (1.0F + bed.gathering)) : 0.0F;
    const float missing = dose.x * (bed.capacity * exchange.power * channeled - carried.z);
    const float digging = limit * exchange.drop / ends;
    const float swept = metal::max(metal::min3(missing * run_share(bed.settling, travel), carried.x, digging), -limit * exchange.climb / ends);
    const float lifted = metal::max(swept, 0.0F);
    const float bared = metal::exp((swept - carried.x) / armoring);
    const float cut = metal::clamp((missing - lifted) * run_share(bed.abrasion * yielding, travel) * bared, 0.0F, metal::max(digging - lifted, 0.0F));
    const float beaten = dose.x * travel * bed.beating * arriving.x * yielding * bared;
    const float smoothed = metal::min(beaten * bed.rounding / (ends * domain.texel_size.x * domain.texel_size.y), limit / ends);
    const float worn = cut + metal::max(beaten - smoothed * exchange.bend, 0.0F);
    const float crumbled = yielding * limit * exchange.crumbling * metal::min(dose.x * travel, 1.0F);

    const float absorbed = run_share(bed.soaking * control(pores, float4(1.0F)).r, travel);
    const float left = metal::max(carried.y * (1.0F - absorbed) - bed.drying * travel, 0.0F);
    const float load = (carried.z + safe_div(swept + worn, dose.x)) * (1.0F - run_share(bed.shedding, travel));
    const float kept = metal::min(load, densest * left);
    ground.write(float4(state.x - worn - crumbled, carried.x - swept + crumbled + dose.x * (load - kept), left, kept), pixel);
    write_bound(runoff, float4(exchange.runoff, 0.0F, 1.0F), pixel);

    const float wet = metal::saturate(safe_div(carried.y, storm.rain * travel));
    const auto recolored = [&] {
        const float fresh = worn + crumbled;
        const float own = metal::max(carried.x + dose.x * carried.z - exchange.matter.a - dusted, 0.0F);
        const float3 sum = own * lying.rgb + exchange.matter.rgb + dusted * float3(storm.dust) + fresh * control(colors, float4(lying.rgb, 0.0F)).rgb;
        const float weight = own + exchange.matter.a + dusted + fresh;
        return float4(weight > FLT_MIN ? sum / weight : lying.rgb, lying.a + (1.0F - lying.a) * wet * absorbed);
    };
    const auto crusted = [&] {
        const float2 dissolved = metal::max(salts.xy + exchange.dissolved, 0.0F) + float2(bed.dissolving) * control(sources, float4(0.0F)).xy * (travel * wet);
        const float2 carrying = left > 0.0F ? dissolved * (1.0F - absorbed) * metal::exp(-float2(bed.fixing) * travel) : float2(0.0F);
        return float4(carrying, salts.zw + dose.y * (dissolved - carrying));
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
    constant float2& dose [[buffer(2)]]) {
    const uint2 pixel = grid_position();
    const float4 state = states.read(pixel);
    const float4 salts = read_or(crusts, pixel, float4(0.0F));
    ground.write(float4(state.x, state.y + dose.x * state.w, settings.storm.film * state.z, 0.0F), pixel);
    write_bound(crust, float4(salts.zw + dose.y * salts.xy, 0.0F, 0.0F), pixel);
}
