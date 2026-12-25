#include <metal_stdlib>

#include "graphics/imaging/color/blue_noise.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/sampling.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Voids {
    float4 crowding;
    uint4 sites;

    static auto none() -> Voids { return {float4(INFINITY), uint4(~0U)}; }

    auto larger(const Voids other) const -> Voids {
        const bool4 emptier = other.crowding < crowding;
        return {metal::select(crowding, other.crowding, emptier), metal::select(sites, other.sites, emptier)};
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel, max_total_threads_per_threadgroup(1024)]] void noise_mask_ranks(metal::texture2d<float, metal::access::read_write> state [[texture(0)]],
    metal::texture2d<float, metal::access::read> held [[texture(1)]],
    constant Noise_mask_parameters& parameters [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint lanes [[threads_per_threadgroup]],
    const uint group [[simdgroup_index_in_threadgroup]],
    const uint groups [[simdgroups_per_threadgroup]]) {
    constexpr uint most_groups = 64U;
    constexpr float tie = FLT_EPSILON * FLT_EPSILON;
    threadgroup Voids found[most_groups];
    const uint2 stored = texture_extent(state);
    const uint3 extent(stored.x, stored.y / parameters.frames, parameters.frames);
    const Steps<noise_mask_limit_texels> share((stored.x * stored.y + lanes - 1U - lane) / lanes);
    const auto texel = [&](const uint step) { return uint2((lane + step * lanes) % stored.x, (lane + step * lanes) / stored.x); };
    const auto apart = [](const uint4 sites, const uint at, const uint period) {
        const uint4 direct = metal::absdiff(sites, uint4(at));
        const float4 nearest(metal::min(direct, period - direct));
        return nearest * nearest;
    };
    const auto placed = [&](const uint4 sites, const uint rank) {
        const metal::array<uint4, 3> places{{sites % stored.x, sites / stored.x % extent.y, sites / stored.x / extent.y}};
        return fold(share, Voids::none(), [&](const uint step, const Voids low) {
            const uint2 at = texel(step);
            const uint index = lane + step * lanes;
            const float4 crowding = state.read(at);
            const float4 across = apart(places[0], at.x, extent.x) + apart(places[1], at.y % extent.y, extent.y);
            const float4 later = apart(places[2], at.y / extent.y, extent.z);
            const float4 near = metal::exp(-0.5F * (across / (parameters.spread * parameters.spread) + later / (parameters.persistence * parameters.persistence)));
            const float4 added = metal::select(float4(0.0F), near, sites != ~0U && (across == 0.0F || later == 0.0F));
            const float4 next = metal::select(metal::select(crowding + added, float4(-float(rank)), sites == index), crowding, crowding < 0.0F);
            state.write(next, at);
            return low.larger({metal::select(next, float4(INFINITY), next < 0.0F), uint4(index)});
        });
    };
    const auto largest = [&](const Voids low) {
        const float4 least = metal::simd_min(low.crowding);
        const uint4 sites = metal::simd_min(metal::select(uint4(~0U), low.sites, low.crowding == least));
        each(0U, uint(metal::simd_is_first()), 1U, [&](const uint) { found[group] = {least, sites}; });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        const Voids best = fold(Steps<most_groups>(groups), Voids::none(), [&](const uint index, const Voids prior) { return prior.larger(found[index]); });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        return best.sites;
    };
    const uint begun = fold(share, 0U, [&](const uint step, const uint) {
        const uint2 at = texel(step);
        return (state.write(metal::is_null_texture(held) ? tie * unit_draws(pcg(uint4(at, parameters.seed, 0U))) : held.read(at), at), step);
    });
    static_cast<void>(begun);
    state.fence();
    const uint4 last = fold(Steps<noise_mask_limit_steps>(parameters.steps), uint4(~0U), [&](const uint step, const uint4 sites) {
        const Voids low = placed(sites, parameters.first + step);
        state.fence();
        return largest(low);
    });
    static_cast<void>(placed(last, parameters.first + parameters.steps));
}

[[kernel]] void noise_mask_values(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> ranks [[texture(1)]],
    constant Noise_mask_parameters& parameters [[buffer(0)]]) {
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
