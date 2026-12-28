#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "structure_tensor.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint stated_source [[function_constant(structure_constant_source)]];
constant uint structure_source = is_function_constant_defined(stated_source) ? stated_source : uint(structure_source_picture);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_structure_tensor(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> outlines [[texture(2)]]) {
    constexpr float strongest = 4096.0F;
    const uint2 position = grid_position();
    const float2 at = shading::sample_position(position);
    const float2 extent = float2(texture_extent(source));
    const Outline_marks marks{outlines};
    const bool covering = structure_source == structure_source_positions;
    const float4 center = source.read(position);
    const auto taps = clamped_window(source, int2(position), center);
    const auto shown = [&](const uint tap) {
        const float2 place = at + float2(int2(tap % 3U, tap / 3U) - 1);
        return metal::all(place > 0.0F && place < extent) && (!covering || taps[tap].w > 0.0F) && !marks.between(at / extent, place / extent);
    };
    const auto tap = [&](const uint index) {
        const uint opposite = 8U - index;
        return shown(index) ? taps[index].rgb : shown(opposite) ? 2.0F * center.rgb - taps[opposite].rgb : center.rgb;
    };
    const auto window = collected<9U>(tap);
    const auto scharr = [&](const uint along, const uint aside) {
        const auto rise = [&](const uint row) { return window[4U + along + row * aside - aside] - window[4U - along + row * aside - aside]; };
        return (3.0F * (rise(0U) + rise(2U)) + 10.0F * rise(1U)) / 32.0F;
    };
    const float3 across = scharr(1U, 3U);
    const float3 down = scharr(3U, 1U);
    const auto bent = [&] {
        const float3 normal = safe_normalize(metal::cross(across, down));
        const auto bend = [&](const float3 change) { return metal::dot(normal, change); };
        const float3 bends(bend(window[5] - 2.0F * window[4] + window[3]), bend(0.25F * (window[8] - window[2] - window[6] + window[0])), bend(window[7] - 2.0F * window[4] + window[1]));
        const float3 metric = structure_tensor(across, down);
        const metal::float2x2 second(bends.xy, bends.yz);
        const metal::float2x2 turned = second * metal::float2x2(float2(metric.z, -metric.y), float2(-metric.y, metric.x)) * second;
        const float area = metric.x * metric.z - metric.y * metric.y;
        return center.w > 0.0F ? safe_div(float3(turned[0], turned[1].y), float3(area)) : float3(0.0F);
    };
    const auto measured = [&] {
        switch (Structure_source(structure_source)) {
        case structure_source_picture:
            return structure_tensor(across, down);
        case structure_source_positions:
            return bent();
        case structure_source_vectors:
            return structure_along(center.xy);
        }
    };
    const float3 tensor = measured();
    output.write(float4(present(tensor) ? tensor * metal::min(1.0F, safe_div(strongest, tensor.x + tensor.z, 1.0F)) : float3(0.0F), 1.0F), position);
}

[[kernel]] void imaging_structure_gather(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> finer [[texture(1)]],
    metal::texture2d<float, metal::access::read> outlines [[texture(2)]],
    constant imaging_structure_level& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Outline_marks marks{outlines};
    const Halved_grid own{uint2(record.width, record.height), record.level};
    const Halved_grid below = own.below();
    const float2 extent = float2(own.base);
    const float2 center = own.center(int2(position)) / extent;
    const float4 sum = fold(Steps<4U>(), float4(0.0F), [&](const uint index, const float4 held) {
        const int2 cell = 2 * int2(position) + int2(uint2(index, index >> 1U) & 1U);
        return below.holds(cell) && !marks.between(center, below.center(cell) / extent) ? held + float4(finer.read(uint2(cell)).xyz, 1.0F) : held;
    });
    output.write(float4(sum.xyz / metal::max(sum.w, 1.0F), 1.0F), position);
}

[[kernel]] void imaging_structure_spread(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> gathered [[texture(1)]],
    metal::texture2d<float, metal::access::read> coarser [[texture(2)]],
    metal::texture2d<float, metal::access::read> outlines [[texture(3)]],
    metal::texture2d<float, metal::access::read> under [[texture(4)]],
    constant imaging_structure_level& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Outline_marks marks{outlines};
    const Halved_grid grid{uint2(record.width, record.height), record.level};
    const Halved_grid above = grid.above();
    const float2 extent = float2(grid.base);
    const float2 center = grid.center(int2(position)) / extent;
    const auto around = [&] {
        return fold_above(int2(position), float4(0.0F), [&](const int2 cell, const float share, const float4 held) {
            const auto met = [&] {
                const float4 found = coarser.read(uint2(cell));
                return held + share * float4(Orientation::doubled(found.xyz), found.w, 1.0F);
            };
            return above.holds(cell) && !marks.between(center, above.center(cell) / extent) ? met() : held;
        });
    };
    const float4 sum = metal::is_null_texture(coarser) ? float4(0.0F) : around();
    const float3 wide = safe_div(sum.xyz, float3(sum.w));
    const float cells = float(1U << record.level) * float(1U << record.level);
    const float smoothed = sum.w > 0.0F ? metal::saturate((record.structure.deviation * record.structure.deviation - (cells - 1.0F) / 3.0F) / cells) : 0.0F;
    const float3 tensor = gathered.read(position).xyz;
    const float energy = tensor.x + tensor.z;
    const float2 own = Orientation::doubled(tensor) * safe_div(energy, energy + record.structure.faint * record.structure.faint);
    const auto filled = [](const float3 found, const float2 beyond) { return float3(found.xy + (1.0F - metal::saturate(metal::length(found.xy))) * beyond, found.z); };
    const float3 held = metal::mix(filled(float3(own, metal::length(own)), wide.xy), wide, smoothed);
    const auto below = [&] {
        const float4 last = under.read(position);
        return filled(float3(held.xy, held.z + (1.0F - held.z) * last.w), Orientation::doubled(last.xyz));
    };
    const float3 stated = metal::is_null_texture(under) ? held : below();
    output.write(float4(Orientation::tensor(stated.xy), stated.z), position);
}

[[kernel]] void imaging_structure_blur(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float> tensor [[texture(1)]], constant float2& deviation [[buffer(0)]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    constexpr uint pairs = 16U;
    const uint2 position = grid_position();
    const float2 at = shading::sample_position(position);
    const float sigma = metal::max(deviation.x, deviation.y);
    const float2 axis = deviation / metal::max(sigma, FLT_MIN);
    const float4 sum = fold(Steps<pairs>(metal::ceil(1.5F * sigma)), float4(tensor.sample(linear, at).xyz, 1.0F), [&](const uint step, const float4 held) {
        const float near = float(2U * step + 1U);
        const float2 weights = gaussian_weight(float2(near * near, (near + 1.0F) * (near + 1.0F)), sigma);
        const float weight = weights.x + weights.y;
        const float2 reach = axis * (near + weights.y / metal::max(weight, FLT_MIN));
        return held + weight * float4(tensor.sample(linear, at + reach).xyz + tensor.sample(linear, at - reach).xyz, 2.0F);
    });
    output.write(float4(sum.xyz / sum.w, 1.0F), position);
}
