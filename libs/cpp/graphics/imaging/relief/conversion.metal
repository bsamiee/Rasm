#include <metal_stdlib>

#include "graphics/shading/grid.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/imaging/relief/conversion.h"

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Height_fit {
    float3 metric;
    float2 response;

    auto determinant() const -> float { return metal::fma(metric.x, metric.z, -metric.y * metric.y); }

    auto full_rank() const -> bool { return determinant() > FLT_EPSILON * (metric.x + metric.z) * (metric.x + metric.z); }

    auto added(const float2 offset, const float rise, const float coverage) const -> Height_fit {
        const float reach = metal::max(metal::abs(offset.x), metal::abs(offset.y));
        const float speed = reach > FLT_MIN ? rise / reach : INFINITY;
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

inline auto statistics_of(const float4 stored, const Relief_level level) -> Relief_statistics {
    const float own = stored[level.channel & 3U];
    return level.reduced != 0U ? Relief_statistics{stored.x, stored.y, stored.z, stored.w} : Relief_statistics{own, own, own, 0.0F};
}

inline auto quarter_turned(const int2 step, const uint quarters) -> int2 {
    const int2 aside = (quarters & 1U) != 0U ? int2(-step.y, step.x) : step;
    return (quarters & 2U) != 0U ? -aside : aside;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void height_normals(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> heights [[texture(1)]],
    metal::texture2d<float, metal::access::write> moments [[texture(2)]],
    constant Relief_domain& domain [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const uint2 extent = texture_extent(heights);
    const float2 ratio = float2(extent) / float2(texture_extent(output));
    const auto summed = fold_footprint(Footprint(shading::sample_position(pixel) * ratio, ratio), extent, metal::float2x3(0.0F), [&](const uint2 at, const float share, const metal::float2x3 held) {
        const float3 slope = raster_up(float3(surface_slope(heights, domain, at), 0.0F));
        return held + share * metal::float2x3(slope, slope.xyx * slope.xyy);
    });
    const float3 mean = summed[0];
    const float3 variance = metal::max(summed[1] - mean.xyx * mean.xyy, float3(0.0F, 0.0F, -INFINITY));
    output.write(float4(slope_normal(mean.xy), 1.0F), pixel);
    metal::is_null_texture(moments) ? void() : moments.write(float4(variance, 1.0F), pixel);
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
        const int2 last = int2(texture_extent(positions)) - 1;
        const auto around = [&](const int2 first, const Height_fit start) {
            return fold(Steps<4U>(), start, [&](const uint quarters, const Height_fit fit) {
                const uint2 at = uint2(metal::clamp(int2(pixel) + quarter_turned(first, quarters), int2(0), last));
                const float4 other = positions.read(at);
                return connected(at) && other.w > 0.0F && present(other) ? fit.added(axes * (other.xyz - point.xyz), heights.read(at).r - height, metal::saturate(other.w)) : fit;
            });
        };
        const Height_fit beside = around(int2(1, 0), Height_fit{});
        const Height_fit fit = beside.full_rank() ? beside : around(int2(1, 1), beside);
        return float4(slope_normal(fit.slope()), metal::saturate(point.w));
    };
    output.write(point.w > 0.0F && present(point) && present(height) && framed ? solved() : float4(0.0F, 0.0F, 1.0F, 0.0F), pixel);
}

[[kernel]] void relief_statistics(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    constant Relief_level& level [[buffer(0)]]) {
    struct Pool {
        float3 moments;
        float2 range;
        float pivot;
    };

    const uint2 pixel = grid_position();
    const uint2 extent = texture_extent(source);
    const float2 ratio = float2(extent) / float2(texture_extent(output));
    const auto [moments, range, pivot] = fold_footprint(
        Footprint(shading::sample_position(pixel) * ratio, ratio), extent, Pool{float3(0.0F), float2(INFINITY, -INFINITY), 0.0F}, [&](const uint2 at, const float share, const Pool held) {
            const Relief_statistics part = statistics_of(source.read(at), level);
            const float origin = held.moments.x > 0.0F ? held.pivot : part.mean;
            const float offset = part.mean - origin;
            const float3 counted = share * float3(1.0F, offset, part.variance + offset * offset);
            return present(offset) ? Pool{held.moments + counted, float2(metal::min(held.range.x, part.minimum), metal::max(held.range.y, part.maximum)), origin} : held;
        });
    const float2 mean = moments.yz / moments.x;
    output.write(float4(pivot + mean.x, range, metal::max(0.0F, mean.y - mean.x * mean.x)), pixel);
}

[[kernel]] void relief_rises(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> normals [[texture(1)]],
    constant Relief_domain& domain [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const auto slope = [&](const int2 offset) { return normal_slope(raster_up(texel(normals, int2(pixel) + offset, domain.across, domain.down).xyz)); };
    const float2 next(slope(int2(1, 0)).x, slope(int2(0, 1)).y);
    output.write(float4(0.5F * float2(domain.texel_size) * (slope(int2(0)) + next), 0.0F, 1.0F), pixel);
}

[[kernel]] void relief_rises_reduced(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> rises [[texture(1)]]) {
    const uint2 pixel = grid_position();
    const auto block = [&](const uint2 step) { return Block_rise::of(rises, int2((pixel + step) % texture_extent(output))); };
    const Block_rise own = block(uint2(0U));
    const float2 next(block(uint2(1U, 0U)).within.x, block(uint2(0U, 1U)).within.y);
    output.write(float4(own.onward + 0.5F * (own.within + next), 0.0F, 1.0F), pixel);
}

[[kernel]] void relief_heights(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> rises [[texture(1)]],
    metal::texture2d<float, metal::access::read> coarse [[texture(2)]]) {
    const uint2 pixel = grid_position();
    const Block_rise block = Block_rise::of(rises, int2(pixel / 2U));
    const float2 side = float2(pixel % 2U) - 0.5F;
    const float mean = metal::is_null_texture(coarse) ? 0.0F : coarse.read(pixel / 2U).r;
    output.write(float4(mean + metal::dot(side, block.within) + side.x * side.y * block.twist, 0.0F, 0.0F, 1.0F), pixel);
}

[[kernel]] void relief_relaxation(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> rises [[texture(1)]],
    metal::texture2d<float, metal::access::read> heights [[texture(2)]],
    constant Relief_relaxation& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const float height = heights.read(pixel).r;
    const float2 stiffness = float2(settings.domain.texel_size).yx * float2(settings.domain.texel_size).yx;
    const auto pulled = [&](const int2 step) {
        const int2 at = texel_index(settings.domain, int2(pixel) + step, texture_extent(rises));
        const auto met = [&] {
            const float rise = metal::dot(rises.read(step.x + step.y > 0 ? pixel : uint2(at)).xy, float2(step));
            return metal::dot(stiffness, metal::abs(float2(step))) * float2(heights.read(uint2(at)).r - height - rise, 1.0F);
        };
        return metal::all(at >= 0) && metal::any(at != int2(pixel)) ? met() : float2(0.0F);
    };
    const float2 pull = pulled(int2(1, 0)) + pulled(int2(-1, 0)) + pulled(int2(0, 1)) + pulled(int2(0, -1));
    output.write(float4(height + settings.relaxation * safe_div(pull.x, pull.y), 0.0F, 0.0F, 1.0F), pixel);
}

[[kernel]] void relief_histogram(metal::texture2d<float, metal::access::read> source [[texture(0)]],
    metal::texture2d<float, metal::access::read> range [[texture(1)]],
    constant Relief_level& level [[buffer(0)]],
    device metal::atomic_uint* bins [[buffer(2)]],
    constant uint& count [[buffer(3)]]) {
    const float value = statistics_of(source.read(grid_position()), {0U, level.channel}).mean;
    const Relief_statistics held = statistics_of(range.read(uint2(0U)), {1U, 0U});
    const float place = metal::saturate(safe_div(value - held.minimum, held.maximum - held.minimum)) * float(count);
    histogram_vote(bins, present(value) ? metal::min(uint(place), count - 1U) : 0U, uint(present(value)));
}

[[kernel]] void chart_padding(metal::array<metal::texture2d<float, metal::access::write>, relief_planes> outputs [[texture(0)]],
    metal::array<metal::texture2d<float, metal::access::sample>, relief_planes> sources [[texture(8)]],
    const device uint* donors [[buffer(2)]]) {
    const uint2 pixel = grid_position();
    const uint width = sources[0].get_width();
    const uint donor = donors[pixel.y * width + pixel.x];
    const uint2 from = donor == UINT_MAX ? pixel : uint2(donor % width, donor / width);
    each(Steps<relief_planes>(), [&](const uint plane) { metal::is_null_texture(outputs[plane]) ? void() : outputs[plane].write(sources[plane].read(from), pixel); });
}
