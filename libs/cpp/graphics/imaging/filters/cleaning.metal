#include "graphics/imaging/filters/cleaning.h"
#include "graphics/imaging/color/grading.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/color.h"
#include "graphics/shading/sampling.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler half_step(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
constexpr constant uint noise_side = 32U;

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto profiled(const Noise_reduction settings, const metal::texture2d<float, metal::access::read> measured) -> Noise_profile {
    const float2 found = settings.measured != 0U ? measured.read(uint2(0U)).xy : float2(settings.noise.shot, settings.noise.read);
    return {metal::max(found.x, FLT_MIN), metal::max(found.y, 0.0F)};
}

template <uint Side, int... Tap>
auto square_window(const metal::texture2d<float, metal::access::read> source, const int2 at, const float3 center, metal::integer_sequence<int, Tap...>) -> metal::array<half3, Side * Side> {
    return {{half3(clamped(source, at, int2(Tap % int(Side), Tap / int(Side)) - int(Side) / 2).rgb - center)...}};
}

template <typename Light>
auto curvature(const Light light) {
    constexpr int spacing = 2;
    const auto sides = light(int2(-spacing, 0)) + light(int2(spacing, 0)) + light(int2(0, -spacing)) + light(int2(0, spacing));
    const auto corners = light(int2(-spacing, -spacing)) + light(int2(spacing, -spacing)) + light(int2(-spacing, spacing)) + light(int2(spacing, spacing));
    return (4.0F * light(int2(0)) - 2.0F * sides + corners) / 6.0F;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [NOISE]

[[kernel, required_threads_per_threadgroup(noise_side, noise_side, 1U)]] void noise_measurement(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    constant Noise_measurement& parameters [[buffer(0)]],
    const uint2 cell [[thread_position_in_threadgroup]],
    const uint index [[thread_index_in_threadgroup]]) {
    constexpr uint cells = noise_side * noise_side;
    constexpr uint window = 8U;
    constexpr uint partners = 8U;
    threadgroup float2 seen[cells];
    threadgroup float losses[cells];
    const uint2 extent = texture_extent(source);
    const int2 first = int2(cell * extent / noise_side + 1U);
    const float3 sum = fold_grid(uint2(window), float3(0.0F), [&](const uint2 tap, const float3 held) {
        const int2 at = first + int2(tap);
        const auto light = [&](const int2 offset) { return unpremultiply_translucent(clamped(source, at, offset)).rgb; };
        const float3 center = light(int2(0));
        const float3 response = curvature(light);
        const bool whole = metal::max3(center.r, center.g, center.b) < parameters.clipping;
        return held + (whole ? float3(center.r + center.g + center.b, metal::dot(response, response), 3.0F) : float3(0.0F));
    });
    seen[index] = sum.z > 1.5F * float(window * window) && sum.y > 0.0F ? sum.xy / sum.z : float2(-1.0F);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const float2 own = seen[index];
    const auto misfit = [&](const float2 line) {
        const float total = fold(0U, cells, 1U, 0.0F, [&](const uint other, const float held) {
            const float2 at = seen[other];
            const auto residual = [&] {
                const float ratio = metal::log2(at.y / metal::fma(line.x, at.x, line.y));
                return parameters.share * metal::max(ratio, 0.0F) + (1.0F - parameters.share) * metal::max(-ratio, 0.0F);
            };
            return held + (at.y > 0.0F ? residual() : 0.0F);
        });
        return float3(line, total);
    };
    const float3 best = fold(0U, partners, 1U, float3(FLT_MIN, FLT_MIN, INFINITY), [&](const uint partner, const float3 held) {
        const float2 other = seen[(index + 1U + partner * (cells / partners + 1U)) % cells];
        const float slope = metal::max(safe_div(other.y - own.y, other.x - own.x), 0.0F);
        const float2 line = metal::max(float2(slope, own.y - slope * own.x), FLT_MIN);
        const float3 found = own.y > 0.0F && other.y > 0.0F ? misfit(line) : float3(INFINITY);
        return found.z < held.z ? found : held;
    });
    losses[index] = best.z;
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const bool chosen = fold(0U, cells, 1U, true, [&](const uint other, const bool) { return best.z < losses[other] || (best.z == losses[other] && index <= other); }, [](const bool held) { return held; });
    each(0U, uint(chosen), 1U, [&](const uint) { output.write(float4(best.xy, 0.0F, 1.0F), uint2(0U)); });
}

[[kernel]] void noise_stabilized(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> measured [[texture(2)]],
    constant Noise_reduction& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 color = unpremultiply_translucent(source.read(position));
    output.write(float4(cleaning::rgb_to_opponent * cleaning::stabilized(color.rgb, profiled(parameters, measured)), color.a), position);
}

[[kernel]] void noise_halved(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::sample> finer [[texture(1)]]) {
    const uint2 position = grid_position();
    output.write(finer.sample(half_step, 2.0F * float2(position) + 1.0F), position);
}

[[kernel, required_threads_per_threadgroup(noise_side, noise_side, 1U)]] void noise_deviations(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    constant Noise_measurement& parameters [[buffer(0)]],
    const uint2 cell [[thread_position_in_threadgroup]],
    const uint index [[thread_index_in_threadgroup]]) {
    constexpr uint cells = noise_side * noise_side;
    constexpr uint window = 8U;
    threadgroup float2 seen[cells];
    const int2 first = int2(cell * texture_extent(source) / noise_side);
    const float2 own = fold_grid(uint2(window), float2(0.0F), [&](const uint2 tap, const float2 held) {
        const float3 response = curvature([&](const int2 offset) { return clamped(source, first + int2(tap), offset).rgb; });
        const float3 power = response * response / cleaning::opponent_variance;
        return held + float2(power.x, 0.5F * (power.y + power.z)) / float(window * window);
    });
    seen[index] = own;
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const uint2 below = fold(0U, cells, 1U, uint2(0U), [&](const uint other, const uint2 held) { return held + uint2(seen[other] < own || (seen[other] == own && other < index)); });
    const uint wanted = uint(parameters.share * float(cells - 1U));
    each(0U, uint(below.x == wanted), 1U, [&](const uint) { output.write(float4(own.x), uint2(0U, 0U)); });
    each(0U, uint(below.y == wanted), 1U, [&](const uint) { output.write(float4(own.y), uint2(1U, 0U)); });
}

[[kernel]] void noise_filtered(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> deviations [[texture(2)]],
    constant Noise_reduction& parameters [[buffer(0)]]) {
    constexpr uint patch = 1U;
    constexpr uint reach = 2U;
    constexpr uint side = 2U * (reach + patch) + 1U;
    constexpr uint shifts = 2U * reach + 1U;
    constexpr uint cells = 2U * patch + 1U;
    const uint2 position = grid_position();
    const Noise_reduction settings = parameters;
    const float4 center = source.read(position);
    const auto window = square_window<side>(source, int2(position), center.rgb, metal::make_integer_sequence<int, int(side * side)>{});
    const float2 strength(settings.luminance, settings.chroma);
    const float2 power = strength * strength * float2(deviations.read(uint2(0U, 0U)).r, deviations.read(uint2(1U, 0U)).r);
    const float3 spread = metal::max(cleaning::opponent_variance * power.xyy, FLT_MIN);
    struct Average {
        float3 color;
        float2 weight;
    };
    constexpr uint middle = side * side / 2U;
    const auto matched = [&](const uint tap, const Average held) {
        const uint shift = (tap / shifts + patch) * side + tap % shifts + patch;
        const half3 total = fold(0U, cells * cells, 1U, half3(0.0H), [&](const uint pixel, const half3 sum) {
            const uint offset = (pixel / cells) * side + pixel % cells;
            constexpr uint origin = patch * (side + 1U);
            const half3 change = window[middle - origin + offset] - window[shift - origin + offset];
            return sum + change * change;
        });
        const float3 distance = float3(total) / (float(cells * cells) * spread);
        const float2 excess = metal::max(float2(distance.x, 0.5F * (distance.y + distance.z)) - 2.0F, 0.0F);
        const float2 weight = metal::exp(-excess);
        return Average{held.color + weight.xyy * float3(window[shift]), held.weight + weight};
    };
    const Average mean = fold(0U, shifts * shifts, 1U, Average{float3(0.0F), float2(0.0F)}, matched);
    const float3 smooth = mean.color / mean.weight.xyy;
    output.write(float4(center.rgb + metal::select(float3(0.0F), smooth, bool3(settings.luminance > 0.0F, bool2(settings.chroma > 0.0F))), center.a), position);
}

[[kernel]] void noise_merged(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> filtered [[texture(1)]],
    metal::texture2d<float, metal::access::sample> coarse [[texture(2)]],
    metal::texture2d<float, metal::access::sample> replaced [[texture(3)]]) {
    const uint2 position = grid_position();
    const float2 at = 0.5F * (float2(position) + 0.5F);
    const float4 fine = filtered.read(position);
    output.write(float4(fine.rgb + coarse.sample(half_step, at).rgb - replaced.sample(half_step, at).rgb, fine.a), position);
}

[[kernel]] void noise_restored(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> measured [[texture(2)]],
    constant Noise_reduction& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 level = source.read(position);
    output.write(premultiply_translucent(float4(cleaning::restored(cleaning::opponent_to_rgb * level.rgb, profiled(parameters, measured)), level.a)), position);
}

// --- [DEFECTS]

[[kernel]] void defects_found(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> first [[texture(2)]],
    metal::texture2d<float, metal::access::read> second [[texture(3)]],
    constant Defect_repair& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Defect_repair settings = parameters;
    const auto stops = [&](const float4 light) { return metal::log2(metal::max(metal::dot(unpremultiply_translucent(light).rgb, float3(settings.luminance)), FLT_MIN)); };
    const auto beyond = [](const float level, const float2 bounds) { return float2(metal::min(bounds.x, bounds.y) - level, level - metal::max(bounds.x, bounds.y)); };
    const float2 bounds(stops(first.read(position)), stops(second.read(position)));
    const float2 excess = beyond(stops(source.read(position)), bounds) - settings.threshold;
    const auto isolated = [&] {
        constexpr uint axes = 4U;
        constexpr uint rings = 4U;
        const float2 texture = fold(0U, axes, 1U, float2(0.0F), [&](const uint axis, const float2 held) {
            const float along = fold(0U, 2U * rings, 1U, 0.0F, [&](const uint tap, const float sum) {
                const float reach = settings.reach * float(1U + tap / 2U) / float(rings);
                const float turn = (float(axis) + 0.5F * float(tap / 2U % 2U)) / float(axes) + float(tap % 2U);
                const int2 at = int2(position) + int2(metal::rint(reach * bearing(M_PI_F * turn)));
                const float2 change = beyond(stops(clamped(source, at)), float2(stops(clamped(first, at)), stops(clamped(second, at))));
                return sum + metal::max3(change.x, change.y, 0.0F) / float(2U * rings);
            });
            return float2(held.x + along, metal::max(held.y, along));
        });
        const float busy = (texture.x - texture.y) / float(axes - 1U);
        return float2(settings.dark, settings.bright) * metal::smoothstep(0.0F, metal::max(settings.softness, FLT_EPSILON), excess - settings.isolation * busy);
    };
    const float2 found = metal::any(excess > 0.0F && float2(settings.dark, settings.bright) > 0.0F) ? isolated() : float2(0.0F);
    output.write(float4(found, 0.0F, metal::max(found.x, found.y)), position);
}

[[kernel]] void defects_repaired(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> first [[texture(2)]],
    metal::texture2d<float, metal::access::read> second [[texture(3)]],
    metal::texture2d<float, metal::access::read> found [[texture(4)]]) {
    const uint2 position = grid_position();
    const float4 color = source.read(position);
    const float share = metal::saturate(found.read(position).a);
    output.write(share > 0.0F ? metal::mix(color, metal::mix(first.read(position), second.read(position), 0.5F), share) : color, position);
}

[[kernel]] void fringes_removed(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> source [[texture(1)]],
    constant Fringe_removal& parameters [[buffer(0)]]) {
    constexpr uint directions = 8U;
    constexpr uint rings = 2U;
    const uint2 position = grid_position();
    const Fringe_removal settings = parameters;
    const float3 weights = float3(settings.luminance);
    const float4 color = source.read(position);
    const float3 light = unpremultiply_translucent(color).rgb;
    const float level = metal::max(metal::dot(light, weights), FLT_MIN);
    const float3 tint = light / level;
    const auto fringed = [&](const float3 rgb) {
        const float offset = hexcone_hue(rgb) - settings.hue;
        return 1.0F - metal::smoothstep(settings.width, 1.5F * settings.width, metal::abs(offset - metal::rint(offset)));
    };
    const auto cleaned = [&] {
        struct Surround {
            float4 tint;
            float2 stops;
        };
        const Surround around = fold(0U, directions * rings, 1U, Surround{float4(FLT_EPSILON), float2(INFINITY, -INFINITY)}, [&](const uint tap, const Surround held) {
            const float2 offset = settings.radius * float(1U + tap / directions) / float(rings) * bearing(math_tau * (float(tap) + 0.5F * float(tap / directions)) / float(directions));
            const float4 sample = unpremultiply_translucent(source.sample(half_step, float2(position) + 0.5F + offset));
            const float near = metal::max(metal::dot(sample.rgb, weights), FLT_MIN);
            const float stop = metal::log2(near);
            const float3 relative = sample.rgb / near;
            const float strength = metal::max3(relative.r, relative.g, relative.b) - metal::min3(relative.r, relative.g, relative.b);
            const float weight = sample.a * (1.0F - metal::saturate(strength) * fringed(sample.rgb)) / (1.0F + strength * strength);
            return Surround{held.tint + weight * float4(relative, 1.0F), float2(metal::min(held.stops.x, stop), metal::max(held.stops.y, stop))};
        });
        const float edge = metal::saturate((around.stops.y - around.stops.x) / settings.contrast);
        const float3 calm = around.tint.rgb / around.tint.a;
        const float excess = metal::saturate(1.0F - safe_div(metal::distance(calm, float3(1.0F)), metal::distance(tint, float3(1.0F)), 1.0F));
        const float3 clean = level * metal::mix(tint, calm, settings.amount * edge * edge * excess * fringed(light));
        return float4(clean * translucency(color.a), color.a);
    };
    output.write(color.a > 0.0F && settings.amount > 0.0F ? cleaned() : color, position);
}

[[kernel]] void flicker_removed(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::sample> levels [[texture(2)]],
    metal::texture2d<float, metal::access::sample> steady [[texture(3)]],
    constant Flicker_removal& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 uv = (float2(position) + 0.5F) / float2(texture_extent(source));
    const float change = metal::clamp(cubic_bspline(steady, uv).r - cubic_bspline(levels, uv).r, -parameters.limit, parameters.limit);
    const float4 color = source.read(position);
    output.write(float4(color.rgb * metal::exp2(parameters.amount * change), color.a), position);
}
