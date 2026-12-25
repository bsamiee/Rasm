#pragma once

#include "../structure/nap.h"
#include "yarn.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_tuft_reach = 5 };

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
                const Yarn_section next = yarn_section(yarn, yarn_highest<6U>(curve, point, float2(0.0F, 1.0F), length, 1.0F, key.x), pixel);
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

PRESET material_pile material_pile_velvet = {
    .yarn = {.color = {0.52F, 0.02F, 0.045F, 1.0F}, .fiber = material_fiber_pile, .diameter = 0.00019F, .reach = 0.012F, .shade = 0.06F, .wander = 0.06F, .twist = 80.0F},
    .tufts = {.pitch = {0.00018F, 0.00018F}, .stagger = 0.5F, .scatter = 0.7F, .height_spread = 0.03F, .splay = 0.4F},
    .nap = {.direction = -1.2F, .lean = 0.35F, .disorder = 0.16F, .strokes = 0.25F, .stroke_length = 0.05F, .stroke_width = 0.018F, .length = 0.0015F, .clump = 0.0006F, .hollow = 0.5F, .cover = 1.0F, .seed = 7U},
    .hairs = {.color = {1.0F, 1.0F, 1.0F, 0.25F}, .fuzz = 0.55F, .lie = 0.25F},
    .backing = {0.1F, 0.006F, 0.012F, 1.0F},
    .seed = 5U
};

PRESET material_pile material_pile_crushed_velvet = {
    .yarn = {.color = {0.07F, 0.044F, 0.2F, 1.0F}, .fiber = material_fiber_pile, .diameter = 0.00019F, .reach = 0.012F, .shade = 0.06F, .wander = 0.06F, .twist = 80.0F},
    .tufts = {.pitch = {0.00018F, 0.00018F}, .stagger = 0.5F, .scatter = 0.7F, .height_spread = 0.04F, .splay = 0.4F},
    .nap = {.direction = -1.2F, .lean = 0.3F, .disorder = 0.15F, .strokes = 2.2F, .stroke_length = 0.03F, .stroke_width = 0.008F, .length = 0.0014F, .clump = 0.0006F, .hollow = 0.6F, .cover = 1.0F, .seed = 7U},
    .hairs = {.color = {1.0F, 1.0F, 1.0F, 0.25F}, .fuzz = 0.6F, .lie = 0.25F},
    .backing = {0.01F, 0.008F, 0.03F, 1.0F},
    .seed = 5U
};

PRESET material_pile material_pile_corduroy = {
    .yarn = {.color = {0.46F, 0.24F, 0.09F, 1.0F}, .fiber = material_fiber_cotton, .diameter = 0.0002F, .reach = 0.012F, .shade = 0.06F, .wander = 0.06F, .twist = 80.0F},
    .tufts = {.pitch = {0.00019F, 0.0002F}, .stagger = 0.5F, .scatter = 0.6F, .height_spread = 0.08F, .splay = 0.4F},
    .nap = {.direction = -1.57F, .lean = 0.25F, .disorder = 0.18F, .strokes = 0.15F, .stroke_length = 0.08F, .stroke_width = 0.03F, .length = 0.0013F, .clump = 0.0005F, .hollow = 0.5F, .cover = 1.0F, .seed = 7U},
    .wales = {.width = 0.00231F, .valley = 0.2F, .crown = 0.75F},
    .hairs = {.color = {1.0F, 1.0F, 1.0F, 0.25F}, .fuzz = 0.3F, .lie = 0.25F},
    .backing = {0.13F, 0.062F, 0.022F, 1.0F},
    .seed = 5U
};

PRESET material_pile material_pile_terry = {
    .yarn = {.color = {0.008F, 0.11F, 0.52F, 1.0F}, .fiber = material_fiber_cotton, .diameter = 0.00031F, .reach = 0.012F, .shade = 0.05F, .wander = 0.06F, .twist = 582.0F, .unevenness = 0.08F, .looseness = 0.15F},
    .tufts = {.pitch = {0.00077F, 0.00088F}, .stagger = 0.5F, .scatter = 0.7F, .height_spread = 0.18F, .looped = 1.0F, .reach = 1.0F, .bow = 0.9F},
    .nap = {.direction = -0.6F, .lean = 0.85F, .disorder = 0.45F, .strokes = 0.2F, .stroke_length = 0.04F, .stroke_width = 0.02F, .length = 0.004F, .clump = 0.0016F, .hollow = 0.3F, .cover = 1.0F, .seed = 7U},
    .hairs = material_hairs_cotton,
    .backing = {0.003F, 0.04F, 0.2F, 1.0F},
    .seed = 5U
};

PRESET material_pile material_pile_boucle = {
    .yarn = {.color = {0.8F, 0.74F, 0.62F, 1.0F}, .fiber = material_fiber_wool, .diameter = 0.0016F, .reach = 0.004F, .shade = 0.05F, .wander = 0.06F, .twist = 160.0F, .unevenness = 0.2F, .looseness = 0.6F},
    .tufts = {.pitch = {0.0019F, 0.0019F}, .stagger = 0.5F, .scatter = 0.95F, .height_spread = 0.25F, .looped = 1.0F, .reach = 1.3F, .bow = 1.5F},
    .nap = {.lean = 0.3F, .disorder = 0.9F, .length = 0.003F, .clump = 0.004F, .hollow = 0.2F, .cover = 1.0F, .seed = 7U},
    .hairs = material_hairs_wool,
    .backing = {0.5F, 0.46F, 0.38F, 1.0F},
    .seed = 5U
};

PRESET material_pile material_pile_carpet_loop = {
    .yarn = {.color = {0.68F, 0.58F, 0.38F, 1.0F}, .blend = {0.6F, 0.47F, 0.27F, 0.3F}, .fiber = material_fiber_wool, .diameter = 0.0125F, .reach = 0.012F, .shade = 0.04F, .wander = 0.06F, .twist = 12.0F, .unevenness = 0.15F, .looseness = 0.7F},
    .tufts = {.pitch = {0.0125F, 0.014F}, .stagger = 0.5F, .scatter = 0.55F, .height_spread = 0.2F, .looped = 1.0F, .reach = 0.45F, .bow = 0.2F},
    .nap = {.direction = 1.57F, .lean = 0.1F, .disorder = 0.12F, .length = 0.008F, .clump = 0.0125F, .hollow = 0.15F, .cover = 1.0F, .seed = 7U},
    .hairs = material_hairs_wool,
    .backing = {0.4F, 0.33F, 0.2F, 1.0F},
    .heather = {0.52F, 0.3F, 0.09F, 0.06F},
    .seed = 5U
};

PRESET material_pile material_pile_carpet_cut = {
    .yarn = {.color = {0.055F, 0.046F, 0.036F, 1.0F}, .blend = {0.13F, 0.105F, 0.075F, 0.3F}, .fiber = material_fiber_wool, .diameter = 0.00055F, .reach = 0.012F, .shade = 0.14F, .wander = 0.06F, .twist = 60.0F, .unevenness = 0.1F, .looseness = 0.4F},
    .tufts = {.pitch = {0.0016F, 0.0016F}, .stagger = 0.5F, .scatter = 0.95F, .gathering = 0.75F, .height_spread = 0.12F, .bow = 0.8F},
    .nap = {.direction = -1.2F, .lean = 0.55F, .disorder = 0.4F, .strokes = 0.2F, .stroke_length = 0.25F, .stroke_width = 0.08F, .length = 0.006F, .clump = 0.0088F, .hollow = 0.45F, .cover = 1.0F, .seed = 7U},
    .hairs = material_hairs_wool,
    .backing = {0.012F, 0.01F, 0.008F, 1.0F},
    .heather = {0.26F, 0.2F, 0.03F, 0.04F},
    .seed = 5U
};

PRESET material_pile material_pile_felt = {
    .yarn = {.color = {0.2F, 0.21F, 0.22F, 1.0F}, .fiber = material_fiber_wool, .diameter = 0.0001F, .reach = 0.012F, .shade = 0.05F, .wander = 0.06F},
    .tufts = {.pitch = {0.0003F, 0.0003F}},
    .hairs = {.strands = {.length = 0.004F, .length_spread = 1.0F, .width = 0.00008F, .width_spread = 0.8F, .depth = 0.00002F, .depth_spread = 0.6F, .curvature_spread = 900.0F, .orientation_spread = 3.1416F, .density = 1.5F, .density_spread = 1.6F, .taper = 0.4F, .seed = 9U}, .color = {0.3F, 0.31F, 0.32F, 0.3F}, .lift = 0.00004F, .fuzz = 0.35F, .lie = 0.6F},
    .backing = {0.19F, 0.2F, 0.21F, 1.0F},
    .seed = 5U
};
