#include <metal_stdlib>

#include "graphics/imaging/color/blue_noise.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/sampling.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Voids {
    float4 crowding;
    uint4 sites;

    static auto none() -> Voids { return {float4(INFINITY), uint4(~0U)}; }

    auto wider(const Voids other) const -> Voids {
        const bool4 emptier = other.crowding < crowding;
        return {metal::select(crowding, other.crowding, emptier), metal::select(sites, other.sites, emptier)};
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel, max_total_threads_per_threadgroup(group_threads)]] void noise_mask_ranks(metal::texture2d<float, metal::access::read_write> state [[texture(0)]],
    constant Noise_mask_parameters& parameters [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint lanes [[threads_per_threadgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]],
    const uint waves [[simdgroups_per_threadgroup]]) {
    threadgroup Voids found[64];
    threadgroup Voids widest;
    const uint width = state.get_width();
    const uint texels = width * state.get_height();
    const uint frame = texels / parameters.frames;
    constexpr float vanishing = 87.0F;
    const float2 precision = 0.5F / float2(parameters.spread * parameters.spread, parameters.persistence * parameters.persistence);
    const auto apart = [](const uint4 sites, const uint index, const uint stride, const uint period) {
        const uint4 direct = metal::absdiff(sites / stride % period, uint4(index / stride % period));
        const float4 nearest = float4(metal::min(direct, period - direct));
        return nearest * nearest;
    };
    const auto across_lanes = [](const Voids low) -> Voids {
        const float4 least = metal::simd_min(low.crowding);
        return {least, metal::simd_min(metal::select(uint4(~0U), low.sites, low.crowding == least))};
    };
    fold(Steps<noise_mask_limit_steps + 1U>(metal::min(parameters.steps, uint(noise_mask_limit_visits) / texels) + 1U), uint4(~0U), [&](const uint step, const uint4 sites) {
        const uint rank = parameters.first + step;
        const Voids low = fold_share<uint(noise_mask_limit_texels) / uint(noise_mask_limit_threads)>(texels, {lane, lanes}, Voids::none(), [&](const uint index, const Voids held) {
            const uint2 at(index % width, index / width);
            const float4 crowding = rank == 0U ? FLT_EPSILON * FLT_EPSILON * unit_draws(pcg(uint4(at, parameters.seed, 0U))) : state.read(at);
            const float4 across = apart(sites, index, 1U, width) + apart(sites, index, width, frame / width);
            const float4 later = apart(sites, index, frame, parameters.frames);
            const float4 distance = metal::select(float4(INFINITY), precision.x * across + precision.y * later, sites != ~0U && (across == 0.0F || later == 0.0F));
            const float4 near = metal::any(distance < vanishing) ? metal::exp(-distance) : float4(0.0F);
            const float4 next = metal::select(metal::select(crowding + near, float4(-float(rank)), sites == index), crowding, crowding < 0.0F);
            state.write(next, at);
            return held.wider({metal::select(next, float4(INFINITY), next < 0.0F), uint4(index)});
        });
        state.fence();
        return group_reduced(low, Voids::none(), &found[0], widest, {wave, waves}, across_lanes, [](const Voids a, const Voids b) { return a.wider(b); }).sites;
    });
}

[[kernel]] void noise_mask_values(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> ranks [[texture(1)]], constant Noise_mask_parameters& parameters [[buffer(0)]]) {
    const uint2 texel = grid_position();
    const uint2 stored = texture_extent(ranks);
    const float4 level = (-ranks.read(texel) - 0.5F) / float(stored.x * stored.y);
    const Sample_point first{level.xy};
    const auto placed = [&] {
        switch (parameters.domain) {
        case noise_mask_domain_code_uniform:
            return level;
        case noise_mask_domain_code_triangular:
            return triangular_quantile(level);
        case noise_mask_domain_code_normal:
            return normal_quantile(level);
        case noise_mask_domain_code_disc:
            return float4(first.disc(), Sample_point{level.zw}.disc());
        case noise_mask_domain_code_hemisphere:
            return float4(first.hemisphere(), 0.0F);
        case noise_mask_domain_code_sphere:
            return float4(first.sphere(), 0.0F);
        }
    };
    output.write(placed(), texel);
}
