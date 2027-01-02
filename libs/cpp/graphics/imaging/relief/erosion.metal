#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"

#include "domain.h"
#include "erosion.h"
#include "padding.h"
#include "sky_view.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { plane_state, plane_matter, plane_crust, plane_stance, plane_share, plane_arrival, plane_wind, plane_brim, held_planes };

enum { plane_runoff = plane_stance, plane_airborne, made_planes };

constant bool crossings_stated [[function_constant(imaging_erosion_constant_crossings)]];
constant bool ending_stated [[function_constant(imaging_erosion_constant_ending)]];
constant bool arrivals_stated [[function_constant(imaging_erosion_constant_arrivals)]];

constant float brim_falling = -1.0F;
constant float brim_unmet = -2.0F;

constant imaging_relief_erosion* constant process [[buffer(0)]];
constant imaging_relief_domain* constant domain [[buffer(1)]];
constant float4* constant doses [[buffer(2)]];
const device uint* constant pasts [[buffer(3), function_constant(crossings_stated)]];
const device imaging_continuation* constant rows [[buffer(4), function_constant(crossings_stated)]];

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Chart_borders {
    metal::texture2d<uint, metal::access::read> charts;
    uint2 extent;

    MEANING("Middle of a texel of this level in halves of a texel of the picture") auto middle(const uint2 texel) const -> uint2 { return (2U * texel + 1U) * texture_extent(charts) / extent; }

    MEANING("One of the four texels of this level whose middles lie within its width of a row") auto beside(const uint2 entry) const -> uint2 {
        const uint2 whole = texture_extent(charts);
        const uint2 at(rows[entry.x].at.x, rows[entry.x].at.y);
        return ((2U * at + 1U) * extent + whole) / (2U * whole) - uint2(entry.y & 1U, entry.y >> 1U);
    }

    MEANING("Row that stands for a texel past a chart, counted from 1, the closest to its middle") auto row(const uint2 texel) const -> uint {
        return crossings_stated ? pasts[texel.y * extent.x + texel.x] : 0U;
    }

    auto chart(const uint2 texel) const -> uint {
        const uint past = row(texel);
        const auto site = [&] { return past != 0U ? uint2(rows[past - 1U].at.x, rows[past - 1U].at.y) : middle(texel) / 2U; };
        return metal::is_null_texture(charts) ? 1U : charts.read(site()).x;
    }

    auto covers(const uint2 texel) const -> bool { return metal::all(texel < extent) && (metal::is_null_texture(charts) || (row(texel) == 0U && charts.read(middle(texel) / 2U).x != 0U)); }

    MEANING("Where the surface goes on under a texel past a chart, in texels of this level, and the texel itself where a chart covers it") auto place(const uint2 texel) const -> imaging_continuation {
        const uint past = row(texel);
        const float2 center = graphics::shading::sample_position(texel);
        const auto carried = [&] {
            const imaging_continuation held = rows[past - 1U];
            const float2 scale = float2(texture_extent(charts)) / float2(extent);
            const float2 aside = center * scale - graphics::shading::sample_position(uint2(held.at.x, held.at.y));
            return with<&imaging_continuation::texel>(held, packed_float2((float2(held.texel) + aside.x * float2(held.right) + aside.y * float2(held.down)) / scale));
        };
        return past != 0U ? carried() : imaging_continuation{{texel.x, texel.y}, packed_float2(center), packed_float2(1.0F, 0.0F), packed_float2(0.0F, 1.0F)};
    }

    auto around(const uint2 texel) const -> Covered_texels {
        return Covered_texels::around(float2(place(texel).texel) - 0.5F, extent, [&](const uint2 at) { return covers(at); });
    }

    auto home(const uint2 texel) const -> uint2 {
        const Covered_texels there = row(texel) != 0U ? around(texel) : Covered_texels{};
        return there.total() > 0.0F ? there.closest() : texel;
    }
};

struct Layers {
    float4 state;
    float2 rim;
    float3 heights MEANING("Of the bed, of loose matter on it, and of water, which stands no lower than its way out");
    float brim MEANING("Height of the lowest way out of the hollow it lies in, that of the ground where water runs off or no way out is known");
    float lip MEANING("The same as far as it was followed, still falling where no way out was seen to its end");
    float peak MEANING("Highest point of the ground on that way, which a finer level starts from");
    bool ponds MEANING("Water there gets out at that height, however thin a film would carry it");

    auto hollow() const -> float { return brim - heights.y; }
};

struct Leaving {
    float2 flux MEANING("Loose matter and water that the neighbors take, for each unit of a share");
    float steepest;
    float spill;
    float peak;
};

struct Neighbor {
    uint2 at;
    bool inside;
    float ratio MEANING("Width of its texels over the own ones");
    float2 reach MEANING("Way to it over the width of an own texel");
    float grade;
    float bend;
    float3 outflow MEANING("Bed, loose matter and water falling toward the neighbor, weighted by the width of the passage over its length");
    float3 inflow;
    float3 depths;
    float rising;
    float spill MEANING("Height own water gets out at by that way");
    float peak MEANING("Highest point of the ground on it");
};

struct Exchange {
    imaging_relief_crossing gain;
    float4 stands MEANING("Meters over the neighbors: past the slope bed bears, of water over lower water, of higher water over it, and of their bed over the own one");
    float3 runoff MEANING("Water that leaves to the right and down, and the power it has");
};

struct Level {
    metal::array<metal::texture2d<float, metal::access::read>, held_planes> held;
    Chart_borders borders;

    auto layers(uint2 at) const -> Layers;

    template <typename State, typename Step>
    [[gnu::always_inline]] auto fold_neighbors(uint2 pixel, const Layers& center, State start, Step step) const -> State;

    MEANING("Covered texels that take what runs off a chart into this texel past it, as far in as a step of the next chart reaches, less what four texels smear") auto landing(
        uint2 pixel, Covered_texels under) const -> metal::array<Covered_texels, 2>;

    auto exchanged(uint2 pixel, const Layers& center, imaging_relief_crossing arrived) const -> Exchange;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto step_length() -> float { return metal::sqrt(domain->texel_size.x * domain->texel_size.y); }

auto stable_share() -> float {
    constexpr float coupling = 6.0F;
    const float ratio = safe_div(domain->texel_size.x, domain->texel_size.y);
    return 1.0F / (1.0F + coupling * metal::max(ratio, safe_div(1.0F, ratio)));
}

auto run_share(const float rate, const float length) -> float { return -expm1(-rate * length); }

auto drawn(const float grade) -> float { return grade > 0.0F ? metal::powr(grade, process->ground.gathering) : 0.0F; }

auto flow(const float3 across, const float grade) -> float2 { return float2(across.y, across.z * drawn(grade)); }

MEANING("How far the level of a pond rises over a way, by which its water finds out") auto leaning(const float way) -> float {
    constexpr float slope = 0.001F;
    return slope * way;
}

MEANING("Fall of a level in one step past what a wearing rim and rounding account for") auto lasting_fall(const float height) -> float {
    return leaning(4.0F * step_length()) + 4.0F * FLT_EPSILON * metal::abs(height);
}

MEANING("How fast rain meets a face, then depth over that on open ground, including storms that come from behind") auto landed(const float3 stance) -> float2 {
    const float slant = process->storm.slant.y;
    const float2 depth = metal::max(slant * stance.z + metal::length(stance.xy) * float2(1.0F, -1.0F), 0.0F);
    return float2(depth.x, slant > 0.0F ? metal::mix(depth.x, depth.y, process->storm.behind) / slant : float(depth.x > 0.0F));
}

auto continued() -> imaging_relief_domain {
    const auto kept = [](const shading_texture_wrap wrap) { return wrap == shading_texture_wrap_transparent_black ? shading_texture_wrap_clamp : wrap; };
    return {domain->texel_size, kept(domain->across), kept(domain->down)};
}

auto averaged(const metal::texture2d<float, metal::access::sample> image, const float2 place, const uint2 extent, const float4 absent) -> float4 {
    const auto held = [&] {
        const float2 scale = float2(texture_extent(image)) / float2(extent);
        return domain_sample(image, continued(), place * scale, span_level(metal::max(scale.x, scale.y)));
    };
    return metal::is_null_texture(image) ? absent : held();
}

inline auto Level::layers(const uint2 at) const -> Layers {
#pragma METAL fp math_mode(safe)
    const float4 state = held[plane_state].read(at);
    const float2 rim = held[plane_brim].read(at).xy;
    const float3 heights = state.x + float3(0.0F, state.y, state.y + process->storm.film * state.z);
    const float lip = metal::max(rim.x, heights.y);
    const float brim = rim.y < 0.0F ? heights.y : lip;
    return {.state = state, .rim = rim, .heights = float3(heights.xy, metal::max(heights.z, brim)), .brim = brim, .lip = lip, .peak = lip + metal::max(rim.y, 0.0F), .ponds = brim > heights.z};
}

template <typename State, typename Step>
[[gnu::always_inline]] inline auto Level::fold_neighbors(const uint2 pixel, const Layers& center, const State start, const Step step) const -> State {
    constexpr float steepest_floor = 0.25F;
    const float4 stance = held[plane_stance].read(pixel);
    const float2 size(domain->texel_size);
    const bool2 closed = !wraps(*domain, shading_texture_wrap_periodic) && !wraps(*domain, shading_texture_wrap_transparent_black);
    const uint own = borders.chart(pixel);
    return fold(Steps<8U>(own != 0U ? 8U : 0U), start, [&](const uint neighbor, const State before) {
        const uint index = neighbor + uint(neighbor >= 4U);
        const int2 offset = int2(uint2(index % 3U, index / 3U)) - 1;
        const int2 beside = texel_index(*domain, int2(pixel) + offset, borders.extent);
        const uint2 at = uint2(metal::max(beside, 0));
        const uint chart = metal::all(beside >= 0) ? borders.chart(at) : 0U;
        const auto met = [&] {
#pragma METAL fp math_mode(safe)
            const bool inside = chart != 0U;
            const float4 beyond = inside ? held[plane_stance].read(at) : stance;
            const float bed = center.heights.x;
            const Layers other = inside ? layers(at) : Layers{.state = {}, .rim = {}, .heights = float3(bed), .brim = bed, .lip = bed, .peak = bed, .ponds = false};
            const float2 across = float2(offset) * size;
            const float2 reach = across * (0.5F * (stance.w + beyond.w));
            const float distance = metal::length(reach);
            const float width = safe_div(size.x * size.y, metal::length_squared(across));
            const float pulled = 0.5F * metal::dot(reach, stance.xy + beyond.xy);
            const float upward = 0.5F * (stance.z + beyond.z);
            const float3 drop = (1.0F + metal::min(stance.z, 0.0F) + metal::min(beyond.z, 0.0F)) * (center.heights - other.heights.yyz) + pulled;
            const float level_drop = upward * (center.brim - other.brim) + pulled;
            const float falls = center.ponds ? level_drop : drop.z;
            const float rises = other.ponds ? -level_drop : -drop.z;
            const float3 threshold = distance * float3(process->ground.strength, process->ground.repose, 0.0F);
            const auto over = [&](const float height) { return upward > steepest_floor ? height - pulled / upward : -INFINITY; };
            return Neighbor{
                .at = at,
                .inside = inside,
                .ratio = beyond.w / stance.w,
                .reach = reach / (stance.w * step_length()),
                .grade = safe_div(falls, distance),
                .bend = width * (other.heights.x - bed),
                .outflow = width * metal::max(float3(drop.xy, falls) - threshold, 0.0F),
                .inflow = width * metal::max(float3(-drop.xy, rises) - threshold, 0.0F),
                .depths = other.state.yzw,
                .rising = safe_div(rises, distance),
                .spill = over(other.lip + leaning(distance)),
                .peak = over(other.peak),
            };
        };
        const bool open = !metal::any(closed && beside != int2(pixel) + offset);
        return open && (chart == own || chart == 0U) ? step(met(), before) : before;
    });
}

inline auto Level::landing(const uint2 pixel, const Covered_texels under) const -> metal::array<Covered_texels, 2> {
    constexpr float smeared = 0.25F;
    const imaging_continuation there = borders.place(pixel);
    const uint next = borders.chart(under.closest());
    const float2 toward =
        fold_neighbors(pixel, layers(pixel), float2(0.0F), [&](const Neighbor& neighbor, const float2 sum) { return borders.covers(neighbor.at) ? sum + safe_normalize(neighbor.reach) : sum; });
    const float2 back = safe_normalize(toward) * step_length() / float2(domain->texel_size);
    const auto met = [&](const float way, const float aside) {
        const float2 off = back * way + float2(-back.y, back.x) * aside;
        const float2 point = float2(there.texel) - 0.5F + off.x * float2(there.right) + off.y * float2(there.down);
        return Covered_texels::around(point, borders.extent, [&](const uint2 at) { return borders.covers(at) && borders.chart(at) == next; });
    };
    const float border = fold(Steps<4U>(), 0.0F, [&](const uint index, const float before) {
        const float way = 0.25F * float(index + 1U);
        return met(way, 0.0F).total() >= 0.5F ? way : before;
    });
    const float ratio = held[plane_stance].read(under.closest()).w / held[plane_stance].read(pixel).w;
    const float pulled = border * metal::saturate(1.0F + smeared - ratio);
    const metal::array<Covered_texels, 2> spread{{met(pulled, -smeared), met(pulled, smeared)}};
    return spread[0].total() + spread[1].total() > 0.0F ? spread : metal::array<Covered_texels, 2>{{under, under}};
}

inline auto Level::exchanged(const uint2 pixel, const Layers& center, const imaging_relief_crossing arrived) const -> Exchange {
    const float2 whole = held[plane_share].read(pixel).xy;
    const float2 salts = read_or(held[plane_crust], pixel, float4(0.0F)).xy;
    const float dose = doses->x / held[plane_stance].read(pixel).w;
    return fold_neighbors(pixel, center, Exchange{arrived, float4(0.0F), float3(0.0F)}, [&](const Neighbor& neighbor, const Exchange sum) {
        const auto beside = [&](const uint plane) { return neighbor.inside ? read_or(held[plane], neighbor.at, float4(0.0F)) : float4(0.0F); };
        const float inner = float(neighbor.inside);
        const float2 leaving = safe_div(flow(neighbor.outflow, neighbor.grade), whole);
        const float2 entering = safe_div(flow(neighbor.inflow, neighbor.rising), beside(plane_share).xy) * neighbor.ratio;
        const float3 sent = center.state.yzw * leaving.xyy;
        const float3 received = neighbor.depths * entering.xyy * float3(neighbor.ratio, 1.0F, 1.0F);
        const float4 grains = float4(sum.gain.matter) + (received.x + dose * received.z) * float4(beside(plane_matter).rgb, 1.0F);
        const float2 dissolved = beside(plane_crust).xy * entering.y - salts * leaving.y;
        return Exchange{
            {packed_float4(grains), packed_float3(float3(sum.gain.depths) + (received - sent)), packed_float2(float2(sum.gain.dissolved) + dissolved)},
            sum.stands + float4(neighbor.outflow.x, inner * neighbor.outflow.z, neighbor.inflow.z, neighbor.bend),
            sum.runoff + sent.y * float3(neighbor.reach, inner * neighbor.grade)
        };
    });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [CHARTS]

[[kernel]] void imaging_erosion_pasts(metal::texture2d<uint, metal::access::read> charts [[texture(0)]],
    device metal::atomic_uint* nearness [[buffer(5)]],
    constant uint2& extent [[buffer(6)]],
    device metal::atomic_uint* found [[buffer(7)]]) {
    const uint2 entry = grid_position();
    const Chart_borders borders{charts, extent};
    const uint2 texel = borders.beside(entry);
    const auto claimed = [&] {
        const uint2 middle = borders.middle(texel);
        const uint2 at(rows[entry.x].at.x, rows[entry.x].at.y);
        const uint2 away = metal::absdiff(middle, 2U * at + 1U);
        const uint near = ~(away.x * away.x + away.y * away.y);
        const uint place = texel.y * extent.x + texel.x;
        const auto named = [&] {
            const bool nearest = metal::atomic_load_explicit(&nearness[place], metal::memory_order_relaxed) == near;
            nearest ? void(metal::atomic_fetch_max_explicit(&found[place], 1U + entry.x, metal::memory_order_relaxed)) : void();
        };
        const bool open = metal::all(middle / 2U == at) || charts.read(middle / 2U).x == 0U;
        !open ? void() : found != nullptr ? named() : void(metal::atomic_fetch_max_explicit(&nearness[place], near, metal::memory_order_relaxed));
    };
    metal::all(texel < extent) ? claimed() : void();
}

[[kernel]] void imaging_erosion_crossed(metal::array<metal::texture2d<float, metal::access::read>, held_planes> held [[texture(0)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(8)]],
    device metal::atomic_float* arrived [[buffer(5)]]) {
    constexpr uint lanes = uint(sizeof(imaging_relief_crossing) / sizeof(float));
    constexpr uint volumes = uint(__builtin_offsetof(imaging_relief_crossing, depths) / sizeof(float)) + 1U;
    const uint2 entry = grid_position();
    const Chart_borders borders{charts, texture_extent(held[plane_state])};
    const uint2 pixel = borders.beside(entry);
    const bool stands_for = metal::all(pixel < borders.extent) && borders.row(pixel) == 1U + entry.x;
    const Level level{held, borders};
    const Covered_texels under = stands_for ? borders.around(pixel) : Covered_texels{};
    const auto there = under.total() > 0.0F ? level.landing(pixel, under) : metal::array<Covered_texels, 2>{};
    const float whole = there[0].total() + there[1].total();
    const imaging_relief_crossing gain = whole > 0.0F ? level.exchanged(pixel, level.layers(pixel), {}).gain : imaging_relief_crossing{};
    each(Steps<8U>(whole > 0.0F ? 8U : 0U), [&](const uint index) {
        const uint corner = index % 4U;
        const Covered_texels beside = there[index / 4U];
        const float part = beside.weights()[corner];
        const auto landed = [&] {
            const uint2 at = uint2(beside.corner(int(corner)));
            const float ratio = held[plane_stance].read(pixel).w / held[plane_stance].read(at).w;
            const float share = part / whole * ratio;
            const ulong first = ulong(at.y * borders.extent.x + at.x) * lanes;
            each(Steps<lanes>(), [&](const uint lane) {
                const float brought = share * (lane < volumes ? ratio : 1.0F) * reinterpret_cast<const thread float*>(&gain)[lane];
                metal::atomic_fetch_add_explicit(&arrived[first + lane], brought, metal::memory_order_relaxed);
            });
        };
        part > 0.0F ? landed() : void();
    });
}

// --- [INITIALIZATION]

[[kernel]] void imaging_erosion_arrival(metal::texture2d<float, metal::access::write> stances [[texture(0)]],
    metal::texture2d<float, metal::access::write> arrivals [[texture(1)]],
    metal::texture2d<float, metal::access::write> winds [[texture(2)]],
    metal::texture2d<float, metal::access::read> positions [[texture(3)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(4)]],
    metal::array<metal::texture2d<float, metal::access::sample>, imaging_erosion_role_positions> given [[texture(5)]]) {
    constexpr float speedup = 16.0F;
    constexpr float capillary = 0.0027F;
    const imaging_erosion_storm storm = process->storm;
    const uint2 pixel = grid_position();
    const uint2 extent = texture_extent(stances);
    const float2 size(domain->texel_size);
    const float2 whole = float2(extent) * size;
    const auto heights = given[imaging_erosion_role_levels];
    const float2 scale = float2(texture_extent(heights)) / float2(extent);
    const Texture_level seen{heights, uint(metal::rint(span_level(scale.x)))};
    const float height = seen.read(pixel).r;
    const float2 slope = surface_slope(seen, continued(), pixel, height);
    const Texture_level finer{heights, metal::subsat(seen.level, 1U)};
    const float2 ratio = float2(texture_extent(finer)) / float2(extent);
    const auto highest = [&](const uint2 at, const float, const float found) { return metal::max(found, finer.read(at).r); };
    const float peak = seen.level > 0U ? fold_footprint(Footprint(graphics::shading::sample_position(pixel) * ratio, ratio), texture_extent(finer), height, highest) : height;
    const auto sampled = [&](const float2 offset, const float level) {
        return domain_sample(heights, continued(), (graphics::shading::sample_position(pixel) + offset) * scale, level + float(seen.level)).r;
    };
    const auto horizon = [&](const float2 heading, const float radius, const float from, const float least) {
        const imaging_relief_sky_view search{.radius = radius, .steps = 1U + uint(metal::ceil(metal::log2(float(metal::max(extent.x, extent.y)))))};
        return metal::any(heading != 0.0F) ? horizon_slope(sampled, size, search, from, safe_normalize(heading), least) : least;
    };

    const Chart_borders borders{charts, extent};
    const imaging_continuation place = borders.place(pixel);
    const auto control = [&](const imaging_erosion_role role, const float4 absent) { return averaged(given[role], float2(place.texel), extent, absent); };
    const bool flat = metal::any(float3(storm.up) != 0.0F);
    const bool stands = !flat && !metal::is_null_texture(given[imaging_erosion_role_facing]);
    const float4 found = control(imaging_erosion_role_facing, float4(0.0F, 1.0F, 0.0F, 0.0F));
    const float3 stance = flat ? safe_normalize(float3(storm.up)) * float3(-1.0F, -1.0F, 1.0F) : found.xyz;
    const bool meshed = !metal::is_null_texture(positions);
    const float2 finest = meshed ? whole / float2(texture_extent(positions)) : size;
    const Surface_location located = !meshed ? Surface_location{} : surface_steps(positions, charts, uint2(float2(place.texel) * size / finest));
    const float area = metal::length(metal::cross(located.dx, located.dy)) / (finest.x * finest.y);
    const float stretch = metal::sqrt((area > 0.0F ? area : 1.0F) * metal::abs(wedge(float2(place.right), float2(place.down))));
    stances.write(float4(Chart_turn::of(float2(place.right), float2(place.down)).vector(stance.xy), stance.z, stretch), pixel);

    const float steepness = metal::length(stance.xy);
    const float2 falling = safe_normalize(stance.xy);
    const float2 rain = stands ? landed(stance) : float2(1.0F);
    const auto crossing = [&] { return safe_div(falling * (storm.slant.y * steepness - stance.z) + float2(falling.y, -falling.x) * storm.slant.x, float2(rain.x)); };
    const auto blowing = [&] {
        const metal::float3x3 axes = surface_axes(located);
        const float3 above = axes * (stance * float3(-1.0F, -1.0F, 1.0F));
        const float3 right = safe_normalize(float3(1.0F, 0.0F, 0.0F) - above * above.x);
        return ((storm.push.x * right + storm.push.y * metal::cross(right, above)) * axes).xy;
    };
    const float2 slant = stands ? crossing() : float2(storm.slant);
    const float2 push = stands && area > 0.0F ? blowing() : float2(storm.push);
    const float shaded = smootherstep(1.0F - storm.scatter, 1.0F + storm.scatter, horizon(-slant, metal::max(whole.x, whole.y), height, 0.0F) * metal::length(slant));
    const float stilled = metal::saturate(safe_div(horizon(-push, metal::max(whole.x, whole.y), height, 0.0F), storm.wake));
    const float raised = (height - sampled(float2(0.0F), span_level(process->ground.travel / step_length()))) / process->ground.travel;
    const float2 open = rain.yx * float2(1.0F - shaded, control(imaging_erosion_role_sky, float4(1.0F)).a);
    const float2 arriving = control(imaging_erosion_role_supply, float4(1.0F)).xy * open * metal::max(1.0F + metal::dot(slant, slope), 0.0F) + float2(found.a, 0.0F);
    write_bound(winds, float4(safe_normalize(push), metal::length(push) * (1.0F - stilled) * metal::max(1.0F + speedup * raised, 0.0F), 0.0F), pixel);
    const float under = -(stance.z + metal::dot(slope, stance.xy)) * metal::rsqrt(1.0F + metal::length_squared(slope));
    const auto caught = [&] { return horizon(falling, 10.0F * metal::max(process->ground.scale, step_length()), height - capillary, -INFINITY) > safe_div(-stance.z, steepness, INFINITY); };
    const auto clinging = [&] { return metal::max(process->ground.clinging, 1.85F * capillary * metal::sqrt(1.0F - under * under) / metal::powr(under, 1.5F)); };
    arrivals.write(float4(arriving * float(borders.chart(pixel) != 0U), under > 0.0F && !caught() ? safe_div(clinging(), storm.film, INFINITY) : INFINITY, peak - height), pixel);
}

[[kernel]] void imaging_erosion_begin(metal::array<metal::texture2d<float, metal::access::write>, plane_runoff> made [[texture(0)]],
    metal::texture2d<float, metal::access::write> brims [[texture(3)]],
    metal::texture2d<float, metal::access::write> runoff [[texture(4)]],
    metal::texture2d<float, metal::access::sample> coarse [[texture(5)]],
    metal::texture2d<float, metal::access::sample> coarse_matter [[texture(6)]],
    metal::texture2d<float, metal::access::sample> coarse_brim [[texture(7)]],
    metal::texture2d<float, metal::access::sample> coarse_crust [[texture(8)]],
    metal::texture2d<float, metal::access::sample> coarse_runoff [[texture(9)]],
    metal::array<metal::texture2d<float, metal::access::sample>, imaging_erosion_role_positions> given [[texture(10)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(21)]]) {
    constexpr float deepest = 0.25F;
    constexpr float spare = 0.05F;
    const uint2 pixel = grid_position();
    const uint2 extent = texture_extent(made[plane_state]);
    const uint2 size = metal::is_null_texture(coarse) ? extent : texture_extent(coarse);
    const float2 at(Chart_borders{charts, extent}.place(pixel).texel);
    const auto before = [&](const float2 place, const uint2 across) {
        const float lying = averaged(given[imaging_erosion_role_loose], place, across, float4(0.0F)).r;
        return float4(averaged(given[imaging_erosion_role_levels], place, across, float4(0.0F)).r - lying, lying, 0.0F, 0.0F);
    };
    const auto change = [&](const float2 place, const float weight) { return weight * (domain_sample(coarse, continued(), place, 0.0F) - before(place, size)); };
    const float2 grid = at * float2(size) / float2(extent) - 0.5F;
    const float4 changed = metal::is_null_texture(coarse) ? float4(0.0F) : cubic_bspline_taps(change, grid, bool2(true));
    const float4 state = before(at, extent) + changed;
    const float4 grains(
        averaged(given[imaging_erosion_role_grains], at, extent, float4(float3(process->storm.dust), 0.0F)).rgb, averaged(given[imaging_erosion_role_damp], at, extent, float4(0.0F)).r);
    made[plane_state].write(float4(state.x + metal::min(state.y, 0.0F), metal::max(state.yzw, 0.0F)), pixel);
    write_bound(made[plane_matter], averaged(coarse_matter, at, extent, grains), pixel);
    const auto flooded = [&] {
        const auto heights = given[imaging_erosion_role_levels];
        const float2 scale = float2(texture_extent(heights)) / float2(extent);
        return domain_sample(heights, continued(), at * scale, span_level(scale.x * process->ground.travel / step_length())).r + deepest * process->ground.travel;
    };
    const auto known = [&] {
        const float2 corner = metal::floor(at * float2(size) / float2(extent) - 0.5F) + 0.5F;
        return fold(Steps<4U>(), -INFINITY, [&](const uint index, const float found) {
            const float2 rim = domain_sample(coarse_brim, continued(), corner + float2(uint2(index & 1U, index >> 1U)), 0.0F).xy;
            return metal::max(found, rim.x + metal::max(rim.y, 0.0F));
        });
    };
    const auto started = [&] {
        const float highest = metal::is_null_texture(coarse_brim) ? flooded() : known();
        const float over = highest + spare * step_length() + lasting_fall(highest);
        brims.write(float4(metal::max(over, state.x + state.y), brim_unmet, 0.0F, 0.0F), pixel);
    };
    metal::is_null_texture(brims) ? void() : started();
    const auto dried = [&](const float2 place, const float weight) { return weight * domain_sample(coarse_crust, continued(), place, 0.0F); };
    write_bound(made[plane_crust], metal::is_null_texture(coarse_crust) ? float4(0.0F) : cubic_bspline_taps(dried, grid, bool2(true)), pixel);
    write_bound(runoff, averaged(coarse_runoff, at, extent, float4(0.0F)), pixel);
}

// --- [WATER]

[[kernel]] void imaging_erosion_shares(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> brims [[texture(1)]],
    metal::array<metal::texture2d<float, metal::access::read>, held_planes> held [[texture(2)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(10)]],
    device imaging_relief_crossing* arrived [[buffer(5), function_constant(arrivals_stated)]]) {
    const uint2 pixel = grid_position();
    const Level level{held, {charts, texture_extent(held[plane_state])}};
    const bool flowing = !metal::is_null_texture(output);
    const Layers own = level.layers(pixel);
    const Leaving found = level.fold_neighbors(pixel, own, Leaving{float2(0.0F), 0.0F, INFINITY, -INFINITY}, [&](const Neighbor& neighbor, const Leaving sum) {
        return Leaving{
            .flux = flowing ? sum.flux + flow(neighbor.outflow, neighbor.grade) : sum.flux,
            .steepest = metal::max(sum.steepest, neighbor.grade),
            .spill = metal::min(sum.spill, neighbor.spill),
            .peak = neighbor.spill < sum.spill ? neighbor.peak : sum.peak,
        };
    });
    const bool covered = level.borders.covers(pixel);
    const auto outflow = [&] {
        const float2 depth(own.state.y, own.ponds ? 0.0F : process->storm.film * own.state.z * drawn(found.steepest));
        return metal::max(found.flux, depth / stable_share());
    };
    flowing ? output.write(float4(covered ? outflow() : float2(0.0F), 0.0F, 0.0F), pixel) : void();
    const float2 rim = covered ? own.rim : held[plane_brim].read(level.borders.home(pixel)).xy;
    const float lowered = metal::max(own.heights.y, metal::min(found.spill, rim.x + leaning(step_length())));
    const auto followed = [&] {
        const float peak = metal::max(own.heights.y + held[plane_arrival].read(pixel).w, found.peak);
        const bool unmet = rim.y == brim_unmet && lowered > own.heights.y;
        return lowered < rim.x - lasting_fall(rim.x) ? brim_falling : unmet ? brim_unmet : metal::max(peak - lowered, 0.0F);
    };
    write_bound(brims, float4(covered ? float2(lowered, followed()) : rim, 0.0F, 0.0F), pixel);
    arrivals_stated ? void(arrived[pixel.y * level.borders.extent.x + pixel.x] = imaging_relief_crossing{}) : void();
}

[[kernel]] void imaging_erosion_step(metal::array<metal::texture2d<float, metal::access::write>, made_planes> made [[texture(0)]],
    metal::array<metal::texture2d<float, metal::access::read>, held_planes> held [[texture(5)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(13)]],
    metal::texture2d<float, metal::access::sample> upwind [[texture(14)]],
    metal::array<metal::texture2d<float, metal::access::sample>, imaging_erosion_role_positions> given [[texture(15)]],
    const device imaging_relief_crossing* arrived [[buffer(5), function_constant(arrivals_stated)]]) {
    constexpr float armoring = 0.0005F;
    constexpr float densest = 0.5F;
    const uint2 texel = grid_position();
    const Level level{held, {charts, texture_extent(held[plane_state])}};
    const uint2 pixel = level.borders.home(texel);
    const imaging_erosion_storm storm = process->storm;
    const imaging_erosion_ground bed = process->ground;
    const Layers center = level.layers(pixel);
    const float4 state = center.state;
    const float4 stance = held[plane_stance].read(pixel);
    const float4 arrival = held[plane_arrival].read(pixel);
    const float4 loose = read_or(held[plane_matter], pixel, float4(0.0F));
    const float4 salts = read_or(held[plane_crust], pixel, float4(0.0F));
    const Exchange exchange = level.exchanged(pixel, center, arrivals_stated ? arrived[pixel.y * level.borders.extent.x + pixel.x] : imaging_relief_crossing{});
    const auto control = [&](const imaging_erosion_role role, const float4 absent) { return averaged(given[role], graphics::shading::sample_position(pixel), level.borders.extent, absent); };
    const float2 dose = doses->xy / stance.w;
    const float travel = step_length() * stance.w;
    const float limit = 0.5F * stable_share();
    const float struck = dose.x * travel;
    const float yielding = bed.yielding(control(imaging_erosion_role_hardness, float4(0.0F)).r);
    const bool stands = metal::all(float3(storm.up) == 0.0F) && !metal::is_null_texture(given[imaging_erosion_role_facing]);
    const float fallen = storm.rain * (stands ? landed(stance.z < 0.0F ? float3(0.0F, 1.0F, 0.0F) : stance.xyz).y : 1.0F);
    const float2 arriving = storm.storms > 0.0F ? arrival.xy * float2(storm.rain, storm.fall) : float2(0.0F);
    const float dusted = struck * arriving.y;
    const float3 brought = state.yzw + float3(exchange.gain.depths) + float3(dusted, arriving.x * travel, 0.0F);

    const float3 wind = read_or(held[plane_wind], pixel, float4(0.0F)).xyz;
    const imaging_continuation place = level.borders.place(texel);
    const float2 before = float2(place.texel) - wind.xy * step_length() / float2(domain->texel_size);
    const float airborne = averaged(upwind, before, level.borders.extent, float4(0.0F)).r;
    const float steady = 0.5F * limit * bed.repose * travel;
    const float blown =
        metal::is_null_texture(made[plane_airborne]) ? -dose.x * airborne : metal::clamp(dose.x * (wind.z - airborne) * run_share(bed.settling, travel), -steady, metal::min(steady, brought.x));
    const float3 carried = brought - float3(blown, 0.0F, 0.0F);
    const float channeled = exchange.runoff.z > 0.0F ? metal::powr(safe_div(exchange.runoff.z, fallen), bed.gathering / (1.0F + bed.gathering)) : 0.0F;
    const float suspended = dose.x * carried.z;
    const float missing = dose.x * bed.capacity * exchange.runoff.z * channeled - suspended;
    const float digging = limit * exchange.stands.y;
    const float hollow = center.hollow();
    const float laid = metal::max3(limit * exchange.stands.z, storm.film * carried.y, hollow);
    const float swept = metal::clamp(missing * run_share(bed.settling, travel), -metal::min(laid, suspended), metal::min(carried.x, digging));
    const float lifted = metal::max(swept, 0.0F);
    const float bared = metal::exp((swept - carried.x) / armoring);
    const float cut = metal::clamp((missing - lifted) * run_share(bed.abrasion * yielding, travel) * bared, 0.0F, metal::max(digging - lifted, 0.0F));
    const float beaten = struck * bed.beating * arriving.x * yielding * bared;
    const float worn = cut + metal::max(beaten - metal::min(beaten * bed.rounding / (2.0F * travel * travel), limit) * exchange.stands.w, 0.0F);
    const float crumbled = yielding * 2.0F * limit * exchange.stands.x * metal::min(struck, 1.0F);

    const float wet = metal::saturate(safe_div(carried.y, fallen * travel));
    const float absorbed = run_share(bed.soaking * control(imaging_erosion_role_pores, float4(1.0F)).r, travel);
    const float running = metal::max(carried.y * (1.0F - absorbed) - bed.drying * travel, 0.0F);
    const float standing = metal::min(hollow * travel, running);
    const float lying = running - standing;
    const float passing = safe_div(lying, running, 1.0F);
    const float left = metal::min(lying, arrival.z);
    const float staying = safe_div(left, lying, 1.0F);
    const float load = (suspended + swept + worn) * staying * metal::exp(-bed.shedding * (1.0F - metal::max(stance.z, 0.0F)) * travel);
    const float kept = metal::min(load * passing, densest * left * dose.x);
    const float bedded = (carried.x - swept) + crumbled + (load - kept);
    const auto recolored = [&] {
        const float own = metal::max(carried.x + suspended - exchange.gain.matter.w - dusted, 0.0F);
        const float4 worn_off = (worn + crumbled) * float4(control(imaging_erosion_role_bed, float4(loose.rgb, 0.0F)).rgb, 1.0F);
        const float4 sum = own * float4(loose.rgb, 1.0F) + float4(exchange.gain.matter) + dusted * float4(float3(storm.dust), 1.0F) + worn_off;
        return float4(sum.a > FLT_MIN ? sum.rgb / sum.a : loose.rgb, loose.a + (1.0F - loose.a) * wet * absorbed);
    };
    const auto crusted = [&] {
        const float2 reach = doses->zw;
        const bool2 coverage = reach > 0.0F;
        const float2 supply = metal::select(float2(bed.dissolving) * storm.storms, float2(1.0F), coverage) * wet;
        const float share = dose.y * travel;
        const float2 taken = metal::min(supply, safe_div(salts.zw, float2(share))) * float2(bed.redissolving);
        const float2 dissolved = (supply * control(imaging_erosion_role_sources, float4(0.0F)).xy + taken) * travel;
        const float2 hung = (metal::max(salts.xy + float2(exchange.gain.dissolved), 0.0F) + dissolved) * staying;
        const float2 decay = metal::select(float2(bed.fixing) * travel, travel / metal::select(float2(1.0F), reach, coverage), coverage);
        const float2 carrying = left > 0.0F ? hung * (passing * (1.0F - absorbed)) * metal::exp(-decay) : float2(0.0F);
        return float4(carrying, metal::max(salts.zw - share * taken, 0.0F) + dose.y * (hung - carrying));
    };
    const float4 salted = metal::is_null_texture(held[plane_crust]) ? float4(0.0F) : crusted();
    const float2 dried = salted.zw + dose.y * salted.xy;
    const float3 lasting = ending_stated ? float3(bedded + kept, storm.film * left + standing / travel, dried.x) : float3(bedded, left, safe_div(kept, dose.x));
    made[plane_state].write(float4(state.x - worn - crumbled, level.borders.covers(pixel) ? lasting : float3(0.0F)), texel);
    metal::is_null_texture(made[plane_matter]) ? void() : made[plane_matter].write(recolored(), texel);
    write_bound(made[plane_crust], ending_stated ? float4(dried, 0.0F, 0.0F) : salted, texel);
    write_bound(made[plane_runoff], float4(Chart_turn::of(float2(place.right), float2(place.down)).vector(exchange.runoff.xy), lying - left, 1.0F), texel);
    write_bound(made[plane_airborne], float4(airborne + safe_div(blown, dose.x)), texel);
}
