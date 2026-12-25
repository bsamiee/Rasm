#pragma once

#include "../structure/nap.h"
#include "yarn.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_tufts {
    simd_float2 pitch PARAMETER(parameter_unit_meter, 0.00002F, 0.1F, "Distance between tufts across and along the rows") USUAL(0.0001F, 0.01F);
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of every second row, in tufts");
    float scatter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Farthest a tuft strays from its place, in tufts") USUAL(0.1F, 0.8F);
    float height_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the length of the pile over its mean") USUAL(0.02F, 0.3F);
    float looped PARAMETER(parameter_unit_one, 0.0F, 1.0F, "0 for cut ends, 1 for closed loops");
    float reach PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Distance between the feet of a loop, in tufts") USUAL(0.3F, 1.5F);
    float bow PARAMETER(parameter_unit_one, 0.0F, 4.0F, "How far a tuft curls sideways, in tufts") USUAL(0.0F, 1.0F);
    float splay PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Width a cut tuft gains toward its tip") USUAL(0.0F, 1.0F);
} material_tufts;

typedef struct material_wales {
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between ridges of pile, 0 for pile all over") USUAL(0.001F, 0.008F);
    float valley PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that distance left bare") USUAL(0.1F, 0.3F);
    float crown PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How round a ridge is, level at 0") USUAL(0.4F, 1.0F);
} material_wales;

typedef struct material_pile {
    material_yarn yarn MEANING("Yarn of a tuft");
    material_tufts tufts;
    material_nap nap MEANING("Length and lie of the pile, tufts beyond its cover trodden flat and those of a clump leaning together");
    material_wales wales;
    material_hairs hairs;
    simd_float4 backing MEANING("Color of the ground cloth, linear Rec.709");
    simd_float4 heather MEANING("Color of a second yarn, then the share of tufts made of it");
    uint32_t seed MEANING("Draw of the pile");
    STAGE
} material_pile;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_pile::operator()(const Surface_state held) const -> Surface_state {
    constexpr float resolved = 0.5F;
    constexpr uint finest = 2U;
    constexpr float shortest = 0.05F;
    constexpr float trodden = 0.3F;
    constexpr float triangular = 2.449490F;
    constexpr uint widest = 3U;
    const Surface_location at = held.stock;
    const float width = at.footprint();
    const float2 counts(repeats_in(held.period.x, tufts.pitch.x, 1.0F), repeats_in(held.period.y, tufts.pitch.y, 2.0F));
    const float2 pitch(fitted_pitch(held.period.x, tufts.pitch.x, counts.x), fitted_pitch(held.period.y, tufts.pitch.y, counts.y));
    const float narrow = metal::min(pitch.x, pitch.y);
    const uint side = uint(metal::clamp(metal::ceil(width / (resolved * narrow)), 1.0F, float(finest)));
    const float pixel = width / float(side);
    const float distance = metal::smoothstep(0.6F, 1.0F, width / (resolved * narrow * float(finest)));
    const Nap_lie lie = nap.lying(at.point.xy, width);
    const float2 limited = lie.lean;
    const float upright = lie.upright;

    const float2 members = metal::max(metal::round(nap.clump / pitch), 1.0F);
    const float farthest = 0.5F * nap.length * (metal::length(limited) + nap.disorder) * upright + (0.5F * tufts.looped * tufts.reach + tufts.bow + 0.5F * tufts.scatter) * narrow + 0.5F * yarn.diameter * (1.0F + tufts.splay);
    const uint window = metal::clamp(uint(metal::ceil(farthest / narrow)), 1U, widest);
    const uint across = 2U * window + 1U;

    const auto ridge = [&](const float x) {
        const float place = metal::abs(metal::fract(x / wales.width) - 0.5F) * 2.0F / (1.0F - wales.valley);
        const float level = metal::sqrt(metal::max(1.0F - place * place, 0.0F));
        const float slope = place < 1.0F ? -metal::sign(metal::fract(x / wales.width) - 0.5F) * 2.0F * place / (metal::max(level, 0.15F) * wales.width * (1.0F - wales.valley)) : 0.0F;
        return wales.width > 0.0F ? float2(place < 1.0F ? metal::mix(1.0F, level, wales.crown) : 0.0F, wales.crown * slope) : float2(1.0F, 0.0F);
    };

    const auto planted = [&](const float2 point) -> Cloth_sample {
        const float longest = nap.length * (1.0F + tufts.height_spread);
        const float2 center = point - 0.5F * limited * nap.length * upright;
        const float2 cell = metal::floor(center / pitch);
        const auto grown = [&](const uint index, const Yarn_section top) -> Yarn_section {
            const float2 place = cell + float2(float(index % across), float(index / across)) - float(window);
            const float2 wrapped(repeated_index(place.x, counts.x), repeated_index(place.y, counts.y));
            const float4 draw = unit_draws(pcg(uint4(as_type<uint2>(int2(wrapped)), seed, 1U)));
            const float4 form = unit_draws(pcg(uint4(as_type<uint2>(int2(wrapped)), seed, 2U)));
            const float2 shifted(place.x + 0.5F + tufts.stagger * (place.y - 2.0F * metal::floor(0.5F * place.y)), place.y + 0.5F);
            const float2 root = (shifted + tufts.scatter * (draw.xy - 0.5F)) * pitch;
            const float fall = form.w < nap.cover ? 1.0F : trodden;
            const float length = nap.length * fall * metal::max(1.0F + tufts.height_spread * triangular * triangular_quantile(draw.z), trodden) * ridge(root.x).x;
            const float4 shared = unit_draws(pcg(uint4(as_type<uint2>(int2(metal::floor(wrapped / members))), seed, 4U)));
            const float2 gathered = nap.disorder * M_SQRT1_2_F * triangular * float2(triangular_quantile(shared.x), triangular_quantile(shared.y));
            const float2 tilt = limited + gathered + nap.disorder * M_SQRT1_2_F * triangular * float2(triangular_quantile(form.x), triangular_quantile(form.y));
            const float2 way = bearing(math_tau * form.z);
            const float2 reach = tufts.looped * tufts.reach * narrow * way;
            const float2 curl = tufts.bow * narrow * (2.0F * draw.w - 1.0F) * float2(-way.y, way.x);
            const float stand = metal::rsqrt(1.0F + metal::length_squared(tilt));
            const auto curve = [&](const float u) {
                const float arch = 4.0F * u * (1.0F - u);
                const float rise = metal::mix(1.0F - (1.0F - u) * (1.0F - u), arch, tufts.looped);
                const float swing = metal::mix(u * u, arch, tufts.looped);
                return float4(root + tilt * (stand * length * swing) + reach * (u - 0.5F) + curl * arch, stand * length * rise, 0.5F * yarn.diameter * (1.0F + tufts.splay * u * (1.0F - tufts.looped)));
            };
            const auto cut = [&]() -> Yarn_section {
                const uint key = pcg(uint4(as_type<uint2>(int2(wrapped)), seed, 3U)).x;
                const Yarn_section next = yarn_swept(yarn, curve, point, float2(0.0F, 1.0F), 5U, length, 1.0F, key, pixel);
                return next.cover > 0.5F && next.height > top.height ? next : top;
            };
            return length > shortest * longest ? cut() : top;
        };
        Yarn_section bare{};
        bare.height = -INFINITY;
        const Yarn_section top = nap.length > 0.0F ? fold(0U, across * across, 1U, bare, grown) : bare;
        const auto lit = [&] {
            const bool second = unit_draws(pcg(uint3(top.path.key, 9U, 0U))).x < heather.a;
            const float fade = metal::mix(1.0F, metal::saturate(top.height / metal::max(nap.length, FLT_MIN)), 0.7F * nap.hollow);
            return yarn_shaded(yarn, top, (second ? heather.rgb : yarn.fiber.color.rgb) * (lie.tone * fade), pixel);
        };
        const auto ground = [&]() -> Cloth_sample {
            return {backing.rgb * (1.0F - 0.7F * nap.hollow), 1.0F, 0.0F, float3(0.0F, 0.0F, 0.8F), float3(0.18F, 0.18F, 0.0F), float3(0.5F, 0.5F, 0.0F), float3(0.0F), yarn.fiber.ior, 0.0F, 1.0F, 0U};
        };
        return metal::isfinite(top.height) && top.cover > 0.5F ? lit() : ground();
    };
    const auto near = [&](const uint tap, const Cloth_sample sum) {
        const float2 shift = (float2(float(tap % side), float(tap / side)) + 0.5F) / float(side) - 0.5F;
        return sum + planted(at.point.xy + at.dx.xy * shift.x + at.dy.xy * shift.y);
    };
    const auto far = [&]() -> Cloth_sample {
        const float2 band = ridge(at.point.x);
        const float grain = gradient_noise(at.point.xy / (3.0F * width), seed + 31U) * metal::min(1.0F, 2.0F * narrow / width);
        const float3 color = metal::mix(metal::mix(yarn.fiber.color.rgb, yarn.fiber.blend.rgb, yarn.fiber.blend.a), heather.rgb, heather.a) * lie.tone * metal::exp(2.0F * (yarn.shade + yarn.fiber.mottle) * grain);
        const float3 axis = lie.axis();
        const float loose = nap.disorder * nap.disorder;
        const float3 directions = (axis * axis + 0.33F * loose) / (1.0F + loose);
        const float2 slope(-band.y * nap.length, 0.0F);
        const float2 tipped = -0.35F * limited * upright;
        const float3 normal = metal::normalize(float3(slope + tipped, 1.0F));
        const float3 lobe(0.28F + 0.2F * loose, 0.28F + 0.2F * loose, 0.0F);
        const Cloth_sample sample{metal::mix(backing.rgb * (1.0F - 0.7F * nap.hollow), color, float(band.x > 0.0F)), 1.0F, nap.length * band.x * upright, normal, float3(normal.xy * normal.xy, normal.x * normal.y) + lobe, directions, axis.yxx * axis.zzy / (1.0F + loose), yarn.fiber.ior, yarn.fiber.color.a, 1.0F, 0U};
        return sample;
    };
    const Cloth_sample close = distance < 1.0F ? fold(0U, side * side, 1U, Cloth_sample{}, near) * ((1.0F - distance) / float(side * side)) : Cloth_sample{};
    return hairs(clothed(held, distance > 0.0F ? close + far() * distance : close, 0.0F));
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_pile material_pile_velvet = {
    .yarn = {.fiber = {.color = {0.52F, 0.02F, 0.045F, 0.0F}, .diameter = 0.000013F, .roughness = 0.35F, .ior = 1.55F, .disorder = 0.1F, .mottle = 0.08F, .relief = 0.1F}, .diameter = 0.00011F, .plies = 1U, .ply_twist = 0.0F, .twist = 120.0F, .unevenness = 0.05F, .reach = 0.01F, .shade = 0.08F, .wander = 0.0F},
    .tufts = {.pitch = {0.00011F, 0.00011F}, .stagger = 0.5F, .scatter = 0.7F, .height_spread = 0.04F, .splay = 0.5F},
    .nap = {.direction = -1.2F, .lean = 0.35F, .disorder = 0.12F, .strokes = 0.35F, .stroke_length = 0.05F, .stroke_width = 0.018F, .hollow = 0.55F, .length = 0.0011F, .clump = 0.00044F, .cover = 1.0F, .seed = 7U},
    .hairs = {.strands = {.length = 0.003F, .length_spread = 1.2F, .width = 0.000018F, .width_spread = 0.4F, .depth = 0.000009F, .curvature_spread = 900.0F, .orientation_spread = 3.1416F, .density = 0.0F, .density_spread = 1.0F, .taper = 0.1F, .seed = 9U}, .color = {0.75F, 0.25F, 0.3F, 0.6F}, .lift = 0.0002F, .fuzz = 0.55F, .lie = 0.25F},
    .backing = {0.1F, 0.006F, 0.012F, 1.0F},
    .seed = 5U
};

PRESET material_pile material_pile_crushed_velvet = {
    .yarn = {.fiber = {.color = {0.07F, 0.044F, 0.2F, 0.0F}, .diameter = 0.000013F, .roughness = 0.35F, .ior = 1.55F, .disorder = 0.1F, .mottle = 0.08F, .relief = 0.1F}, .diameter = 0.00011F, .plies = 1U, .ply_twist = 0.0F, .twist = 120.0F, .unevenness = 0.05F, .reach = 0.01F, .shade = 0.08F, .wander = 0.0F},
    .tufts = {.pitch = {0.00011F, 0.00011F}, .stagger = 0.5F, .scatter = 0.7F, .height_spread = 0.05F, .splay = 0.5F},
    .nap = {.direction = -1.2F, .lean = 0.4F, .disorder = 0.18F, .strokes = 1.7F, .stroke_length = 0.014F, .stroke_width = 0.006F, .hollow = 0.6F, .length = 0.0014F, .clump = 0.00044F, .cover = 1.0F, .seed = 7U},
    .hairs = {.strands = {.length = 0.003F, .length_spread = 1.2F, .width = 0.000018F, .width_spread = 0.4F, .depth = 0.000009F, .curvature_spread = 900.0F, .orientation_spread = 3.1416F, .density = 0.0F, .density_spread = 1.0F, .taper = 0.1F, .seed = 9U}, .color = {0.4F, 0.33F, 0.75F, 0.6F}, .lift = 0.0002F, .fuzz = 0.6F, .lie = 0.25F},
    .backing = {0.01F, 0.008F, 0.03F, 1.0F},
    .seed = 5U
};

PRESET material_pile material_pile_corduroy = {
    .yarn = {.fiber = {.color = {0.46F, 0.24F, 0.09F, 0.0F}, .diameter = 0.000013F, .roughness = 0.35F, .ior = 1.55F, .disorder = 0.1F, .mottle = 0.08F, .relief = 0.1F}, .diameter = 0.00016F, .plies = 1U, .ply_twist = 0.0F, .twist = 120.0F, .unevenness = 0.05F, .reach = 0.01F, .shade = 0.08F, .wander = 0.0F},
    .tufts = {.pitch = {0.00016F, 0.00018F}, .stagger = 0.5F, .scatter = 0.6F, .height_spread = 0.08F, .splay = 0.5F},
    .nap = {.direction = -1.57F, .lean = 0.25F, .disorder = 0.2F, .strokes = 0.2F, .stroke_length = 0.08F, .stroke_width = 0.03F, .hollow = 0.55F, .length = 0.0011F, .clump = 0.00064F, .cover = 1.0F, .seed = 7U},
    .wales = {.width = 0.0028F, .valley = 0.2F, .crown = 0.75F},
    .hairs = {.strands = {.length = 0.003F, .length_spread = 1.2F, .width = 0.000018F, .width_spread = 0.4F, .depth = 0.000009F, .curvature_spread = 900.0F, .orientation_spread = 3.1416F, .density = 0.0F, .density_spread = 1.0F, .taper = 0.1F, .seed = 9U}, .color = {0.6F, 0.4F, 0.22F, 0.6F}, .lift = 0.0002F, .fuzz = 0.3F, .lie = 0.25F},
    .backing = {0.13F, 0.062F, 0.022F, 1.0F},
    .seed = 5U
};

PRESET material_pile material_pile_terry = {
    .yarn = {.fiber = {.color = {0.008F, 0.11F, 0.52F, 0.0F}, .diameter = 0.000015F, .roughness = 0.45F, .ior = 1.55F, .disorder = 0.16F, .mottle = 0.08F, .relief = 0.14F}, .diameter = 0.00052F, .plies = 2U, .ply_twist = 320.0F, .twist = -420.0F, .unevenness = 0.1F, .reach = 0.01F, .shade = 0.05F, .wander = 0.0F},
    .tufts = {.pitch = {0.00074F, 0.00092F}, .stagger = 0.5F, .scatter = 0.7F, .height_spread = 0.18F, .looped = 1.0F, .reach = 1.0F, .bow = 0.9F},
    .nap = {.direction = -0.6F, .lean = 0.95F, .disorder = 0.6F, .strokes = 0.4F, .stroke_length = 0.04F, .stroke_width = 0.02F, .hollow = 0.3F, .length = 0.0023F, .clump = 0.00296F, .cover = 1.0F, .seed = 7U},
    .hairs = {.strands = {.length = 0.002F, .length_spread = 1.2F, .width = 0.000015F, .width_spread = 0.4F, .depth = 0.0000075F, .curvature_spread = 1000.0F, .orientation_spread = 3.1416F, .density = 0.02F, .density_spread = 1.0F, .taper = 0.1F, .seed = 9U}, .color = {0.1F, 0.25F, 0.65F, 0.5F}, .lift = 0.0003F, .fuzz = 0.15F, .lie = 0.5F},
    .backing = {0.003F, 0.04F, 0.2F, 1.0F},
    .seed = 5U
};

PRESET material_pile material_pile_boucle = {
    .yarn = {.fiber = {.color = {0.8F, 0.74F, 0.62F, 0.0F}, .diameter = 0.000026F, .roughness = 0.45F, .ior = 1.55F, .disorder = 0.35F, .mottle = 0.08F, .relief = 0.45F}, .diameter = 0.0016F, .plies = 1U, .ply_twist = 0.0F, .twist = 160.0F, .unevenness = 0.2F, .reach = 0.004F, .shade = 0.06F, .wander = 0.0F},
    .tufts = {.pitch = {0.0019F, 0.0019F}, .stagger = 0.5F, .scatter = 0.95F, .height_spread = 0.25F, .looped = 1.0F, .reach = 1.3F, .bow = 1.5F},
    .nap = {.direction = 0.0F, .lean = 0.3F, .disorder = 1.1F, .strokes = 0.0F, .stroke_length = 0.1F, .stroke_width = 0.05F, .hollow = 0.2F, .length = 0.003F, .clump = 0.0076F, .cover = 1.0F, .seed = 7U},
    .hairs = {.strands = {.length = 0.005F, .length_spread = 1.2F, .width = 0.000026F, .width_spread = 0.4F, .depth = 0.000013F, .curvature_spread = 800.0F, .orientation_spread = 3.1416F, .density = 0.12F, .density_spread = 1.0F, .taper = 0.1F, .seed = 9U}, .color = {0.8F, 0.75F, 0.64F, 0.6F}, .lift = 0.0008F, .fuzz = 0.25F, .lie = 0.5F},
    .backing = {0.4F, 0.36F, 0.29F, 1.0F},
    .seed = 5U
};

PRESET material_pile material_pile_carpet_loop = {
    .yarn = {.fiber = {.color = {0.68F, 0.56F, 0.34F, 0.0F}, .blend = {0.6F, 0.46F, 0.26F, 0.3F}, .diameter = 0.000032F, .roughness = 0.5F, .ior = 1.55F, .disorder = 0.4F, .mottle = 0.14F, .relief = 0.42F}, .diameter = 0.0066F, .plies = 1U, .ply_twist = 0.0F, .twist = 50.0F, .unevenness = 0.12F, .reach = 0.01F, .shade = 0.05F, .wander = 0.0F},
    .tufts = {.pitch = {0.0054F, 0.0062F}, .stagger = 0.5F, .scatter = 0.35F, .height_spread = 0.12F, .looped = 1.0F, .reach = 0.6F, .bow = 0.2F},
    .nap = {.direction = 1.57F, .lean = 0.1F, .disorder = 0.12F, .strokes = 0.1F, .stroke_length = 0.3F, .stroke_width = 0.1F, .hollow = 0.15F, .length = 0.0055F, .clump = 0.0216F, .cover = 1.0F, .seed = 7U},
    .hairs = {.strands = {.length = 0.003F, .length_spread = 1.2F, .width = 0.000032F, .width_spread = 0.4F, .depth = 0.000016F, .curvature_spread = 1400.0F, .orientation_spread = 3.1416F, .density = 0.12F, .density_spread = 1.0F, .taper = 0.1F, .seed = 9U}, .color = {0.66F, 0.56F, 0.36F, 0.5F}, .lift = 0.0005F, .fuzz = 0.15F, .lie = 0.5F},
    .backing = {0.18F, 0.15F, 0.11F, 1.0F},
    .heather = {0.52F, 0.37F, 0.17F, 0.08F},
    .seed = 5U
};

PRESET material_pile material_pile_carpet_cut = {
    .yarn = {.fiber = {.color = {0.14F, 0.12F, 0.1F, 0.0F}, .blend = {0.4F, 0.345F, 0.26F, 0.3F}, .diameter = 0.00006F, .roughness = 0.5F, .ior = 1.55F, .disorder = 0.4F, .mottle = 0.3F, .relief = 0.5F}, .diameter = 0.0011F, .plies = 1U, .ply_twist = 0.0F, .twist = 90.0F, .unevenness = 0.12F, .reach = 0.01F, .shade = 0.16F, .wander = 0.0F},
    .tufts = {.pitch = {0.0014F, 0.0016F}, .stagger = 0.5F, .scatter = 0.95F, .height_spread = 0.12F, .splay = 0.5F, .bow = 1.2F},
    .nap = {.direction = -1.2F, .lean = 0.85F, .disorder = 0.7F, .strokes = 0.35F, .stroke_length = 0.25F, .stroke_width = 0.08F, .hollow = 0.6F, .length = 0.0065F, .clump = 0.0056F, .cover = 1.0F, .seed = 7U},
    .hairs = {.strands = {.length = 0.004F, .length_spread = 1.2F, .width = 0.000032F, .width_spread = 0.4F, .depth = 0.000016F, .curvature_spread = 700.0F, .orientation_spread = 3.1416F, .density = 0.05F, .density_spread = 1.0F, .taper = 0.1F, .seed = 9U}, .color = {0.4F, 0.37F, 0.32F, 0.4F}, .lift = 0.0006F, .fuzz = 0.25F, .lie = 0.5F},
    .backing = {0.03F, 0.027F, 0.022F, 1.0F},
    .heather = {0.08F, 0.07F, 0.06F, 0.3F},
    .seed = 5U
};

PRESET material_pile material_pile_felt = {
    .yarn = {.fiber = {.color = {0.2F, 0.21F, 0.22F, 0.0F}, .diameter = 0.000024F, .roughness = 0.45F, .ior = 1.55F, .disorder = 0.5F, .mottle = 0.1F, .relief = 0.3F}, .diameter = 0.0001F, .plies = 1U, .ply_twist = 0.0F, .twist = 80.0F, .unevenness = 0.1F, .reach = 0.01F, .shade = 0.1F, .wander = 0.0F},
    .tufts = {.pitch = {0.0003F, 0.0003F}},
    .nap = {.direction = 0.0F, .lean = 0.0F, .disorder = 0.2F, .stroke_length = 0.1F, .stroke_width = 0.05F, .hollow = 0.0F, .length = 0.0F, .clump = 0.0012F, .cover = 1.0F, .seed = 7U},
    .hairs = {.strands = {.length = 0.004F, .length_spread = 1.0F, .width = 0.00008F, .width_spread = 0.8F, .depth = 0.00002F, .depth_spread = 0.6F, .curvature_spread = 900.0F, .orientation_spread = 3.1416F, .density = 1.5F, .density_spread = 1.2F, .taper = 0.3F, .seed = 9U}, .color = {0.3F, 0.31F, 0.32F, 0.45F}, .lift = 0.00004F, .fuzz = 0.3F, .lie = 0.6F},
    .backing = {0.15F, 0.158F, 0.165F, 1.0F},
    .seed = 5U
};
