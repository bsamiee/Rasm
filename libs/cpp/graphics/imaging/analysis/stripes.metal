#include <metal_stdlib>

#include "graphics/shading/filter.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "stripes.h"
#include "structure_tensor.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint stripes_stage [[function_constant(stripes_constant_stage)]];

namespace {

constexpr constant float2 trusted_coherence(0.05F, 0.4F);
constexpr constant float least_trust = 0.0625F;
constexpr metal::sampler picture_uv(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);

// --- [TYPES] ---------------------------------------------------------------------------

struct Walk {
    Stripe_wave wave;
    float2 rise;
    float sign;
};

struct Stripe_solution {
    metal::texture2d<float> waves;
    metal::texture2d<float> held;
    Stripes record;

    auto wave(const float2 at) const -> Stripe_wave { return Stripe_wave::of(waves.read(edge_texels, int2(metal::rint(at))), record.stagger); }

    auto trust(const float2 at) const -> float { return waves.read(edge_texels, int2(metal::rint(at))).w; }

    static auto center(const int2 cell, const uint level) -> float2 { return (float2(cell) + 0.5F) * float(1U << level) - 0.5F; }

    auto walked(const float2 start, const float2 end) const -> Walk {
        constexpr uint most = 8U;
        const Steps<most> steps(1U << metal::min(record.level, 3U));
        const float2 stride = (end - start) / float(steps.count);
        const Stripe_wave first = wave(start);
        return fold(steps, Walk{first, float2(0.0F), 1.0F}, [&](const uint index, const Walk held) {
            const Stripe_wave next = wave(start + float(index + 1U) * stride);
            const float sign = held.wave.facing(next);
            const Stripe_wave turned = next.turned(sign);
            return Walk{turned, held.rise + 0.5F * (held.wave.rise(stride) + turned.rise(stride)), held.sign * sign};
        });
    }

    auto expected(const int2 cell, const uint level, const float2 at) const -> float2 {
        const Walk walk = walked(at, center(cell, level));
        return walk.sign * held.read(uint2(cell)).xy - walk.rise;
    }

    template <uint Most, typename Neighbor>
    auto settled(const Steps<Most> steps, const float2 own, const float self, const uint level, const float2 at, const Neighbor neighbor) const -> float2 {
        const int2 extent = int2(level_extent(level));
        const float4 sum = fold(steps, float4(self, self, 0.0F, 0.0F), [&](const uint index, const float4 turns) {
            const float3 beside = neighbor(index);
            const int2 cell = int2(beside.xy);
            const auto pulled = [&] {
                const float2 away = 2.0F * (expected(cell, level, at) - own);
                return turns + beside.z * trust(center(cell, level)) * float4(metal::cospi(away), metal::sinpi(away));
            };
            return beside.z > 0.0F && metal::all(cell >= 0 && cell < extent) ? pulled() : turns;
        });
        return own + metal::precise::atan2(sum.zw, sum.xy) / math_tau;
    }

    auto level_extent(const uint level) const -> uint2 { return (texture_extent(waves) + (1U << level) - 1U) >> level; }

    auto descended(const int2 cell) const -> float2 {
        const uint above = record.level + 1U;
        const float2 at = center(cell, record.level);
        const int2 parent = cell / 2;
        const int2 side = 2 * (cell & 1) - 1;
        return settled(Steps<3U>(), expected(parent, above, at), 0.5625F, above, at, [&](const uint index) {
            const int2 step(int((index + 1U) & 1U), int((index + 1U) >> 1U));
            return float3(float2(parent + step * side), step.x + step.y == 2 ? 0.0625F : 0.1875F);
        });
    }

    auto rounded(const int2 cell) const -> float2 {
        return settled(Steps<9U>(), held.read(uint2(cell)).xy, 0.5F, record.level, center(cell, record.level), [&](const uint index) {
            const int2 step(int(index % 3U) - 1, int(index / 3U) - 1);
            const int apart = metal::abs(step.x) + metal::abs(step.y);
            return float3(float2(cell + step), apart == 0 ? 0.0F : apart == 1 ? 1.0F : 0.5F);
        });
    }

    auto begun(const int2 cell) const -> float {
        const int2 last = int2(texture_extent(waves)) - 1;
        const auto corner = [&](const uint index) { return metal::min(cell + int2(int(((index + 1U) >> 1U) & 1U), int((index >> 1U) & 1U)), last); };
        const float2 around = fold(Steps<4U>(), float2(0.0F, 1.0F), [&](const uint index, const float2 total) {
            const int2 from = corner(index);
            const int2 to = corner((index + 1U) & 3U);
            const Walk walk = walked(float2(from), float2(to));
            const float2 own = held.read(uint2(from)).xy;
            const float2 risen = stripe_beside(own, held.read(uint2(to)).xy, walk.sign, walk.rise) - own;
            return float2(total.x + total.y * risen.x, total.y * walk.sign);
        });
        return around.y < 0.0F ? 0.5F : metal::rint(around.x);
    }

    auto strayed(const int2 cell) const -> float {
        constexpr uint most = 13U;
        const float deviation = 0.6F / metal::max(metal::length(wave(float2(cell)).across), FLT_MIN);
        const uint reach = Steps<most / 2U>(metal::ceil(2.5F * deviation)).count;
        const uint side = 2U * reach + 1U;
        const float2 sum = fold(Steps<most * most>(side * side), float2(0.0F), [&](const uint index, const float2 total) {
            const int2 step = int2(uint2(index % side, index / side)) - int(reach);
            const float weight = gaussian_weight(float(step.x * step.x + step.y * step.y), deviation);
            return total + weight * float2(metal::cospi(2.0F * held.read(edge_texels, cell, step).x), 1.0F);
        });
        return sum.x / sum.y;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto laid_waves(const metal::texture2d<float> directions, const metal::texture2d<float> tone, const Stripes record, const float2 uv) -> float4 {
    const float2 turn = metal::is_null_texture(directions) ? float2(0.0F) : Orientation::doubled(directions.sample(picture_uv, uv).xyz);
    const float coherence = metal::length(turn);
    const float share = record.following * metal::smoothstep(trusted_coherence.x, trusted_coherence.y, coherence);
    const float2 form = Orientation::of(metal::mix(bearing(2.0F * record.hand), safe_div(turn, float2(coherence)), share)).along;
    const float2 facing = rotation(record.angle) * metal::copysign(1.0F, metal::dot(form, bearing(record.hand))) * form;
    const float darkness = metal::is_null_texture(tone) ? record.middle : metal::saturate(record.ground + metal::dot(float4(record.tone), tone.sample(picture_uv, uv)));
    const float2 closer = metal::clamp(metal::powr(float2(metal::max(darkness / record.middle, FLT_MIN)), float2(record.crowding)), float2(1.0F / record.reach), float2(record.reach)) / record.spacing;
    return float4(float2(-facing.y, facing.x) * closer.x, closer.y / record.pitch, metal::max(share, least_trust));
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_stripes(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> first [[texture(1)]],
    metal::texture2d<float> second [[texture(2)]],
    constant Stripes& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const int2 cell = int2(position);
    const Stripe_solution solution{first, second, record};
    const auto stated = [&] {
        switch (Stripes_stage(stripes_stage)) {
        case stripes_stage_waves:
            return laid_waves(first, second, record, shading::sample_position(position) / float2(texture_extent(output)));
        case stripes_stage_descent:
            return metal::is_null_texture(second) ? float4(0.0F) : float4(solution.descended(cell), 0.0F, 0.0F);
        case stripes_stage_round:
            return float4(solution.rounded(cell), 0.0F, 0.0F);
        case stripes_stage_finish:
            return float4(second.read(position).xy, solution.begun(cell), solution.strayed(cell));
        }
    };
    output.write(stated(), position);
}
