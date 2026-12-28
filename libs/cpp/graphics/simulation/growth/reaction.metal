#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/simulation/domain.h"
#include "reaction.h"

constant uint reaction_model [[function_constant(simulation_reaction_constant_model)]];

struct Reaction_ground {
    half4 links;
    half4 local;

    auto open() const -> bool { return local.w > 0.5H; }
};

static_assert(sizeof(Reaction_ground) == 16U);

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint tile_side = simulation_reaction_tile;
constexpr constant uint rings = simulation_reaction_rings;
constexpr constant uint padded = simulation_reaction_padded;
constexpr constant uint padded_cells = padded * padded;
constexpr constant uint most_reach = 6U;
constexpr constant float start_share = 0.3F;

static_assert(padded == tile_side + 2U * rings);

// --- [TYPES] ---------------------------------------------------------------------------

struct Tile {
    const threadgroup Reaction_ground* ground;
    const threadgroup float2* amounts;
    float4 even_links;
    float ratio;
    float interval;

    auto advanced(const uint slot) const -> float2 {
        constexpr int offsets[4] = {1, int(padded), int(padded) + 1, 1 - int(padded)};
        const Reaction_ground here = ground[slot];
        const float2 held = amounts[slot];
        const auto gathered = [&](const uint side, const float2 sum) {
            const uint link = side / 2U;
            const uint next = uint(int(slot) + (side % 2U == 0U ? offsets[link] : -offsets[link]));
            const Reaction_ground there = ground[next];
            const float along = 0.5F * (float(here.links[link]) + float(there.links[link]));
            return sum + float(there.open()) * float2(along, even_links[link]) * (amounts[next] - held);
        };
        const float2 spread = fold(Steps<8U>(), float2(0.0F), gathered);
        const float3 local = float3(here.local.xyz);
        const auto replicating = [&] {
            const float eaten = held.y * held.x * held.x;
            return float2(ratio * spread.x + eaten - (local.y + local.z) * held.x, spread.y - eaten + local.y * (1.0F - held.y));
        };
        const auto pulsing = [&] { return float2(spread.x + held.x * (1.0F - held.x) * (held.x - local.y) - held.y, ratio * spread.y + local.z * (held.x - held.y)); };
        return held + interval * local.x * (reaction_model == simulation_reaction_model_gray_scott ? replicating() : pulsing());
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MODELS]

static inline auto resting() -> float2 { return float2(0.0F, reaction_model == simulation_reaction_model_gray_scott ? 1.0F : 0.0F); }

static inline auto passed_level() -> float { return reaction_model == simulation_reaction_model_gray_scott ? 0.35F : 0.5F; }

static inline auto activity(const float2 amounts) -> float { return reaction_model == simulation_reaction_model_gray_scott ? 1.0F - amounts.y : amounts.x; }

// --- [GROUND]

static inline auto spread_links(const float2 cell, const float2 grain, const float stretch) -> float4 {
    const float length = metal::length(grain);
    const float2 along = length > 0.0F ? grain / length : float2(0.0F);
    const float more = (stretch - 1.0F) * metal::min(length, 1.0F);
    const float2 straight = (1.0F + more * along * along) / (cell * cell);
    const float crossed = more * along.x * along.y / (cell.x * cell.y);
    const float least = metal::min(straight.x, straight.y);
    const float shared = metal::min(metal::max(least / 3.0F, metal::abs(crossed)), least);
    return float4(straight - shared, 0.5F * (shared + crossed), 0.5F * (shared - crossed));
}

// --- [FRONT]

static inline auto traveled(const metal::texture3d<float, metal::access::read> before, const Grid grid, const int3 cell) -> float {
    constexpr uint3 sides(3U, 3U, 1U);
    const auto offset = [&](const uint index) { return int3(cell_of(index, sides)) - int3(1, 1, 0); };
    const auto distances = collected<9U>([&](const uint index) { return grid.beside(cell, offset(index), -1.0F, [&](const int3 at) { return before.read(uint3(at)).w; }); });
    const auto outward = [&](const uint index) { return -float2(offset(index).xy) * grid.spacing.xy; };
    const float2 way = fold(Steps<9U>(), float2(0.0F), [&](const uint index, const float2 sum) {
        const float2 step = outward(index);
        return distances[index] >= 0.0F && index != 4U ? sum + step * metal::fast::rsqrt(metal::length_squared(step)) : sum;
    });
    const float length = metal::length(way);
    const float2 sum = fold(Steps<9U>(), float2(0.0F), [&](const uint index, const float2 held) {
        const float along = length > 0.0F ? metal::max(metal::dot(outward(index), way / length), 0.0F) : 0.0F;
        return distances[index] >= 0.0F && index != 4U ? held + along * along * float2(distances[index] + along, 1.0F) : held;
    });
    return safe_div(sum.x, sum.y);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void simulation_reaction_ground(metal::texture3d<float, metal::access::write> links [[texture(0)]],
    metal::texture3d<float, metal::access::write> local [[texture(1)]],
    const metal::texture3d<float> rates [[texture(2)]],
    const metal::texture3d<float> pace [[texture(3)]],
    const metal::texture3d<float> grain [[texture(4)]],
    const metal::texture3d<float, metal::access::read> openness [[texture(5)]],
    constant simulation_reaction_leg& leg [[buffer(0)]]) {
    const uint3 cell = grid_index();
    const Grid grid = grid_over(leg.domain, links);
    const float3 place = float3(cell) + 0.5F;
    const auto parameters = leg.parameters;
    links.write(spread_links(grid.spacing.xy / leg.unit, pictured(grain, grid, place, float4(float2(parameters.grain), 0.0F, 0.0F)).xy, parameters.stretch), cell);
    local.write(
        float4(metal::saturate(pictured(pace, grid, place, float4(1.0F)).x), pictured(rates, grid, place, float4(float2(parameters.rates), 0.0F, 0.0F)).xy, float(is_open(openness, cell))), cell);
}

[[kernel]] void simulation_reaction_raise(metal::texture3d<float, metal::access::write> after [[texture(0)]],
    const metal::texture3d<float, metal::access::read> before [[texture(1)]],
    const metal::texture3d<float> raised [[texture(2)]],
    const metal::texture3d<float, metal::access::read> openness [[texture(3)]],
    constant simulation_reaction_leg& leg [[buffer(0)]]) {
    const uint3 cell = grid_index();
    const Grid grid = grid_over(leg.domain, after);
    const float4 held = metal::is_null_texture(before) ? float4(resting(), leg.start, -1.0F) : before.read(cell);
    const float2 reach = start_share * leg.parameters.spacing / grid.spacing.xy;
    const uint2 taps = metal::min(uint2(reach), most_reach);
    const uint2 span = 2U * taps + 1U;
    constexpr uint most_span = 2U * most_reach + 1U;
    const auto widest = [&](const uint index, const float2 most) {
        const float2 offset = float2(uint2(index % span.x, index / span.x)) - float2(taps);
        const auto read = [&] { return pictured(raised, grid, float3(cell) + 0.5F + float3(offset, 0.0F), float4(0.0F)).xy; };
        return metal::length_squared(offset / reach) <= 1.0F ? metal::max(most, read()) : most;
    };
    const bool lays = !metal::is_null_texture(raised) && is_open(openness, cell);
    const float2 start = lays ? metal::saturate(fold(Steps<most_span * most_span>(span.x * span.y), float2(0.0F), widest)) : float2(0.0F);
    const float2 amounts = reaction_model == simulation_reaction_model_gray_scott ? float2(metal::max(held.x, 0.25F * start.x), metal::min(held.y, 1.0F - 0.5F * start.x)) : metal::max(held.xy, start);
    const bool passes = activity(amounts) >= passed_level() && activity(held.xy) < passed_level() && (held.w < 0.0F || reaction_model != simulation_reaction_model_gray_scott);
    after.write(metal::any(start > 0.0F) ? float4(amounts, passes ? float2(leg.start, 0.0F) : held.zw) : held, cell);
}

[[kernel, required_threads_per_threadgroup(padded, padded, 1)]] void simulation_reaction_advance(metal::texture3d<float, metal::access::write> after [[texture(0)]],
    const metal::texture3d<float, metal::access::read> before [[texture(1)]],
    const metal::texture3d<float, metal::access::read> links [[texture(2)]],
    const metal::texture3d<float, metal::access::read> local [[texture(3)]],
    constant simulation_reaction_leg& leg [[buffer(0)]],
    threadgroup Reaction_ground* const ground [[threadgroup(0)]],
    threadgroup float2* const amounts [[threadgroup(1)]],
    const uint2 lane [[thread_position_in_threadgroup]],
    const uint2 tile [[threadgroup_position_in_grid]]) {
    const Grid grid = grid_over(leg.domain, before);
    const int3 at(int2(tile * tile_side + lane) - int(rings), 0);
    const int3 cell = grid.wrapped(at);
    const uint slot = lane.y * padded + lane.x;
    const float4 even_links = spread_links(grid.spacing.xy / leg.unit, float2(0.0F), 1.0F);
    const bool inside = grid.holds(cell);
    const bool bare = metal::any((cell < 0) & grid.open_below) || metal::any((cell >= grid.cells) & grid.open_above);
    const auto stored = [&] { return Reaction_ground{half4(links.read(uint3(cell))), half4(local.read(uint3(cell)))}; };
    const float4 held = inside ? before.read(uint3(cell)) : float4(resting(), 0.0F, 0.0F);
    ground[slot] = inside ? stored() : Reaction_ground{half4(even_links), half4(0.0H, 0.0H, 0.0H, half(bare))};
    amounts[slot] = held.xy;
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const Reaction_ground own = ground[slot];
    const bool open = inside && own.open();
    const uint last = fold(Steps<rings>(leg.steps), 0U, [&](const uint step, const uint) {
        const threadgroup float2* const from = amounts + (step % 2U) * padded_cells;
        const bool known = open && metal::all(lane > step) && metal::all(lane + step + 1U < padded);
        amounts[((step + 1U) % 2U) * padded_cells + slot] = known ? Tile{ground, from, even_links, leg.parameters.ratio, leg.interval}.advanced(slot) : from[slot];
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        return step + 1U;
    });
    const float2 ended = amounts[(last % 2U) * padded_cells + slot];
    const auto arrived = [&] {
        const float2 level(activity(held.xy), activity(ended));
        const bool passes = level.x < passed_level() && level.y >= passed_level() && (held.w < 0.0F || reaction_model != simulation_reaction_model_gray_scott);
        const float share = metal::saturate((passed_level() - level.x) / (level.y - level.x));
        return passes ? float2(leg.start + share * leg.duration, traveled(before, grid, cell)) : held.w < 0.0F ? float2(leg.start + leg.duration, held.w) : held.zw;
    };
    const bool kept = grid.holds(at) && metal::all(lane >= rings) && metal::all(lane < rings + tile_side);
    kept ? after.write(float4(ended, arrived()), uint3(cell)) : void();
}
