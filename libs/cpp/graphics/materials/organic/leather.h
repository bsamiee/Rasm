#pragma once

#include "../../shading/substances.h"
#include "../coatings/dye.h"
#include "../coatings/films.h"
#include "hide.h"
#include "../../shading/primitives.h"
#include "../stage.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.1F) material_leather_finish {
    float load PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pores between fibers that wax or oil fills, which deepens the color");
    float ior PARAMETER(parameter_unit_one, 1.0F, 2.0F, "Index of refraction of the dressing");
    float pull PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the dressing bending drives out of strained creases, which pales them");
    float rubbing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the dye worn from strained creases and high domes");
    float burnish PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness handling polished from the domes");
    STAGE
} material_leather_finish;

typedef struct ROLE(finish, 0.05F) material_perforation {
    material_rows rows MEANING("Rows the punch follows");
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction from one row to the next");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Radius of a hole, 0 for whole leather") USUAL(0.0003F, 0.002F);
    float lip PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width over which the punch drew the edge down");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Thickness of the leather") USUAL(0.0006F, 0.003F);
    float backing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Opacity of the lining seen through a hole");
    simd_float4 lining COLOR("Color of that lining, linear Rec.709, and its roughness");
    STAGE
} material_perforation;

typedef struct ROLE(finish, 0.3F) material_quilting {
    simd_float4 twine COLOR("Color of the thread, linear Rec.709, and its roughness");
    packed_float2 pitch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between seams of each direction, 0 for a direction without") USUAL(0.02F, 0.15F);
    packed_float2 turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Heading of the seams of each direction");
    float loft PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height of the padding between seams, 0 for leather without") USUAL(0.002F, 0.02F);
    float fullness PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Section of the padding, round at 2 and flat on top above it");
    float stitch PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Distance from one stitch to the next") USUAL(0.002F, 0.006F);
    float covering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that distance the thread lies on top");
    float gauge PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness of the thread") USUAL(0.0003F, 0.001F);
    float pucker PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height of the gathers each stitch draws up beside a seam");
    float gather PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance from the seam those gathers reach");
    STAGE
} material_quilting;

typedef struct ROLE(substance, 0.1F) material_leather {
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
    const float crest = metal::saturate(held.wear + dome * dome);
    const Surface_state rubbed = rubbing > 0.0F ? redyed(held, [&](const float3 dye) { return dye * (1.0F - rubbing * crest); }) : held;
    const auto filled = load > 0.0F ? wetted(rubbed.surface, load, 1.0F - pull * held.wear, ior) : rubbed.surface;
    return held.with<&Surface_state::surface>(with<&metal_surface_properties::coat, &metal_surface_properties::coat_roughness, &metal_surface_properties::coat_ior, &metal_surface_properties::roughness>(
        filled, held.surface.coat, held.surface.coat_roughness, held.surface.coat_ior, held.surface.roughness * (1.0F - burnish * dome)));
}

// --- [WORK]

inline auto material_perforation::operator()(const Surface_state held) const -> Surface_state {
    const auto punched = [&] {
        const material_pelt sheet{.heading = turn};
        const Row_member hole = rows.nearest(sheet.mapped(held.site, 0U), 0.0F, 0U);
        const Dual<2> outside = length(hole.along, hole.across) - radius;
        const Dual<2> open = coverage(outside);
        const Dual<2> bent = lip > 0.0F ? exp(max(outside, 0.0F) * (-1.0F / lip)) * -lip : Dual<2>();
        const auto cloth = with<&metal_surface_properties::opacity>(dielectric_surface(lining.rgb, lining.a), backing);
        const Dual<2> height = mix(held.height + bent, Dual<2>(-thickness), open);
        const Dual<2> coat = height + (held.coat - held.height) * (1.0F - open);
        return held.with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::height, &Surface_state::coat, &Surface_state::edge>(
            phase_mixed(held.surface, cloth, open.value), held.constituent + uint(open.value > 0.5F), height, coat, max(held.edge, -outside));
    };
    return radius > 0.0F ? punched() : held;
}

inline auto material_quilting::operator()(const Surface_state held) const -> Surface_state {
    struct Seam {
        Dual<2> padding = 1.0F;
        Dual<2> height = 0.0F;
        Dual<2> cover = 0.0F;
        float tangent = 0.0F;
    };
    constexpr float sunk = 0.7F;
    constexpr float ply_length = 1.2F;
    constexpr float ply_depth = 0.12F;
    constexpr float ply_angle = 0.6F;
    constexpr float combing = 0.5F;
    const auto sewn = [&](const uint index) {
        const Strand_guide path = straight_guide(held.site, turn[index]);
        const Dual<2> away = abs(path.across - (metal::floor(path.across.value / pitch[index]) + 0.5F) * pitch[index]);
        const Dual<2> beside = 0.5F * pitch[index] - away;
        const float turns = path.along.value / stitch;
        const float phase = math_tau * metal::fract(turns);
        const Dual<2> wave = path.along.mapped(metal::cos(phase), -metal::sin(phase) * math_tau / stitch);
        const Dual<2> gathered = wave * exp(beside * (-1.0F / gather)) * beside * (M_E_F / gather * pucker);
        const Dual<2> past = max(abs(path.along - (metal::floor(turns) + 0.5F) * stitch) - 0.5F * (covering * stitch - gauge), 0.0F);
        const Dual<2> from = length(past, beside) * (2.0F / gauge);
        const Dual<2> lay = path.along * (math_tau / (ply_length * gauge)) + beside * (math_tau / gauge);
        const Dual<2> twist = lay.mapped(metal::cos(lay.value), -metal::sin(lay.value)) * ply_depth;
        return Seam{1.0F - powr(away * (2.0F / pitch[index]), fullness), gathered + sqrt(max(1.0F - from * from, 0.0F)) * (1.0F + twist) * (sunk * gauge), coverage(from - 1.0F), turn[index]};
    };
    const auto quilted = [&] {
        const Seam seam = fold(Steps<2U>(), Seam{}, [&](const uint index, const Seam below) {
            const auto crossed = [&] {
                const Seam above = sewn(index);
                return Seam{below.padding * above.padding, below.height * (1.0F - above.cover) + above.height * (1.0F - below.cover), max(below.cover, above.cover), above.cover.value > below.cover.value ? above.tangent : below.tangent};
            };
            return pitch[index] > 0.0F ? crossed() : below;
        });
        const auto spun = with<&metal_surface_properties::anisotropy>(dielectric_surface(twine.rgb, twine.a), slope_moment(combing, seam.tangent + ply_angle));
        const Dual<2> bare = 1.0F - seam.cover;
        const Dual<2> height = held.height * bare + seam.padding * loft + seam.height;
        return held.replaced(spun, seam.cover, held.constituent + 2U).with<&Surface_state::height, &Surface_state::coat>(height, height + (held.coat - held.height) * bare);
    };
    return loft > 0.0F ? quilted() : held;
}

// --- [LEATHER]

inline auto material_leather::operator()(const Surface_state held) const -> Surface_state {
    return finish.over(held, [&](const Surface_state raw) { return raw >> hide >> emboss >> dye >> dressing; }) >> perforation >> quilting;
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_leather_finish material_leather_finish_wax = {.load = 0.75F, .ior = 1.45F, .pull = 0.95F, .rubbing = 0.35F, .burnish = 0.7F};
PRESET material_leather_finish material_leather_finish_fatliquor = {.load = 0.12F, .ior = 1.46F, .pull = 0.2F, .burnish = 0.6F};
PRESET material_leather_finish material_leather_finish_worn = {.load = 0.35F, .ior = 1.46F, .pull = 0.9F, .rubbing = 0.7F, .burnish = 0.75F};

PRESET material_perforation material_perforation_car_seat = {.rows = {.pitch = {0.0031F, 0.0062F}, .stagger = 0.5F}, .radius = 0.0005F, .lip = 0.0002F, .thickness = 0.0011F, .backing = 1.0F, .lining = {0.02F, 0.02F, 0.021F, 0.9F}};

PRESET material_quilting material_quilting_diamond = {.twine = {0.02F, 0.018F, 0.016F, 0.45F}, .pitch = {0.036F, 0.036F}, .turn = {0.96F, -0.96F}, .loft = 0.0042F, .fullness = 2.4F, .stitch = 0.0036F, .covering = 0.78F, .gauge = 0.00055F, .pucker = 0.00012F, .gather = 0.0025F};
PRESET material_quilting material_quilting_channel = {.twine = {0.55F, 0.42F, 0.26F, 0.45F}, .pitch = {0.045F}, .turn = {1.5708F}, .loft = 0.006F, .fullness = 2.8F, .stitch = 0.004F, .covering = 0.78F, .gauge = 0.0007F, .pucker = 0.00015F, .gather = 0.003F};

PRESET material_dye material_dye_cognac = {.color = {0.2F, 0.055F, 0.014F, 1.0F}, .depth = 0.9F, .absorption = 0.6F, .mottling = 0.3F, .reach = 0.03F, .seed = 2U};
PRESET material_dye material_dye_logwood = {.color = {0.013F, 0.013F, 0.014F, 1.0F}, .depth = 2.2F, .absorption = 0.3F, .mottling = 0.05F, .reach = 0.05F, .seed = 2U};

PRESET material_film material_film_pigment = {.colorants = {{pigment_ivory_black, 0.2F}}, .thickness = 0.000022F, .leveling = 0.0001F, .cling = 0.35F, .unevenness = 0.08F, .reach = 0.15F, .roughness = 0.45F, .ior = 1.5F};
PRESET material_film material_film_patent = {.thickness = 0.00012F, .leveling = 0.006F, .cling = 0.5F, .unevenness = 0.05F, .reach = 0.05F, .roughness = 0.05F, .ior = 1.5F};

PRESET material_leather material_leather_aniline = {.hide = material_hide_calf, .dye = material_dye_cognac, .dressing = material_leather_finish_fatliquor};
PRESET material_leather material_leather_pigmented = {.hide = material_hide_cow, .dye = material_dye_logwood, .finish = {.film = material_film_pigment, .seed = 1U}};
PRESET material_leather material_leather_waxed = {.hide = material_hide_calf, .dye = material_dye_walnut, .dressing = material_leather_finish_wax};
PRESET material_leather material_leather_distressed = {.hide = material_hide_calf, .dye = material_dye_cognac, .dressing = material_leather_finish_worn};
PRESET material_leather material_leather_patent = {.hide = material_hide_calf, .dye = material_dye_logwood, .finish = {.film = material_film_patent, .seed = 2U}};
PRESET material_leather material_leather_saffiano = {.hide = material_hide_calf, .emboss = material_emboss_saffiano, .dye = material_dye_logwood, .finish = {.film = material_film_pigment, .seed = 3U}};
PRESET material_leather material_leather_mock_crocodile = {.hide = material_hide_calf, .emboss = material_emboss_crocodile, .dye = material_dye_cognac, .finish = {.film = material_film_patent, .seed = 6U}};
PRESET material_leather material_leather_perforated = {.hide = material_hide_calf, .emboss = material_emboss_haircell, .dye = material_dye_logwood, .finish = {.film = material_film_pigment, .seed = 4U}, .perforation = material_perforation_car_seat};
PRESET material_leather material_leather_quilted = {.hide = material_hide_lamb, .dye = material_dye_logwood, .dressing = material_leather_finish_fatliquor, .quilting = material_quilting_diamond};
PRESET material_leather material_leather_cracked = {
    .hide = material_hide_calf, .dye = material_dye_cognac,
    .finish = {.film = {.colorants = {{pigment_iron_oxide_red, 0.2F}, {pigment_ivory_black, 0.02F}}, .thickness = 0.00006F, .leveling = 0.0003F, .cling = 0.35F, .unevenness = 0.15F, .reach = 0.05F, .roughness = 0.42F, .ior = 1.5F},
        .cracks = {.walls = material_fracture_walls_grain, .across = 0.02F, .along = 0.035F, .turn = 0.5F, .spread = 0.7F, .bend = 0.3F, .share = 0.9F, .aperture = 0.00035F, .aperture_spread = 0.6F, .scaling = 0.8F, .bias = 0.4F, .zone = 0.05F, .zoning = 1.2F, .divisions = 8U, .division = 0.85F, .curl = 0.00006F, .curl_reach = 0.0008F, .seed = 21U},
        .loss = {.fronts = {.preference = {.reach = 0.002F, .clustering = 1.4F, .cluster = 0.05F}, .sites = {.spacing = 0.02F, .delay = 5.0F, .speed = 0.0015F, .speed_spread = 1.5F, .raggedness = 0.5F}, .grain = 0.01F, .seed = 22U}, .dose = 1.2F, .breakage = 0.8F, .scatter = 0.0015F}, .seed = 5U}
};
