#include <metal_stdlib>

#include "domain.h"
#include "erosion.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "outlines.h"
#include "sky_view.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint stencil_width = 3U;
constexpr constant uint stencil_sides = stencil_width * stencil_width - 1U;
constexpr constant uint side_bits = 4U;
constexpr constant uint mirrored = 1U << 31U;
constexpr constant float ends = 2.0F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Chart_links {
    metal::texture2d<uint, metal::access::read> held;

    auto lies(const uint2 texel) const -> bool { return read_or(held, texel, uint4(1U)).x != 0U; }

    auto home(const uint2 texel) const -> uint2 {
        const uint place = metal::is_null_texture(held) ? 0U : held.read(texel).x;
        return place != 0U ? uint2((place - 1U) % held.get_width(), (place - 1U) / held.get_width()) : texel;
    }

    auto turned(const uint2 texel, const float2 there) const -> float2 {
        const auto across = [&] {
            const uint4 link = held.read(texel);
            return Chart_turn{metal::unpack_snorm2x16_to_float(link.z), (link.w & mirrored) != 0U ? -1.0F : 1.0F}.vector(there);
        };
        return metal::any(home(texel) != texel) ? across() : there;
    }
};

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

auto side_of(const uint index) -> int2 {
    const uint place = index + index / (stencil_width + 1U);
    return int2(uint2(place % stencil_width, place / stencil_width)) - 1;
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
auto fold_neighbors(const metal::texture2d<float, metal::access::read> states,
    const metal::texture2d<float, metal::access::read> stances,
    const Chart_links charts,
    const constant Relief_erosion& settings,
    const Relief_domain domain,
    const uint2 pixel,
    const State start,
    const Step step) -> State {
    const uint2 extent = texture_extent(states);
    const float2 size(domain.texel_size);
    const float3 center = layer_heights(settings, states.read(pixel));
    const float3 stance = stances.read(pixel).xyz;
    const bool2 closed = !wraps(domain, metal_wrap_mode_code_periodic) && !wraps(domain, metal_wrap_mode_code_black);
    const auto link_at = [&](const uint2 at) { return read_or(charts.held, at, uint4(1U, 0U, 0U, 0U)); };
    const uint4 own = link_at(pixel);
    return fold(Steps<stencil_sides>(own.x != 0U ? stencil_sides : 0U), start, [&](const uint index, const State held) {
        const int2 raw = int2(pixel) + side_of(index);
        const int2 beside = texel_index(domain, raw, extent);
        const bool kept = metal::all(beside >= 0);
        const uint4 link = kept ? link_at(uint2(beside)) : uint4(0U);
        const bool inside = link.x != 0U;
        const uint2 at = inside ? charts.home(uint2(beside)) : uint2(0U);
        const bool crosses = inside && metal::any(at != uint2(beside));
        const uint back = link.y >> (side_bits * (stencil_sides - 1U - index)) & ((1U << side_bits) - 1U);
        const bool parted = inside && (((link.w ^ own.w) & ~mirrored) != 0U || (crosses && back == 0U));
        const auto estimate_flux = [&] {
#pragma METAL fp math_mode(safe)
            const float2 reach = float2(side_of(index)) * size;
            const float2 onward = crosses ? -float2(side_of(back - 1U)) * size : reach;
            const float distance = 0.5F * (metal::length(reach) + metal::length(onward));
            const float width = safe_div(size.x * size.y, distance * distance);
            const float4 there = inside ? states.read(at) : float4(0.0F);
            const float3 heights = inside ? layer_heights(settings, there) : center.xxx;
            const float3 leaning = inside ? stances.read(at).xyz : stance;
            const float outward = 1.0F + metal::min(stance.z, 0.0F) + metal::min(leaning.z, 0.0F);
            const float3 drop = outward * (center - heights.yyz) + 0.5F * (metal::dot(reach, stance.xy) + metal::dot(onward, leaning.xy));
            const float3 threshold = distance * float3(settings.ground.strength, settings.ground.repose, 0.0F);
            return Neighbor_flux{
                at,
                inside,
                there,
                safe_normalize(reach),
                width * (heights.x - center.x),
                safe_div(metal::max(drop.z, 0.0F), distance),
                safe_div(metal::max(-drop.z, 0.0F), distance),
                width * metal::max(drop - threshold, 0.0F),
                width * metal::max(-drop - threshold, 0.0F)
            };
        };
        return parted || metal::any(closed && beside != raw) ? held : step(estimate_flux(), held);
    });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [CHARTS]

[[kernel]] void imaging_erosion_continued(device uint2* found [[buffer(0)]], const device imaging_continuation* rows [[buffer(1)]], constant uint4& sides [[buffer(2)]]) {
    const imaging_continuation row = rows[grid_position().x];
    const float2 scale = float2(sides.xy) / float2(sides.zw);
    const float2 at = shading::sample_position(uint2(row.at.x, row.at.y));
    const uint2 texel = uint2(at / scale);
    const float2 middle = shading::sample_position(texel) * scale;
    const float2 aside = middle - at;
    const float2 right(row.right);
    const float2 down(row.down);
    const int2 there = int2(metal::floor((float2(row.texel) + aside.x * right + aside.y * down) / scale));
    const Chart_turn turn = Chart_turn::of(right, down);
    const bool nearest = metal::all(uint2(middle) == uint2(at)) && metal::all(there >= 0 && there < int2(sides.zw));
    const auto goes_on = [&] {
        found[texel.y * sides.z + texel.x] = uint2((1U + uint(there.y) * sides.z + uint(there.x)) | (turn.hand < 0.0F ? mirrored : 0U), metal::pack_float_to_snorm2x16(turn.across));
    };
    nearest ? goes_on() : void();
}

[[kernel]] void imaging_erosion_links(
    metal::texture2d<uint, metal::access::write> output [[texture(0)]], metal::texture2d<uint, metal::access::read> charts [[texture(1)]], const device uint2* found [[buffer(0)]]) {
    const uint2 texel = grid_position();
    const uint2 extent = texture_extent(output);
    const auto place_of = [&](const uint2 at) { return at.y * extent.x + at.x; };
    const auto chart_at = [&](const uint2 at) { return charts.read(uint2(shading::sample_position(at) * float2(texture_extent(charts)) / float2(extent))).x & ~mirrored; };
    const auto beyond = [&](const uint2 at) { return found[place_of(at)].x & ~mirrored; };
    const auto owned = [&](const uint2 at) { return beyond(at) == 0U && chart_at(at) != 0U; };
    const auto beside = [&](const uint2 at, const uint index) {
        const int2 near = int2(at) + side_of(index);
        return metal::all(near >= 0 && near < int2(extent)) ? uint2(near) : at;
    };
    const auto way_to = [&](const uint2 from, const uint place) {
        const uint chart = chart_at(from);
        return fold(Steps<stencil_sides>(), 0U, [&](const uint index, const uint held) {
            const uint2 near = beside(from, index);
            return held == 0U && beyond(near) == place && chart_at(near) == chart ? index + 1U : held;
        });
    };
    const uint place = beyond(texel);
    const uint2 there = place != 0U ? uint2((place - 1U) % extent.x, (place - 1U) / extent.x) : texel;
    const bool crosses = place != 0U && owned(there);
    const auto back_to = [&](const uint index) {
        const uint2 near = beside(texel, index);
        const bool leads = owned(near) && chart_at(near) == chart_at(texel) && way_to(near, place) == stencil_sides - index;
        return leads ? way_to(there, 1U + place_of(near)) : 0U;
    };
    const uint sides = fold(Steps<stencil_sides>(crosses ? stencil_sides : 0U), 0U, [&](const uint index, const uint held) { return held | back_to(index) << (side_bits * index); });
    const uint chart = chart_at(texel);
    const uint2 link = found[place_of(texel)];
    output.write(uint4(crosses ? place : chart != 0U ? 1U + place_of(texel) : 0U, sides, link.y, chart | (link.x & mirrored)), texel);
}

// --- [ARRIVAL]

[[kernel]] void imaging_erosion_arrival(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> stances [[texture(1)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(2)]],
    metal::texture2d<float, metal::access::sample> sky [[texture(3)]],
    metal::texture2d<float, metal::access::sample> supply [[texture(4)]],
    metal::texture2d<float, metal::access::sample> facing [[texture(5)]],
    metal::texture2d<uint, metal::access::read> links [[texture(6)]],
    constant Relief_erosion& settings [[buffer(0)]],
    constant Relief_domain& stated [[buffer(1)]]) {
    constexpr float speedup = 16.0F;
    constexpr float bridged = 0.0027F;
    constexpr float clung = 0.5F;
    constexpr float widths = 10.0F;
    constexpr float level_ground = 0.05F;
    const Relief_domain domain = continued(stated);
    const imaging_erosion_storm storm = settings.storm;
    const uint2 texel = grid_position();
    const uint2 pixel = Chart_links{links}.home(texel);
    const float2 at = shading::sample_position(pixel);
    const float2 extent = float2(texture_extent(output));
    const float2 size = extent * float2(domain.texel_size);
    const float2 scale = float2(texture_extent(heights)) / extent;
    const Texture_level seen{heights, mip_level(heights, texture_extent(output))};
    const float height = seen.read(pixel).r;
    const auto sampled = [&](const float2 offset, const float level) { return domain_sample(heights, domain, (at + offset) * scale, level + float(seen.level)).r; };
    const auto horizon = [&](const float2 heading, const float radius, const float least) {
        const Relief_sky_view search{.radius = radius, .steps = 1U + uint(metal::ceil(metal::log2(metal::max(extent.x, extent.y))))};
        return metal::any(heading != 0.0F) ? horizon_slope(sampled, float2(domain.texel_size), search, height, safe_normalize(heading), least) : least;
    };

    // --- [STANCE]

    const float3 up(storm.up);
    const bool drawn = metal::any(up != 0.0F);
    const bool stands = !drawn && !metal::is_null_texture(facing);
    const float4 found = averaged(facing, domain, at, extent, float4(0.0F, 1.0F, 0.0F, 0.0F));
    const float3 stance = drawn ? safe_normalize(up) * float3(-1.0F, -1.0F, 1.0F) : found.xyz;
    const float steepness = metal::length(stance.xy);
    const float2 falling = safe_normalize(stance.xy);
    const float met = stands ? metal::max(storm.slant.y * stance.z + steepness, 0.0F) : 1.0F;
    const auto crossed = [&] { return safe_div(falling * (storm.slant.y * steepness - stance.z) + float2(falling.y, -falling.x) * storm.slant.x, float2(met)); };
    const float2 slant = stands ? crossed() : float2(storm.slant);

    // --- [WEATHER]

    const float whole = metal::max(size.x, size.y);
    const float2 slope = surface_slope(seen, domain, pixel);
    const float faced = metal::max(1.0F + metal::dot(slant, slope), 0.0F);
    const float shaded = smootherstep(1.0F - storm.scatter, 1.0F + storm.scatter, horizon(-slant, whole, 0.0F) * metal::length(slant));
    const float stilled = metal::saturate(safe_div(horizon(-float2(storm.push), whole, 0.0F), storm.wake));
    const float raised = (height - sampled(float2(0.0F), span_level(texels(domain, settings.ground.travel)))) / settings.ground.travel;
    const float2 supplied = averaged(supply, domain, at, extent, float4(1.0F)).xy;
    const float2 open(float(met > 0.0F) * (1.0F - shaded), met * averaged(sky, domain, at, extent, float4(1.0F)).a);
    const float4 arriving(supplied * faced * open + float2(found.a, 0.0F), (1.0F - stilled) * metal::max(1.0F + speedup * raised, 0.0F), 0.0F);

    // --- [OVERHANGS]

    const float under = -(stance.z + metal::dot(slope, stance.xy));
    const float hanging = under * metal::rsqrt(1.0F + metal::length_squared(slope)) > clung ? under * step_length(domain) : 0.0F;
    const bool caught = hanging > 0.0F && horizon(falling, widths * metal::max(settings.ground.scale, step_length(domain)), -INFINITY) > -level_ground;
    const float lies = float(Chart_links{links}.lies(texel));
    output.write(float4(arriving.xyz * lies, caught ? 1.0F : metal::exp(-hanging / bridged)), texel);
    stances.write(float4(stance, 0.0F), texel);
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
    metal::texture2d<uint, metal::access::read> links [[texture(9)]],
    constant Relief_erosion& settings [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const uint2 extent = texture_extent(ground);
    const float2 at = shading::sample_position(Chart_links{links}.home(pixel));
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
    metal::texture2d<uint, metal::access::read> links [[texture(5)]],
    constant Relief_erosion& settings [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]],
    constant float2& dose [[buffer(2)]]) {
    constexpr float steadying = 0.25F;
    const uint2 texel = grid_position();
    const uint2 pixel = Chart_links{links}.home(texel);
    const float4 state = states.read(pixel);
    const float length = step_length(domain);
    const float2 push(settings.storm.push);
    const float2 before = shading::sample_position(pixel) - safe_normalize(push) * length / float2(domain.texel_size);
    const float most = metal::length(push) * arrivals.read(pixel).b;
    const float carried = averaged(upwind, domain, before, float2(texture_extent(states)), float4(most)).r;
    const float limit = steadying * stable_share(domain) * settings.ground.repose * length;
    const float lifted = metal::clamp(dose.x * (most - carried) * run_share(settings.ground.settling, length), -limit, metal::min(limit, state.y));
    ground.write(state - float4(0.0F, lifted, 0.0F, 0.0F), texel);
    airborne.write(float4(carried + safe_div(lifted, dose.x)), texel);
}

// --- [WATER]

[[kernel]] void imaging_erosion_shares(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> states [[texture(1)]],
    metal::texture2d<float, metal::access::read> stances [[texture(2)]],
    metal::texture2d<uint, metal::access::read> links [[texture(3)]],
    constant Relief_erosion& settings [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]]) {
    const uint2 texel = grid_position();
    const Chart_links charts{links};
    const uint2 pixel = charts.home(texel);
    const float4 state = states.read(pixel);
    const float3 found = fold_neighbors(states, stances, charts, settings, domain, pixel, float3(0.0F), [&](const Neighbor_flux neighbor, const float3 sum) {
        return float3(sum.xy + float2(neighbor.outflow.y, neighbor.outflow.z * drawn(settings, neighbor.grade)), metal::max(sum.z, neighbor.grade));
    });
    const float steepest = float(half(found.z));
    const float2 leaving(found.x, safe_div(found.y, drawn(settings, steepest)));
    const float2 depth(state.y, settings.storm.film * state.z);
    const float2 rates = metal::min(safe_div(float2(stable_share(domain)), depth, float2(INFINITY)), safe_div(float2(1.0F), leaving));
    const float3 shares = state.yzw * rates.xyy * (1.0F - float(metal::numeric_limits<half>::epsilon())) - float(metal::numeric_limits<half>::denorm_min());
    output.write(float4(metal::max(shares, 0.0F), steepest), texel);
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
    metal::texture2d<float, metal::access::read> matters [[texture(9)]],
    metal::texture2d<float, metal::access::sample> colors [[texture(10)]],
    metal::texture2d<float, metal::access::read> crusts [[texture(11)]],
    metal::texture2d<float, metal::access::sample> sources [[texture(12)]],
    metal::texture2d<float, metal::access::read> stances [[texture(13)]],
    metal::texture2d<uint, metal::access::read> links [[texture(14)]],
    constant Relief_erosion& settings [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]],
    constant float2& dose [[buffer(2)]]) {
    constexpr float armoring = 0.0005F;
    constexpr float densest = 0.5F;
    constexpr float clinging = 5.0e-5F;
    const uint2 texel = grid_position();
    const Chart_links charts{links};
    const uint2 pixel = charts.home(texel);
    const imaging_erosion_storm storm = settings.storm;
    const imaging_erosion_ground bed = settings.ground;
    const float4 state = states.read(pixel);
    const float4 share = shares.read(pixel);
    const float4 arrival = arrivals.read(pixel);
    const float4 loose = read_or(matters, pixel, float4(0.0F));
    const float4 salts = read_or(crusts, pixel, float4(0.0F));
    const auto exchange = fold_neighbors(states, stances, charts, settings, domain, pixel, Transport_balance{}, [&](const Neighbor_flux neighbor, const Transport_balance sum) {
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
    const float2 arriving = arrival.xy * float2(storm.rain, storm.fall);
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
    const float lying = metal::max(carried.y * (1.0F - absorbed) - bed.drying * travel, 0.0F);
    const float left = lying - metal::fdim(lying, clinging / storm.film) * (1.0F - arrival.w);
    const float staying = safe_div(left, lying, 1.0F);
    const float upright = 1.0F - metal::max(stances.read(pixel).z, 0.0F);
    const float load = (carried.z + safe_div(swept + worn, dose.x)) * (staying * (1.0F - run_share(bed.shedding * upright, travel)));
    const float kept = metal::min(load, densest * left);
    ground.write(float4(state.x - worn - crumbled, carried.x - swept + crumbled + dose.x * (load - kept), left, kept), texel);
    write_bound(runoff, float4(charts.turned(texel, exchange.runoff), 0.0F, 1.0F), texel);

    const float wet = metal::saturate(safe_div(carried.y, storm.rain * travel));
    const auto recolored = [&] {
        const float fresh = worn + crumbled;
        const float own = metal::max(carried.x + dose.x * carried.z - exchange.matter.a - dusted, 0.0F);
        const float3 sum = own * loose.rgb + exchange.matter.rgb + dusted * float3(storm.dust) + fresh * control(colors, float4(loose.rgb, 0.0F)).rgb;
        const float weight = own + exchange.matter.a + dusted + fresh;
        return float4(weight > FLT_MIN ? sum / weight : loose.rgb, loose.a + (1.0F - loose.a) * wet * absorbed);
    };
    const auto crusted = [&] {
        const float2 dissolved = metal::max(salts.xy + exchange.dissolved, 0.0F) + float2(bed.dissolving) * control(sources, float4(0.0F)).xy * (travel * wet);
        const float2 hung = dissolved * staying;
        const float2 carrying = left > 0.0F ? hung * (1.0F - absorbed) * metal::exp(-float2(bed.fixing) * travel) : float2(0.0F);
        return float4(carrying, salts.zw + dose.y * (hung - carrying));
    };
    metal::is_null_texture(matter) ? void() : matter.write(recolored(), texel);
    metal::is_null_texture(crust) ? void() : crust.write(crusted(), texel);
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
