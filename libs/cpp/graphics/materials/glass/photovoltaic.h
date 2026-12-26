#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../layouts/units.h"
#include "../stage.h"
#include "../structure/solids.h"

#ifdef __METAL_VERSION__
#include "sheet.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_photovoltaic_constituent : uint32_t {
    material_photovoltaic_constituent_cell,
    material_photovoltaic_constituent_metal,
    material_photovoltaic_constituent_backing
} material_photovoltaic_constituent;

typedef struct material_electrode {
    packed_float3 color REFLECTANCE("Reflectance of the metal head-on, linear Rec.709");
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

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ELECTRODES]

inline auto material_electrode::line(const Dual<2> place, const float extent) const -> Dual<2> {
    const auto drawn_in = [&] {
        const float gap = extent / float(count);
        const Dual<2> away = place - (metal::floor(place.value / gap) + 0.5F) * gap;
        return mix(Dual<2>(metal::min(width / gap, 1.0F)), coverage(away - 0.5F * width) - coverage(away + 0.5F * width), noise_visibility(metal::length(place.slope) / gap));
    };
    return count > 0U && width > 0.0F ? drawn_in() : Dual<2>(0.0F);
}

// --- [CELL_ASSEMBLY]

inline auto material_photovoltaic::operator()(const Surface_state held) const -> Surface_state {
    const Laid_unit cell = cells.laid(held);
    const Surface_state cell_surface = cell.state;
    const Surface_location at = cell.within;
    const auto axis = [&](const int lane) { return Dual<2>(at.point[lane] + cell.half_extent[lane], float2(at.dx[lane], at.dy[lane])); };
    const float4 draw = normal_quantile(unit_draws(pcg(uint4(cell_surface.element, seed, 1U, 0U))));
    const float side = 2.0F * metal::max(cell.half_extent.x, cell.half_extent.y);
    const float drift = film_drift > 0.0F ? wander<2U>(at.point, side, brownian, 1.0F, at.footprint(), branch(seed ^ cell_surface.element, 2U)).standard().x : 0.0F;
    const float coating_thickness = film * metal::max(1.0F + film_spread * draw.x + film_drift * drift, 0.0F);
    const auto wafer = with<&metal_surface_properties::ior, &metal_surface_properties::film_weight, &metal_surface_properties::film_thickness, &metal_surface_properties::film_ior>(
        dielectric_surface(float3(silicon), roughness), ior, float(film > 0.0F), coating_thickness, film_ior);
    const Dual<2> on_cell = coverage(cell_surface.edge);
    const auto deposit_electrode = [&](const Surface_state before, const material_electrode contact, const Dual<2> cover) {
        return before.replaced(metallic_beneath(before.surface, float3(contact.color), contact.roughness, 0.0F), cover, material_photovoltaic_constituent_metal).raised(cover * contact.rise);
    };
    const Surface_state silicon_cell = cell_surface.with<&Surface_state::surface, &Surface_state::constituent>(wafer, uint(material_photovoltaic_constituent_cell));
    const Surface_state with_fingers = deposit_electrode(silicon_cell, fingers, fingers.line(axis(1), 2.0F * cell.half_extent.y));
    const Surface_state with_busbars = deposit_electrode(with_fingers, busbars, busbars.line(axis(0), 2.0F * cell.half_extent.x));
    const Surface_state laid = with_busbars.replaced(dielectric_surface(float3(backing), backing_roughness), 1.0F - on_cell, material_photovoltaic_constituent_backing);
    const auto glazed = [&] {
        const Figure_relief relief = face(held.site, face.seed);
        const auto cover = overlaid(laid.surface, absorbed(glass, 2.0F * thickness).rgb, glass.ior, roughened(matte(laid.surface, face.roughness), relief.spread, held.site).roughness, thickness);
        return laid.with<&Surface_state::surface, &Surface_state::coat>(cover, held.coat + relief.height + thickness);
    };
    return thickness > 0.0F ? glazed() : laid;
}

#endif
