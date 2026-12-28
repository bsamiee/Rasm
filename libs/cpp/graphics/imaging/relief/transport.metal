#include <metal_stdlib>

#include "domain.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "transport.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void relief_downslope(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(1)]],
    constant Relief_downslope& settings [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const float2 pull = float2(settings.drift) - relief_slope(heights, domain, shading::sample_position(pixel), settings.radius);
    output.write(float4(safe_div(pull, float2(metal::length(pull) + settings.steepness)), 0.0F, 1.0F), pixel);
}

[[kernel]] void relief_transport(metal::array<metal::texture2d<float, metal::access::write>, relief_planes> outputs [[texture(0)]],
    metal::array<metal::texture2d<float, metal::access::sample>, relief_planes> sources [[texture(8)]],
    metal::texture2d<float, metal::access::sample> flow [[texture(16)]],
    metal::texture2d<float, metal::access::read> controls [[texture(17)]],
    constant Relief_transport& settings [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]]) {
    struct Path {
        float2 at;
        float length;
        float level;
    };

    struct Load {
        Path path;
        metal::array<float4, relief_planes> sums;
        float mass;
    };

    struct Extreme {
        Path path;
        Path found;
        float rank;
    };

    const uint2 pixel = grid_position();
    const Steps<relief_steps> steps(settings.steps);
    const float2 control = metal::is_null_texture(controls) ? float2(0.0F, 1.0F) : controls.read(pixel).xy;
    const float step = safe_div(settings.distance * control.y, float(steps.count));
    const float2 scale = float2(texture_extent(flow)) / float2(texture_extent(sources[0]));
    const auto turn = rotation(settings.angle + control.x);
    const auto velocity = [&](const float2 at) { return safe_div(turn * domain_sample(flow, domain, at * scale, 0.0F).xy, float2(domain.texel_size)); };
    const auto advanced = [&](const Path path) {
        const float2 moved = step * velocity(path.at - 0.5F * step * velocity(path.at));
        return Path{path.at - moved, path.length + metal::length(moved * float2(domain.texel_size)), span_level(metal::length(moved))};
    };
    const auto weight = [&](const Path path) { return metal::exp(-safe_div(path.length, settings.decay, INFINITY)); };
    const auto sampled = [&](const uint plane, const Path path) { return domain_sample(sources[plane], domain, path.at, path.level); };
    const auto planes = [&](const auto plane) {
        return collected([&](const uint index) { return metal::is_null_texture(outputs[index]) ? float4(0.0F) : plane(index); }, metal::make_integer_sequence<uint, relief_planes>{});
    };
    const auto here = planes([&](const uint plane) { return sources[plane].read(pixel); });
    const Path start{shading::sample_position(pixel), 0.0F, 0.0F};
    const auto averaged = [&] {
        const Load load = fold(steps, Load{start, here, 1.0F}, [&](const uint, const Load held) {
            const Path path = advanced(held.path);
            const float share = weight(path);
            return Load{path, planes([&](const uint plane) { return metal::fma(sampled(plane, path), float4(share), held.sums[plane]); }), held.mass + share};
        });
        return planes([&](const uint plane) { return load.sums[plane] / load.mass; });
    };
    const auto spread = [&] {
        const float sense = settings.carried == transport_code_highest ? 1.0F : -1.0F;
        const uint channel = metal::min(settings.channel, 3U);
        const float own = sources[0].read(pixel)[channel];
        const Extreme extreme = fold(steps, Extreme{start, start, 0.0F}, [&](const uint, const Extreme held) {
            const Path path = advanced(held.path);
            const float rank = sense * weight(path) * (sampled(0U, path)[channel] - own);
            return rank > held.rank ? Extreme{path, path, rank} : Extreme{path, held.found, held.rank};
        });
        return planes([&](const uint plane) { return extreme.rank > 0.0F ? metal::mix(here[plane], sampled(plane, extreme.found), weight(extreme.found)) : here[plane]; });
    };
    const auto carried = settings.carried == transport_code_average ? averaged() : spread();
    each(Steps<relief_planes>(), [&](const uint plane) { write_bound(outputs[plane], carried[plane], pixel); });
}
