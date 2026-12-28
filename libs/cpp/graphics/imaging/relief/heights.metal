#include <metal_stdlib>

#include "domain.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "heights.h"

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Height_fit {
    float3 metric;
    float2 response;

    auto determinant() const -> float { return metal::fma(metric.x, metric.z, -metric.y * metric.y); }

    auto full_rank() const -> bool { return determinant() > FLT_EPSILON * (metric.x + metric.z) * (metric.x + metric.z); }

    auto added(const float2 offset, const float rise, const float coverage) const -> Height_fit {
        const float reach = metal::max(metal::abs(offset.x), metal::abs(offset.y));
        const float speed = rise / reach;
        const float2 axis = offset / reach;
        const float weight = coverage / metal::length_squared(axis);
        return present(speed) ? Height_fit{metric + weight * float3(axis.x * axis, axis.y * axis.y), response + weight * speed * axis} : *this;
    }

    auto slope() const -> float2 {
        const auto [xx, xy, yy] = metric;
        const float2 solved = float2(yy, xx) * response - xy * response.yx;
        const float2 projected = float2(xx, yy) * response + xy * response.yx;
        return full_rank() ? solved / determinant() : safe_div(projected, float2((xx + yy) * (xx + yy)));
    }
};

struct Block_rise {
    float2 within;
    float2 onward;
    float twist;

    static auto of(const metal::texture2d<float, metal::access::read> rises, const int2 block) -> Block_rise {
        const auto [corner, right] = clamped_pair<2, 1>(rises, 2 * block);
        const auto [below, opposite] = clamped_pair<2, 1>(rises, 2 * block, int2(0, 1));
        const float2 paired = float2(2 * block + 1 < int2(texture_extent(rises)));
        const float2 far(below.x, right.y);
        return {0.5F * paired * (corner.xy + far), 0.5F * (opposite.xy + float2(right.x, below.y)), 0.5F * paired.x * paired.y * metal::dot(far - corner.xy, float2(1.0F))};
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [MEASURES]

[[kernel]] void height_normals(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> heights [[texture(1)]],
    metal::texture2d<float, metal::access::write> moments [[texture(2)]],
    metal::texture2d<float, metal::access::read> normals [[texture(3)]],
    metal::texture2d<float, metal::access::read> spreads [[texture(4)]],
    constant Relief_domain& domain [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const bool measured = metal::is_null_texture(normals);
    const uint2 extent = measured ? texture_extent(heights) : texture_extent(normals);
    const float2 ratio = float2(extent) / float2(texture_extent(output));
    const auto rising = [&](const uint2 at) { return float4(raster_up(float3(surface_slope(heights, domain, at), 0.0F)), float(present(heights.read(at).r))); };
    const auto stated = [&](const uint2 at) {
        const float4 normal = normals.read(at);
        const float2 slope = normal_slope(normal.xyz);
        return present(slope) ? float4(slope, 0.0F, normal.w) : float4(0.0F);
    };
    const auto summed = fold_footprint(Footprint(shading::sample_position(pixel) * ratio, ratio), extent, metal::float2x4(0.0F), [&](const uint2 at, const float share, const metal::float2x4 held) {
        const float4 slope = measured ? rising(at) : stated(at);
        const float3 spread = read_or(spreads, at, float4(0.0F)).xyz + slope.xxy * slope.xyy;
        return held + share * slope.w * metal::float2x4(float4(slope.xyz, 1.0F), float4(spread, 0.0F));
    });
    const float covered = summed[0].w;
    const float2 mean = safe_div(summed[0].xy, float2(covered));
    const float3 variance = metal::max(safe_div(summed[1].xyz, float3(covered)) - mean.xxy * mean.xyy, float3(0.0F, -INFINITY, 0.0F));
    output.write(float4(slope_normal(mean), metal::saturate(covered)), pixel);
    write_bound(moments, float4(variance, 1.0F), pixel);
}

[[kernel]] void height_normals_projected(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> heights [[texture(1)]],
    metal::texture2d<float, metal::access::read> positions [[texture(2)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(3)]],
    metal::texture2d<float, metal::access::read> normals [[texture(4)]],
    metal::texture2d<float, metal::access::read> tangents [[texture(5)]]) {
    const uint2 pixel = grid_position();
    const float4 point = positions.read(pixel);
    const float4 frame = tangents.read(pixel);
    const float height = heights.read(pixel).r;
    const float3 normal = safe_normalize(normals.read(pixel).xyz);
    const float3 along = safe_normalize(frame.xyz);
    const float3 aligned = along - normal * metal::dot(along, normal);
    const bool framed = present(frame) && frame.w != 0.0F && metal::any(normal != 0.0F) && metal::length_squared(aligned) > FLT_EPSILON;
    const auto solved = [&] {
        const float3 tangent = safe_normalize(aligned);
        const metal::float3x2 axes = metal::transpose(metal::float2x3(tangent, metal::sign(frame.w) * metal::cross(normal, tangent)));
        const auto connected = same_chart(charts, pixel);
        const uint2 extent = texture_extent(positions);
        const auto around = [&](const int2 first, const Height_fit start) {
            const int2 aside(-first.y, first.x);
            return fold(Steps<4U>(), start, [&](const uint quarters, const Height_fit fit) {
                const uint2 at = uint2(int2(pixel) + (1 - int(quarters & 2U)) * metal::select(first, aside, (quarters & 1U) != 0U));
                const float4 other = metal::all(at < extent) && connected(at) ? positions.read(at) : float4(0.0F);
                return other.w > 0.0F && present(other) ? fit.added(axes * (other.xyz - point.xyz), heights.read(at).r - height, metal::saturate(other.w)) : fit;
            });
        };
        const Height_fit beside = around(int2(1, 0), Height_fit{});
        const Height_fit fit = beside.full_rank() ? beside : around(int2(1, 1), beside);
        return float4(slope_normal(fit.slope()), metal::saturate(point.w));
    };
    output.write(point.w > 0.0F && present(point) && present(height) && framed ? solved() : float4(0.0F, 0.0F, 1.0F, 0.0F), pixel);
}

[[kernel]] void relief_curvature(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(1)]],
    constant Relief_curvature& settings [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const auto [convexity, axis] = principal_curvature(relief_dual(heights, domain, shading::sample_position(pixel), settings.radius), domain.texel_size);
    output.write(float4(convexity, axis), pixel);
}

[[kernel]] void relief_level(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::write> filled [[texture(2)]],
    metal::texture2d<float, metal::access::read> shares [[texture(3)]],
    constant uint& channel [[buffer(0)]]) {
    struct Pool {
        float2 moments;
        float pivot;
    };

    const uint2 pixel = grid_position();
    const uint2 extent = texture_extent(source);
    const float2 ratio = float2(extent) / float2(texture_extent(output));
    const auto [moments, pivot] = fold_footprint(Footprint(shading::sample_position(pixel) * ratio, ratio), extent, Pool{float2(0.0F), 0.0F}, [&](const uint2 at, const float share, const Pool held) {
        const float height = source.read(at)[channel & 3U];
        const float origin = held.moments.x > 0.0F ? held.pivot : height;
        return present(height) ? Pool{held.moments + share * read_or(shares, at, float4(1.0F)).r * float2(1.0F, height - origin), origin} : held;
    });
    output.write(float4(present(pivot + moments.y / moments.x, moments.x > 0.0F), 0.0F, 0.0F, 1.0F), pixel);
    write_bound(filled, float4(moments.x), pixel);
}

[[kernel]] void imaging_height_fill(
    metal::texture2d<float, metal::access::read_write> heights [[texture(0)]], metal::texture2d<float, metal::access::read> coarser [[texture(1)]], constant Relief_domain& domain [[buffer(1)]]) {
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

[[kernel]] void relief_rises(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> normals [[texture(1)]],
    metal::texture2d<float, metal::access::read> finer [[texture(2)]],
    constant Relief_domain& domain [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const auto stated = [&] {
        const auto slope = [&](const int2 offset) {
            const float2 found = normal_slope(raster_up(texel(normals, int2(pixel) + offset, domain.across, domain.down).xyz));
            return metal::select(float2(0.0F), found, metal::isfinite(found));
        };
        return 0.5F * float2(domain.texel_size) * (slope(int2(0)) + float2(slope(int2(1, 0)).x, slope(int2(0, 1)).y));
    };
    const auto reduced = [&] {
        const auto block = [&](const uint2 step) { return Block_rise::of(finer, int2((pixel + step) % texture_extent(output))); };
        const Block_rise own = block(uint2(0U));
        return own.onward + 0.5F * (own.within + float2(block(uint2(1U, 0U)).within.x, block(uint2(0U, 1U)).within.y));
    };
    output.write(float4(metal::is_null_texture(normals) ? reduced() : stated(), 0.0F, 1.0F), pixel);
}

[[kernel]] void relief_heights(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> rises [[texture(1)]],
    metal::texture2d<float, metal::access::read> coarse [[texture(2)]]) {
    const uint2 pixel = grid_position();
    const Block_rise block = Block_rise::of(rises, int2(pixel / 2U));
    const float2 side = float2(pixel % 2U) - 0.5F;
    const float mean = read_or(coarse, pixel / 2U, float4(0.0F)).r;
    output.write(float4(mean + metal::dot(side, block.within) + side.x * side.y * block.twist, 0.0F, 0.0F, 1.0F), pixel);
}

[[kernel]] void relief_relaxation(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> rises [[texture(1)]],
    metal::texture2d<float, metal::access::read> heights [[texture(2)]],
    constant Relief_relaxation& settings [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const float height = heights.read(pixel).r;
    const float2 stiffness = float2(domain.texel_size).yx * float2(domain.texel_size).yx;
    const auto pulled = [&](const int2 step) {
        const int2 at = texel_index(domain, int2(pixel) + step, texture_extent(rises));
        const auto met = [&] {
            const float rise = metal::dot(rises.read(step.x + step.y > 0 ? pixel : uint2(at)).xy, float2(step));
            return metal::dot(stiffness, metal::abs(float2(step))) * float2(heights.read(uint2(at)).r - height - rise, 1.0F);
        };
        return metal::all(at >= 0) && metal::any(at != int2(pixel)) ? met() : float2(0.0F);
    };
    const float2 pull = pulled(int2(1, 0)) + pulled(int2(-1, 0)) + pulled(int2(0, 1)) + pulled(int2(0, -1));
    output.write(float4(height + settings.relaxation * safe_div(pull.x, pull.y), 0.0F, 0.0F, 1.0F), pixel);
}

// --- [TRANSPORT]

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
    const auto planes = [&](const auto plane) { return collected<relief_planes>([&](const uint index) { return metal::is_null_texture(outputs[index]) ? float4(0.0F) : plane(index); }); };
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
