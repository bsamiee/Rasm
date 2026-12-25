#pragma once

#include "../aggregates/minerals.h"
#include "../layouts/units.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_terrazzo {
    material_units layout MEANING("Panels the floor is poured in, or slabs set by hand, with the width between them");
    material_aggregate chips;
    material_exposure exposure MEANING("How far the floor is ground and what falls out");
    material_packing air MEANING("Bubbles the grout missed");
    material_constituent binder MEANING("Cement or resin around the chips");
    float mottling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of the binder's tone") USUAL(0.0F, 0.2F);
    float mottle PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between darker and lighter binder");
    float wear PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Depth the binder is worn below the chips") USUAL(0.0F, 0.0001F);
    material_constituent strip MEANING("Divider between panels");
    float grit PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness the last abrasive leaves") USUAL(0.05F, 0.6F);
    uint32_t inlaid PARAMETER(parameter_unit_one, 0, 1, "The mix lies between slabs of the coarsest kinds at 1, or fills the panels at 0");
    STAGE
} material_terrazzo;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_terrazzo::operator()(const Surface_state held) const -> Surface_state {
    const bool between = inlaid != 0U;
    const auto whole = [&]() -> Laid_unit { return {.state = held.with<&Surface_state::edge>(Dual<2>(-FLT_MAX)), .bed = held}; };
    const Laid_unit unit = metal::all(layout.module > 0.0F) ? layout.laid(held) : whole();
    const Surface_state ground = between ? unit.bed : unit.state;
    const Surface_state other = between ? unit.state : unit.bed.raised(unit.joint);
    const auto polished = [&](metal_surface_properties surface) {
        surface.roughness = 1.0F - (1.0F - grit) * (1.0F - surface.roughness);
        return surface;
    };
    const auto poured = [&] {
        const Surface_location at = between ? held.site : unit.state.stock;
        const Dual<2> inside = ground.edge;
        const float3 outward = (at.dx * inside.slope.x + at.dy * inside.slope.y) / (at.footprint() * at.footprint());
        const auto wall = [&](const float3 place) { return Dual<3>(-inside.value - metal::dot(outward, place - at.point), -outward); };
        const float cloud = mottling > 0.0F ? ruggedness(at, mottle, 0.55F, chips.packing.seed).value : 0.0F;
        const Packed pin = air.pores(at);
        const float open = metal::saturate(pin.share.value + metal::dot(pin.unresolved, float4(1.0F)));
        auto paste = surfaced(binder);
        paste.base.rgb *= metal::exp(mottling * (cloud - 0.5F * mottling));
        paste.roughness = metal::mix(paste.roughness, 1.0F, open);
        const Surface_state cast = ground.with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::pores>(polished(paste), 0U, open).raised(pin.relief - wear);
        return chips(cast, at, exposure, level_recess(exposure.recess), wall, polished);
    };
    const auto beside = [&] {
        const metal_surface_properties set = between ? chips.surface({.share = 1.0F, .stock = other.stock, .grade = 0U, .element = other.element}) : surfaced(strip);
        return other.with<&Surface_state::surface, &Surface_state::constituent>(polished(set), 2U + uint(material_packing_grades));
    };
    const Dual<2> area = coverage(ground.edge);
    return area.value >= 1.0F ? poured() : area.value <= 0.0F ? beside() : blended(beside(), poured(), area);
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

#define GRID(side, strip) {.cell = material_cell_stack, .module = {side, side}, .cut = {1.0F, 1.0F, 1.0F, 0.0F}, .tolerance = {.reach = 0.1F, .span = 1.0F}, .edge = material_edge_square, .joint = {.width = {strip, strip}, .fullness = 2.0F, .feather = 64.0F}, .turns = 1U}
#define GROUND(depth) {.cut = depth, .hold = {0.0F, 0.02F}}
#define PINHOLES(amount) {.grading = {.openings = {0.0012F, 0.0008F, 0.0005F, 0.0003F}, .passing = {1.0F, 0.6F, 0.3F, 0.1F}, .finest = 0.0002F}, .shape = material_particle_shape_bubble, .volume = amount, .patch = 0.08F, .segregation = 0.7F, .seed = 5U}
#define BRASS {.color = {0.9097F, 0.7783F, 0.4228F, 1.0F}, .roughness = 0.12F, .ior = 1.5F, .metalness = 1.0F}
#define CEMENT(red, green, blue) .binder = {.color = {red, green, blue, 1.0F}, .roughness = 0.12F, .ior = 1.52F}, .mottling = 0.06F, .mottle = 0.12F, .wear = 0.00001F
#define RESIN(red, green, blue) .binder = {.color = {red, green, blue, 1.0F}, .roughness = 0.03F, .ior = 1.55F}, .mottling = 0.03F, .mottle = 0.2F, .strip = BRASS

PRESET material_terrazzo material_terrazzo_standard = {
    .layout = GRID(0.5F, 0.003F),
    .chips = {.packing = {.grading = material_grading_terrazzo_standard, .shape = material_particle_shape_crushed, .volume = 0.68F, .film = 0.00015F, .patch = 0.12F, .segregation = 0.15F, .seed = 3U}, .kinds = {material_particle_kind_verona, material_particle_kind_botticino, material_particle_kind_bardiglio, material_particle_kind_siena, material_particle_kind_basalt}, .shares = {0.5F, 0.25F, 0.18F, 0.05F, 0.02F}, .fining = {-0.05F, 0.1F}},
    .exposure = GROUND(0.02F), .air = PINHOLES(0.004F), CEMENT(0.245F, 0.165F, 0.105F), .strip = {.color = {0.1F, 0.085F, 0.065F, 1.0F}, .roughness = 0.4F, .ior = 1.5F}, .grit = 0.24F
};
PRESET material_terrazzo material_terrazzo_venetian = {
    .layout = GRID(0.6F, 0.0015F),
    .chips = {.packing = {.grading = material_grading_terrazzo_venetian, .shape = material_particle_shape_crushed, .volume = 0.74F, .film = 0.0003F, .patch = 0.2F, .segregation = 0.1F, .seed = 7U}, .kinds = {material_particle_kind_botticino, material_particle_kind_breccia, material_particle_kind_bardiglio, material_particle_kind_siena, material_particle_kind_marquina}, .shares = {0.62F, 0.18F, 0.12F, 0.06F, 0.02F}},
    .exposure = GROUND(0.05F), .air = PINHOLES(0.003F), CEMENT(0.49F, 0.425F, 0.325F), .strip = {.color = {0.2F, 0.165F, 0.125F, 1.0F}, .roughness = 0.4F, .ior = 1.5F}, .grit = 0.22F
};
PRESET material_terrazzo material_terrazzo_bianco_nero = {
    .chips = {.packing = {.grading = material_grading_terrazzo_venetian, .shape = material_particle_shape_crushed, .volume = 0.33F, .film = 0.0002F, .patch = 0.2F, .segregation = 0.2F, .seed = 3U}, .kinds = {material_particle_kind_basalt, material_particle_kind_breccia}, .shares = {1.0F, 0.02F}, .fining = {-2.0F, 2.0F}},
    .exposure = GROUND(0.05F), .air = PINHOLES(0.004F), CEMENT(0.83F, 0.785F, 0.75F), .grit = 0.16F
};
PRESET material_terrazzo material_terrazzo_palladiana = {
    .layout = {.cell = material_cell_rubble, .module = {0.24F, 0.2F}, .scatter = {0.24F, 0.3F}, .cut = {8.0F, 8.0F, 8.0F, 0.0F}, .tolerance = {.shift = {0.002F, 0.002F}, .turn = 0.03F, .wander = 0.0012F, .reach = 0.05F, .span = 1.0F}, .edge = {.fullness = 2.0F, .corner = 0.004F}, .joint = {.width = {0.022F, 0.022F}, .fullness = 2.0F, .feather = 64.0F}, .turns = 1U, .seed = 9U},
    .chips = {.packing = {.grading = material_grading_terrazzo_standard, .shape = material_particle_shape_crushed, .volume = 0.6F, .film = 0.0002F, .seed = 13U}, .kinds = {material_particle_kind_botticino, material_particle_kind_verona, material_particle_kind_alpi, material_particle_kind_marquina, material_particle_kind_siena}, .shares = {0.4F, 0.2F, 0.18F, 0.12F, 0.1F}, .fining = {0.3F}},
    .exposure = GROUND(0.02F), .air = PINHOLES(0.003F), CEMENT(0.5F, 0.46F, 0.4F), .grit = 0.15F, .inlaid = 1U
};
PRESET material_terrazzo material_terrazzo_resin = {
    .layout = GRID(0.625F, 0.0032F),
    .chips = {.packing = {.grading = {.openings = {0.036F, 0.022F, 0.0095F, 0.004F}, .passing = {1.0F, 0.42F}, .finest = 0.002F}, .shape = material_particle_shape_crushed, .volume = 0.17F, .film = 0.0005F, .patch = 0.3F, .segregation = 0.3F, .seed = 21U}, .kinds = {material_particle_kind_marquina}, .shares = {1.0F}},
    .exposure = {.cut = 0.06F}, RESIN(0.021F, 0.0215F, 0.0215F), .grit = 0.16F
};
PRESET material_terrazzo material_terrazzo_glass = {
    .layout = GRID(0.45F, 0.0032F),
    .chips = {.packing = {.grading = material_grading_terrazzo_standard, .shape = {.flatness = {0.5F, 0.2F}, .elongation = {0.7F, 0.2F}, .roundness = {0.08F, 0.03F}, .facets = {0.34F, 0.22F}, .breakage = 0.72F}, .volume = 0.6F, .film = 0.0002F, .seed = 31U}, .kinds = {material_particle_kind_sea_glass, material_particle_kind_cobalt_glass, material_particle_kind_clear_glass, material_particle_kind_mother_of_pearl, material_particle_kind_amber_glass}, .shares = {0.42F, 0.16F, 0.2F, 0.16F, 0.06F}},
    .exposure = {.cut = 0.03F}, RESIN(0.79F, 0.78F, 0.755F), .grit = 0.09F
};

#undef GRID
#undef GROUND
#undef PINHOLES
#undef BRASS
#undef CEMENT
#undef RESIN
