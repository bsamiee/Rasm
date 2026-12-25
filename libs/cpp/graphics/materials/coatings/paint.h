#pragma once

#include "../../shading/substances.h"
#include "films.h"
#include "../../shading/primitives.h"
#include "../stage.h"
#include "strokes.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.01F) material_flakes {
    packed_float3 color COLOR("Reflectance of a flake facing the light, linear Rec.709");
    packed_float3 edge COLOR("Reflectance of a flake seen at 82 degrees, linear Rec.709");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light a flake stops, the rest reaching the paint below");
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
#ifdef __METAL_VERSION__
    template <typename Ground>
    auto over(const struct Surface_state held, const Ground ground, const struct Surface_state attacked) const -> struct Surface_state;
#endif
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
        const auto flake = with<&metal_surface_properties::conductor, &metal_surface_properties::edge, &metal_surface_properties::conductor_weight, &metal_surface_properties::roughness, &metal_surface_properties::film_weight, &metal_surface_properties::film_thickness, &metal_surface_properties::film_ior>(
            held.surface, float4(color, 1.0F), edge, 1.0F, roughness, float(shell > 0.0F), shell * metal::max(1.0F + shell_spread * metal::rsqrt(count) * lean.w, 0.0F), metal::select(held.surface.film_ior, shell_ior, shell > 0.0F));
        const float shown = share * opacity;
        const Dual<2> facing = held.height + Dual<2>(0.0F, shown * float2(metal::dot(held.site.dx.xy, slope), metal::dot(held.site.dy.xy, slope)), metal::float2x2(0.0F), 0.0F, shown * tilt * tilt * (1.0F - 1.0F / count) * (metal::length_squared(held.site.dx) + metal::length_squared(held.site.dy)));
        return held.replaced(flake, shown, held.constituent + 1U).with<&Surface_state::height>(facing);
    };
    return cover > 0.0F ? scattered() : held;
}

template <typename Ground>
inline auto material_paint::over(const Surface_state held, const Ground ground, const Surface_state attacked) const -> Surface_state {
    const auto widest = [](const material_film film) { return film.thickness > 0.0F ? film.leveling : 0.0F; };
    const Leveled_ground under = leveled(held, metal::max3(widest(primer.film), widest(color.film), widest(clear.film)), ground);
    const auto coated = [&](const Surface_state below, const material_coating coat, const float laid) {
        return coat.film.thickness > 0.0F ? coat.over(below, mix(below.coat, under.broad + laid, under.share(coat.film.leveling)), attacked) : below;
    };
    return coated(coated(coated(under.bare, primer, 0.0F), color, primer.film.thickness) >> flakes, clear, primer.film.thickness + color.film.thickness);
}

inline auto material_paint::operator()(const Surface_state held) const -> Surface_state { return held >> primer >> color >> flakes >> clear; }

#endif

// --- [PRESETS] -------------------------------------------------------------------------

// --- [COATS]

PRESET material_coating material_coating_lacquer = {
    .film = {.thickness = 0.00005F, .leveling = 0.004F, .cling = 0.6F, .roughness = 0.04F, .ior = 1.5F},
    .strokes = {.stipple = {0.006F, 0.006F}, .relief = 0.0000015F, .smoothness = 0.8F, .seed = 16U},
    .seed = 16U};
PRESET material_coating material_coating_varnish = {
    .film = {.colorants = {{{{0.55F, 0.2F, 0.03F}, 100.0F}, 0.5F}}, .thickness = 0.00012F, .leveling = 0.005F, .cling = 0.35F, .unevenness = 0.12F, .reach = 0.2F, .roughness = 0.12F, .ior = 1.52F},
    .strokes = material_strokes_brush,
    .seed = 17U};
PRESET material_coating material_coating_whitewash = {
    .film = {.colorants = {{pigment_lime, 0.4F}}, .thickness = 0.00006F, .cling = 0.12F, .unevenness = 0.5F, .reach = 0.3F, .roughness = 0.9F, .ior = 1.5F, .chalking = 0.9F},
    .strokes = material_strokes_brush,
    .loss = {.fronts = {.preference = {.reach = 0.004F, .clustering = 1.0F, .cluster = 0.4F}, .sites = {.spacing = 0.09F, .delay = 3.0F, .speed = 0.012F, .speed_spread = 1.5F, .raggedness = 0.6F, .generations = 5U}, .seed = 18U}, .dose = 1.4F, .refuge = 1.5F},
    .seed = 18U};
PRESET material_coating material_coating_red_oxide = {.film = {.colorants = {{pigment_iron_oxide_red, 0.3F}}, .thickness = 0.00005F, .leveling = 0.001F, .cling = 0.4F, .roughness = 0.65F, .ior = 1.5F},
    .loss = {.fronts = {.preference = {.reach = 0.01F, .clustering = 1.0F, .cluster = 0.5F}, .sites = {.spacing = 0.3F, .delay = 9.0F, .speed = 0.02F, .speed_spread = 1.5F, .raggedness = 0.35F, .generations = 5U}, .seed = 61U}, .dose = 1.5F},
    .seed = 62U};
PRESET material_coating material_coating_enamel = {.film = {.colorants = {{pigment_phthalo_green, 0.3F}, {pigment_iron_oxide_yellow, 0.035F}}, .thickness = 0.00018F, .leveling = 0.002F, .cling = 0.3F, .unevenness = 0.12F, .reach = 0.4F, .roughness = 0.42F, .ior = 1.5F, .chalking = 0.12F},
    .strokes = material_strokes_spray,
    .cracks = {.walls = {.amplitude = 0.0008F, .reach = 0.012F, .hurst = 0.8F}, .across = 0.018F, .along = 0.026F, .turn = 0.7F, .spread = 0.8F, .bend = 0.4F, .share = 1.0F, .aperture = 0.0003F, .aperture_spread = 0.7F, .scaling = 0.8F, .divisions = 4U, .division = 1.0F, .curl = 0.0011F, .curl_reach = 0.004F, .seed = 66U},
    .blisters = {.spacing = 0.03F, .share = 0.12F, .radius = 0.006F, .rise = 0.0009F, .spread = 3.0F, .mouth = 0.8F, .burst = 0.2F},
    .loss = {.fronts = {.preference = {.reach = 0.01F, .clustering = 1.0F, .cluster = 0.5F}, .sites = {.spacing = 0.3F, .delay = 9.0F, .speed = 0.02F, .speed_spread = 1.5F, .raggedness = 0.35F, .generations = 5U}, .seed = 61U}, .dose = 1.8F, .breakage = 0.45F, .scatter = 0.006F, .crazing = 0.02F},
    .seed = 63U};

// --- [FLAKES]

PRESET material_flakes material_flakes_aluminum = {.color = {0.9F, 0.91F, 0.92F}, .edge = {0.97F, 0.97F, 0.98F}, .opacity = 1.0F, .size = 0.000035F, .cover = 0.55F, .tilt = 0.09F, .roughness = 0.2F, .seed = 21U};
PRESET material_flakes material_flakes_coarse_aluminum = {.color = {0.9F, 0.91F, 0.92F}, .edge = {0.97F, 0.97F, 0.98F}, .opacity = 1.0F, .size = 0.0002F, .cover = 0.35F, .tilt = 0.16F, .roughness = 0.12F, .seed = 22U};
PRESET material_flakes material_flakes_mica = {.color = {0.93F, 0.92F, 0.9F}, .edge = {1.0F, 1.0F, 1.0F}, .opacity = 0.45F, .size = 0.000025F, .cover = 0.5F, .tilt = 0.12F, .roughness = 0.25F, .shell = 0.25F, .shell_spread = 0.12F, .shell_ior = 2.4F, .seed = 23U};

// --- [WALLS]

PRESET material_paint material_paint_brushed = {
    .color = {.film = {.colorants = {{pigment_titanium_white, 0.15F}, {pigment_ivory_black, 0.0283F}, {pigment_yellow_ochre, 0.1189F}}, .thickness = 0.00007F, .leveling = 0.0011F, .cling = 0.3F, .unevenness = 0.25F, .reach = 0.5F, .roughness = 0.28F, .haze = 0.93F, .haze_spread = 0.45F, .ior = 1.5F, .hunger = 0.5F, .chalking = 0.1F},
        .strokes = material_strokes_brush,
        .seed = 31U}};
PRESET material_paint material_paint_rolled = {
    .color = {.film = {.colorants = {{pigment_titanium_white, 0.15F}, {pigment_ivory_black, 0.0073F}, {pigment_chrome_oxide_green, 0.0187F}}, .thickness = 0.00016F, .leveling = 0.0007F, .cling = 0.3F, .unevenness = 0.06F, .reach = 0.8F, .roughness = 0.28F, .haze = 0.93F, .haze_spread = 0.45F, .ior = 1.5F, .hunger = 0.4F},
        .strokes = material_strokes_roller,
        .seed = 32U}};
PRESET material_paint material_paint_sprayed = {
    .color = {.film = {.colorants = {{pigment_titanium_white, 0.15F}, {pigment_ivory_black, 0.046F}, {pigment_yellow_ochre, 0.2566F}}, .thickness = 0.00011F, .leveling = 0.0012F, .cling = 0.4F, .unevenness = 0.06F, .reach = 0.6F, .roughness = 0.15F, .haze = 0.93F, .haze_spread = 0.53F, .ior = 1.5F, .hunger = 0.3F},
        .strokes = material_strokes_spray,
        .seed = 33U}};
PRESET material_paint material_paint_limewash = {
    .primer = {.film = {.colorants = {{pigment_lime, 0.05F}, {pigment_cadmium_orange, 0.4966F}, {pigment_iron_oxide_yellow, 0.4473F}}, .thickness = 0.00003F, .cling = 0.3F, .unevenness = 0.2F, .reach = 0.3F, .roughness = 0.88F, .ior = 1.5F, .chalking = 0.85F},
        .strokes = material_strokes_brush,
        .seed = 34U},
    .color = {.film = {.colorants = {{pigment_lime, 0.4F}, {pigment_cadmium_orange, 0.35F}, {pigment_iron_oxide_yellow, 0.3F}}, .thickness = 0.000003F, .cling = 0.1F, .unevenness = 0.5F, .reach = 0.25F, .roughness = 0.88F, .ior = 1.5F, .chalking = 0.85F},
        .strokes = material_strokes_brush,
        .seed = 35U}};

PRESET material_paint material_paint_road = {
    .color = {.film = {.colorants = {{pigment_titanium_white, 0.15F}, {pigment_ivory_black, 0.0094F}}, .thickness = 0.0004F, .leveling = 0.003F, .cling = 0.3F, .unevenness = 0.12F, .reach = 0.1F, .roughness = 0.6F, .ior = 1.5F, .chalking = 0.1F},
        .strokes = material_strokes_spray,
        .loss = {.fronts = {.preference = {.pit = -2.0F, .reach = 0.004F, .clustering = 1.2F, .cluster = 0.4F}, .sites = {.spacing = 0.12F, .delay = 5.0F, .speed = 0.012F, .speed_spread = 1.5F, .raggedness = 0.5F, .generations = 5U}, .seed = 36U}, .dose = 1.5F, .refuge = 1.5F},
        .seed = 37U}};

// --- [FACTORY]

PRESET material_paint material_paint_powder = {
    .color = {.film = {.colorants = {{pigment_titanium_white, 0.004F}, {pigment_ivory_black, 0.1F}}, .thickness = 0.00008F, .leveling = 0.0012F, .cling = 0.5F, .unevenness = 0.05F, .reach = 0.05F, .roughness = 0.3F, .ior = 1.5F},
        .strokes = {.stipple = {0.0032F, 0.0032F}, .relief = 0.000012F, .smoothness = 0.8F, .peaking = -0.4F, .seed = 41U},
        .seed = 41U}};
PRESET material_paint material_paint_powder_textured = {
    .color = {.film = {.colorants = {{pigment_titanium_white, 0.004F}, {pigment_ivory_black, 0.1F}}, .thickness = 0.0001F, .leveling = 0.0002F, .cling = 0.5F, .roughness = 0.45F, .ior = 1.5F},
        .strokes = {.stipple = {0.0009F, 0.0009F}, .relief = 0.00004F, .smoothness = 0.8F, .peaking = 0.8F, .seed = 42U},
        .seed = 42U}};
PRESET material_paint material_paint_metallic = {
    .color = {.film = {.colorants = {{pigment_ivory_black, 0.1F}, {pigment_phthalo_blue, 0.2F}}, .thickness = 0.00003F, .leveling = 0.001F, .cling = 0.6F, .roughness = 0.35F, .ior = 1.5F}, .seed = 43U},
    .flakes = material_flakes_aluminum,
    .clear = {.film = {.colorants = {{{{0.012F, 0.03F, 0.3F}, 2000.0F}, 0.2F}}, .thickness = 0.00005F, .leveling = 0.004F, .cling = 0.6F, .roughness = 0.04F, .ior = 1.5F},
        .strokes = {.stipple = {0.006F, 0.006F}, .relief = 0.0000015F, .smoothness = 0.8F, .seed = 16U},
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
        .cracks = {.walls = {.amplitude = 0.0012F, .reach = 0.03F, .hurst = 0.9F}, .across = 0.014F, .along = 0.16F, .turn = 0.2F, .spread = 0.8F, .bend = 0.5F, .share = 1.0F, .aperture = 0.0006F, .aperture_spread = 0.6F, .scaling = 0.7F, .zone = 0.3F, .zoning = 0.6F, .divisions = 6U, .division = 1.0F, .curl = 0.0022F, .curl_reach = 0.007F, .seed = 52U},
        .loss = {.fronts = {.preference = {.reach = 0.01F, .clustering = 1.2F, .cluster = 0.5F}, .sites = {.spacing = 0.3F, .delay = 3.0F, .speed = 0.05F, .speed_spread = 1.5F, .raggedness = 0.4F, .generations = 5U}, .seed = 53U}, .dose = 1.4F, .breakage = 0.5F, .scatter = 0.02F, .crazing = 0.05F, .refuge = 1.5F},
        .seed = 54U}};
PRESET material_paint material_paint_peeling_plaster = {
    .primer = {.film = {.colorants = {{pigment_titanium_white, 0.15F}, {pigment_ivory_black, 0.0094F}, {pigment_yellow_ochre, 0.05F}}, .thickness = 0.0002F, .leveling = 0.002F, .cling = 0.3F, .unevenness = 0.2F, .reach = 0.3F, .roughness = 0.75F, .ior = 1.5F, .chalking = 0.5F},
        .strokes = material_strokes_brush,
        .loss = {.fronts = {.preference = {.reach = 0.01F, .clustering = 1.2F, .cluster = 1.0F}, .sites = {.spacing = 0.6F, .delay = 5.0F, .speed = 0.09F, .speed_spread = 1.5F, .raggedness = 0.7F, .generations = 5U}, .seed = 55U}, .dose = 0.6F},
        .seed = 56U},
    .color = {.film = {.colorants = {{pigment_titanium_white, 0.15F}, {pigment_ivory_black, 0.0022F}}, .thickness = 0.0006F, .leveling = 0.004F, .cling = 0.3F, .unevenness = 0.12F, .reach = 0.4F, .roughness = 0.6F, .ior = 1.5F, .chalking = 0.15F},
        .strokes = material_strokes_roller,
        .cracks = {.walls = {.amplitude = 0.003F, .reach = 0.05F, .hurst = 0.8F}, .across = 0.08F, .along = 0.1F, .turn = 1.0F, .spread = 0.8F, .bend = 0.5F, .share = 1.0F, .aperture = 0.0005F, .aperture_spread = 0.7F, .scaling = 0.8F, .zone = 0.8F, .zoning = 0.6F, .divisions = 4U, .division = 1.0F, .healing = 0.5F, .curl = 0.0008F, .curl_reach = 0.006F, .seed = 57U},
        .loss = {.fronts = {.preference = {.reach = 0.01F, .clustering = 1.2F, .cluster = 1.0F}, .sites = {.spacing = 0.6F, .delay = 5.0F, .speed = 0.09F, .speed_spread = 1.5F, .raggedness = 0.7F, .generations = 5U}, .seed = 55U}, .dose = 0.9F, .breakage = 1.0F, .scatter = 0.01F, .crazing = 0.03F},
        .seed = 58U}};
PRESET material_paint material_paint_peeling_steel = {.primer = material_coating_red_oxide, .color = material_coating_enamel};
PRESET material_paint material_paint_alligatored = {
    .color = {.film = {.colorants = {{pigment_titanium_white, 0.15F}, {pigment_ivory_black, 0.0283F}, {pigment_yellow_ochre, 0.1189F}}, .thickness = 0.0014F, .leveling = 0.02F, .cling = 0.4F, .unevenness = 0.12F, .reach = 0.1F, .roughness = 0.4F, .haze = 0.87F, .haze_spread = 0.26F, .ior = 1.5F, .chalking = 0.25F},
        .cracks = {.filling = {.body = {.color = {0.045F, 0.036F, 0.027F}, .roughness = 0.9F, .ior = 1.5F}, .opacity = 1.0F},
            .walls = {.amplitude = 0.0016F, .reach = 0.03F, .hurst = 0.8F, .ductility = 1.0F}, .across = 0.032F, .along = 0.05F, .turn = 1.0F, .spread = 0.7F, .bend = 0.5F, .share = 1.0F, .aperture = 0.0032F, .aperture_spread = 0.4F, .scaling = 1.0F, .divisions = 4U, .division = 1.0F, .healing = 0.6F, .rounding = 0.05F, .seed = 64U},
        .loss = {.rolling = 0.0016F},
        .seed = 65U}};
