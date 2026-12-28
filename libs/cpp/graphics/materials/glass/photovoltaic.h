#pragma once

#include "graphics/materials/layouts/units.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/solids.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/weathering/liquids.h"
#include "graphics/shading/fields/gradient_noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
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
    const float gap = safe_div(extent, float(count));
    const auto drawn_in = [&] {
        const Dual<2> away = place - (metal::floor(place.value / gap) + 0.5F) * gap;
        return mix(Dual<2>(width / gap), band_coverage(away, 0.5F * width), noise_visibility(metal::length(place.slope) / gap));
    };
    return gap > 0.0F && width > 0.0F ? (width < gap ? drawn_in() : Dual<2>(1.0F)) : Dual<2>();
}

// --- [CELL_ASSEMBLY]

inline auto material_photovoltaic::operator()(const Surface_state held) const -> Surface_state {
    const Laid_unit cell = cells.laid(held);
    const Surface_state cell_surface = cell.state;
    const Surface_location at = cell.within;
    const float2 extent = 2.0F * cell.half_extent - float2(cells.joint);
    const auto axis = [&](const int lane) { return Dual<2>(at.point[lane] + 0.5F * extent[lane], float2(at.dx[lane], at.dy[lane])); };
    const float4 draw = normal_quantile(unit_draws(pcg(uint4(cell_surface.element, seed, 1U, 0U))));
    const float side = metal::max(extent.x, extent.y);
    const Surface_location stock = cell_surface.stock;
    const float drift = film_drift > 0.0F && side > 0.0F ? wander<2U>(stock.point, side, brownian, 1.0F, stock.footprint(), branch(seed ^ cell_surface.element, 2U)).standard().x : 0.0F;
    const float coating_thickness = film * metal::max(1.0F + film_spread * draw.x + film_drift * drift, 0.0F);
    const auto wafer = with<&metal_surface_properties::ior, &metal_surface_properties::film_weight, &metal_surface_properties::film_thickness, &metal_surface_properties::film_ior>(
        dielectric_surface(float3(silicon), roughness), ior, float(coating_thickness > 0.0F), coating_thickness, film_ior);
    const Dual<2> on_cell = unit_coverage(cell_surface.edge);
    const auto deposit_electrode = [&](const Surface_state before, const material_electrode contact, const Dual<2> cover) {
        const auto conductor = metallic_beneath(dielectric_surface(), float3(contact.color), contact.roughness, 0.0F);
        return before.replaced(conductor, cover, material_photovoltaic_constituent_metal).raised(on_cell * cover * contact.rise);
    };
    const Surface_state silicon_cell = cell_surface.with<&Surface_state::surface, &Surface_state::constituent>(wafer, uint(material_photovoltaic_constituent_cell));
    const Surface_state with_fingers = deposit_electrode(silicon_cell, fingers, fingers.line(axis(1), extent.y));
    const Surface_state with_busbars = deposit_electrode(with_fingers, busbars, busbars.line(axis(0), extent.x));
    const auto back = dielectric_surface(float3(backing), backing_roughness);
    const auto& support = with_busbars.dominated_by(back, 1.0F - on_cell.value) ? held : cell_surface;
    const Surface_state laid = with_busbars.replaced(back, 1.0F - on_cell, material_photovoltaic_constituent_backing)
                                   .with<&Surface_state::element, &Surface_state::part, &Surface_state::stock>(support.element, support.part, support.stock);
    const auto glazed = [&] {
        const Figure_relief relief = face(held.site, face.seed);
        const Dual<2> top = held.coat + relief.height + thickness;
        const float depth = top.value - laid.coat.value;
        const auto sealed = [&] {
            const auto finish = roughened(dielectric_surface(float3(1.0F), face.roughness), relief.spread, held.site);
            const auto cover = submerged(laid.surface, glass, finish.roughness, depth);
            return laid.with<&Surface_state::surface, &Surface_state::coat>(with<&metal_surface_properties::coat_anisotropy>(cover, finish.anisotropy), top);
        };
        return depth > 0.0F ? sealed() : laid;
    };
    return cell.clipped(thickness > 0.0F ? glazed() : laid);
}

#endif
