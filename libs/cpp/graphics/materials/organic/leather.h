#pragma once

#include "../coatings/dye.h"
#include "../coatings/films.h"
#include "hide.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_leather_finish {
    float load PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pores between fibers that wax or oil fills, which deepens the color");
    float ior PARAMETER(parameter_unit_one, 1.0F, 2.0F, "Index of refraction of the dressing");
    float pull PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the dressing bending drives out of strained creases, which pales them");
    float rubbing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the dye worn from strained creases and high domes");
    float burnish PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness handling polished from the domes");
    STAGE
} material_leather_finish;

typedef struct material_perforation {
    packed_float2 pitch PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance between holes along a row and between rows") USUAL(0.003F, 0.02F);
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of each row over the one before, in holes");
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the rows");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Radius of a hole, 0 for whole leather") USUAL(0.0003F, 0.002F);
    float lip PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width over which the punch drew the edge down");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Thickness of the leather") USUAL(0.0006F, 0.003F);
    float backing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Opacity of the lining seen through a hole");
    simd_float4 lining MEANING("Color of that lining, linear Rec.709");
    STAGE
} material_perforation;

typedef struct material_quilting {
    simd_float4 twine MEANING("Color of the thread, linear Rec.709");
    packed_float2 pitch PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between seams of each direction, 0 for a direction without") USUAL(0.02F, 0.15F);
    packed_float2 turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Heading of the seams of each direction");
    float loft PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height of the padding between seams, 0 for leather without") USUAL(0.002F, 0.02F);
    float fullness PARAMETER(parameter_unit_one, 1.0F, 8.0F, "Section of the padding, round at 2 and flat on top above it");
    float stitch PARAMETER(parameter_unit_meter, 0.0005F, 0.05F, "Distance from one stitch to the next") USUAL(0.002F, 0.006F);
    float covering PARAMETER(parameter_unit_one, 0.1F, 1.0F, "Share of that distance the thread lies on top");
    float gauge PARAMETER(parameter_unit_meter, 0.00005F, 0.01F, "Thickness of the thread") USUAL(0.0003F, 0.001F);
    float pucker PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height of the gathers each stitch draws up beside a seam");
    float gather PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Distance from the seam those gathers reach");
    STAGE
} material_quilting;

typedef struct material_leather {
    material_hide hide;
    material_emboss emboss;
    material_dye dye;
    material_leather_finish dressing;
    material_coating finish MEANING("Pigment, resin or lacquer over the dressed grain");
    material_perforation perforation;
    material_quilting quilting;
    STAGE
} material_leather;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COLOR]

inline auto material_leather_finish::operator()(const Surface_state held) const -> Surface_state {
    const float dome = 1.0F - held.pores;
    const float strained = held.wear;
    const float worn = rubbing * metal::saturate(strained + 0.35F * dome * dome);
    const auto rubbed = [&](const float3 color) { return deep_reflectance(absorption_ratio(color) * (1.0F - worn), float3(1.0F)); };
    auto surface = held.surface;
    surface.base.rgb = rubbed(surface.base.rgb);
    surface.subsurface.rgb = rubbed(surface.subsurface.rgb);
    surface = load > 0.0F ? wetted(surface, load, 1.0F - pull * strained, ior) : surface;
    surface.coat = held.surface.coat;
    surface.coat_roughness = held.surface.coat_roughness;
    surface.coat_ior = held.surface.coat_ior;
    surface.roughness = metal::saturate(held.surface.roughness * (1.0F - burnish * dome) + 0.4F * pull * strained);
    return held.with<&Surface_state::surface>(surface);
}

// --- [WORK]

inline auto material_perforation::operator()(const Surface_state held) const -> Surface_state {
    const auto punched = [&] {
        const Strand_guide rows = straight_guide(held.site, turn);
        const float row = metal::floor(rows.across.value / pitch[1]);
        const float shift = metal::fract(stagger * row);
        const float hole = metal::floor(rows.along.value / pitch[0] - shift);
        const Dual<2> x = rows.along - (hole + shift + 0.5F) * pitch[0];
        const Dual<2> y = rows.across - (row + 0.5F) * pitch[1];
        const Dual<2> outside = length(x, y) - radius;
        const Dual<2> open = coverage(outside);
        const Dual<2> bent = lip > 0.0F ? exp(max(outside, 0.0F) * (-1.0F / lip)) * -lip : Dual<2>();
        auto cloth = dielectric_surface();
        cloth.base = float4(lining.rgb, 1.0F);
        cloth.roughness = 0.9F;
        cloth.opacity = backing;
        const Dual<2> height = mix(held.height + bent, Dual<2>(-thickness), open);
        return held.with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::height, &Surface_state::coat, &Surface_state::edge>(
            phase_mixed(held.surface, cloth, open.value), open.value > 0.5F ? held.constituent + 1U : held.constituent, height, height, max(held.edge, -outside));
    };
    return radius > 0.0F ? punched() : held;
}

inline auto material_quilting::operator()(const Surface_state held) const -> Surface_state {
    struct Seam {
        Dual<2> padding;
        Dual<2> height;
        Dual<2> cover;
        float2 tangent;
    };
    const auto sewn = [&](const uint index) {
        const Strand_guide path = straight_guide(held.site, turn[index]);
        const Dual<2> across = path.across - (metal::floor(path.across.value / pitch[index]) + 0.5F) * pitch[index];
        const Dual<2> beside = 0.5F * pitch[index] + -abs(across);
        const Dual<2> middle = abs(across) * (2.0F / pitch[index]);
        const float level = metal::powr(middle.value, fullness);
        const Dual<2> raised = 1.0F + -middle.mapped(level, fullness * safe_div(level, middle.value));
        const float turns = path.along.value / stitch;
        const Dual<2> along = path.along - metal::floor(turns) * stitch - 0.5F * stitch;
        const float phase = math_tau * turns;
        const Dual<2> wave = path.along.mapped(metal::cos(phase), -metal::sin(phase) * math_tau / stitch);
        const Dual<2> gathered = wave * exp(beside * (-1.0F / gather)) * beside * (M_E_F / gather * pucker);
        const Dual<2> past = max(abs(along) - 0.5F * (covering * stitch - gauge), 0.0F);
        const Dual<2> from = length(past, beside) * (2.0F / gauge);
        const Dual<2> round = sqrt(max(1.0F - from * from, 0.0F));
        const Dual<2> lay = path.along * (math_tau / (1.2F * gauge)) + beside * (math_tau / gauge);
        const Dual<2> twist = lay.mapped(metal::cos(lay.value), -metal::sin(lay.value)) * 0.12F;
        return Seam{raised, gathered + round * (1.0F + twist) * (0.7F * gauge), coverage(from - 1.0F), bearing(turn[index])};
    };
    const auto quilted = [&] {
        const bool2 sewing = float2(pitch) > 0.0F;
        const Seam first = sewn(sewing.x ? 0U : 1U);
        const Seam second = sewn(sewing.y ? 1U : 0U);
        const bool upper = second.cover.value > first.cover.value;
        const Seam seam = upper ? second : first;
        const Dual<2> padding = metal::all(sewing) ? sqrt(first.padding * second.padding) : first.padding;
        const Dual<2> gathers = metal::all(sewing) ? first.height * (1.0F - second.cover) + second.height * (1.0F - first.cover) : first.height;
        auto spun = dielectric_surface();
        spun.base = float4(twine.rgb, 1.0F);
        spun.roughness = 0.45F;
        spun.anisotropy = slope_moment(0.5F, metal::atan2(seam.tangent.y, seam.tangent.x) + 0.6F);
        const Dual<2> height = held.height * (1.0F - seam.cover) + padding * loft + gathers;
        return held.replaced(spun, seam.cover, held.constituent + 2U).with<&Surface_state::height, &Surface_state::coat>(height, height + (held.coat - held.height) * (1.0F - seam.cover));
    };
    return loft > 0.0F ? quilted() : held;
}

// --- [LEATHER]

inline auto material_leather::operator()(const Surface_state held) const -> Surface_state {
    const auto dressed = [&](const Surface_state raw) { return raw >> hide >> emboss >> dye >> dressing; };
    return (finish.film.thickness > 0.0F ? finish.over(held, dressed) : dressed(held)) >> perforation >> quilting;
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_leather_finish material_leather_finish_wax = {.load = 0.75F, .ior = 1.45F, .pull = 0.95F, .rubbing = 0.35F, .burnish = 0.3F};
PRESET material_leather_finish material_leather_finish_fatliquor = {.load = 0.12F, .ior = 1.46F, .pull = 0.2F, .burnish = 0.35F};

PRESET material_perforation material_perforation_car_seat = {.pitch = {0.0062F, 0.0031F}, .stagger = 0.5F, .radius = 0.0005F, .lip = 0.0002F, .thickness = 0.0011F, .backing = 1.0F, .lining = {0.02F, 0.02F, 0.021F, 1.0F}};

PRESET material_quilting material_quilting_diamond = {.twine = {0.02F, 0.018F, 0.016F, 1.0F}, .pitch = {0.036F, 0.036F}, .turn = {0.96F, -0.96F}, .loft = 0.0042F, .fullness = 2.4F, .stitch = 0.0036F, .covering = 0.78F, .gauge = 0.00055F, .pucker = 0.00012F, .gather = 0.0025F};
PRESET material_quilting material_quilting_channel = {.twine = {0.55F, 0.42F, 0.26F, 1.0F}, .pitch = {0.045F, 0.0F}, .turn = {1.5708F, 0.0F}, .loft = 0.006F, .fullness = 2.8F, .stitch = 0.004F, .covering = 0.78F, .gauge = 0.0007F, .pucker = 0.00015F, .gather = 0.003F};

PRESET material_leather material_leather_aniline = {
    .hide = material_hide_calf,
    .dye = {.color = {0.2F, 0.055F, 0.014F, 1.0F}, .depth = 0.9F, .absorption = 0.6F, .mottling = 0.3F, .reach = 0.03F, .seed = 2U},
    .dressing = material_leather_finish_fatliquor
};

PRESET material_leather material_leather_pigmented = {
    .hide = material_hide_cow,
    .dye = {.color = {0.03F, 0.06F, 0.08F, 1.0F}, .depth = 1.2F, .absorption = 0.5F, .mottling = 0.1F, .reach = 0.05F, .seed = 2U},
    .dressing = {.burnish = 0.1F},
    .finish = {.film = {.colorants = {{{{0.055F, 0.115F, 0.145F}, 250000.0F}, 0.2F}}, .thickness = 0.000022F, .leveling = 0.00012F, .cling = 0.35F, .unevenness = 0.08F, .reach = 0.15F, .roughness = 0.5F, .ior = 1.5F}, .seed = 7U}
};

PRESET material_leather material_leather_waxed = {
    .hide = material_hide_calf,
    .dye = {.color = {0.13F, 0.045F, 0.015F, 1.0F}, .depth = 1.3F, .absorption = 0.5F, .mottling = 0.35F, .reach = 0.05F, .seed = 2U},
    .dressing = material_leather_finish_wax
};

PRESET material_leather material_leather_patent = {
    .hide = material_hide_calf,
    .dye = {.color = {0.012F, 0.012F, 0.013F, 1.0F}, .depth = 3.0F, .absorption = 0.2F, .seed = 2U},
    .finish = {.film = {.colorants = {{{{0.9F, 0.9F, 0.9F}, 1000.0F}, 0.0F}}, .thickness = 0.00012F, .leveling = 0.006F, .cling = 0.35F, .unevenness = 0.08F, .reach = 0.15F, .roughness = 0.05F, .ior = 1.5F}, .seed = 7U}
};

PRESET material_leather material_leather_distressed = {
    .hide = material_hide_calf,
    .dye = {.color = {0.23F, 0.045F, 0.01F, 1.0F}, .depth = 0.95F, .absorption = 0.35F, .mottling = 0.75F, .reach = 0.03F, .seed = 6U},
    .dressing = {.load = 0.35F, .ior = 1.46F, .pull = 0.9F, .rubbing = 0.8F, .burnish = 0.35F}
};

PRESET material_leather material_leather_saffiano = {
    .hide = material_hide_calf,
    .emboss = material_emboss_saffiano,
    .dye = {.color = {0.02F, 0.022F, 0.03F, 1.0F}, .depth = 1.5F, .absorption = 0.3F, .seed = 2U},
    .finish = {.film = {.colorants = {{{{0.020F, 0.026F, 0.050F}, 250000.0F}, 0.2F}}, .thickness = 0.000025F, .leveling = 0.0001F, .cling = 0.35F, .unevenness = 0.08F, .reach = 0.15F, .roughness = 0.33F, .ior = 1.5F}, .seed = 7U}
};

PRESET material_leather material_leather_perforated = {
    .hide = material_hide_calf,
    .emboss = material_emboss_haircell,
    .dye = {.color = {0.02F, 0.018F, 0.017F, 1.0F}, .depth = 2.0F, .absorption = 0.3F, .seed = 2U},
    .finish = {.film = {.colorants = {{{{0.028F, 0.027F, 0.027F}, 250000.0F}, 0.2F}}, .thickness = 0.000025F, .leveling = 0.0001F, .cling = 0.35F, .unevenness = 0.08F, .reach = 0.15F, .roughness = 0.52F, .ior = 1.5F}, .seed = 7U},
    .perforation = material_perforation_car_seat
};

PRESET material_leather material_leather_quilted = {
    .hide = material_hide_lamb,
    .dye = {.color = {0.014F, 0.013F, 0.013F, 1.0F}, .depth = 2.2F, .absorption = 0.3F, .seed = 2U},
    .dressing = material_leather_finish_fatliquor,
    .quilting = material_quilting_diamond
};

PRESET material_leather material_leather_cracked = {
    .hide = material_hide_calf,
    .dye = {.color = {0.12F, 0.05F, 0.02F, 1.0F}, .depth = 0.8F, .absorption = 0.5F, .mottling = 0.4F, .reach = 0.04F, .seed = 2U},
    .finish = {.film = {.colorants = {{{{0.10F, 0.022F, 0.014F}, 250000.0F}, 0.22F}}, .thickness = 0.00006F, .leveling = 0.0003F, .cling = 0.35F, .unevenness = 0.15F, .reach = 0.05F, .roughness = 0.42F, .ior = 1.5F},
        .cracks = {.walls = {.amplitude = 0.0008F, .reach = 0.01F, .hurst = 0.6F, .ductility = 0.3F}, .spacing = {0.02F, 0.035F, 0.0F}, .orientation = {0.2F, 0.0F, 0.0F}, .turn = 0.5F, .spread = 0.7F, .bend = 0.3F, .share = 0.9F, .aperture = 0.00035F, .aperture_spread = 0.6F, .scaling = 0.8F, .bias = 0.4F, .zone = 0.05F, .zoning = 1.2F, .divisions = 8U, .division = 0.85F, .curl = 0.00006F, .curl_reach = 0.0008F, .seed = 21U},
        .loss = {.fronts = {.preference = {.reach = 0.002F, .clustering = 1.4F, .cluster = 0.05F}, .spacing = 0.02F, .delay = 5.0F, .speed = 0.0015F, .speed_spread = 1.5F, .raggedness = 0.5F, .grain = 0.01F, .seed = 22U}, .dose = 1.2F, .breakage = 0.8F, .scatter = 0.0015F},
        .seed = 7U}
};
