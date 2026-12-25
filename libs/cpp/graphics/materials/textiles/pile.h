#pragma once

#include "../../shading/primitives.h"
#include "../stage.h"
#include "../structure/nap.h"
#include "figure.h"
#include "yarn.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_tuft_reach = 7 };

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
    float trodden PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Length a strand beyond the cover of the pile keeps") USUAL(0.1F, 0.6F);
    float splay PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Width a cut strand gains toward its tip") USUAL(0.0F, 1.0F);
    float compression PARAMETER(parameter_unit_one, 0.0F, 0.99F, "Thickness a strand loses to its width under feet and press") USUAL(0.0F, 0.6F);
} material_tufts;

typedef struct material_wales {
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between ridges of pile, 0 for pile all over") USUAL(0.001F, 0.008F);
    float valley PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Share of that distance left bare") USUAL(0.1F, 0.3F);
    float crown PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How round a ridge is, level at 0") USUAL(0.4F, 1.0F);
} material_wales;

typedef struct ROLE(substance, 0.1F) material_pile {
    material_yarn yarn MEANING("Yarn of a strand");
    material_tufts tufts;
    material_nap nap MEANING("Length and lie of the pile, strands beyond its cover trodden flat and those of a clump leaning together");
    material_wales wales;
    material_weave_figure figure MEANING("Drawing shorn into the pile");
    float shorn PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Length of the pile inside that drawing over the length around it") USUAL(0.2F, 1.0F);
    material_hairs hairs;
    packed_float3 backing COLOR("Color of the ground cloth, linear Rec.709");
    packed_float3 heather COLOR("Color of a second yarn");
    float heather_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the clumps made of it");
    uint32_t seed MEANING("Draw of the pile");
    STAGE
} material_pile;

#ifdef __METAL_VERSION__

struct Pile_strand {
    Yarn_path path;
    float level;
    float tone;
    uint clump;
};

struct Pile_band {
    float standing;
    float level;
    float slope;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto pile_band(const material_wales wales, const float x, const float width) -> Pile_band {
    constexpr float steepest = 0.95F;
    const auto ridged = [&]() -> Pile_band {
        const float half_width = 0.5F * wales.width * (1.0F - wales.valley);
        const float across = (metal::fract(x / wales.width) - 0.5F) * wales.width;
        const float place = metal::clamp(across / half_width, -steepest, steepest);
        const float dome = metal::sqrt(1.0F - place * place);
        const float lost = metal::smoothstep(0.25F, 1.0F, width / wales.width);
        return {
            metal::mix(metal::saturate(0.5F + (half_width - metal::abs(across)) / metal::max(width, FLT_MIN)), 1.0F - wales.valley, lost),
            metal::mix(1.0F, metal::mix(dome, 0.25F * M_PI_F, lost), wales.crown),
            (lost - 1.0F) * wales.crown * place / (dome * half_width)
        };
    };
    return wales.width > 0.0F ? ridged() : Pile_band{1.0F, 1.0F, 0.0F};
}

inline auto material_pile::operator()(const Surface_state held) const -> Surface_state {
    constexpr float triangular = 2.4495F;
    constexpr uint widest = 2U * material_tuft_reach + 1U;
    const Lattice_repeat grid = Lattice_repeat::fitted(held.period, tufts.pitch, float2(1.0F, 2.0F));
    const float2 pitch = grid.pitch;
    const float narrow = metal::min(pitch.x, pitch.y);
    const float2 members = metal::max(metal::round(nap.clump / pitch), 1.0F);
    const float2 together = metal::sqrt(float2(tufts.gathering, 1.0F - tufts.gathering)) * nap.disorder;
    const float thickest = 0.5F * yarn.diameter * (1.0F + tufts.splay) * metal::rsqrt(1.0F - tufts.compression);
    const float wandering = (tufts.bow + 0.5F * tufts.looped * tufts.reach) * narrow;
    const auto spread = [&](const float2 draws) { return triangular * float2(triangular_quantile(draws.x), triangular_quantile(draws.y)); };
    const auto ground = [&](const float share) {
        return Cloth_sample::lying(yarn.fiber, float3(backing) * (1.0F - nap.hollow), float3(1.0F, 0.0F, 0.0F), float3(0.0F, 0.0F, 1.0F), 0.0F, 1.0F, 0U) * share;
    };

    const auto sheared = [&](const float2 at) { return figure.drawn() ? metal::mix(1.0F, shorn, metal::smoothstep(0.0F, 1.0F, figure.share(at))) : 1.0F; };

    const auto near = [&](const float2 point, const float pixel) {
        const Nap_lie lie = nap.lying(point, pixel);
        const float2 carried = lie.lean * lie.upright * nap.length;
        const float2 cell = metal::floor((point - 0.5F * carried) / pitch);
        const float reach = 0.5F * metal::length(carried) + nap.length * nap.disorder * lie.upright + wandering + tufts.scatter * narrow + 0.5F * tufts.gathering * nap.clump + thickest;
        const uint window = 2U * uint(metal::clamp(metal::ceil(reach / narrow), 1.0F, float(material_tuft_reach))) + 1U;
        const Pile_strand top = fold(Steps<widest * widest>(nap.length > 0.0F ? window * window : 0U), Pile_strand{{}, 0.0F, 0.0F, 0U}, [&](const uint index, const Pile_strand held_strand) {
            const float2 place = cell + float2(float(index % window), float(index / window)) - float(window / 2U);
            const float2 clump = metal::floor(place / members);
            const uint4 key = grid.key(place, seed, 1U);
            const float4 draw = unit_draws(key);
            const auto rooted = [&](const float2 apart, const float2 root) -> Pile_strand {
                const uint4 clumped = grid.key(members * clump, seed, 2U);
                const float4 form = unit_draws(pcg(key));
                const Pile_band band = pile_band(wales, root.x, 0.0F);
                const float length = nap.length * metal::mix(tufts.trodden, 1.0F, float(form.w < nap.cover)) * metal::max(1.0F + tufts.height_spread * triangular * triangular_quantile(draw.z), 0.0F)
                                     * band.level * sheared(root);
                const float2 tilt = lie.lean + together.x * spread(unit_draws(clumped).xy) + together.y * spread(form.xy);
                const float stand = metal::rsqrt(1.0F + metal::length_squared(tilt)) * length;
                const float2 way = bearing(math_tau * form.z);
                const float2 curl = tufts.bow * narrow * (2.0F * draw.w - 1.0F) * float2(-way.y, way.x);
                const float2 carry = stand * tilt + (1.0F - tufts.looped) * apart;
                const auto grown = [&]() -> Pile_strand {
                    const auto curve = [&](const float u) {
                        const float arch = 4.0F * u * (1.0F - u);
                        return float4(root + carry * metal::mix(u * u, arch, tufts.looped) + tufts.looped * tufts.reach * narrow * (u - 0.5F) * way
                                          + curl * arch * (1.0F + (1.0F - tufts.looped) * (1.0F - 2.0F * u)),
                            stand * metal::mix(u * (2.0F - u), arch, tufts.looped),
                            0.5F * yarn.diameter * (1.0F + tufts.splay * u * (1.0F - tufts.looped)));
                    };
                    const Yarn_path path = yarn_highest<6U>(curve, point, float2(0.0F, 1.0F), length, 1.0F - tufts.compression, key.x);
                    const float level = path.top();
                    return level > held_strand.level ? Pile_strand{path, level, lie.leaned(tilt - lie.lean).tone, clumped.z} : held_strand;
                };
                const bool near_enough = metal::length_squared(segment_offset(point, root, root + carry)) < (wandering + thickest) * (wandering + thickest);
                return near_enough && band.standing > 0.5F && stand + thickest > held_strand.level ? grown() : held_strand;
            };
            const float2 even = float2(place.x + 0.5F + tufts.stagger * (place.y - 2.0F * metal::floor(0.5F * place.y)), place.y + 0.5F) + tufts.scatter * (draw.xy - 0.5F);
            const float2 apart = tufts.gathering * (even - members * (clump + 0.5F)) * pitch;
            const float2 root = even * pitch - apart;
            return metal::distance(point - 0.5F * carried, root) < reach ? rooted(apart, root) : held_strand;
        });
        const auto lit = [&] {
            const float depth = 1.0F - nap.hollow * metal::saturate(1.0F - top.level / metal::max(nap.length * sheared(point), FLT_MIN));
            const float2 lot = unit_draws(uint2(top.clump));
            const float3 dyed = (lot.x < heather_share ? float3(heather) : float3(yarn.color)) * metal::exp(yarn.shade * normal_quantile(lot.y));
            const Yarn_section section = yarn_section(yarn, top.path, pixel);
            return yarn_shaded(yarn, section, dyed * (top.tone * depth), pixel) * section.cover + ground(1.0F - section.cover);
        };
        return top.level > 0.0F ? lit() : ground(1.0F);
    };
    const auto far = [&](const float width) {
        const float2 point = held.stock.point.xy;
        const Pile_band band = pile_band(wales, point.x, width);
        const Nap_tuft tuft = nap.tufted(point, width);
        const float fiber = gradient_noise(branch(seed, 4U))(point / narrow, width / narrow).value / noise_deviation;
        const float yarns = heather_share > 0.0F ? metal::smoothstep(-0.5F, 0.5F, normal_quantile(heather_share) + tuft.rise.value / noise_deviation) : 0.0F;
        const float3 color = metal::mix(metal::mix(float3(yarn.color), float3(yarn.blend), yarn.blend_share), float3(heather), yarns)
                             * (tuft.lie.tone * metal::exp(yarn.shade * tuft.rise.value / noise_deviation + yarn.fiber.mottle * fiber));
        const float left = sheared(point);
        const float reach = metal::max(figure.cell(), FLT_MIN);
        const float2 shear = figure.drawn() ? (float2(sheared(point + float2(reach, 0.0F)), sheared(point + float2(0.0F, reach))) - left) / metal::max(reach, width) : float2(0.0F);
        const float standing = nap.length * band.level * tuft.lie.upright * left;
        const float2 slope = nap.length * tuft.lie.upright * (float2(band.slope * left, 0.0F) + band.level * shear) + tuft.rise.slope * (standing * tufts.height_spread / noise_deviation);
        return Cloth_sample::lying(yarn.fiber,
                   color,
                   tuft.lie.axis(),
                   metal::normalize(float3(-slope, 1.0F)),
                   standing * (1.0F + tufts.height_spread * tuft.rise.value / noise_deviation),
                   0.5F * yarn.fiber.roundness * yarn.fiber.roundness,
                   0U)
                   * band.standing
               + ground(1.0F - band.standing);
    };
    const bool distinct = nap.length < float(widest) * narrow;
    return hairs(cloth_sampled<2U>(held.stock, distinct ? narrow : 0.0F, near, far).over(held, 0.0F));
}

#endif
