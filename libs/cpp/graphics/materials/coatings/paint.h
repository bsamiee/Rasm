#pragma once

#include "../../shading/substances.h"
#include "films.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.01F) material_flakes {
    simd_float4 color COLOR("Reflectance of a flake facing the light, linear Rec.709, and the share of the light it stops, the rest reaching the paint below");
    simd_float4 edge COLOR("Reflectance of a flake seen at 82 degrees, linear Rec.709");
    float size PARAMETER(parameter_unit_meter, 0.000001F, 0.01F, "Width of a flake") USUAL(0.00001F, 0.0003F);
    float cover PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the area flakes hide");
    float tilt PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of a flake's slope from the film") USUAL(0.03F, 0.3F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the face of one flake");
    float shell PARAMETER(parameter_unit_micrometer, 0.0F, 3.0F, "Thickness of the clear shell around a pearl, 0 for bare metal") USUAL(0.05F, 0.7F);
    float shell_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of that thickness between flakes over the mean");
    float shell_ior PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Index of refraction of the shell, 0 without one");
    uint32_t seed MEANING("Draw of the flakes");
    STAGE
} material_flakes;

typedef struct ROLE(finish, 0.3F) material_paint {
    material_coating primer MEANING("First coat, whose binder grips the ground");
    material_coating color MEANING("Coat that hides it");
    material_flakes flakes MEANING("Flakes floating at the top of the color");
    material_coating clear MEANING("Lacquer over them");
    STAGE
} material_paint;

#ifdef __METAL_VERSION__

#include "../../shading/cells.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_flakes::operator()(const Surface_state held) const -> Surface_state {
    const float pixel = metal::max(metal::length(held.site.dx), metal::length(held.site.dy));
    const auto scattered = [&] {
        const float count = metal::max(pixel * pixel / (size * size), 1.0F);
        const float pitch = metal::max(size, pixel);
        const auto nearest = Cells<>{{}, 1.0F, 0.0F}(placed(held.site.point.xy / pitch).branched(seed)).first;
        const float4 draw = unit_draws(nearest.cell, branch(seed, 1U));
        const float4 lean = normal_quantile(unit_draws(nearest.cell, branch(seed, 2U)));
        const float deviation = metal::sqrt(cover * (1.0F - cover) / count);
        const float share = count > 1.0F ? metal::saturate(cover + deviation * lean.z) : float(draw.x < cover);
        const float2 slope = tilt * metal::rsqrt(count) * lean.xy;
        auto flake = held.surface;
        flake.conductor = float4(color.rgb, 1.0F);
        flake.edge = edge.rgb;
        flake.conductor_weight = 1.0F;
        flake.roughness = roughness;
        flake.film_weight = float(shell > 0.0F);
        flake.film_thickness = shell * metal::max(1.0F + shell_spread * metal::rsqrt(count) * lean.w, 0.0F);
        flake.film_ior = shell_ior;
        const float shown = share * color.a;
        Dual<2> facing = held.height;
        facing.slope += shown * float2(metal::dot(held.site.dx.xy, slope), metal::dot(held.site.dy.xy, slope));
        facing.slope_variance += shown * tilt * tilt * (1.0F - 1.0F / count) * pixel * pixel;
        return held.replaced(flake, shown, held.constituent + 1U).with<&Surface_state::height>(facing);
    };
    return cover > 0.0F ? scattered() : held;
}

inline auto material_paint::operator()(const Surface_state held) const -> Surface_state { return held >> primer >> color >> flakes >> clear; }

#endif

// --- [PRESETS] -------------------------------------------------------------------------

// --- [COATS]

PRESET material_coating material_coating_lacquer = {
    .film = {.thickness = 0.00005F, .leveling = 0.004F, .cling = 0.6F, .roughness = 0.04F, .ior = 1.5F},
    .strokes = {.stipple = {0.006F, 0.006F}, .relief = 0.0000015F, .seed = 16U},
    .seed = 16U};
PRESET material_coating material_coating_varnish = {
    .film = {.colorants = {{{{0.55F, 0.2F, 0.03F}, 100.0F}, 0.5F}}, .thickness = 0.00012F, .leveling = 0.005F, .cling = 0.35F, .unevenness = 0.12F, .reach = 0.2F, .roughness = 0.12F, .ior = 1.52F},
    .strokes = material_strokes_brush,
    .seed = 17U};
PRESET material_coating material_coating_whitewash = {
    .film = {.colorants = {{pigment_lime, 0.4F}}, .thickness = 0.00006F, .cling = 0.12F, .unevenness = 0.5F, .reach = 0.3F, .roughness = 0.9F, .ior = 1.5F, .chalking = 0.9F},
    .strokes = material_strokes_brush,
    .loss = {.fronts = {.preference = {.reach = 0.004F, .clustering = 1.0F, .cluster = 0.4F}, .spacing = 0.09F, .delay = 3.0F, .speed = 0.012F, .speed_spread = 1.5F, .raggedness = 0.6F, .generations = 5U, .seed = 18U}, .dose = 1.4F, .refuge = 1.5F},
    .seed = 18U};

// --- [FLAKES]

PRESET material_flakes material_flakes_aluminum = {.color = {0.9F, 0.91F, 0.92F, 1.0F}, .edge = {0.97F, 0.97F, 0.98F, 1.0F}, .size = 0.000035F, .cover = 0.55F, .tilt = 0.09F, .roughness = 0.2F, .seed = 21U};
PRESET material_flakes material_flakes_coarse_aluminum = {.color = {0.9F, 0.91F, 0.92F, 1.0F}, .edge = {0.97F, 0.97F, 0.98F, 1.0F}, .size = 0.0002F, .cover = 0.35F, .tilt = 0.16F, .roughness = 0.12F, .seed = 22U};
PRESET material_flakes material_flakes_mica = {.color = {0.93F, 0.92F, 0.9F, 0.45F}, .edge = {1.0F, 1.0F, 1.0F, 1.0F}, .size = 0.000025F, .cover = 0.5F, .tilt = 0.12F, .roughness = 0.25F, .shell = 0.25F, .shell_spread = 0.12F, .shell_ior = 2.4F, .seed = 23U};

// --- [WALLS]

PRESET material_paint material_paint_brushed = {
    .color = {.film = {.colorants = {{pigment_titanium_white, 0.15F}, {pigment_ivory_black, 0.0283F}, {pigment_yellow_ochre, 0.1189F}}, .thickness = 0.00007F, .leveling = 0.0011F, .cling = 0.3F, .unevenness = 0.08F, .reach = 0.5F, .roughness = 0.5F, .ior = 1.5F, .hunger = 0.5F},
        .strokes = material_strokes_brush,
        .seed = 31U}};
PRESET material_paint material_paint_rolled = {
    .color = {.film = {.colorants = {{pigment_titanium_white, 0.15F}, {pigment_ivory_black, 0.0144F}, {pigment_yellow_ochre, 0.0109F}}, .thickness = 0.00016F, .leveling = 0.0012F, .cling = 0.3F, .unevenness = 0.06F, .reach = 0.8F, .roughness = 0.55F, .ior = 1.5F, .hunger = 0.4F},
        .strokes = material_strokes_roller,
        .seed = 32U}};
PRESET material_paint material_paint_sprayed = {
    .color = {.film = {.colorants = {{pigment_titanium_white, 0.15F}, {pigment_ivory_black, 0.046F}, {pigment_yellow_ochre, 0.2566F}}, .thickness = 0.00011F, .leveling = 0.0012F, .cling = 0.4F, .unevenness = 0.06F, .reach = 0.6F, .roughness = 0.5F, .ior = 1.5F, .hunger = 0.3F},
        .strokes = material_strokes_spray,
        .seed = 33U}};
PRESET material_paint material_paint_limewash = {
    .primer = {.film = {.colorants = {{pigment_lime, 0.2F}, {pigment_cadmium_orange, 0.4966F}, {pigment_yellow_ochre, 0.0954F}}, .thickness = 0.00003F, .cling = 0.3F, .unevenness = 0.2F, .reach = 0.3F, .roughness = 0.88F, .ior = 1.5F, .chalking = 0.85F},
        .strokes = material_strokes_brush,
        .seed = 34U},
    .color = {.film = {.colorants = {{pigment_lime, 0.3F}, {pigment_cadmium_orange, 0.25F}, {pigment_yellow_ochre, 0.05F}}, .thickness = 0.000008F, .cling = 0.1F, .unevenness = 0.5F, .reach = 0.25F, .roughness = 0.88F, .ior = 1.5F, .chalking = 0.85F},
        .strokes = material_strokes_brush,
        .seed = 35U}};

// --- [FACTORY]

PRESET material_paint material_paint_powder = {
    .color = {.film = {.colorants = {{pigment_titanium_white, 0.004F}, {pigment_ivory_black, 0.1F}}, .thickness = 0.00008F, .leveling = 0.0012F, .cling = 0.5F, .unevenness = 0.05F, .reach = 0.05F, .roughness = 0.3F, .ior = 1.5F},
        .strokes = {.stipple = {0.0032F, 0.0032F}, .relief = 0.000012F, .peaking = -0.4F, .seed = 41U},
        .seed = 41U}};
PRESET material_paint material_paint_powder_textured = {
    .color = {.film = {.colorants = {{pigment_titanium_white, 0.004F}, {pigment_ivory_black, 0.1F}}, .thickness = 0.0001F, .leveling = 0.0002F, .cling = 0.5F, .roughness = 0.45F, .ior = 1.5F},
        .strokes = {.stipple = {0.0009F, 0.0009F}, .relief = 0.00004F, .peaking = 0.8F, .seed = 42U},
        .seed = 42U}};
PRESET material_paint material_paint_metallic = {
    .color = {.film = {.colorants = {{pigment_ivory_black, 0.1F}, {pigment_phthalo_blue, 0.2F}}, .thickness = 0.00003F, .leveling = 0.001F, .cling = 0.6F, .roughness = 0.35F, .ior = 1.5F}, .seed = 43U},
    .flakes = material_flakes_aluminum,
    .clear = {.film = {.colorants = {{{{0.012F, 0.03F, 0.3F}, 2000.0F}, 0.02F}}, .thickness = 0.00005F, .leveling = 0.004F, .cling = 0.6F, .roughness = 0.04F, .ior = 1.5F},
        .strokes = {.stipple = {0.006F, 0.006F}, .relief = 0.0000015F, .seed = 16U},
        .seed = 44U}};
PRESET material_paint material_paint_coarse_metallic = {
    .color = {.film = {.colorants = {{pigment_ivory_black, 0.2F}}, .thickness = 0.00003F, .leveling = 0.001F, .cling = 0.6F, .roughness = 0.35F, .ior = 1.5F}, .seed = 45U},
    .flakes = material_flakes_coarse_aluminum,
    .clear = material_coating_lacquer};
PRESET material_paint material_paint_pearl = {
    .color = {.film = {.colorants = {{pigment_titanium_white, 0.18F}}, .thickness = 0.00005F, .leveling = 0.001F, .cling = 0.6F, .roughness = 0.4F, .ior = 1.5F}, .seed = 46U},
    .flakes = material_flakes_mica,
    .clear = material_coating_lacquer};
PRESET material_paint material_paint_urushi = {
    .primer = {.film = {.colorants = {{pigment_iron_oxide_red, 0.3F}}, .thickness = 0.00008F, .leveling = 0.004F, .cling = 0.6F, .roughness = 0.2F, .ior = 1.53F}, .seed = 47U},
    .color = {.film = {.colorants = {{pigment_ivory_black, 0.15F}}, .thickness = 0.00005F, .leveling = 0.012F, .cling = 0.35F, .drainage = 0.002F, .roughness = 0.05F, .ior = 1.53F}, .seed = 48U},
    .clear = {.film = {.colorants = {{{{0.3F, 0.06F, 0.012F}, 200.0F}, 0.5F}}, .thickness = 0.00009F, .leveling = 0.012F, .cling = 0.35F, .roughness = 0.025F, .ior = 1.53F}, .seed = 49U}};

// --- [FAILING]

PRESET material_paint material_paint_peeling_wood = {
    .color = {.film = {.colorants = {{pigment_titanium_white, 0.15F}, {pigment_chrome_oxide_green, 0.1246F}, {pigment_ivory_black, 0.0075F}}, .thickness = 0.00035F, .leveling = 0.003F, .cling = 0.3F, .unevenness = 0.12F, .reach = 0.2F, .roughness = 0.55F, .ior = 1.5F, .chalking = 0.3F},
        .strokes = {.pass = {0.5F, 0.06F}, .overlap = 0.1F, .swing = 0.05F, .feather = 0.006F, .bead = 0.00004F, .load = 0.2F, .marks = material_strands_bristles, .seed = 51U},
        .cracks = {.walls = {.amplitude = 0.0012F, .reach = 0.03F, .hurst = 0.9F}, .spacing = {0.04F, 0.16F, 0.0F}, .turn = 0.25F, .spread = 0.7F, .bend = 0.3F, .share = 1.0F, .aperture = 0.0006F, .aperture_spread = 0.6F, .scaling = 0.7F, .zone = 0.3F, .zoning = 0.6F, .divisions = 9U, .division = 0.9F, .curl = 0.0022F, .curl_reach = 0.007F, .seed = 52U},
        .loss = {.fronts = {.preference = {.reach = 0.01F, .clustering = 1.2F, .cluster = 0.5F}, .spacing = 0.3F, .delay = 3.0F, .speed = 0.05F, .speed_spread = 1.5F, .raggedness = 0.4F, .generations = 5U, .seed = 53U}, .dose = 1.4F, .breakage = 1.0F, .scatter = 0.008F, .crazing = 0.05F},
        .seed = 54U}};
PRESET material_paint material_paint_peeling_plaster = {
    .primer = {.film = {.colorants = {{pigment_titanium_white, 0.15F}, {pigment_ivory_black, 0.0094F}, {pigment_yellow_ochre, 0.05F}}, .thickness = 0.0002F, .leveling = 0.002F, .cling = 0.3F, .unevenness = 0.2F, .reach = 0.3F, .roughness = 0.75F, .ior = 1.5F, .chalking = 0.5F},
        .strokes = material_strokes_brush,
        .loss = {.fronts = {.preference = {.reach = 0.01F, .clustering = 1.2F, .cluster = 1.0F}, .spacing = 0.6F, .delay = 5.0F, .speed = 0.09F, .speed_spread = 1.5F, .raggedness = 0.7F, .generations = 5U, .seed = 55U}, .dose = 0.8F},
        .seed = 56U},
    .color = {.film = {.colorants = {{pigment_titanium_white, 0.15F}, {pigment_ivory_black, 0.0024F}}, .thickness = 0.0006F, .leveling = 0.004F, .cling = 0.3F, .unevenness = 0.12F, .reach = 0.4F, .roughness = 0.6F, .ior = 1.5F, .chalking = 0.15F},
        .strokes = material_strokes_roller,
        .cracks = {.walls = {.amplitude = 0.003F, .reach = 0.05F, .hurst = 0.8F}, .spacing = {0.16F, 0.2F, 0.0F}, .turn = 0.6F, .spread = 0.7F, .bend = 0.4F, .share = 1.0F, .aperture = 0.0012F, .aperture_spread = 0.7F, .scaling = 0.8F, .zone = 0.8F, .zoning = 0.6F, .divisions = 10U, .division = 0.88F, .curl = 0.002F, .curl_reach = 0.009F, .seed = 57U},
        .loss = {.fronts = {.preference = {.reach = 0.01F, .clustering = 1.2F, .cluster = 1.0F}, .spacing = 0.6F, .delay = 5.0F, .speed = 0.09F, .speed_spread = 1.5F, .raggedness = 0.7F, .generations = 5U, .seed = 55U}, .dose = 1.5F, .breakage = 1.0F, .scatter = 0.012F, .crazing = 0.05F},
        .seed = 58U}};
PRESET material_paint material_paint_peeling_steel = {
    .primer = {.film = {.colorants = {{pigment_iron_oxide_red, 0.3F}}, .thickness = 0.00005F, .leveling = 0.001F, .cling = 0.4F, .roughness = 0.65F, .ior = 1.5F},
        .loss = {.fronts = {.preference = {.reach = 0.01F, .clustering = 1.0F, .cluster = 0.5F}, .spacing = 0.3F, .delay = 9.0F, .speed = 0.02F, .speed_spread = 1.5F, .raggedness = 0.35F, .generations = 5U, .seed = 61U}, .dose = 1.5F},
        .seed = 62U},
    .color = {.film = {.colorants = {{pigment_chrome_oxide_green, 0.3F}, {pigment_viridian, 0.3F}, {pigment_ivory_black, 0.13F}}, .thickness = 0.00018F, .leveling = 0.002F, .cling = 0.3F, .unevenness = 0.12F, .reach = 0.4F, .roughness = 0.42F, .ior = 1.5F, .chalking = 0.12F},
        .strokes = material_strokes_spray,
        .blisters = {.spacing = 0.03F, .share = 0.12F, .radius = 0.006F, .rise = 0.0009F, .burst = 0.2F},
        .loss = {.fronts = {.preference = {.reach = 0.01F, .clustering = 1.0F, .cluster = 0.5F}, .spacing = 0.3F, .delay = 9.0F, .speed = 0.02F, .speed_spread = 1.5F, .raggedness = 0.35F, .generations = 5U, .seed = 61U}, .dose = 1.8F},
        .seed = 63U}};
PRESET material_paint material_paint_alligatored = {
    .color = {.film = {.colorants = {{pigment_burnt_umber, 0.35F}, {pigment_ivory_black, 0.02F}}, .thickness = 0.0009F, .leveling = 0.012F, .cling = 0.4F, .unevenness = 0.12F, .reach = 0.1F, .roughness = 0.4F, .ior = 1.5F, .chalking = 0.2F},
        .cracks = {.walls = {.amplitude = 0.0008F, .reach = 0.02F, .hurst = 0.9F, .ductility = 1.0F}, .spacing = {0.05F, 0.07F, 0.0F}, .turn = 0.5F, .spread = 0.5F, .share = 1.0F, .aperture = 0.0028F, .aperture_spread = 0.35F, .scaling = 0.8F, .divisions = 5U, .division = 0.95F, .healing = 0.5F, .rounding = 0.05F, .seed = 64U},
        .seed = 65U}};
