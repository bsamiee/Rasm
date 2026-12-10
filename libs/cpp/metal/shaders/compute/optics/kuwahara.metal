#include <metal_stdlib>

#include "metal/shaders/compute/optics/filtering.h"
#include "metal/shaders/shared/sampling.h"
#include "metal/shaders/shared/shader_types.h"

// --- [TYPES] ---------------------------------------------------------------------------

using Read = metal::texture2d<float, metal::access::read>;
using Write = metal::texture2d<float, metal::access::write>;

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constexpr constant uint kuwahara_sector_count = 8U;

static_assert(kuwahara_sector_count == 2U * 4U, "Kuwahara sector count must hold 4 mirrored pairs");

}

// --- [MODELS] --------------------------------------------------------------------------

namespace {

struct Structure_frame {
    float2 axis;
    float2 scale;
    int2 reach;
};

struct Sector_weights {
    float4 lower;
    float4 higher;
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto structure_frame(const float4 tensor, const float radius, const float eccentricity) -> Structure_frame {
    const float mean = (tensor.x + tensor.z) * 0.5F;
    const float root = metal::length(float2(tensor.x - tensor.z, 2.0F * tensor.y)) * 0.5F;
    const float angle = metal::atan2(-2.0F * tensor.y, tensor.z - tensor.x) * 0.5F;
    float cosine = 0.0F;
    const float sine = metal::sincos(angle, cosine);
    const float2 axis = float2(cosine, sine);
    const float stretch = 1.0F + eccentricity * (mean > 0.0F ? root / mean : 0.0F);
    const float2 scale = float2(radius * stretch, radius / stretch);
    const int2 reach = int2(metal::ceil(float2(metal::length(scale * axis), metal::length(scale * axis.yx))));
    return Structure_frame{axis, scale, reach};
}

inline auto sector_weights(const float2 disk, const float overlap, const float envelope) -> Sector_weights {
    const float distance = metal::dot(disk, disk);
    const float4 projections = float4(disk.x, (disk.x - disk.y) / M_SQRT2_F, disk.y, (disk.x + disk.y) / M_SQRT2_F);
    const float4 bend = overlap - envelope * projections * projections;
    const float4 swing = float4(projections.z, projections.w, -projections.x, -projections.y);
    const float4 low = metal::max(bend + swing, 0.0F);
    const float4 high = metal::max(bend - swing, 0.0F);
    const float norm = metal::max(metal::dot(low * low + high * high, float4(1.0F)), FLT_MIN);
    const float radial = metal::exp(-M_PI_F * distance) / norm;
    return Sector_weights{low * low * radial, high * high * radial};
}

inline auto reduce_sectors(const thread metal::array<float4, kuwahara_sector_count>& sums, const thread metal::array<float4, kuwahara_sector_count>& squares, const float sharpness) -> float3 {
    float3 total = float3(0.0F);
    float total_weight = 0.0F;
    for (uint sector = 0; sector < kuwahara_sector_count; ++sector) {
        const float4 sum = sums[sector];
        const float3 mean_color = sum.rgb / sum.w;
        const float3 variance = metal::max(squares[sector].rgb / sum.w - mean_color * mean_color, 0.0F);
        const float standard_deviation = metal::sqrt(variance.r + variance.g + variance.b);
        const float weight = 1.0F / (1.0F + metal::powr(metal::max(standard_deviation, FLT_MIN), sharpness));
        total += mean_color * weight;
        total_weight += weight;
    }
    return total / total_weight;
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void kuwahara_quadrants(Write output [[texture(0)]],
                                   Read means [[texture(1)]],
                                   Read squares [[texture(2)]],
                                   constant Kuwahara_quadrants_parameters& parameters [[buffer(0)]],
                                   const uint2 position [[thread_position_in_grid]]) {
    float4 chosen = float4(0.0F);
    float best = INFINITY;
    for (uint quadrant = 0; quadrant < 4; ++quadrant) {
        const int2 at = int2(position) + int2((quadrant & 1) != 0 ? parameters.reach : 0, quadrant < 2 ? parameters.reach : 0);
        const float4 mean = clamped(means, at);
        const float3 spread = (clamped(squares, at) - mean * mean).rgb;
        const float sum = spread.r + spread.g + spread.b;
        chosen = quadrant == 0 || sum < best ? mean : chosen;
        best = quadrant == 0 ? sum : metal::min(sum, best);
    }
    output.write(chosen, position);
}

[[kernel]] void structure_tensor(Write output [[texture(0)]], Read horizontal [[texture(1)]], Read vertical [[texture(2)]], const uint2 position [[thread_position_in_grid]]) {
    const float3 across = horizontal.read(position).rgb;
    const float3 down = vertical.read(position).rgb;
    output.write(float4(metal::dot(across, across), metal::dot(across, down), metal::dot(down, down), 0.0F), position);
}

[[kernel]] void kuwahara_sectors(Write output [[texture(0)]],
                                 Read source [[texture(1)]],
                                 Read structure [[texture(2)]],
                                 constant Kuwahara_sectors_parameters& parameters [[buffer(0)]],
                                 constant rasm_metal_grid_origin& origin [[buffer(1)]],
                                 const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float4 pixel = source.read(position);
    if (parameters.radius == 0.0F) {
        output.write(pixel, position);
        return;
    }
    const float overlap = 2.0F / parameters.radius;
    const float angle_step = 1.5F / float(kuwahara_sector_count);
    const float envelope = (overlap + metal::cospi(angle_step)) / metal::pow(metal::sinpi(angle_step), 2.0F);
    const Structure_frame frame = structure_frame(structure.read(position), parameters.radius, parameters.eccentricity);
    metal::array<float4, kuwahara_sector_count> sums;
    metal::array<float4, kuwahara_sector_count> squares;
    const float4 center = float4(pixel.rgb, 1.0F);
    for (uint sector = 0; sector < kuwahara_sector_count; ++sector) {
        sums[sector] = center / float(kuwahara_sector_count);
        squares[sector] = center * center / float(kuwahara_sector_count);
    }
    for (int down = 0; down <= frame.reach.y; ++down) {
        for (int across = down == 0 ? 1 : -frame.reach.x; across <= frame.reach.x; ++across) {
            const float2 disk = float2(frame.axis.x * float(across) + frame.axis.y * float(down), frame.axis.x * float(down) - frame.axis.y * float(across)) / frame.scale;
            if (metal::dot(disk, disk) > 1.0F) {
                continue;
            }
            const Sector_weights weights = sector_weights(disk, overlap, envelope);
            const float4 upper = float4(clamped(source, int2(position) + int2(across, down)).rgb, 1.0F);
            const float4 opposite = float4(clamped(source, int2(position) - int2(across, down)).rgb, 1.0F);
            constexpr uint half_count = kuwahara_sector_count / 2U;
            for (uint sector = 0; sector < half_count; ++sector) {
                sums[sector] += weights.lower[sector] * upper + weights.higher[sector] * opposite;
                squares[sector] += weights.lower[sector] * upper * upper + weights.higher[sector] * opposite * opposite;
                sums[sector + half_count] += weights.higher[sector] * upper + weights.lower[sector] * opposite;
                squares[sector + half_count] += weights.higher[sector] * upper * upper + weights.lower[sector] * opposite * opposite;
            }
        }
    }
    output.write(float4(reduce_sectors(sums, squares, parameters.sharpness), pixel.a), position);
}
