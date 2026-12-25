#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../aggregates/matrix.h"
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
    float stretching PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the core's heat that shows between the ropes, where the skin tore thin") USUAL(0.0F, 1.0F);
    float cooling PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from a crack over which the skin loses two thirds of that difference") USUAL(0.001F, 0.03F);
    uint32_t seed MEANING("Draw of the flow");
    STAGE
} material_lava;

#ifdef __METAL_VERSION__

#include "../metals/treated.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_lava::operator()(const Surface_state held) const -> Surface_state {
    const auto flowed = [&](const Surface_state ground) -> Surface_state {
        const Surface_location at = ground.stock;
        const float2 heading = bearing(folds.wind);
        const auto carried = [&] {
            const Dual<2> ahead = undulation(at, lobe, branch(seed, 1U)) * drag;
            return Surface_location{at.point + float3(heading * ahead.value, 0.0F), at.dx + float3(heading * ahead.slope.x, 0.0F), at.dy + float3(heading * ahead.slope.y, 0.0F)};
        };
        const Surface_location streamed = drag * lobe > 0.0F ? carried() : at;
        const auto roped = [&] {
            const Dual<2> crest = folds(streamed);
            return 1.0F - squared(1.0F - crest);
        };
        const Dual<2> rope = folds.wavelength > 0.0F ? roped() : Dual<2>();
        const Dual<2> swells = swell.amplitude > 0.0F ? along(broken_face(swell, at, branch(seed, 2U)), at) : Dual<2>();
        const auto torn = [&] {
            constexpr float drawn_out = 8.0F;
            constexpr float finer = 0.5F;
            const metal::float3x3 along_ropes(float3(heading.x, -heading.y, 0.0F), float3(heading.y, heading.x, 0.0F), float3(0.0F, 0.0F, 1.0F));
            const Dual<2> skinned = ruggedness(along_ropes * streamed, float3(1.0F, drawn_out, 1.0F) * metal::max(finer * folds.wavelength, crust.pitch), brownian, branch(seed, 3U));
            constexpr float gradual = 3.0F;
            return exceeding(skinned - rope, 1.0F - 3.0F * stretching, gradual).value;
        };
        const float bared = stretching > 0.0F ? torn() : 0.0F;
        const Surface_state cooled = ground.raised(swells + rope * safe_div(folds.wavelength, folds.index)) >> crust;
        const float warm = metal::mix(skin, core, bared);
        return cooled >> material_glow{.temperature = warm, .ambient = warm};
    };
    const auto split = [&] {
        const Fractured found = fractures(cracks, held.stock);
        const float away = found.presence > 0.0F ? metal::max(found.edge.value, 0.0F) : INFINITY;
        const float hot = metal::mix(skin, core, metal::exp(-safe_div(away, cooling, INFINITY)) * metal::saturate(found.presence));
        return fractured(cracks, held, flowed) >> material_glow{.temperature = hot, .ambient = hot};
    };
    return cracks.aperture > 0.0F ? split() : flowed(held);
}

#endif
