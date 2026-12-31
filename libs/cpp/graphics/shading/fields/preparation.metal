#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/textures.h"

#include "evaluation.h"
#include "preparation.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto distribution_reached(const float value, device field_distribution& distribution) -> void {
    const bool valid = metal::isfinite(value);
    const uint order = ordered_float(value);
    const uint2 limits = metal::simd_max(valid ? uint2(~order, order) : uint2(0U));
    const uint count = metal::simd_sum(uint(valid));
    const auto reached = [&] {
        metal::atomic_fetch_max_explicit(reinterpret_cast<device metal::atomic_uint*>(&distribution.below), limits.x, metal::memory_order_relaxed);
        metal::atomic_fetch_max_explicit(reinterpret_cast<device metal::atomic_uint*>(&distribution.above), limits.y, metal::memory_order_relaxed);
        metal::atomic_fetch_add_explicit(reinterpret_cast<device metal::atomic_uint*>(&distribution.count), count, metal::memory_order_relaxed);
    };
    metal::simd_is_first() && count != 0U ? reached() : void();
}

static inline auto distribution_counted(const float value, device field_distribution& distribution) -> void {
    const float least = float_of(~distribution.below);
    const float most = float_of(distribution.above);
    const auto counted = [&] {
        const float share = linearstep(least, most, value);
        const uint bin = metal::min(uint(share * float(field_distribution_bins)), uint(field_distribution_bins) - 1U);
        return histogram_vote(reinterpret_cast<device metal::atomic_uint*>(distribution.bins), bin, 1U);
    };
    static_cast<void>(metal::isfinite(value) ? counted() : 0U);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE("shading_fields_plane", kernel, fields_plane, Field_textures FIELD_KINDS(FIELD_TYPE_AFTER));
INSTANTIATE("shading_fields_box", kernel, fields_box, void FIELD_KINDS(FIELD_TYPE_AFTER));
INSTANTIATE("shading_fields_points", kernel, fields_points, void FIELD_KINDS(FIELD_TYPE_AFTER));

[[kernel]] void shading_moments_reduced(const metal::texture2d<float, metal::access::read> finer [[texture(0)]], const metal::texture2d<float, metal::access::write> coarser [[texture(1)]]) {
    const uint2 cell = grid_position();
    const uint2 last = texture_extent(finer) - 1U;
    const auto tap = [&](const uint2 step) { return finer.read(metal::min(2U * cell + step, last)); };
    const auto lanes = metal::transpose(metal::float4x4(tap(uint2(0U, 0U)), tap(uint2(1U, 0U)), tap(uint2(0U, 1U)), tap(uint2(1U, 1U))));
    const auto mean = [](const float4 taps) { return metal::dot(taps, float4(0.25F)); };
    const float level = mean(lanes[0]);
    const float4 apart = lanes[0] - level;
    coarser.write(float4(level, mean(lanes[1] + apart * apart), 2.0F * mean(lanes[2]), 2.0F * mean(lanes[3])), cell);
}

[[kernel]] void shading_area_reached(const metal::texture2d<float, metal::access::read> values [[texture(0)]], device field_distribution& distribution [[buffer(0)]]) {
    distribution_reached(values.read(grid_position()).x, distribution);
}

[[kernel]] void shading_area_counted(const metal::texture2d<float, metal::access::read> values [[texture(0)]], device field_distribution& distribution [[buffer(0)]]) {
    distribution_counted(values.read(grid_position()).x, distribution);
}

[[kernel]] void shading_pieces_reached(const device packed_float4* values [[buffer(1)]], device field_distribution& distribution [[buffer(0)]]) {
    distribution_reached(values[grid_position().x].x, distribution);
}

[[kernel]] void shading_pieces_counted(const device packed_float4* values [[buffer(1)]], device field_distribution& distribution [[buffer(0)]]) {
    distribution_counted(values[grid_position().x].x, distribution);
}
