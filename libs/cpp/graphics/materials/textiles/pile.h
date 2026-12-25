#pragma once

#include "../structure/nap.h"
#include "yarn.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_tuft_reach = 3 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_tufts {
    simd_float2 pitch PARAMETER(parameter_unit_meter, 0.00002F, 0.1F, "Distance between strands across and along the rows") USUAL(0.0001F, 0.01F);
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of every second row, in strands");
    float scatter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Farthest a strand strays from its place, in strands") USUAL(0.1F, 0.8F);
    float gathering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the strands of a clump draw together at the foot, standing even at 0 and from one hole at 1");
    float height_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the length of the pile over its mean") USUAL(0.02F, 0.3F);
    float looped PARAMETER(parameter_unit_one, 0.0F, 1.0F, "0 for cut ends, 1 for closed loops");
    float reach PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Distance between the feet of a loop, in strands") USUAL(0.3F, 1.5F);
    float bow PARAMETER(parameter_unit_one, 0.0F, 4.0F, "How far a strand curls sideways, in strands") USUAL(0.0F, 1.0F);
    float splay PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Width a cut strand gains toward its tip") USUAL(0.0F, 1.0F);
} material_tufts;

typedef struct material_wales {
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between ridges of pile, 0 for pile all over") USUAL(0.001F, 0.008F);
    float valley PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that distance left bare") USUAL(0.1F, 0.3F);
    float crown PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How round a ridge is, level at 0") USUAL(0.4F, 1.0F);
} material_wales;

typedef struct ROLE(substance, 0.1F) material_pile {
    material_yarn yarn MEANING("Yarn of a strand");
    material_tufts tufts;
    material_nap nap MEANING("Length and lie of the pile, strands beyond its cover trodden flat and those of a clump leaning together");
    material_wales wales;
    material_hairs hairs;
    simd_float4 backing COLOR("Color of the ground cloth, linear Rec.709");
    simd_float4 heather COLOR("Color of a second yarn, then the share of clumps made of it");
    uint32_t seed MEANING("Draw of the pile");
    STAGE
} material_pile;

#ifdef __METAL_VERSION__

struct Pile_strand {
    Yarn_section section;
    float tone;
    uint clump;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_pile::operator()(const Surface_state held) const -> Surface_state {
    constexpr float trodden = 0.3F;
    constexpr float triangular = 2.4495F;
    constexpr float tipped = 0.35F;
    constexpr uint widest = 2U * material_tuft_reach + 1U;
    const Lattice_repeat grid = Lattice_repeat::fitted(held.period, tufts.pitch, float2(1.0F, 2.0F));
    const float2 pitch = grid.pitch;
    const float narrow = metal::min(pitch.x, pitch.y);
    const float2 members = metal::max(metal::round(nap.clump / pitch), 1.0F);
    const float3 heathered = heather.rgb;

    const auto ridge = [&](const float x) {
        const float2 crest(metal::fract(x / wales.width) - 0.5F, 0.5F * (1.0F - wales.valley));
        const float place = crest.x / crest.y;
        const float level = metal::sqrt(metal::max(1.0F - place * place, 0.0F));
        const bool standing = metal::abs(place) < 1.0F;
        return wales.width > 0.0F ? float2(standing ? metal::mix(1.0F, level, wales.crown) : 0.0F, standing ? -wales.crown * place / (metal::max(level, 1.0F - wales.crown) * crest.y * wales.width) : 0.0F) : float2(1.0F, 0.0F);
    };
    const auto spread = [&](const float2 draws) { return triangular * float2(triangular_quantile(draws.x), triangular_quantile(draws.y)); };

    const auto near = [&](const float2 point, const float pixel) {
        const Nap_lie lie = nap.lying(point, pixel);
        const float2 cell = metal::floor((point - tipped * lie.lean * lie.upright * nap.length) / pitch);
        const float reach = nap.length * ((1.0F - tipped) * metal::length(lie.lean) + nap.disorder) * lie.upright + (0.5F * tufts.looped * tufts.reach + tufts.bow + tufts.scatter) * narrow + 0.5F * tufts.gathering * nap.clump + 0.5F * yarn.diameter * (1.0F + tufts.splay);
        const uint window = 2U * metal::clamp(uint(metal::min(metal::ceil(reach / narrow), float(material_tuft_reach))), 1U, uint(material_tuft_reach)) + 1U;
        const auto grown = [&](const uint index, const Pile_strand top) {
            const float2 place = cell + float2(float(index % window), float(index / window)) - float(window / 2U);
            const float2 clump = metal::floor(place / members);
            const uint4 key = grid.key(place, seed, 1U);
            const float4 draw = unit_draws(key);
            const float4 form = unit_draws(pcg(key));
            const float2 shared = spread(unit_draws(grid.key(members * clump, seed, 2U)).xy);
            const float2 even = float2(place.x + 0.5F + tufts.stagger * (place.y - 2.0F * metal::floor(0.5F * place.y)), place.y + 0.5F) + tufts.scatter * (draw.xy - 0.5F);
            const float2 apart = (even - members * (clump + 0.5F)) * pitch;
            const float2 root = even * pitch - tufts.gathering * apart;
            const float length = nap.length * (form.w < nap.cover ? 1.0F : trodden) * metal::max(1.0F + tufts.height_spread * triangular * triangular_quantile(draw.z), trodden) * ridge(root.x).x;
            const float2 tilt = lie.lean + M_SQRT1_2_F * nap.disorder * (shared + spread(form.xy));
            const float stand = metal::rsqrt(1.0F + metal::length_squared(tilt));
            const float2 way = bearing(math_tau * form.z);
            const float2 curl = tufts.bow * narrow * (2.0F * draw.w - 1.0F) * float2(-way.y, way.x);
            const auto curve = [&](const float u) {
                const float arch = 4.0F * u * (1.0F - u);
                const float rise = metal::mix(u * (2.0F - u), arch, tufts.looped);
                const float swing = metal::mix(u * u, arch, tufts.looped);
                return float4(root + tilt * (stand * length * swing) + tufts.gathering * apart * u + tufts.looped * tufts.reach * narrow * (u - 0.5F) * way + curl * arch, stand * length * rise, 0.5F * yarn.diameter * (1.0F + tufts.splay * u * (1.0F - tufts.looped)));
            };
            const auto cut = [&] {
                const Yarn_section next = yarn_swept<6U>(yarn, curve, point, float2(0.0F, 1.0F), length, 1.0F, key.x, pixel);
                return next.cover > 0.5F && next.height > top.section.height ? Pile_strand{next, lie.leaned(tilt - lie.lean).tone, grid.key(members * clump, seed, 3U).x} : top;
            };
            return length > 0.0F ? cut() : top;
        };
        Pile_strand bare{};
        bare.section.height = -INFINITY;
        const Pile_strand top = fold(Steps<widest * widest>(nap.length > 0.0F ? window * window : 0U), bare, grown);
        const auto lit = [&] {
            const float depth = metal::mix(1.0F, metal::saturate(top.section.height / nap.length), tipped * nap.hollow);
            const bool second = unit_draws(uint2(top.clump)).x < heather.a;
            return yarn_shaded(yarn, top.section, (second ? heathered : yarn.color.rgb) * (top.tone * depth), pixel);
        };
        const auto ground = [&] { return Cloth_sample::lying(yarn.fiber, backing.rgb * (1.0F - nap.hollow), float3(1.0F, 0.0F, 0.0F), float4(0.0F, 0.0F, 1.0F, 0.0F), 1.0F, 0U); };
        return top.section.height > 0.0F ? lit() : ground();
    };
    const auto far = [&](const float width) {
        constexpr float parted = 0.8F;
        const float2 point = held.stock.point.xy;
        const Nap_lie lie = nap.lying(point, width);
        const float2 band = ridge(point.x);
        const float grain = gradient_noise(branch(seed, 4U))(point / (3.0F * width)).value / noise_deviation * metal::min(1.0F, metal::max(nap.clump, narrow) / width);
        const float3 color = metal::mix(metal::mix(yarn.color.rgb, yarn.blend.rgb, yarn.blend.a), heathered, heather.a) * (lie.tone * (1.0F - 0.5F * tipped * nap.hollow) * metal::exp(yarn.shade * grain));
        const float3 normal = metal::normalize(float3(-band.y * nap.length - tipped * lie.lean.x * lie.upright, -tipped * lie.lean.y * lie.upright, 1.0F));
        const Cloth_sample standing = Cloth_sample::lying(yarn.fiber, color, lie.axis(), float4(normal, nap.length * band.x * lie.upright), parted, 0U);
        const Cloth_sample valley = Cloth_sample::lying(yarn.fiber, backing.rgb * (1.0F - nap.hollow), float3(1.0F, 0.0F, 0.0F), float4(0.0F, 0.0F, 1.0F, 0.0F), 1.0F, 0U);
        return band.x > 0.0F ? standing : valley;
    };
    return hairs(cloth_sampled<2U>(held.stock, narrow, near, far).over(held, 0.0F));
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

