#pragma once

#include "../../shading/primitives.h"
#include "../stage.h"
#include "../structure/nap.h"
#include "motif.h"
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
    float looped PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of closed loops among the cut ends");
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
    material_sett rows MEANING("Dye sequence of the second yarn along the rows, 0 runs for its usual color");
    packed_float3 dyes COLOR("Colors in the row sequence, linear Rec.709")[material_sett_dyes];
    uint32_t seed MEANING("Draw of the pile");
    STAGE
} material_pile;

#ifdef __METAL_VERSION__

struct Pile_strand {
    Yarn_section section;
    uint clump;
    float row;
};

struct Pile_layers {
    Pile_strand upper;
    Pile_strand lower;

    auto included(const Pile_strand next) const -> Pile_layers {
        return next.section.cover <= 0.0F || next.section.height <= 0.0F ? *this
               : next.section.height > upper.section.height              ? Pile_layers{next, upper}
               : next.section.height > lower.section.height              ? Pile_layers{upper, next}
                                                                         : *this;
    }
};

struct Pile_band {
    float standing;
    float level;
    float slope;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TUFTS]

static inline auto sample_cut_tuft(const material_yarn yarn, const material_tufts tufts, const float2 point, const float2 carry, const float stand, const float2 way, const float bow, const uint key)
    -> Yarn_path {
    const float down = metal::length(carry);
    const float2 heading = down > 0.0F ? carry / down : way;
    const float2 offset = point * rotation(heading);
    const float flatness = 1.0F - tufts.compression;
    const float foot = 0.5F * yarn.diameter * metal::rsqrt(flatness);
    const float span = down + foot * (2.0F + tufts.splay);
    const float u = metal::saturate((offset.x + foot) / span);
    const float rest = u * (1.0F - u);
    const float spread = metal::smoothstep(0.0F, 1.0F, u);
    const float rate = 6.0F * rest / span;
    const float width = 1.0F + tufts.splay * spread;
    const float bend = 16.0F * bow * rest;
    const float rise = stand * flatness * down / span;
    const float2 lay = safe_normalize(float2(down, stand));
    return {
        .along = offset.x,
        .offset = float2(offset.x - metal::clamp(offset.x, 0.0F, down), offset.y - bend * rest),
        .heading = heading,
        .lift = stand - rise * (1.0F - spread),
        .climb = rise * rate,
        .flatness = flatness,
        .radius = 0.5F * yarn.diameter * width,
        .crest = spread,
        .key = key,
        .widening = tufts.splay * rate / width,
        .lay = lay,
        .cut = metal::saturate(1.0F - yarn.fiber.diameter / yarn.diameter),
        .drift = 2.0F * bend * (1.0F - 2.0F * u) / span
    };
}

// --- [WALES]

static inline auto sample_wale(const material_wales wales, const float x, const float width) -> Pile_band {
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

// --- [PILE]

inline auto material_pile::operator()(const Surface_state held) const -> Surface_state {
    constexpr float triangular = 2.4495F;
    constexpr uint widest = 2U * material_tuft_reach + 1U;
    const Lattice_repeat grid = Lattice_repeat::fitted(held.period, tufts.pitch, float2(1.0F, float(yarn_repeat(2U, sett_yarns(rows)))));
    const float2 pitch = grid.pitch;
    const float narrow = metal::min(pitch.x, pitch.y);
    const float2 members = metal::max(metal::round(nap.clump / pitch), 1.0F);
    const float2 together = metal::sqrt(float2(tufts.gathering, 1.0F - tufts.gathering)) * nap.disorder;
    const float flatness = 1.0F - tufts.compression;
    const float diameter = yarn.diameter * (1.0F + tufts.splay * (1.0F - tufts.looped)) * metal::rsqrt(flatness);
    const float broadest = yarn.diameter * (tufts.looped < 1.0F ? 1.0F + tufts.splay : 1.0F) * metal::rsqrt(flatness);
    const float thickest = 0.5F * broadest * (1.0F + yarn.looseness + 2.0F * yarn.unevenness + 2.0F * yarn.slub_swell * float(yarn.slubs > 0.0F));
    const float wandering = (tufts.bow + 0.5F * float(tufts.looped > 0.0F) * tufts.reach) * narrow + 2.0F * yarn.wander * yarn.diameter;
    const auto spread = [&](const float2 draws) { return triangular * float2(triangular_quantile(draws.x), triangular_quantile(draws.y)); };
    const auto sheltered = [&](const float gap, const float density) {
        const float opening = narrow * metal::rsqrt(metal::max(density, FLT_MIN));
        return 1.0F - nap.hollow * fiber_horizon(gap, opening);
    };
    const auto ground = [&](const float share, const float canopy, const float density) {
        const float packing = 0.5F * yarn.fiber.roundness * yarn.fiber.roundness;
        const Cloth_sample backing_sample = Cloth_sample::lying(yarn.fiber, float3(backing), float3(1.0F, 0.0F, 0.0F), float3(0.0F, 0.0F, 1.0F), 0.0F, packing, 0U);
        return with<&Cloth_sample::open>(backing_sample, sheltered(canopy, density)) * share;
    };
    const auto projected_cover = [&](const Nap_lie lie, const float standing) {
        const float arc = standing * metal::length(float3(lie.lean, M_SQRT2_F * nap.disorder)) + tufts.looped * tufts.reach * narrow + tufts.bow * narrow;
        const float area = diameter * (0.25F * M_PI_F * diameter + arc);
        const float layers = area / (pitch.x * pitch.y);
        return metal::mix(metal::saturate(layers), shading::removed_share(layers), metal::saturate(tufts.scatter + tufts.gathering));
    };

    const auto sheared = [&](const float2 at, const float pixel) { return figure.drawn() ? metal::mix(1.0F, shorn, figure.inside(at, pixel)) : 1.0F; };

    const auto near = [&](const float2 point, const metal::float2x2 footprint) {
        const float pixel = metal::max(metal::length(footprint[0]), metal::length(footprint[1]));
        const Nap_lie lie = nap.lying(point, pixel);
        const float2 cell = metal::floor(point / pitch);
        const float reach = nap.length * (1.0F + triangular * tufts.height_spread) + wandering + thickest + pixel;
        const float2 margin = reach / pitch + 0.5F * (tufts.scatter + tufts.gathering * members);
        const uint window = 2U * uint(metal::clamp(metal::ceil(metal::max(margin.x + tufts.stagger, margin.y)), 1.0F, float(material_tuft_reach))) + 1U;
        const Pile_layers layers = fold(Steps<widest * widest>(nap.length > 0.0F ? window * window : 0U), Pile_layers{}, [&](const uint index, const Pile_layers held_layers) {
            const float2 place = cell + float2(float(index % window), float(index / window)) - float(window / 2U);
            const float2 clump = metal::floor(place / members);
            const uint4 key = grid.key(place, seed, 1U);
            const float4 draw = unit_draws(key);
            const auto rooted = [&](const float2 apart, const float2 root) -> Pile_layers {
                const uint4 clumped = grid.key(members * clump, seed, 2U);
                const float4 form = unit_draws(pcg(key));
                const Pile_band band = sample_wale(wales, root.x, 0.0F);
                const float length = nap.length * metal::mix(tufts.trodden, 1.0F, float(form.w < nap.cover)) * metal::max(1.0F + tufts.height_spread * triangular * triangular_quantile(draw.z), 0.0F)
                                     * band.level * sheared(root, pixel);
                const float2 tilt = nap.lying(root, pixel).lean + together.x * spread(unit_draws(clumped).xy) + together.y * spread(form.xy);
                const float stand = metal::rsqrt(1.0F + metal::length_squared(tilt)) * length;
                const float2 way = bearing(math_tau * form.z);
                const float bow = tufts.bow * narrow * (2.0F * draw.w - 1.0F);
                const bool looped = unit_draws(pcg(uint3(key.x, 3U, seed))).x < tufts.looped;
                const float2 carry = stand * tilt + (looped ? float2(0.0F) : apart);
                const auto grown = [&]() -> Pile_layers {
                    const auto curve = [&](const float u) {
                        const float arch = 4.0F * u * (1.0F - u);
                        const float2 crown = carry + bow * float2(-way.y, way.x);
                        return float4(root + crown * arch + tufts.reach * narrow * (u - 0.5F) * way, stand * arch, 0.5F * yarn.diameter);
                    };
                    const Yarn_path path =
                        looped ? sample_yarn_crest<8U>(curve, point, float2(0.0F, 1.0F), length, flatness, key.x) : sample_cut_tuft(yarn, tufts, point - root, carry, stand, way, bow, key.x);
                    return held_layers.included({yarn_section(yarn, path, footprint), clumped.z, place.y});
                };
                const float clearance = wandering + thickest + pixel;
                const bool near_enough = metal::length_squared(segment_offset(point, root, root + carry)) < clearance * clearance;
                return near_enough && length > 0.0F && band.standing > 0.5F && stand + thickest > held_layers.lower.section.height ? grown() : held_layers;
            };
            const float2 even = float2(place.x + 0.5F + tufts.stagger * (place.y - 2.0F * metal::floor(0.5F * place.y)), place.y + 0.5F) + tufts.scatter * (draw.xy - 0.5F);
            const float2 apart = tufts.gathering * (even - members * (clump + 0.5F)) * pitch;
            const float2 root = even * pitch - apart;
            return metal::distance(point, root) < reach + metal::length(apart) ? rooted(apart, root) : held_layers;
        });
        const float canopy = nap.length * lie.upright * sheared(point, pixel) * sample_wale(wales, point.x, pixel).level;
        const float density = projected_cover(lie, canopy);
        const auto lit = [&](const Pile_strand strand) {
            const auto finished = [&] {
                const float2 lot = unit_draws(pcg(uint3(strand.clump, seed, 5U)).xy);
                const float3 spun = lot.x < heather_share ? sett_mean(rows, float3(heather), dyes, strand.row + float2(0.0F, 1.0F)) : float3(yarn.color);
                const float3 dyed = spun * lognormal(yarn.shade, normal_quantile(lot.y));
                const Cloth_sample seen = shade_yarn_section(yarn, strand.section, dyed, footprint);
                return with<&Cloth_sample::open>(seen, sheltered(metal::max(canopy - seen.height, 0.0F), density)) * strand.section.cover;
            };
            return strand.section.cover > 0.0F ? finished() : Cloth_sample{};
        };
        const Cloth_sample upper = lit(layers.upper);
        const float overlap = layers.lower.section.cover > 0.0F ? layers.lower.section.above(layers.upper.section) : 0.0F;
        const float below = 1.0F - upper.cover * (1.0F - overlap);
        const Cloth_sample lower = below > 0.0F ? lit(layers.lower) : Cloth_sample{};
        return upper * (1.0F - lower.cover * overlap) + lower * below + ground((1.0F - upper.cover) * (1.0F - lower.cover), canopy, density);
    };
    const auto far = [&](const float width) {
        const float2 point = held.stock.point.xy;
        const Pile_band band = sample_wale(wales, point.x, width);
        const Nap_tuft tuft = nap.tufted(point, width);
        const auto variation = [&](const uint stream, const float size, const float deviation) {
            const Dual<2> dye = gradient_noise(branch(seed, stream))(point / size, width / size);
            const float visible = metal::saturate(1.0F - dye.variance / (noise_deviation * noise_deviation));
            return deviation * (dye.value / noise_deviation - 0.5F * deviation * visible);
        };
        const float span = metal::max(1.0F, (metal::abs(held.stock.dx.y) + metal::abs(held.stock.dy.y)) / pitch.y);
        const float2 range = point.y / pitch.y + 0.5F * span * float2(-1.0F, 1.0F);
        const float3 spun = metal::mix(float3(yarn.color), sett_mean(rows, float3(heather), dyes, range), heather_share);
        const float tone = variation(5U, metal::max(nap.clump, narrow), yarn.shade) + variation(4U, narrow, yarn.fiber.mottle);
        const float3 color = metal::mix(spun, float3(yarn.blend), yarn.blend_share) * metal::exp(tone);
        const float left = sheared(point, width);
        const float reach = metal::max(0.5F * figure.cell(), 0.5F * width);
        const auto height_at = [&](const float2 shift) { return sheared(point + shift, width) - sheared(point - shift, width); };
        const float2 shear = figure.drawn() ? float2(height_at(float2(reach, 0.0F)), height_at(float2(0.0F, reach))) / (2.0F * reach) : float2(0.0F);
        const float upright = tuft.lie.upright;
        const float projected = nap.length * metal::mix(tufts.trodden, 1.0F, nap.cover) * upright;
        const float standing = projected * band.level * left;
        const float density = standing > 0.0F ? projected_cover(tuft.lie, standing) : 0.0F;
        const float2 tilt = (tuft.rise.curvature * tuft.lie.lean) * (nap.disorder * nap.clump * upright * upright);
        const float2 grade = projected * (float2(band.slope * left, 0.0F) + band.level * shear) - standing * tilt;
        const Dual<2> rise = Dual<2>(standing, grade) * max(1.0F + tuft.rise * (tufts.height_spread / noise_deviation), Dual<2>());
        const float visible = band.standing * density;
        const Cloth_sample canopy =
            Cloth_sample::lying(yarn.fiber, color, tuft.lie.axis(), metal::normalize(float3(-rise.slope, 1.0F)), rise.value, 0.5F * yarn.fiber.roundness * yarn.fiber.roundness, 0U);
        const float edge_power = 0.5F * flatness * flatness * metal::mix(0.2F, 1.0F, tufts.looped);
        const float2 cross(-tuft.lie.lean.y, tuft.lie.lean.x);
        const float2 across = safe_normalize(cross);
        const float3 rounded = metal::length_squared(across) > 0.0F ? float3(across * across, across.x * across.y) : float3(0.5F, 0.5F, 0.0F);
        return with<&Cloth_sample::power>(canopy, canopy.power + edge_power * rounded) * visible + ground(1.0F - visible, standing, density);
    };
    const Nap_lie central = nap.lying(held.stock.point.xy, held.stock.footprint());
    const float reach = nap.length * central.upright * (0.5F * metal::length(central.lean) + nap.disorder) + wandering + tufts.scatter * narrow + 0.5F * tufts.gathering * nap.clump + thickest;
    const float statistical = metal::smoothstep(0.75F, 1.0F, reach / (float(material_tuft_reach) * narrow));
    return hairs(sample_filtered_cloth<2U>(held.stock, narrow, near, far, statistical).over(held, 0.0F));
}

#endif
