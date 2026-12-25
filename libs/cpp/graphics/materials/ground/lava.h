#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../aggregates/matrix.h"
#include "../metals/treated.h"
#include "../stage.h"
#include "../structure/fractures.h"
#include "../structure/relief.h"
#include "granular.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 1.0F) material_lava {
    material_matrix crust MEANING("Chilled skin, its sand and grit the gas bubbles that broke through");
    material_fracture_walls swell MEANING("Rise and fall of the flow beneath its folds");
    material_ripples folds MEANING("Ropes the skin wrinkled into, their wind the way the lava ran");
    material_fractures cracks MEANING("Cracks that opened as the skin cooled over a moving core");
    float drag PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance the middle of a flow carried its folds ahead of its sides") USUAL(0.0F, 0.3F);
    float lobe PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Width of one flow, across which its folds bow") USUAL(0.2F, 2.0F);
    float core PARAMETER(parameter_unit_kelvin, 0.0F, 2000.0F, "Temperature of the lava at the bottom of a crack, light showing from 800") USUAL(293.0F, 1450.0F);
    float skin PARAMETER(parameter_unit_kelvin, 0.0F, 2000.0F, "Temperature of the skin far from a crack") USUAL(293.0F, 700.0F);
    float cooling PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from a crack over which the skin loses two thirds of that difference") USUAL(0.001F, 0.03F);
    uint32_t seed MEANING("Draw of the flow");
    STAGE
} material_lava;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_lava::operator()(const Surface_state held) const -> Surface_state {
    const auto frozen = [&](const Surface_state ground) {
        const Surface_location at = ground.stock;
        const float2 heading = bearing(folds.wind);
        const auto carried = [&] {
            const Dual<2> ahead = undulation(at, lobe, branch(seed, 1U)) * drag;
            return Surface_location{at.point + float3(heading * ahead.value, 0.0F), at.dx + float3(heading * ahead.slope.x, 0.0F), at.dy + float3(heading * ahead.slope.y, 0.0F)};
        };
        const auto roped = [&] {
            const Dual<2> crest = folds(drag * lobe > 0.0F ? carried() : at);
            return crest * (2.0F - crest) * safe_div(folds.wavelength, folds.index);
        };
        const Dual<2> ropes = folds.wavelength > 0.0F ? roped() : Dual<2>();
        const Dual<2> swells = swell.amplitude > 0.0F ? along(broken_face(swell, at, branch(seed, 2U)), at) : Dual<2>();
        return ground.raised(swells + ropes) >> crust;
    };
    const auto split = [&] {
        const Fractured found = fractures(cracks, held.stock);
        const float away = found.presence > 0.0F ? metal::max(found.edge.value, 0.0F) : INFINITY;
        const float hot = metal::mix(skin, core, metal::exp(-safe_div(away, cooling, INFINITY)) * metal::saturate(found.presence));
        return fractured(cracks, held, frozen) >> material_glow{.temperature = hot, .ambient = hot};
    };
    return cracks.aperture > 0.0F ? split() : frozen(held) >> material_glow{.temperature = skin, .ambient = skin};
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_lava material_lava_ropy = {
    .crust =
        {.color = {0.028F, 0.026F, 0.027F},
            .porosity = 0.25F,
            .sand =
                {.color = {0.035F, 0.032F, 0.032F},
                    .dark = {0.012F, 0.011F, 0.012F},
                    .opacity = 0.6F,
                    .size = 0.003F,
                    .share = 0.22F,
                    .relief = -0.5F,
                    .raggedness = 0.15F,
                    .roughness = 0.7F,
                    .halvings = 3U,
                    .seed = 11U},
            .relief = 0.0006F,
            .pitch = 0.012F,
            .persistence = 0.55F,
            .mottle = 0.12F,
            .patch = 0.08F,
            .marbling = 0.6F,
            .roughness = 0.42F,
            .seed = 12U},
    .swell = {.amplitude = 0.05F, .reach = 0.9F, .hurst = 0.8F, .ductility = 1.0F},
    .folds = {.wavelength = 0.075F, .index = 4.5F, .repose = 0.95F, .wind = 1.2F, .run = 5.0F, .spread = 0.12F, .seed = 13U},
    .drag = 0.14F,
    .lobe = 0.7F,
    .core = 293.0F,
    .skin = 293.0F,
    .seed = 14U
};
PRESET material_lava
    material_lava_glowing =
        {.crust =
                {.color = {0.022F, 0.02F, 0.02F},
                    .porosity = 0.3F,
                    .sand =
                        {.color = {0.03F, 0.027F, 0.026F},
                            .dark = {0.01F, 0.009F, 0.009F},
                            .opacity = 0.6F,
                            .size = 0.006F,
                            .share = 0.3F,
                            .relief = -0.5F,
                            .raggedness = 0.2F,
                            .roughness = 0.8F,
                            .halvings = 3U,
                            .seed = 21U},
                    .relief = 0.0025F,
                    .pitch = 0.04F,
                    .persistence = 0.58F,
                    .mottle = 0.15F,
                    .patch = 0.15F,
                    .marbling = 0.6F,
                    .roughness = 0.75F,
                    .seed = 22U},
            .swell = {.amplitude = 0.035F, .reach = 0.5F, .hurst = 0.75F, .ductility = 0.7F},
            .cracks =
                {.filling = {.body = {.color = {0.05F, 0.03F, 0.025F}, .roughness = 0.5F, .ior = 1.6F, .relief = -0.02F}, .opacity = 1.0F, .batter = 0.5F},
                    .walls = {.amplitude = 0.02F, .reach = 0.15F, .hurst = 0.7F, .ductility = 0.35F},
                    .across = 0.35F,
                    .along = 0.35F,
                    .turn = 0.4F,
                    .spread = 0.7F,
                    .bend = 0.4F,
                    .share = 1.0F,
                    .aperture = 0.009F,
                    .aperture_spread = 0.7F,
                    .scaling = 0.8F,
                    .divisions = 6U,
                    .division = 0.88F,
                    .rounding = 0.05F,
                    .seed = 23U},
            .core = 1380.0F,
            .skin = 480.0F,
            .cooling = 0.006F,
            .seed = 24U};
