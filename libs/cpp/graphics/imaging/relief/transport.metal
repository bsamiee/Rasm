#include <metal_stdlib>

#include "graphics/imaging/relief/transport.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/numerics/iteration.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void relief_transport(metal::array<metal::texture2d<float, metal::access::write>, relief_planes> outputs [[texture(0)]],
    metal::array<metal::texture2d<float, metal::access::sample>, relief_planes> sources [[texture(8)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(16)]],
    metal::texture2d<float, metal::access::read> controls [[texture(17)]],
    constant Relief_transport& settings [[buffer(0)]]) {
    using Planes = metal::array<float4, relief_planes>;

    struct Path {
        float2 at;
        float time;
    };

    struct Load {
        Path path;
        Planes sums;
        float mass;
    };

    struct Extreme {
        Path path;
        Path found;
        float rank;
    };

    const uint2 pixel = grid_position();
    const Relief_transport flow = settings;
    const Steps<relief_steps> steps(flow.steps);
    const float2 control = metal::is_null_texture(controls) ? float2(0.0F, 1.0F) : controls.read(pixel).xy;
    const float step = safe_div(flow.distance * control.y, float(steps.count));
    const float level = span_level(texels(flow.domain, metal::abs(step)));
    const auto turn = rotation(flow.angle + control.x);
    const auto velocity = [&](const float2 at) {
        return turn * downslope(relief_slope(heights, flow.domain, at, flow.radius), flow.drift, flow.steepness) / float2(flow.domain.texel_size);
    };
    const auto advanced = [&](const Path path) { return Path{upstream(velocity, path.at, step), path.time + metal::abs(step)}; };
    const auto weight = [&](const Path path) { return metal::fast::exp(-path.time / flow.decay); };
    const auto sampled = [&](const uint plane, const Path path) { return domain_sample(sources[plane], flow.domain, path.at, level); };
    const auto planes = [&](const auto plane) {
        return collected([&](const uint index) { return metal::is_null_texture(outputs[index]) ? float4(0.0F) : plane(index); }, metal::make_integer_sequence<uint, relief_planes>{});
    };
    const auto here = planes([&](const uint plane) { return sources[plane].read(pixel); });
    const Path start{shading::sample_position(pixel), 0.0F};
    const auto averaged = [&] {
        const Load load = fold(steps, Load{start, here, 1.0F}, [&](const uint, const Load held) {
            const Path path = advanced(held.path);
            const float share = weight(path);
            return Load{path, planes([&](const uint plane) { return metal::fma(sampled(plane, path), float4(share), held.sums[plane]); }), held.mass + share};
        });
        return planes([&](const uint plane) { return load.sums[plane] / load.mass; });
    };
    const auto spread = [&] {
        const float sense = flow.carried == transport_code_highest ? 1.0F : -1.0F;
        const float own = sources[0].read(pixel)[flow.channel];
        const Extreme extreme = fold(steps, Extreme{start, start, 0.0F}, [&](const uint, const Extreme held) {
            const Path path = advanced(held.path);
            const float rank = sense * weight(path) * (sampled(0U, path)[flow.channel] - own);
            return rank > held.rank ? Extreme{path, path, rank} : Extreme{path, held.found, held.rank};
        });
        return extreme.rank > 0.0F ? planes([&](const uint plane) { return metal::mix(here[plane], sampled(plane, extreme.found), weight(extreme.found)); }) : here;
    };
    const auto moved = flow.carried == transport_code_average ? averaged() : spread();
    each([&](const uint plane) { metal::is_null_texture(outputs[plane]) ? void() : outputs[plane].write(moved[plane], pixel); }, metal::make_integer_sequence<uint, relief_planes>{});
}
