#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "morphology.h"

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Swept_line {
    int2 extent;
    int2 axis;
    float sign;
    float reach;
    int radius;

    Swept_line(const Extremum settings, const uint2 size)
        : extent(int2(size)),
          axis(settings.down == 0 ? int2(1, 0) : int2(metal::clamp(settings.across, -1, 1) * metal::clamp(settings.down, -1, 1), 1)),
          sign(metal::sign(settings.radius)),
          reach(metal::min(metal::abs(settings.radius), float(metal::max(size.x, size.y)))),
          radius(int(reach)) {}

    auto along(const int2 at) const -> int { return axis.y == 0 ? at.x : at.y; }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [EXTREMA]

[[kernel]] void extremum_runs(
    metal::texture2d_array<float, metal::access::write> runs [[texture(0)]], metal::texture2d<float, metal::access::read> source [[texture(1)]], constant Extremum& parameters [[buffer(0)]]) {
    constexpr uint longest = 16384U;
    const uint3 position = grid_index();
    const Swept_line line(parameters, texture_extent(source));
    const int length = line.along(line.extent);
    const int window = 2 * line.radius + 1;
    const bool backward = position.z != 0U;
    fold(Steps<longest>(uint(length)), float4(-INFINITY), [&](const uint index, const float4 held) {
        const int step = backward ? length - 1 - int(index) : int(index);
        const int column = (int(position.x) + line.axis.x * step) % line.extent.x;
        const int2 at = line.axis.y == 0 ? int2(step, int(position.y)) : int2(column + line.extent.x * int(column < 0), step);
        const bool opened = step % window == (backward ? window - 1 : 0);
        const bool wrapped = line.axis.x * line.axis.y != 0 && at.x == ((line.axis.x > 0) == backward ? line.extent.x - 1 : 0);
        const float4 value = line.sign * source.read(uint2(at));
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
    const Swept_line line(parameters, texture_extent(source));
    const auto room = [&](const int side, const int most) {
        const int2 heading = side * line.axis;
        const int2 free = metal::select(metal::select(int2(most), position, heading < 0), line.extent - 1 - position, heading > 0);
        return metal::min(most, metal::min(free.x, free.y));
    };
    const auto swept = [&] {
        const int window = 2 * line.radius + 1;
        const int ahead = room(1, line.radius);
        const int behind = room(-1, line.radius);
        const float4 through = runs.read(uint2(position + ahead * line.axis), 0U);
        const float4 onward = runs.read(uint2(position - behind * line.axis), 1U);
        const int place = line.along(position);
        const bool joined = (place + ahead) / window != (place - behind) / window;
        const float4 nearest = joined ? metal::max(through, onward) : behind < line.radius ? through : onward;
        const auto beyond = [&](const int side) { return line.sign * source.read(uint2(position + side * room(side, line.radius + 1) * line.axis)); };
        const float share = line.reach - float(line.radius);
        return line.sign * (share > 0.0F ? metal::mix(nearest, metal::max3(nearest, beyond(1), beyond(-1)), share) : nearest);
    };
    output.write(line.sign != 0.0F ? swept() : source.read(uint2(position)), uint2(position));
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
    const float2 uv = shading::sample_position(position) * texel;
    const float3 color = unpremultiply_translucent(source.sample(smooth, uv)).rgb;
    const float alpha = metal::saturate(matte.sample(smooth, uv).r);
    const auto solved = [&] {
        const auto beside = [&](const float2 step) {
            const float2 at = uv + step * texel;
            const float weight = metal::fma(parameters.edge_weight, metal::abs(matte.sample(smooth, at).r - alpha), parameters.smoothness);
            return weight * metal::float2x4(float4(front.sample(smooth, at).rgb, 1.0F), back.sample(smooth, at));
        };
        const metal::float2x4 around = beside(float2(-1.0F, 0.0F)) + beside(float2(1.0F, 0.0F)) + beside(float2(0.0F, -1.0F)) + beside(float2(0.0F, 1.0F));
        const float weight = around[0].a;
        const float2 share(alpha, 1.0F - alpha);
        const metal::float2x3 mean(around[0].rgb / weight, around[1].rgb / weight);
        const float3 step = (color - mean * share) / (weight + metal::length_squared(share));
        return mean + metal::float2x3(share.x * step, share.y * step);
    };
    const metal::float2x3 found = parameters.refined != 0U ? solved() : metal::float2x3(color, color);
    const float3 least = metal::min(color, 0.0F);
    foreground.write(float4(metal::max(found[0], least), 1.0F), position);
    background.write(float4(metal::max(found[1], least), 1.0F), position);
}

[[kernel]] void foreground_matted(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> foreground [[texture(1)]],
    metal::texture2d<float, metal::access::read> matte [[texture(2)]]) {
    const uint2 position = grid_position();
    const float alpha = metal::saturate(matte.read(position).r);
    output.write(float4(foreground.read(position).rgb * alpha, alpha), position);
}
