#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../layouts/units.h"
#include "../stage.h"
#include "../structure/solids.h"

// --- [VALUES] --------------------------------------------------------------------------

typedef enum material_photovoltaic_constituent : uint32_t { material_photovoltaic_constituent_cell, material_photovoltaic_constituent_metal, material_photovoltaic_constituent_backing } material_photovoltaic_constituent;

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_electrode {
    packed_float3 color COLOR("Reflectance of the metal head-on, linear Rec.709");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the metal");
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of a line, 0 for none") USUAL(0.00003F, 0.0015F);
    float rise PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Height of a line above the cell") USUAL(0.00001F, 0.0003F);
    uint32_t count PARAMETER(parameter_unit_one, 0, 400, "Lines across a cell");
#ifdef __METAL_VERSION__
    auto line(const Dual<2> place, const float extent) const -> Dual<2>;
#endif
} material_electrode;

typedef struct ROLE(substance, 1.0F) material_photovoltaic {
    material_units cells MEANING("Cells and the gaps between them");
    packed_float3 silicon COLOR("Light a bare cell scatters back, linear Rec.709");
    float ior PARAMETER(parameter_unit_one, 1.0F, 5.0F, "Index of refraction of the cell, 3.9 for silicon");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness its etched pyramids leave");
    float film PARAMETER(parameter_unit_micrometer, 0.0F, 1.0F, "Thickness of the film that keeps light in, which sets the color, 0 for none") USUAL(0.06F, 0.12F);
    float film_ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of refraction of that film") USUAL(1.9F, 2.2F);
    float film_drift PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Standard deviation of its thickness over a cell") USUAL(0.0F, 0.06F);
    float film_spread PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Standard deviation of its thickness between cells") USUAL(0.0F, 0.05F);
    material_electrode fingers MEANING("Fine lines that gather the current");
    material_electrode busbars MEANING("Wide lines across them that lead it away");
    packed_float3 backing COLOR("Color of the sheet behind the cells, linear Rec.709");
    float backing_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of that sheet");
    material_medium glass MEANING("Glass and sealant over the cells");
    material_face face MEANING("Near face of that glass");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Thickness of the glass, 0 for bare cells") USUAL(0.002F, 0.004F);
    uint32_t seed MEANING("Draw of the films");
    STAGE
} material_photovoltaic;

#ifdef __METAL_VERSION__

#include "sheet.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_electrode::line(const Dual<2> place, const float extent) const -> Dual<2> {
    const auto drawn_in = [&] {
        const float gap = extent / float(count);
        const Dual<2> away = place - (metal::floor(place.value / gap) + 0.5F) * gap;
        return mix(Dual<2>(metal::min(width / gap, 1.0F)), coverage(away - 0.5F * width) - coverage(away + 0.5F * width), noise_visibility(metal::length(place.slope) / gap));
    };
    return count > 0U && width > 0.0F ? drawn_in() : Dual<2>(0.0F);
}

inline auto material_photovoltaic::operator()(const Surface_state held) const -> Surface_state {
    const Laid_unit cell = cells.laid(held);
    const Surface_state tray = cell.state;
    const Surface_location at = tray.stock;
    const auto axis = [&](const int lane) { return Dual<2>(cell.local[lane] + cell.half_extent[lane], float2(at.dx[lane], at.dy[lane])); };
    const float4 draw = normal_quantile(unit_draws(pcg(uint4(tray.element, seed, 1U, 0U))));
    const float side = 2.0F * metal::max(cell.half_extent.x, cell.half_extent.y);
    const float drift = film_drift > 0.0F ? wander<2U>(at.point, side, brownian, 1.0F, at.footprint(), branch(seed ^ tray.element, 2U)).standard().x : 0.0F;
    const float grown = film * metal::max(1.0F + film_spread * draw.x + film_drift * drift, 0.0F);
    const auto wafer = with<&metal_surface_properties::ior, &metal_surface_properties::film_weight, &metal_surface_properties::film_thickness, &metal_surface_properties::film_ior>(dielectric_surface(float3(silicon), roughness), ior, float(film > 0.0F), grown, film_ior);
    const Dual<2> on_cell = coverage(tray.edge);
    const auto soldered = [&](const Surface_state before, const material_electrode contact, const Dual<2> cover) {
        return before.replaced(metallic_beneath(before.surface, float3(contact.color), contact.roughness, 0.0F), cover, material_photovoltaic_constituent_metal).raised(cover * contact.rise);
    };
    const Surface_state gathered = soldered(tray.with<&Surface_state::surface, &Surface_state::constituent>(wafer, uint(material_photovoltaic_constituent_cell)), fingers, fingers.line(axis(1), 2.0F * cell.half_extent.y));
    const Surface_state strung = soldered(gathered, busbars, busbars.line(axis(0), 2.0F * cell.half_extent.x));
    const Surface_state laid = strung.replaced(dielectric_surface(float3(backing), backing_roughness), 1.0F - on_cell, material_photovoltaic_constituent_backing);
    const auto glazed = [&] {
        const Figure_relief relief = face(held.site, face.seed);
        const auto cover = overlaid(laid.surface, absorbed(glass, 2.0F * thickness).rgb, glass.ior, roughened(matte(laid.surface, face.roughness), relief.spread, held.site).roughness, thickness);
        return laid.with<&Surface_state::surface, &Surface_state::coat>(cover, held.coat + relief.height + thickness);
    };
    return thickness > 0.0F ? glazed() : laid;
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_electrode material_electrode_silver_fingers = {.color = {0.72F, 0.71F, 0.68F}, .roughness = 0.45F, .width = 0.00004F, .rise = 0.000015F, .count = 100U};
PRESET material_electrode material_electrode_busbars = {.color = {0.82F, 0.81F, 0.79F}, .roughness = 0.3F, .width = 0.0009F, .rise = 0.0002F, .count = 5U};
PRESET material_electrode material_electrode_wires = {.color = {0.82F, 0.81F, 0.79F}, .roughness = 0.25F, .width = 0.0003F, .rise = 0.00025F, .count = 12U};

PRESET material_face material_face_solar = {.figures = {{.pitch = {0.0012F, 0.0012F}, .depth = 2.0e-5F, .rounding = 0.6F, .scatter = 0.6F, .spread = 0.4F}}, .roughness = 0.08F, .seed = 1U};

PRESET material_photovoltaic material_photovoltaic_monocrystalline = {
    .cells = {.size = {0.1567F, 0.1567F}, .joint = {0.002F, 0.002F}, .cell = material_cell_stack, .tolerance = {.shift = {2.0e-4F, 2.0e-4F}, .turn = 0.001F, .reach = 0.1F, .span = 1.0F}, .edge = {.fullness = 1.0F, .corner = 0.011F}, .turns = 1U},
    .silicon = {0.004F, 0.005F, 0.009F}, .ior = 3.9F, .roughness = 0.42F, .film = 0.076F, .film_ior = 2.05F, .film_drift = 0.02F, .film_spread = 0.02F,
    .fingers = material_electrode_silver_fingers, .busbars = material_electrode_busbars, .backing = {0.78F, 0.79F, 0.78F}, .backing_roughness = 0.6F, .glass = material_medium_low_iron_glass, .face = material_face_solar, .thickness = 0.0032F, .seed = 1U
};
PRESET material_photovoltaic material_photovoltaic_black = {
    .cells = {.size = {0.182F, 0.091F}, .joint = {0.002F, 0.001F}, .cell = material_cell_stack, .tolerance = {.shift = {1.5e-4F, 1.5e-4F}, .turn = 0.001F, .reach = 0.1F, .span = 1.0F}, .edge = {.fullness = 1.0F, .corner = 0.006F}, .turns = 1U},
    .silicon = {0.003F, 0.003F, 0.004F}, .ior = 3.9F, .roughness = 0.42F, .film = 0.072F, .film_ior = 2.05F, .film_drift = 0.02F, .film_spread = 0.015F,
    .fingers = material_electrode_silver_fingers, .busbars = material_electrode_wires, .backing = {0.012F, 0.012F, 0.013F}, .backing_roughness = 0.5F, .glass = material_medium_low_iron_glass, .face = material_face_solar, .thickness = 0.0032F, .seed = 2U
};
PRESET material_photovoltaic material_photovoltaic_polycrystalline = {
    .cells = {.size = {0.156F, 0.156F}, .joint = {0.003F, 0.003F}, .cell = material_cell_stack, .tolerance = {.shift = {3.0e-4F, 3.0e-4F}, .turn = 0.0015F, .reach = 0.1F, .span = 1.0F}, .edge = {.fullness = 1.0F, .corner = 0.001F}, .turns = 4U},
    .silicon = {0.008F, 0.014F, 0.045F}, .ior = 3.9F, .roughness = 0.5F, .film = 0.084F, .film_ior = 2.05F, .film_drift = 0.05F, .film_spread = 0.05F,
    .fingers = material_electrode_silver_fingers, .busbars = material_electrode_busbars, .backing = {0.78F, 0.79F, 0.78F}, .backing_roughness = 0.6F, .glass = material_medium_low_iron_glass, .face = material_face_solar, .thickness = 0.0032F, .seed = 3U
};
