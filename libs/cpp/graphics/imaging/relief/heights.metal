#include <metal_stdlib>

#include "domain.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"
#include "heights.h"
#include "padding.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [MEASURES]

[[kernel]] void height_normals(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> heights [[texture(1)]],
    metal::texture2d<float, metal::access::write> moments [[texture(2)]],
    metal::texture2d<float, metal::access::read> normals [[texture(3)]],
    metal::texture2d<float, metal::access::read> spreads [[texture(4)]],
    metal::texture2d<float, metal::access::read> positions [[texture(5)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(6)]],
    metal::texture2d<float, metal::access::read> mesh_normals [[texture(7)]],
    metal::texture2d<float, metal::access::read> tangents [[texture(8)]],
    constant imaging_relief_domain& domain [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const bool measured = metal::is_null_texture(normals);
    const uint2 extent = measured ? texture_extent(heights) : texture_extent(normals);
    const float2 ratio = float2(extent) / float2(texture_extent(output));
    const auto rising = [&](const uint2 at) { return float4(raster_up(float3(surface_slope(heights, domain, at), 0.0F)), float(present(heights.read(at).r))); };
    const auto framed = [&](const uint2 at) {
        const float4 point = positions.read(at);
        const float4 frame = tangents.read(at);
        const float3 normal = safe_normalize(mesh_normals.read(at).xyz);
        const float3 along = safe_normalize(frame.xyz);
        const auto solved = [&] {
            const Surface_location here = surface_steps(positions, charts, at);
            const auto connected = same_chart(charts, at);
            const float2 rise = height_slope([&](const int2 step) {
                const uint2 near = uint2(int2(at) + step);
                return metal::all(near < extent) && connected(near) && positions.read(near).w > 0.0F ? heights.read(near).r : NAN;
            });
            const metal::float3x3 axes = shading::basis(normal, along);
            const float2 right = here.differential(axes[0]);
            const float2 up = here.differential(metal::sign(frame.w) * axes[1]);
            return float4(safe_div(float2(wedge(rise, up), wedge(right, rise)), float2(wedge(right, up))), 0.0F, metal::saturate(point.w));
        };
        const bool upright = present(frame) && frame.w != 0.0F && metal::length_squared(metal::cross(normal, along)) > FLT_EPSILON;
        return upright && point.w > 0.0F && present(point) && present(heights.read(at).r) ? solved() : float4(0.0F);
    };
    const auto stated = [&](const uint2 at) {
        const float4 normal = normals.read(at);
        const float2 slope = normal_slope(normal.xyz);
        return present(slope) ? float4(slope, 0.0F, normal.w) : float4(0.0F);
    };
    const auto summed = fold_footprint(Footprint(shading::sample_position(pixel) * ratio, ratio), extent, metal::float2x4(0.0F), [&](const uint2 at, const float share, const metal::float2x4 held) {
        const float4 slope = !measured ? stated(at) : metal::is_null_texture(positions) ? rising(at) : framed(at);
        const float3 spread = read_or(spreads, at, float4(0.0F)).xyz + slope.xxy * slope.xyy;
        return held + share * slope.w * metal::float2x4(float4(slope.xyz, 1.0F), float4(spread, 0.0F));
    });
    const float covered = summed[0].w;
    const float2 mean = safe_div(summed[0].xy, float2(covered));
    const float3 variance = metal::max(safe_div(summed[1].xyz, float3(covered)) - mean.xxy * mean.xyy, float3(0.0F, -INFINITY, 0.0F));
    output.write(float4(slope_normal(mean), metal::saturate(covered)), pixel);
    write_bound(moments, float4(variance, 1.0F), pixel);
}

[[host_name("imaging_relief_curvature")]] [[kernel]] void relief_curvature(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(1)]],
    metal::texture2d<float, metal::access::read> positions [[texture(2)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(3)]],
    constant imaging_relief_curvature& settings [[buffer(0)]],
    constant imaging_relief_domain& domain [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const imaging_relief_domain own = domain_at(domain, positions, charts, pixel);
    const auto [convexity, axis] = principal_curvature(relief_dual(heights, own, shading::sample_position(pixel), settings.radius), own.texel_size);
    output.write(float4(convexity, axis), pixel);
}

[[kernel]] void relief_level(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::write> filled [[texture(2)]],
    metal::texture2d<float, metal::access::read> shares [[texture(3)]],
    constant uint& channel [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const uint2 extent = texture_extent(source);
    const float2 ratio = float2(extent) / float2(texture_extent(output));
    const float3 pool = fold_footprint(Footprint(shading::sample_position(pixel) * ratio, ratio), extent, float3(0.0F), [&](const uint2 at, const float share, const float3 held) {
        const float height = source.read(at)[channel & 3U];
        const float origin = held.x > 0.0F ? held.z : height;
        return present(height) ? float3(held.xy + share * read_or(shares, at, float4(1.0F)).r * float2(1.0F, height - origin), origin) : held;
    });
    output.write(float4(present(pool.z + pool.y / pool.x, pool.x > 0.0F), 0.0F, 0.0F, 1.0F), pixel);
    write_bound(filled, float4(pool.x), pixel);
}

[[kernel]] void imaging_height_fill(metal::texture2d<float, metal::access::read_write> heights [[texture(0)]],
    metal::texture2d<float, metal::access::read> coarser [[texture(1)]],
    constant imaging_relief_domain& domain [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const auto around = [&] {
        const float2 at = shading::sample_position(pixel) * float2(texture_extent(coarser)) / float2(texture_extent(heights)) - 0.5F;
        const float2 base = metal::floor(at);
        const float2 share = at - base;
        const float2 sum = unrolled<0, 4>(float2(0.0F), [&](const int index, const float2 held) {
            const int2 corner(index & 1, index >> 1);
            const float height = texel(coarser, int2(base) + corner, domain.across, domain.down).r;
            const float2 weight = metal::select(1.0F - share, share, corner != 0);
            return present(height) ? held + weight.x * weight.y * float2(height, 1.0F) : held;
        });
        return float4(present(sum.x / sum.y, sum.y > 0.0F), 0.0F, 0.0F, 1.0F);
    };
    present(heights.read(pixel).r) ? void() : heights.write(around(), pixel);
}

// --- [INTEGRATION]

[[kernel]] void relief_slopes(metal::texture2d<float, metal::access::write> slopes [[texture(0)]],
    metal::texture2d<float, metal::access::write> joints [[texture(1)]],
    metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(3)]],
    constant imaging_relief_domain& domain [[buffer(1)]],
    const device packed_ushort2* sites [[buffer(2)]]) {
    constexpr float borrowed = 0x1p-8F;
    const uint2 pixel = grid_position();
    const Covered_sites covered{sites, texture_extent(normals)};
    const uint2 site = covered.nearest(pixel);
    const float2 found = normal_slope(raster_up(normals.read(site).xyz));
    const auto squared = [](const uint2 from, const uint2 to) { return metal::length_squared(float2(int2(to) - int2(from))); };
    const auto joint = [&](const int2 step) {
        const int2 near = texel_index(domain, int2(pixel) - step, covered.extent);
        const auto weighed = [&] {
            const uint2 before = uint2(near);
            const uint2 other = covered.nearest(before);
            const bool alike = metal::is_null_texture(charts) || charts.read(site).x == charts.read(other).x;
            const bool beside = squared(site, other) <= metal::max3(2.0F, squared(pixel, site), squared(before, other));
            return !alike ? 0.0F : covered.covers(pixel) && covered.covers(before) ? 1.0F : beside ? borrowed : 0.0F;
        };
        return metal::all(near >= 0) ? weighed() : 1.0F;
    };
    slopes.write(float4(metal::select(float2(0.0F), found, metal::isfinite(found)), 0.0F, 1.0F), pixel);
    metal::is_null_texture(joints) ? void() : joints.write(float4(joint(int2(1, 0)), joint(int2(0, 1)), 0.0F, 1.0F), pixel);
}

// --- [TRANSPORT]

[[host_name("imaging_relief_downslope")]] [[kernel]] void relief_downslope(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(1)]],
    metal::texture2d<float, metal::access::read> positions [[texture(2)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(3)]],
    constant imaging_relief_downslope& settings [[buffer(0)]],
    constant imaging_relief_domain& domain [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const imaging_relief_domain own = domain_at(domain, positions, charts, pixel);
    const float2 pull = float2(settings.drift) - relief_dual(heights, own, shading::sample_position(pixel), settings.radius).slope / float2(own.texel_size);
    output.write(float4(safe_div(pull, float2(metal::length(pull) + settings.steepness)), 0.0F, 1.0F), pixel);
}

[[host_name("imaging_relief_transport")]] [[kernel]] void relief_transport(metal::array<metal::texture2d<float, metal::access::write>, imaging_relief_planes> outputs [[texture(0)]],
    metal::array<metal::texture2d<float, metal::access::sample>, imaging_relief_planes> sources [[texture(8)]],
    metal::texture2d<float, metal::access::sample> flow [[texture(16)]],
    metal::texture2d<float, metal::access::read> controls [[texture(17)]],
    constant imaging_relief_transport& settings [[buffer(0)]],
    constant imaging_relief_domain& domain [[buffer(1)]]) {
    struct Path {
        float2 at;
        float length;
        float level;
    };

    struct Load {
        Path path;
        Path found;
        metal::array<float4, imaging_relief_planes> sums;
        float weight MEANING("Sum of the shares for a mean, greatest rank for an extreme");
    };

    const uint2 pixel = grid_position();
    const Steps<imaging_relief_steps> steps(settings.steps);
    const float2 control = metal::is_null_texture(controls) ? float2(0.0F, 1.0F) : controls.read(pixel).xy;
    const float step = safe_div(settings.distance * control.y, float(steps.count));
    const float2 scale = float2(texture_extent(flow)) / float2(texture_extent(sources[0]));
    const auto turn = rotation(settings.angle + control.x);
    const auto velocity = [&](const float2 at) { return safe_div(turn * domain_sample(flow, domain, at * scale, 0.0F).xy, float2(domain.texel_size)); };
    const auto advanced = [&](const Path path) {
        const float2 moved = step * midway(path.at, -step, velocity);
        return Path{path.at - moved, path.length + metal::length(moved * float2(domain.texel_size)), span_level(metal::length(moved))};
    };
    const auto weight = [&](const Path path) __attribute__((always_inline)) { return metal::exp(-safe_div(path.length, settings.decay, INFINITY)); };
    const auto sampled = [&](const uint plane, const Path path) { return domain_sample(sources[plane], domain, path.at, path.level); };
    const auto planes = [&](const auto plane) { return collected<imaging_relief_planes>([&](const uint index) { return metal::is_null_texture(outputs[index]) ? float4(0.0F) : plane(index); }); };
    const auto here = planes([&](const uint plane) { return sources[plane].read(pixel); });
    const Path start{shading::sample_position(pixel), 0.0F, 0.0F};
    const bool averages = settings.carried == imaging_transport_average;
    const float sense = settings.carried == imaging_transport_highest ? 1.0F : -1.0F;
    const uint channel = metal::min(settings.channel, 3U);
    const float own = sources[0].read(pixel)[channel];
    const Load load = fold(steps, Load{start, start, here, float(averages)}, [&](const uint, const Load held) {
        const Path path = advanced(held.path);
        const float share = weight(path);
        const auto summed = [&] { return Load{path, path, planes([&](const uint plane) { return metal::fma(sampled(plane, path), float4(share), held.sums[plane]); }), held.weight + share}; };
        const auto ranked = [&] {
            const float rank = sense * share * (sampled(0U, path)[channel] - own);
            return rank > held.weight ? Load{path, path, held.sums, rank} : Load{path, held.found, held.sums, held.weight};
        };
        return averages ? summed() : ranked();
    });
    each(Steps<imaging_relief_planes>(), [&](const uint plane) {
        const auto extreme = [&] { return load.weight > 0.0F ? metal::mix(here[plane], sampled(plane, load.found), weight(load.found)) : here[plane]; };
        metal::is_null_texture(outputs[plane]) ? void() : outputs[plane].write(averages ? load.sums[plane] / load.weight : extreme(), pixel);
    });
}
