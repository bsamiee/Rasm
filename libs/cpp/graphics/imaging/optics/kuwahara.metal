#include <metal_stdlib>

#include "graphics/imaging/optics/kuwahara.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"

#pragma METAL fp math_mode(relaxed)

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto structure_frame(const float4 tensor, const float radius, const float eccentricity) -> float4 {
    const float trace = tensor.x + tensor.z;
    const float2 difference = float2(tensor.z - tensor.x, -2.0F * tensor.y);
    const float spread = metal::fast::length(difference);
    const float stretch = 1.0F + eccentricity * (trace > 0.0F ? spread / trace : 0.0F);
    const auto tangent = [&] {
        const float2 doubled = difference / spread;
        const float2 bisector = doubled.x < 0.0F ? float2(metal::abs(doubled.y), metal::copysign(1.0F - doubled.x, doubled.y)) : float2(1.0F + doubled.x, doubled.y);
        return bisector * metal::fast::rsqrt(metal::length_squared(bisector));
    };
    return float4(spread > 0.0F ? tangent() : float2(1.0F, 0.0F), radius * stretch, radius / stretch);
}

inline auto sector_weights(const float radius) {
    constexpr float sector_count = 8.0F;
    const float overlap = 2.0F / radius;
    const float cosine = metal::cospi(1.5F / sector_count);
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
    const auto corners = [at = int2(position), reach = parameters.reach](const metal::texture2d<float, metal::access::read> image) -> metal::float4x4 {
        return metal::float4x4(clamped(image, at + int2(0, reach)), clamped(image, at + reach), clamped(image, at), clamped(image, at + int2(reach, 0)));
    };
    const metal::float4x4 mean = corners(means);
    const metal::float4x4 square = corners(squares);
    const auto spread = [&](const int quadrant) -> float { return metal::dot((square[quadrant] - mean[quadrant] * mean[quadrant]).rgb, float3(1.0F)); };
    const float4 spreads = float4(spread(0), spread(1), spread(2), spread(3));
    const float least = metal::min(spreads.x, spreads.y);
    const bool3 nearer = spreads.yzw < float3(spreads.x, least, metal::min(least, spreads.z));
    output.write(metal::select(metal::select(metal::select(mean[0], mean[1], bool4(nearer.x)), mean[2], bool4(nearer.y)), mean[3], bool4(nearer.z)), position);
}

[[kernel]] void kuwahara_sectors(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> structure [[texture(2)]],
    constant Kuwahara_sectors_parameters& parameters [[buffer(0)]],
    constant rasm_metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float4 pixel = source.read(position);
    const float4 frame = structure_frame(structure.read(position), parameters.radius, parameters.eccentricity);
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
        const auto weights = sector_weights(parameters.radius);
        const auto tap = [&](const int2 offset) -> float4 { return float4(clamped(source, int2(position) + offset).rgb, 1.0F); };
        const auto fold = [&](const auto& self, const metal::array<metal::float4x4, 4> state, const int3 at) -> float4 {
            const float2 disk = float2(at.xy) * axes;
            return at.y <= bottom ? self(self,
                                        at.x <= at.z && metal::length_squared(disk) <= 1.0F ? gathered(state, weights(disk), metal::float2x4(tap(at.xy), tap(-at.xy))) : state,
                                        at.x < at.z ? at + int3(1, 0, 0) : row(at.y + 1))
                                  : reduce_sectors(state, parameters.sharpness);
        };
        const float4 total = fold(fold, gathered({}, weights(float2(0.0F)) * 0.5F, metal::float2x4(center, center)), int3(1, 0, row(0).z));
        return float4(total.rgb / total.w, pixel.a);
    };
    output.write(metal::max(frame.z, frame.w) >= 1.0F ? filtered() : pixel, position);
}
