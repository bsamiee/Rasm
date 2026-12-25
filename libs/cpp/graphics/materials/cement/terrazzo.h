#pragma once

#include "../aggregates/minerals.h"
#include "../layouts/joints.h"
#include "../layouts/units.h"
#include "../../shading/primitives.h"
#include "../aggregates/packing.h"
#include "../stage.h"
#include "../structure/fractures.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.5F) material_terrazzo {
    material_units layout MEANING("Panels the floor is poured in, or slabs set by hand, with the width between them");
    material_aggregate chips;
    material_exposure exposure MEANING("How far the floor is ground and what falls out");
    material_packing air MEANING("Bubbles the grout missed");
    material_constituent binder MEANING("Cement or resin around the chips");
    float mottling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of the binder's tone") USUAL(0.0F, 0.2F);
    float mottle PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between darker and lighter binder");
    float wear PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Depth the binder is worn below the chips") USUAL(0.0F, 0.0001F);
    material_constituent strip MEANING("Divider between panels");
    material_joint joint MEANING("How that divider, or the mix between slabs, meets the faces beside it");
    float grit PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness the last abrasive leaves") USUAL(0.05F, 0.6F);
    uint32_t inlaid PARAMETER(parameter_unit_one, 0, 1, "The mix lies between slabs of the coarsest kinds at 1, or fills the panels at 0");
    STAGE
} material_terrazzo;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_terrazzo::operator()(const Surface_state held) const -> Surface_state {
    const bool divided = metal::all(layout.size > 0.0F);
    const bool between = divided && inlaid != 0U;
    const Surface_state unit = divided ? layout(held) : held.with<&Surface_state::edge>(Dual<2>(-FLT_MAX));
    const Surface_state gap = joint.bedded(unit);
    const Surface_state ground = between ? gap : unit;
    const Surface_state other = between ? unit : gap;
    const auto polished = [&](const metal_surface_properties surface) { return with<&metal_surface_properties::roughness>(surface, 1.0F - (1.0F - grit) * (1.0F - surface.roughness)); };
    const auto poured = [&] {
        constexpr float persistence = 0.55F;
        const Surface_location at = ground.stock;
        const float3 across = metal::cross(at.dx, at.dy);
        const float3 outward = (metal::cross(at.dy, across) * ground.edge.slope.x + metal::cross(across, at.dx) * ground.edge.slope.y) / metal::length_squared(across);
        const auto wall = [&](const float3) { return Dual<3>(-ground.edge.value, -outward); };
        const float cloud = mottling > 0.0F ? ruggedness(at, mottle, persistence, chips.packing.seed).value : 0.0F;
        const Packed pin = air.pores(at);
        const float open = pin.taken();
        const auto mixed = retoned(surfaced(binder), lognormal(mottling, cloud));
        const auto paste = with<&metal_surface_properties::roughness>(mixed, metal::mix(mixed.roughness, 1.0F, open));
        const Surface_state cast = ground.with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::pores>(polished(paste), 0U, open).raised(pin.relief);
        return chips(cast, at, exposure, level_recess(exposure.recess + wear), wall, polished);
    };
    const auto beside = [&] {
        const metal_surface_properties set = between ? chips.surface({.share = 1.0F, .stock = other.stock, .element = other.element}) : surfaced(strip);
        return other.with<&Surface_state::surface, &Surface_state::constituent>(polished(set), 2U + uint(material_packing_grades));
    };
    const Dual<2> area = coverage(ground.edge);
    const Surface_state inside = area.value > 0.0F ? poured() : ground;
    const Surface_state outside = area.value < 1.0F ? beside() : other;
    return area.value >= 1.0F ? inside : blended(outside, inside, area);
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

#define GRID(side, strip) {.size = {(side) - (strip), (side) - (strip)}, .joint = {strip, strip}, .cell = material_cell_stack, .cut = {1.0F, 1.0F, 1.0F}, .tolerance = {.reach = 0.1F, .span = 1.0F}, .edge = material_edge_square, .turns = 1U}
#define GROUND(depth) {.cut = depth, .hold_spread = 0.02F}
#define PINHOLES(amount) {.grading = {.sieves = {{.opening = 0.0012F, .passing = 1.0F}, {.opening = 0.0008F, .passing = 0.6F}, {.opening = 0.0005F, .passing = 0.3F}, {.opening = 0.0003F, .passing = 0.1F}}, .finest = 0.0002F}, .shape = material_particle_shape_bubble, .volume = amount, .patch = 0.08F, .segregation = 0.7F, .seed = 5U}
#define BRASS {.color = {0.9097F, 0.7783F, 0.4228F}, .roughness = 0.12F, .ior = 1.5F, .metalness = 1.0F}
#define CEMENT(red, green, blue) .binder = {.color = {red, green, blue}, .roughness = 0.12F, .ior = 1.52F}, .mottling = 0.06F, .mottle = 0.12F, .wear = 0.00001F
#define RESIN(red, green, blue) .binder = {.color = {red, green, blue}, .roughness = 0.03F, .ior = 1.55F}, .mottling = 0.03F, .mottle = 0.2F, .strip = BRASS

PRESET material_terrazzo material_terrazzo_standard = {
    .layout = GRID(0.5F, 0.003F),
    .chips = {.packing = {.grading = material_grading_terrazzo_standard, .shape = material_particle_shape_crushed, .volume = 0.68F, .film = 0.00015F, .patch = 0.12F, .segregation = 0.15F, .seed = 3U}, .parts = {{.kind = material_particle_kind_verona, .share = 0.5F, .fining = -0.05F}, {.kind = material_particle_kind_botticino, .share = 0.25F, .fining = 0.1F}, {.kind = material_particle_kind_bardiglio, .share = 0.18F}, {.kind = material_particle_kind_siena, .share = 0.05F}, {.kind = material_particle_kind_basalt, .share = 0.02F}}},
    .exposure = GROUND(0.02F), .air = PINHOLES(0.004F), CEMENT(0.245F, 0.165F, 0.105F), .strip = {.color = {0.1F, 0.085F, 0.065F}, .roughness = 0.4F, .ior = 1.5F}, .joint = material_joint_flush, .grit = 0.24F
};
PRESET material_terrazzo material_terrazzo_venetian = {
    .layout = GRID(0.6F, 0.0015F),
    .chips = {.packing = {.grading = material_grading_terrazzo_venetian, .shape = material_particle_shape_crushed, .volume = 0.74F, .film = 0.0003F, .patch = 0.2F, .segregation = 0.1F, .seed = 7U}, .parts = {{.kind = material_particle_kind_botticino, .share = 0.62F}, {.kind = material_particle_kind_breccia, .share = 0.18F}, {.kind = material_particle_kind_bardiglio, .share = 0.12F}, {.kind = material_particle_kind_siena, .share = 0.06F}, {.kind = material_particle_kind_marquina, .share = 0.02F}}},
    .exposure = GROUND(0.05F), .air = PINHOLES(0.003F), CEMENT(0.49F, 0.425F, 0.325F), .strip = {.color = {0.2F, 0.165F, 0.125F}, .roughness = 0.4F, .ior = 1.5F}, .joint = material_joint_flush, .grit = 0.22F
};
PRESET material_terrazzo material_terrazzo_bianco_nero = {
    .chips = {.packing = {.grading = material_grading_terrazzo_venetian, .shape = material_particle_shape_crushed, .volume = 0.33F, .film = 0.0002F, .patch = 0.2F, .segregation = 0.2F, .seed = 3U}, .parts = {{.kind = material_particle_kind_basalt, .share = 1.0F, .fining = -2.0F}, {.kind = material_particle_kind_breccia, .share = 0.02F, .fining = 2.0F}}},
    .exposure = GROUND(0.05F), .air = PINHOLES(0.004F), CEMENT(0.83F, 0.785F, 0.75F), .joint = material_joint_flush, .grit = 0.16F
};
PRESET material_terrazzo material_terrazzo_palladiana = {
    .layout = {.size = {0.218F, 0.178F}, .joint = {0.022F, 0.022F}, .cell = material_cell_rubble, .scatter = {0.24F, 0.3F}, .cut = {8.0F, 8.0F, 8.0F}, .tolerance = {.shift = {0.002F, 0.002F}, .turn = 0.03F, .wander = 0.0012F, .reach = 0.05F, .span = 1.0F}, .edge = {.fullness = 2.0F, .corner = 0.004F}, .turns = 1U, .seed = 9U},
    .chips = {.packing = {.grading = material_grading_terrazzo_standard, .shape = material_particle_shape_crushed, .volume = 0.6F, .film = 0.0002F, .seed = 13U}, .parts = {{.kind = material_particle_kind_botticino, .share = 0.4F, .fining = 0.3F}, {.kind = material_particle_kind_verona, .share = 0.2F}, {.kind = material_particle_kind_alpi, .share = 0.18F}, {.kind = material_particle_kind_marquina, .share = 0.12F}, {.kind = material_particle_kind_siena, .share = 0.1F}}},
    .exposure = GROUND(0.02F), .air = PINHOLES(0.003F), CEMENT(0.5F, 0.46F, 0.4F), .joint = material_joint_flush, .grit = 0.15F, .inlaid = 1U
};
PRESET material_terrazzo material_terrazzo_resin = {
    .layout = GRID(0.625F, 0.0032F),
    .chips = {.packing = {.grading = {.sieves = {{.opening = 0.036F, .passing = 1.0F}, {.opening = 0.022F, .passing = 0.42F}, {.opening = 0.0095F}, {.opening = 0.004F}}, .finest = 0.002F}, .shape = material_particle_shape_crushed, .volume = 0.17F, .film = 0.0005F, .patch = 0.3F, .segregation = 0.3F, .seed = 21U}, .parts = {{.kind = material_particle_kind_marquina, .share = 1.0F}}},
    .exposure = {.cut = 0.06F}, RESIN(0.021F, 0.0215F, 0.0215F), .joint = material_joint_flush, .grit = 0.16F
};
PRESET material_terrazzo material_terrazzo_glass = {
    .layout = GRID(0.45F, 0.0032F),
    .chips = {.packing = {.grading = material_grading_terrazzo_standard, .shape = {.flatness = 0.5F, .flatness_spread = 0.2F, .elongation = 0.7F, .elongation_spread = 0.2F, .roundness = 0.08F, .roundness_spread = 0.03F, .facets = 0.34F, .facets_spread = 0.22F, .breakage = 0.72F}, .volume = 0.6F, .film = 0.0002F, .seed = 31U}, .parts = {{.kind = material_particle_kind_sea_glass, .share = 0.42F}, {.kind = material_particle_kind_cobalt_glass, .share = 0.16F}, {.kind = material_particle_kind_clear_glass, .share = 0.2F}, {.kind = material_particle_kind_mother_of_pearl, .share = 0.16F}, {.kind = material_particle_kind_amber_glass, .share = 0.06F}}},
    .exposure = {.cut = 0.03F}, RESIN(0.79F, 0.78F, 0.755F), .joint = material_joint_flush, .grit = 0.09F
};

#undef GRID
#undef GROUND
#undef PINHOLES
#undef BRASS
#undef CEMENT
#undef RESIN
