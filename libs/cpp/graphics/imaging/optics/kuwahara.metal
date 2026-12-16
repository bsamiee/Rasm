#include <metal_stdlib>

#include "graphics/imaging/optics/kuwahara.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"
#include "graphics/shading/varying.h"

#pragma METAL fp math_mode(relaxed)

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename Moments>
inline auto calmest(const Moments moments) -> float4 {
    const auto quadrant = [&](const int2 side) {
        const metal::float2x4 pair = moments(side);
        const float3 mean = pair[0].rgb;
        const float3 variance = metal::max(metal::fma(-mean, mean, pair[1].rgb), 0.0F);
        return metal::float2x4(pair[0], float4(metal::dot(variance, float3(1.0F))));
    };
    const auto quieter = [](const metal::float2x4 a, const metal::float2x4 b) { return b[1].x < a[1].x ? b : a; };
    return quieter(quieter(quadrant(int2(-1, 1)), quadrant(int2(1, 1))), quieter(quadrant(int2(-1, -1)), quadrant(int2(1, -1))))[0];
}

inline auto structure_frame(const float4 tensor, const float radius, const float eccentricity) -> float4 {
    const float trace = tensor.x + tensor.z;
    const float2 difference = float2(tensor.z - tensor.x, -2.0F * tensor.y);
    const float spread = metal::fast::length(difference);
    const float stretch = 1.0F + eccentricity * (trace > 0.0F ? metal::saturate(spread / trace) : 0.0F);
    const auto tangent = [&] {
        const float2 doubled = difference / spread;
        const float2 bisector = doubled.x < 0.0F ? float2(metal::abs(doubled.y), metal::copysign(1.0F - doubled.x, doubled.y)) : float2(1.0F + doubled.x, doubled.y);
        return metal::fast::normalize(bisector);
    };
    return float4(spread > 0.0F ? tangent() : float2(1.0F, 0.0F), radius * stretch, radius / stretch);
}

inline auto sector_weights(const float radius) {
    const float overlap = 2.0F / radius;
    const float cosine = metal::cospi(1.5F / 8.0F);
    const float envelope = (overlap + cosine) / (1.0F - cosine * cosine);
    return [=](const float2 disk) -> metal::float2x4 {
        const float4 projections = float4(disk.x, (disk.x - disk.y) * M_SQRT1_2_F, disk.y, (disk.x + disk.y) * M_SQRT1_2_F);
        const float4 bend = overlap - envelope * projections * projections;
        const float4 swing = float4(projections.zw, -projections.xy);
        const float4 low = metal::max(bend + swing, 0.0F);
        const float4 high = metal::max(bend - swing, 0.0F);
        const float norm = metal::max(metal::length_squared(low) + metal::length_squared(high), FLT_MIN);
        return metal::fast::exp(-M_PI_F * metal::length_squared(disk)) / norm * metal::float2x4(low * low, high * high);
    };
}

inline auto accrued(const metal::float4x4 sums, const metal::float2x4 weight, const metal::float2x4 taps) -> metal::float4x4 {
    return [&](const auto... channel) { return metal::float4x4(metal::fma(weight[0], float4(taps[0][channel]), metal::fma(weight[1], float4(taps[1][channel]), sums[channel]))...); }(0, 1, 2, 3);
}

[[gnu::always_inline]] inline auto gathered(const metal::array<metal::float4x4, 4> held, const metal::float2x4 weight, const metal::float2x4 taps) -> metal::array<metal::float4x4, 4> {
    const metal::float2x4 mirrored = metal::float2x4(weight[1], weight[0]);
    const metal::float2x4 squares = metal::float2x4(taps[0] * taps[0], taps[1] * taps[1]);
    return {{accrued(held[0], weight, taps), accrued(held[1], mirrored, taps), accrued(held[2], weight, squares), accrued(held[3], mirrored, squares)}};
}

inline auto reduce_sectors(const metal::array<metal::float4x4, 4>& state, const float sharpness) -> float4 {
    const float4 share = 1.0F / state[0][3];
    const auto weighted = [&](const metal::float4x4 sums, const metal::float4x4 squares) -> float4 {
        const auto variance = [&](const int channel) -> float4 {
            const float4 mean = sums[channel] * share;
            return metal::max(squares[channel] * share - mean * mean, 0.0F);
        };
        const float4 deviation = metal::fast::sqrt(variance(0) + variance(1) + variance(2));
        return share / (1.0F + metal::fast::powr(metal::max(deviation, FLT_MIN), float4(sharpness)));
    };
    const float4 near = weighted(state[0], state[2]);
    const float4 far = weighted(state[1], state[3]);
    return float4((near * state[0] + far * state[1]).rgb, metal::dot(near + far, state[0][3]));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void kuwahara_quadrants(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> means [[texture(1)]],
    metal::texture2d<float, metal::access::read> squares [[texture(2)]],
    constant Kuwahara_quadrants_parameters& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    output.write(calmest([&](const int2 side) {
        const uint2 corner = position + metal::select(uint2(0U), uint2(uint(parameters.reach)), side > 0);
        return metal::float2x4(means.read(corner), squares.read(corner));
    }),
        position);
}

[[kernel]] void kuwahara_quadrants_varied(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> integral [[texture(1)]],
    metal::texture2d<float, metal::access::read> squares [[texture(2)]],
    constant Kuwahara_quadrants_varied_parameters& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const int2 extent = int2(texture_extent(output));
    const float2 uv = (float2(position) + 0.5F) / float2(extent);
    const int reach = metal::max(0, int(metal::floor(varied(parameters.reach, uv))));
    const float side = float(reach) + 1.0F;
    const auto moments = [&](const int2 direction) {
        const int2 end = int2(position) + reach * direction;
        const int2 edge = metal::clamp(end, int2(0), extent - 1);
        const int2 low = metal::min(int2(position), edge);
        const int2 high = metal::max(int2(position), edge) + 1;
        const float2 extra = float2(metal::abs(end - edge));
        const auto mean = [&](const metal_table_texture table) {
            const auto strip = [&](const int y) __attribute__((always_inline)) {
                const auto at = [&](const int x) { return table.read(uint2(int2(x, y))); };
                const float4 row = at(high.x) - at(low.x);
                return extra.x > 0.0F ? row + extra.x * (at(edge.x + 1) - at(edge.x)) : row;
            };
            const float4 box = strip(high.y) - strip(low.y);
            const float4 sum = extra.y > 0.0F ? box + extra.y * (strip(edge.y + 1) - strip(edge.y)) : box;
            return sum / (side * side);
        };
        return metal::float2x4(mean(integral), mean(squares));
    };
    output.write(reach == 0 ? moments(int2(0))[0] : calmest(moments), position);
}

[[kernel]] void kuwahara_sectors(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> structure [[texture(2)]],
    constant Kuwahara_sectors_parameters& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float4 pixel = source.read(position);
    const float2 uv = (float2(position) + 0.5F) / float2(texture_extent(output));
    const float radius = varied(parameters.radius, uv);
    const float4 frame = structure_frame(structure.read(position), radius, parameters.eccentricity);
    const auto filtered = [&] {
        const float4 center = float4(pixel.rgb, 1.0F);
        const metal::float2x2 axes = metal::float2x2(frame.xy / frame.z, float2(-frame.y, frame.x) / frame.w);
        const metal::float2x2 form = axes * metal::transpose(axes);
        const float area = 1.0F / (frame.z * frame.z * frame.w * frame.w);
        const int bottom = int(metal::fast::length(frame.zw * frame.yx) + 1e-3F);
        const auto row = [&](const int down) -> int3 {
            const float middle = -form[0].y * float(down);
            const float reach = metal::fast::sqrt(metal::max(form[0].x - area * float(down * down), 0.0F));
            const float2 ends = (middle + float2(-reach, reach)) / form[0].x + float2(-1e-3F, 1e-3F);
            return int3(int(metal::ceil(ends.x)), down, int(metal::floor(ends.y)));
        };
        const auto weights = sector_weights(radius);
        const auto tap = [&](const int2 offset) -> float4 { return float4(clamped(source, int2(position) + offset).rgb, 1.0F); };
        const auto fold = [&](const auto& self, const metal::array<metal::float4x4, 4> state, const int3 at) -> float4 {
            const float2 disk = float2(at.xy) * axes;
            return at.y <= bottom ? self(self,
                                        at.x <= at.z && metal::length_squared(disk) <= 1.0F ? gathered(state, weights(disk), metal::float2x4(tap(at.xy), tap(-at.xy))) : state,
                                        at.x < at.z ? at + int3(1, 0, 0) : row(at.y + 1))
                                  : reduce_sectors(state, parameters.sharpness);
        };
        const float4 total = fold(fold, gathered({}, weights(float2(0.0F)) * 0.5F, metal::float2x4(center, center)), int3(1, 0, row(0).z));
        return total.w > 0.0F ? float4(total.rgb / total.w, pixel.a) : pixel;
    };
    output.write(metal::max(frame.z, frame.w) >= 1.0F ? filtered() : pixel, position);
}
