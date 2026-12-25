#include "graphics/imaging/filters/morphology.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/color.h"
#include "graphics/shading/sampling.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [EXTREMA]

[[kernel]] void extremum_runs(metal::texture2d_array<float, metal::access::write> runs [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    constant Extremum& parameters [[buffer(0)]]) {
    const uint3 position = grid_index();
    const int2 extent = int2(texture_extent(source));
    const int2 axis(parameters.across, parameters.down);
    const int window = 2 * int(metal::clamp(metal::abs(parameters.radius), 0.0F, float(metal::max(extent.x, extent.y)))) + 1;
    const float sign = metal::sign(parameters.radius);
    const bool level = axis.y == 0;
    const int length = level ? extent.x : extent.y;
    const bool backward = position.z != 0U;
    fold(0U, uint(length), 1U, float4(-INFINITY), [&](const uint index, const float4 held) {
        const int step = backward ? length - 1 - int(index) : int(index);
        const int column = (int(position.x) + axis.x * step) % extent.x;
        const int2 at = level ? int2(step, int(position.y)) : int2(column + extent.x * int(column < 0), step);
        const bool opened = step % window == (backward ? window - 1 : 0);
        const bool wrapped = axis.x * axis.y != 0 && at.x == ((axis.x > 0) == backward ? extent.x - 1 : 0);
        const float4 value = sign * source.read(uint2(at));
        const float4 peak = opened || wrapped ? value : metal::max(held, value);
        runs.write(peak, uint2(at), position.z);
        return peak;
    });
}

[[kernel]] void extremum(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d_array<float, metal::access::read> runs [[texture(2)]],
    constant Extremum& parameters [[buffer(0)]]) {
    const int2 position = int2(grid_position());
    const int2 extent = int2(texture_extent(source));
    const int2 axis(parameters.across, parameters.down);
    const float reach = metal::clamp(metal::abs(parameters.radius), 0.0F, float(metal::max(extent.x, extent.y)));
    const float sign = metal::sign(parameters.radius);
    const int radius = int(reach);
    const int window = 2 * radius + 1;
    const int along = axis.y == 0 ? position.x : position.y;
    const auto room = [&](const int side) {
        const int2 heading = side * axis;
        const int2 free = metal::select(metal::select(int2(INT_MAX), position, heading < 0), extent - 1 - position, heading > 0);
        return metal::min(radius, metal::min(free.x, free.y));
    };
    const int ahead = room(1);
    const int behind = room(-1);
    const auto whole = [&] {
        const float4 through = runs.read(uint2(position + ahead * axis), 0U);
        const float4 onward = runs.read(uint2(position - behind * axis), 1U);
        const bool joined = (along + ahead) / window != (along - behind) / window;
        return joined ? metal::max(through, onward) : behind < radius ? through : onward;
    };
    const float4 nearest = whole();
    const auto widened = [&] {
        const auto value = [&](const int2 at) { return metal::all(at >= 0 && at < extent) ? sign * source.read(uint2(at)) : float4(-INFINITY); };
        const float4 wider = metal::max3(nearest, value(position + (radius + 1) * axis), value(position - (radius + 1) * axis));
        return metal::mix(nearest, wider, reach - float(radius));
    };
    const float4 found = reach > float(radius) ? widened() : nearest;
    output.write(sign != 0.0F ? sign * found : source.read(uint2(position)), uint2(position));
}

// --- [MATTES]

[[kernel]] void foreground_estimate(metal::texture2d<float, metal::access::write> foreground [[texture(0)]],
    metal::texture2d<float, metal::access::write> background [[texture(1)]],
    metal::texture2d<float, metal::access::sample> source [[texture(2)]],
    metal::texture2d<float, metal::access::sample> matte [[texture(3)]],
    metal::texture2d<float, metal::access::sample> front [[texture(4)]],
    metal::texture2d<float, metal::access::sample> back [[texture(5)]],
    constant Foreground_estimate& parameters [[buffer(0)]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_edge);
    const uint2 position = grid_position();
    const float2 texel = 1.0F / float2(texture_extent(foreground));
    const float2 uv = (float2(position) + 0.5F) * texel;
    const float3 color = unpremultiply_translucent(source.sample(smooth, uv)).rgb;
    const float alpha = metal::saturate(matte.sample(smooth, uv).r);
    const auto solved = [&] {
        struct Neighbors {
            float3 front;
            float3 back;
            float weight;
        };
        const Neighbors around = fold(0U, 4U, 1U, Neighbors{float3(0.0F), float3(0.0F), 0.0F}, [&](const uint index, const Neighbors held) {
            const float2 at = uv + metal::select(float2(0.0F), float2(1.0F), uint2(index / 2U) == uint2(0U, 1U)) * (index % 2U == 0U ? -texel : texel);
            const float weight = metal::fma(parameters.edge_weight, metal::abs(matte.sample(smooth, at).r - alpha), parameters.smoothness);
            return Neighbors{held.front + weight * front.sample(smooth, at).rgb, held.back + weight * back.sample(smooth, at).rgb, held.weight + weight};
        });
        const float beta = 1.0F - alpha;
        const float3 residual = color - (alpha * around.front + beta * around.back) / around.weight;
        const float3 step = residual / (around.weight + alpha * alpha + beta * beta);
        return metal::float2x3(around.front / around.weight + alpha * step, around.back / around.weight + beta * step);
    };
    const metal::float2x3 found = parameters.refined != 0U ? solved() : metal::float2x3(color, color);
    foreground.write(float4(metal::max(found[0], 0.0F), 1.0F), position);
    background.write(float4(metal::max(found[1], 0.0F), 1.0F), position);
}

[[kernel]] void foreground_matted(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> foreground [[texture(1)]],
    metal::texture2d<float, metal::access::read> matte [[texture(2)]]) {
    const uint2 position = grid_position();
    const float alpha = metal::saturate(matte.read(position).r);
    output.write(float4(foreground.read(position).rgb * alpha, alpha), position);
}
