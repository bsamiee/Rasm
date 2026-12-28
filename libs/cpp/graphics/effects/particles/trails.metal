#include <metal_stdlib>

#include "graphics/effects/fields.h"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "trails.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float deposit_units = 0x1p12F;
constexpr constant uint placement_attempts = 8U;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void effect_trails_seed(device float4* const agents [[buffer(0)]],
    constant effect_trails_step& step [[buffer(1)]],
    constant shading_scatter_settings& starts [[buffer(2)]],
    const device uchar* const fields [[buffer(3)]],
    constant float2& span [[buffer(4)]],
    metal::texture2d<float, metal::access::write> trail [[texture(0)]]) {
    const uint index = grid_index().x;
    const uint2 cells(trail.get_width(), trail.get_height());
    const float2 extent = float2(cells);
    const float side = metal::min(extent.x, extent.y);
    const float3 draws = unit_draws(index, step.seed).xyz;
    const auto clustered = [&] {
        const Scatter elements(starts);
        const auto read = scatter_followed(fields, span, starts.time);
        const auto sample = [&](const uint attempt, const float4 held) -> float4 {
            const float4 random = unit_draws(index, step.seed, attempt, 1U);
            const auto element = elements.element((random.xy - 0.5F) * extent / side, random.z, 0.0F, read);
            const float2 center = element.site * side + 0.5F * extent;
            const float2 offset = bearing(random.w * math_tau) * (metal::fast::sqrt(element.draw.x) * element.size * side);
            const float2 position = center + offset;
            const bool inside = metal::all(position >= 0.0F) && metal::all(position < extent);
            return element.share > 0.0F && element.size > 0.0F && inside ? float4(position, draws.z * math_tau, element.gain * element.share) : held;
        };
        const auto searching = [](const float4 held) { return held.w < 0.0F; };
        const float4 place_found = fold(Steps<placement_attempts>(), float4(0.0F, 0.0F, 0.0F, -1.0F), sample, searching);
        return searching(place_found) ? float4(0.0F) : place_found;
    };
    const auto place = [&] { agents[index] = starts.levels > 0U ? clustered() : float4(draws.xy * extent, draws.z * math_tau, 1.0F); };
    index < step.count ? place() : void();
    index < cells.x* cells.y ? trail.write(float4(0.0F), uint2(index % cells.x, index / cells.x)) : void();
}

[[kernel]] void effect_trails_walk(device float4* const agents [[buffer(0)]],
    device metal::atomic_uint* const deposits [[buffer(1)]],
    const device float4* const previous [[buffer(2)]],
    constant effect_trails_step& step [[buffer(3)]],
    metal::texture2d<float, metal::access::sample> trail [[texture(0)]],
    metal::texture2d<float, metal::access::sample> food [[texture(1)]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::repeat, metal::filter::linear);
    const uint index = grid_index().x;
    const effect_trails trails = step.trails;
    const uint2 size(trail.get_width(), trail.get_height());
    const float2 extent = float2(size);
    const float most = float(metal::min(UINT_MAX / step.count, 1U << 24U));
    const float turning = trails.turn * step.interval;
    const float straying = metal::sqrt(6.0F * trails.straying * step.interval);
    const float4 agent = previous[index];
    const auto advance = [&] {
        const float2 heading = bearing(agent.z);
        const auto steered = [&] {
            const auto spread = rotation(trails.angle);
            const auto response = [&](const float2 toward) {
                const float2 p = (agent.xy + toward * trails.sense * step.scale) / extent;
                const float level = trail.sample(linear, p).r;
                return metal::is_null_texture(food) ? level : metal::fma(food.sample(linear, p).r, trails.hunger, level);
            };
            const float center = response(heading);
            const float left = response(heading * spread);
            const float right = response(spread * heading);
            const auto choose = [&] { return left == right ? (unit_draws(index, step.seed, step.index).x - 0.5F) * 2.0F : metal::sign(right - left); };
            return center >= metal::max(left, right) ? agent.z : coordinate_remainder(metal::fma(turning, choose(), agent.z), math_tau);
        };
        const float directed = trails.sense > 0.0F && turning > 0.0F ? steered() : agent.z;
        const auto perturbed = [&] {
            const float turn = 2.0F * unit_draws(index, step.seed, step.index, 3U).x - 1.0F;
            return coordinate_remainder(metal::fma(turn, straying, directed), math_tau);
        };
        const float angle = straying > 0.0F ? perturbed() : directed;
        const float2 direction = angle == agent.z ? heading : bearing(angle);
        const float2 position = metal::fract((agent.xy + direction * trails.speed * step.scale * step.interval) / extent) * extent;
        const float exact = metal::clamp(metal::min(deposit_units * trails.deposits * step.interval, most) * agent.w, 0.0F, most);
        const float fraction = metal::fract(exact);
        const uint amount = uint(exact) + uint(fraction > 0.0F && unit_draws(index, step.seed, step.index, 2U).x < fraction);
        const auto publish = [&] {
            const uint2 at = metal::min(uint2(position), size - 1U);
            return metal::atomic_fetch_add_explicit(deposits + at.y * size.x + at.x, amount, metal::memory_order_relaxed);
        };
        static_cast<void>(amount > 0U ? publish() : 0U);
        return float4(position, angle, agent.w);
    };
    agents[index] = agent.w > 0.0F ? advance() : agent;
}

[[kernel]] void effect_trails_spread(metal::texture2d<float, metal::access::write> diffused [[texture(0)]],
    metal::texture2d<float, metal::access::sample> trail [[texture(1)]],
    const device uint* const deposits [[buffer(0)]],
    constant effect_trails_step& step [[buffer(1)]]) {
    const uint2 gid = grid_position();
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::repeat, metal::filter::linear);
    const uint2 size(trail.get_width(), trail.get_height());
    const float2 center = float2(gid) + 0.5F;
    const float radius = 0.5F * step.trails.width * step.scale;
    const float share = -expm1(-step.trails.spreading * step.interval);
    const float current = trail.read(gid).r;
    const auto diffused_level = [&] {
        const auto corner = [&](const float2 offset) { return trail.sample(linear, (center + offset * radius) / float2(size)).r; };
        const float blur = 0.25F * (corner(float2(-1.0F)) + corner(float2(1.0F, -1.0F)) + corner(float2(-1.0F, 1.0F)) + corner(float2(1.0F)));
        return metal::mix(current, blur, share);
    };
    const float diffuse = share > 0.0F && radius > 0.0F ? diffused_level() : current;
    const float level = metal::fma(diffuse, metal::exp(-step.trails.decay * step.interval), float(deposits[gid.y * size.x + gid.x]) / deposit_units);
    diffused.write(float4(level), gid);
}
