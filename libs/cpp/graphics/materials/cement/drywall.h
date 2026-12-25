#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../layouts/units.h"
#include "../stage.h"
#include "../structure/fractures.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 1.0F) material_drywall {
    material_units boards MEANING("Boards as they are hung, their joints taped and filled");
    material_constituent face MEANING("Paper of a board");
    material_constituent compound MEANING("Filler over joints and fixings, its relief the height it stands at a joint");
    material_constituent paint MEANING("Coat over both");
    float hiding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of what lies under it the paint hides, 0 for a wall that is only taped");
    float flashing PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Change of the paint's roughness over filler, which drinks more of it than paper") USUAL(-0.1F, 0.15F);
    float band PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from a joint to where its filler ends") USUAL(0.08F, 0.2F);
    float feather PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that distance over which the filler thins to nothing") USUAL(0.3F, 0.9F);
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of the filler's border") USUAL(0.0F, 0.01F);
    simd_float2 fixings PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between fixings along a board and across it, 0 for glued boards") USUAL(0.2F, 0.6F);
    float spot PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Radius of the filler over a fixing") USUAL(0.02F, 0.05F);
    float dish PARAMETER(parameter_unit_meter, -0.005F, 0.005F, "Height at the middle of that filler, sunk below 0") USUAL(-0.0004F, 0.0004F);
    float stipple PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Standard deviation of the paint's height as a roller leaves it") USUAL(0.0F, 0.0001F);
    float nap PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Distance between the points a roller pulls up") USUAL(0.001F, 0.005F);
    float persistence PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Height each halving of that distance keeps") USUAL(0.3F, 0.6F);
    uint32_t seed MEANING("Draw of the hand that filled and rolled it");
    STAGE
} material_drywall;

#ifdef __METAL_VERSION__

#include "../aggregates/packing.h"
#include "../structure/relief.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_drywall::operator()(const Surface_state held) const -> Surface_state {
    const Laid_unit board = boards.laid(held);
    const Surface_state hung = board.state;
    const Surface_location at = hung.stock;
    const Dual<2> strayed = wander * band > 0.0F ? ruggedness(at, band, brownian, branch(seed, 1U)) * wander : Dual<2>();
    const float fade = metal::max(feather * band, FLT_MIN);
    const Dual<2> taped = band > 0.0F ? coverage(-hung.edge - band + strayed + 0.5F * fade, fade) : coverage(-hung.edge);
    const auto fixed = [&] {
        const Dual<2> x = plane_axis(at, float2(1.0F, 0.0F)) - at.point.x + board.local.x;
        const Dual<2> y = plane_axis(at, float2(0.0F, 1.0F)) - at.point.y + board.local.y;
        const Dual<2> away = length(x - fixings.x * metal::rint(x.value / fixings.x), y - fixings.y * metal::rint(y.value / fixings.y));
        return coverage(away - 0.5F * spot + strayed, spot);
    };
    const Dual<2> spotted = metal::all(fixings > 0.0F) && spot > 0.0F ? fixed() : Dual<2>();
    const Dual<2> filled = max(taped, spotted);
    const Dual<2> rolled = stipple * nap > 0.0F ? ruggedness(held.site, nap, persistence, branch(seed, 2U)) * (stipple * hiding) : Dual<2>();
    const auto lined = phase_mixed(surfaced(face, held.surface), surfaced(compound, held.surface), filled.value);
    const auto coat = surfaced(paint, held.surface);
    const auto drunk = with<&metal_surface_properties::roughness>(coat, metal::saturate(coat.roughness + flashing * filled.value));
    return hung
        .with<&Surface_state::surface, &Surface_state::stock, &Surface_state::height, &Surface_state::coat, &Surface_state::constituent>(
            phase_mixed(lined, drunk, hiding), held.stock, hung.bed, hung.bed, uint(filled.value > 0.5F))
        .raised(taped * compound.relief + spotted * dish + rolled);
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_units material_units_drywall = {
    .size = {2.4F, 1.2F},
    .joint = {0.002F, 0.002F},
    .cell = material_cell_running,
    .cut = {10.0F, 10.0F, 1.0F},
    .tolerance = {.tilt = {0.0004F, 0.0004F}, .reach = 0.1F, .span = 1.0F},
    .edge = {.fullness = 2.0F},
    .turns = 2U,
    .seed = 3U
};
PRESET material_drywall material_drywall_taped = {
    .boards = material_units_drywall,
    .face = {.color = {0.5F, 0.49F, 0.45F}, .roughness = 0.85F, .ior = 1.5F},
    .compound = {.color = {0.78F, 0.77F, 0.74F}, .roughness = 0.9F, .ior = 1.52F, .relief = 0.0007F},
    .paint = {.color = {0.8F, 0.79F, 0.76F}, .roughness = 0.7F, .ior = 1.5F},
    .band = 0.14F,
    .feather = 0.45F,
    .wander = 0.006F,
    .fixings = {0.4F, 0.3F},
    .spot = 0.035F,
    .dish = -0.0002F,
    .seed = 1U
};
PRESET material_drywall material_drywall_painted = {
    .boards = material_units_drywall,
    .face = {.color = {0.5F, 0.49F, 0.45F}, .roughness = 0.85F, .ior = 1.5F},
    .compound = {.color = {0.78F, 0.77F, 0.74F}, .roughness = 0.9F, .ior = 1.52F, .relief = 0.0006F},
    .paint = {.color = {0.8F, 0.79F, 0.755F}, .roughness = 0.62F, .ior = 1.5F},
    .hiding = 1.0F,
    .flashing = 0.07F,
    .band = 0.15F,
    .feather = 0.8F,
    .wander = 0.004F,
    .fixings = {0.4F, 0.3F},
    .spot = 0.035F,
    .dish = -0.0002F,
    .stipple = 0.00005F,
    .nap = 0.0028F,
    .persistence = 0.45F,
    .seed = 2U
};
