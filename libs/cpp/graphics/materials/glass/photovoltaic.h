#pragma once

#include "graphics/materials/layouts/units.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/crystals.h"
#include "graphics/materials/structure/impact.h"
#include "graphics/materials/structure/solids.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_photovoltaic_constituent : uint32_t {
    material_photovoltaic_constituent_cell,
    material_photovoltaic_constituent_metal,
    material_photovoltaic_constituent_backing,
    material_photovoltaic_constituent_frame,
    material_photovoltaic_constituent_dust
} material_photovoltaic_constituent;

typedef struct material_electrode {
    packed_float3 color REFLECTANCE("Reflectance of the metal head-on, linear Rec.709");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the metal");
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Width of a line, 0 for none") USUAL(0.00002F, 0.006F);
    float rise PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Height of a line above the cell") USUAL(0.00001F, 0.0003F);
    uint32_t count PARAMETER(parameter_unit_one, 0, 400, "Lines across a cell");
    float overhang PARAMETER(parameter_unit_meter, -0.1F, 0.1F, "Length a line runs on past the edge of the cell, below 0 where it stops short") USUAL(-0.002F, 0.02F);
#ifdef __METAL_VERSION__
    auto line(const Dual<2> across, const Dual<2> along, const float2 extent) const -> Dual<2>;
    auto surface(const float3 stained = float3(1.0F)) const -> metal_surface_properties;
#endif
} material_electrode;

typedef struct material_wafer {
    metal_conductor absorber MEANING("Measured index and extinction of the crystal or film that takes the light");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness its etched pyramids leave");
    float texture PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light that meets the wafer twice between etched pyramids, 0 for a flat one");
    float film PARAMETER(parameter_unit_micrometer, 0.0F, 1.0F, "Thickness of the film that keeps light in, which sets the color, 0 for none") USUAL(0.06F, 0.12F);
    float film_ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of refraction of that film") USUAL(1.9F, 2.2F);
    float film_drift PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Standard deviation of its thickness over a cell") USUAL(0.0F, 0.06F);
    float film_spread PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Standard deviation of its thickness between cells") USUAL(0.0F, 0.05F);
    material_crystal_habit crystal MEANING("Crystals of the block it was sawn from, none for a wafer cut from one");
    float crystal_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the etched share between crystals, each etched by the way it lies") USUAL(0.1F, 0.4F);
    float twinned PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the crystals crossed by twin bands");
    float twin PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Mean breadth of a twin band") USUAL(0.0003F, 0.003F);
    uint32_t seed MEANING("Draw of the films and crystals");
#ifdef __METAL_VERSION__
    auto etched(const Surface_location at, const uint cell) const -> float;
    auto reflected(const float coating, const float etching, const float ambient) const -> float3;
#endif
} material_wafer;

typedef struct material_module_frame {
    material_constituent metal MEANING("Anodized or painted metal");
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Breadth of its lip over the glass, 0 for a module without one") USUAL(0.008F, 0.015F);
    float rise PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height of the lip above the glass") USUAL(0.001F, 0.003F);
} material_module_frame;

typedef struct material_module_wear {
    float cracked PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the cells with cracks through the wafer");
    material_blow load MEANING("Cracks a load on the glass or a stone from the sky sent through a wafer");
    material_star cracks MEANING("How those cracks run");
    float opening PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Width such a crack shows") USUAL(0.00002F, 0.0002F);
    packed_float3 stain COLOR("Share of light silver keeps where a snail trail runs, linear Rec.709");
    float trail PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Distance from a crack or the edge of a cell over which the silver turned brown, 0 for none") USUAL(0.0025F, 0.0045F);
    float trailed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the silver that turned within that distance");
    packed_float3 browned COLOR("Light sealant over the middle of a cell lets through once, linear Rec.709");
    float browning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that browning reached so far");
    float bleached PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Distance from an edge or a crack over which air keeps the sealant clear") USUAL(0.003F, 0.01F);
    packed_float3 dust COLOR("Color of the dust on the glass, linear Rec.709");
    float veil PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light it stops over the whole face") USUAL(0.0F, 0.1F);
    float band PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Height of the band that rain left drying behind the lower lip, 0 for none") USUAL(0.005F, 0.06F);
    float caked PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light it stops in that band");
    uint32_t seed MEANING("Draw of the wear");
} material_module_wear;

typedef struct ROLE(substance, 1.0F) material_photovoltaic {
    material_units modules MEANING("Modules and the gaps between them, cells without end where no size is given");
    material_units cells MEANING("Cells and the gaps between them");
    uint32_t columns PARAMETER(parameter_unit_one, 0, 400, "Cells across a module, 0 without end");
    uint32_t rows PARAMETER(parameter_unit_one, 0, 400, "Cells down a module, 0 without end");
    float parting PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Further gap across the middle, where the two halves of a module are joined") USUAL(0.0F, 0.03F);
    material_wafer wafer;
    material_electrode fingers MEANING("Fine lines that gather the current");
    material_electrode busbars MEANING("Ribbons or wires across them that lead it from cell to cell");
    material_electrode collectors MEANING("Ribbons across both ends and the middle of a module that join its strings, the overhang giving their distance from the last cell");
    packed_float3 backing COLOR("Color of the sheet behind the cells, linear Rec.709");
    float backing_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of that sheet");
    float see_through PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light between the cells that passes through the module, 1 for glass on both sides");
    material_medium glass MEANING("Glass and sealant over the cells");
    material_face face MEANING("Near face of that glass");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Thickness of the glass, 0 for bare cells") USUAL(0.002F, 0.004F);
    material_module_frame frame;
    material_module_wear wear;
    STAGE
} material_photovoltaic;

#ifdef __METAL_VERSION__

#include "graphics/materials/structure/relief.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/materials/weathering/liquids.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float2 pyramid_cosines(0.57735F, 0.96225F);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ELECTRODES]

inline auto material_electrode::line(const Dual<2> across, const Dual<2> along, const float2 extent) const -> Dual<2> {
    const float gap = safe_div(extent.x, float(count));
    const auto drawn_in = [&] {
        const Dual<2> place = across + 0.5F * extent.x;
        const Dual<2> away = place - (metal::floor(place.value / gap) + 0.5F) * gap;
        return mix(Dual<2>(width / gap), band_coverage(away, 0.5F * width), frequency_clamp(metal::length(place.slope) / gap));
    };
    const Dual<2> lines = width < gap ? drawn_in() : Dual<2>(1.0F);
    return gap > 0.0F && width > 0.0F ? lines * coverage(abs(across) - 0.5F * extent.x) * coverage(abs(along) - (0.5F * extent.y + overhang)) : Dual<2>();
}

inline auto material_electrode::surface(const float3 stained) const -> metal_surface_properties { return metallic_beneath(dielectric_surface(), float3(color) * stained, roughness, 0.0F); }

// --- [CRYSTAL_AND_FILM]

inline auto material_wafer::etched(const Surface_location at, const uint cell) const -> float {
    constexpr float uneven_bands = 0.8F;
    const material_crystals block{.confluent = 1U, .seed = branch(seed, cell)};
    const auto lying = [&](const float draw) { return metal::saturate(texture + crystal_spread * normal_quantile(draw)); };
    const auto share = [&](const Crystallite grain) {
        const float4 draw = unit_draws(pcg(uint4(grain.key, 1U, 0U, 0U)));
        const auto banded = [&] {
            const Lamella band = grain.lamella(float3(bearing(M_PI_F * draw.x), 0.0F) * grain.frame, twin, uneven_bands, 0.0F, at);
            const float2 pair(lying(draw.z), lying(draw.w));
            return metal::mix(0.5F * (pair.x + pair.y), (band.index & 1) != 0 ? pair.y : pair.x, band.resolved * (2.0F * coverage(-band.contact).value - 1.0F));
        };
        const float seen = draw.y < twinned && twin > 0.0F ? banded() : lying(draw.z);
        return metal::mix(texture, seen, metal::rsqrt(grain.population));
    };
    const auto sawn = [&] {
        return grown<2, 1U>(
            block,
            [&](const uint) { return material_crystal_phase{.habit = crystal, .population = {.share = 1.0F}}; },
            at,
            Crystal_setting{float3(0.0F, 0.0F, 1.0F), 0.0F},
            texture,
            [&](const float before, const Crystallite grain, const Dual<2> cover) { return metal::mix(before, share(grain), cover.value); });
    };
    return crystal.size > 0.0F && crystal_spread > 0.0F ? sawn() : texture;
}

inline auto material_wafer::reflected(const float coating, const float etching, const float ambient) const -> float3 {
    const metal_film_layer layer{.thickness = coating, .index = film_ior};
    return observed(metal_spectral_quadrature(visible_light), illuminant_d65, [&](const Wavelengths at) {
        const Phasor substrate(absorber.index(at), absorber.extinction(at));
        const auto facet = [&](const float cosine) { return film_light(cosine, at, layer, substrate, ambient).reflected; };
        const float4 once = facet(1.0F);
        return etching > 0.0F ? metal::mix(once, facet(pyramid_cosines.x) * facet(pyramid_cosines.y), etching) : once;
    }).reflectance();
}

// --- [MODULE_ASSEMBLY]

inline auto material_photovoltaic::operator()(const Surface_state held) const -> Surface_state {
    const bool mounted = modules.size.x > 0.0F;
    const Laid_unit panel = mounted ? modules.laid(held) : Laid_unit{.state = held, .within = held.site};
    const Surface_location middle = panel.within;
    const float2 counts(columns, rows);
    const float2 pitch = cells.size + cells.joint;
    const float2 field = 0.5F * counts * pitch;
    const float across_middle = metal::copysign(metal::min(metal::abs(middle.point.y), 0.5F * parting), middle.point.y);
    const float2 place = middle.point.xy - float2(0.0F, across_middle) + field;
    const float down = rows > 0U ? metal::clamp(place.y, finest_relief, 2.0F * field.y - finest_relief) : place.y;
    const Surface_location in_field{float3(place.x, down, middle.point.z), middle.dx, middle.dy};
    const Laid_unit laid = cells.laid(mounted ? panel.state.with<&Surface_state::site, &Surface_state::period>(in_field, Pattern_period{}) : held);
    const Surface_state bare = laid.state.with<&Surface_state::site>(held.site);
    const Surface_location at = laid.within;
    const uint cell = mounted ? branch(panel.state.element, bare.element) : bare.element;
    const bool2 inside = counts == 0.0F || (laid.center > 0.0F && laid.center < 2.0F * field);
    const bool present = metal::all(inside) && place.y == down && metal::abs(middle.point.y) >= 0.5F * parting;
    const float2 extent = 2.0F * laid.half_extent - float2(cells.joint);
    const Dual<2> x = plane_axis(at, float2(1.0F, 0.0F));
    const Dual<2> y = plane_axis(at, float2(0.0F, 1.0F));
    const Dual<2> on_cell = present ? unit_coverage(bare.edge) : Dual<2>();
    const float2 draw = unit_draws(pcg(uint3(cell, wafer.seed, 3U))).xy;

    const auto broken = [&] {
        const uint key = branch(wear.seed, cell);
        const float2 strayed = 0.7F * extent * (unit_draws(pcg(uint3(key, 1U, 0U))).xy - 0.5F);
        return wear.cracks.at(wear.load, key, {at.point - float3(strayed, 0.0F), at.dx, at.dy});
    };
    const bool cracked = present && wear.load.radials > 0U && wear.cracks.active() && draw.x < wear.cracked;
    const Crack_star star = cracked ? broken() : Crack_star{};
    const float around = star.radius.value;
    const Dual<2> far = Dual<2>(FLT_MAX);
    const Dual<2> crack = cracked ? min(star.sector.low.open(around) ? star.low : far, star.sector.high.open(around) ? star.high : far) : far;
    const float sheltered = metal::min(-bare.edge.value, crack.value);

    const auto celled = [&] {
        const float side = metal::max(extent.x, extent.y);
        const float drift = wafer.film_drift > 0.0F && side > 0.0F ? wander<2U>(at.point, side, brownian, 1.0F, at.footprint(), branch(branch(wafer.seed, cell), 4U)).standard().x : 0.0F;
        const float coating = wafer.film * metal::max(1.0F + wafer.film_spread * normal_quantile(draw.y) + wafer.film_drift * drift, 0.0F);
        const float3 color = wafer.reflected(coating, wafer.etched(at, cell), thickness > 0.0F ? glass.ior : 1.0F);
        const Surface_state sound = bare.with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::element>(
            metallic_beneath(dielectric_surface(), color, wafer.roughness, 0.0F), uint(material_photovoltaic_constituent_cell), cell);
        const float turned = wear.trail > 0.0F ? wear.trailed * (1.0F - smootherstep(0.6F * wear.trail, wear.trail, sheltered)) : 0.0F;
        const Dual<2> silver = fingers.line(y, x, extent.yx);
        const Surface_state gathered =
            sound.replaced(fingers.surface(metal::mix(float3(1.0F), float3(wear.stain), turned)), silver, material_photovoltaic_constituent_metal).raised(silver * fingers.rise);
        const Dual<2> split = cracked ? band_coverage(crack, 0.5F * wear.opening) : Dual<2>();
        return gathered.replaced(dielectric_surface(float3(0.0F), 1.0F), split, material_photovoltaic_constituent_cell);
    };
    const auto sheet = dielectric_surface(float3(backing), backing_roughness);
    const auto back = see_through > 0.0F ? phase_mixed(sheet, glass.filling(dielectric_surface(float3(1.0F), 0.0F), thickness), see_through) : sheet;
    const Surface_state open = panel.state.with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::site>(back, uint(material_photovoltaic_constituent_backing), held.site);
    const Surface_state wafered = on_cell.value > 0.0F ? celled() : open;
    const bool covered = on_cell.value >= 0.5F;
    const Surface_state joined = (covered ? wafered : open)
                                     .with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat>(
                                         phase_mixed(back, wafered.surface, on_cell.value), mix(open.height, wafered.height, on_cell), mix(open.coat, wafered.coat, on_cell));

    const auto strung = [&](const Surface_state before, const material_electrode ribbon, const Dual<2> cover) {
        return before.replaced(ribbon.surface(), cover, material_photovoltaic_constituent_metal).raised(cover * ribbon.rise);
    };
    const Dual<2> from_middle = abs(plane_axis(middle, float2(0.0F, 1.0F)));
    const Dual<2> from_last = from_middle - (field.y + 0.5F * parting + collectors.overhang);
    const Dual<2> reaching = mounted && rows > 0U ? coverage(from_last) : Dual<2>(1.0F);
    const Surface_state ribboned = metal::all(inside) ? strung(joined, busbars, busbars.line(x, y, extent) * reaching) : joined;
    const auto collected = [&] {
        const Dual<2> end = band_coverage(from_last, 0.5F * collectors.width);
        const Dual<2> center = parting > collectors.width ? band_coverage(from_middle, 0.5F * collectors.width) : Dual<2>();
        return strung(ribboned, collectors, max(end, center) * coverage(abs(plane_axis(middle, float2(1.0F, 0.0F))) - field.x));
    };
    const Surface_state wired = mounted && collectors.width > 0.0F && metal::all(counts > 0.0F) ? collected() : ribboned;

    const auto glazed = [&] {
        const Figure_relief relief = face(held.site, face.seed);
        const Dual<2> top = open.coat + relief.height + thickness;
        const float depth = top.value - wired.coat.value;
        const auto finish = roughened(dielectric_surface(float3(1.0F), face.roughness), relief.spread, held.site);
        const auto cover = submerged(wired.surface, glass, finish.roughness, depth);
        const float aged = present ? wear.browning * smootherstep(0.0F, wear.bleached, sheltered) : 0.0F;
        const float3 passed = metal::mix(float3(1.0F), float3(wear.browned) * float3(wear.browned), aged);
        const auto sealed = with<&metal_surface_properties::coat, &metal_surface_properties::coat_anisotropy>(cover, float4(cover.coat.rgb * passed, cover.coat.a), finish.anisotropy);
        return wired.with<&Surface_state::surface, &Surface_state::coat>(sealed, top);
    };
    const Surface_state module = thickness > 0.0F ? glazed() : wired;

    const auto soiled = [&] {
        const float pixel = held.site.footprint();
        const float low = middle.point.y - (panel.half_extent.y - 0.5F * modules.joint.y - frame.width);
        const float tide = wear.band * (1.0F + 0.35F * undulation(held.site, float3(4.0F * wear.band), branch(wear.seed, 5U)).value);
        const float caked = mounted && wear.band > 0.0F ? wear.caked * (1.0F - smootherstep(0.6F * tide, tide, -low)) : 0.0F;
        const float share = 1.0F - (1.0F - caked) * (1.0F - metal::saturate(wear.veil * uneven(held.site.point, 0.2F, brownian, 0.6F, pixel, branch(wear.seed, 6U))));
        return module.replaced(dielectric_surface(float3(wear.dust), 1.0F), share, material_photovoltaic_constituent_dust)
            .with<&Surface_state::height>(select(module.height, module.coat, share > 0.5F));
    };
    const Surface_state outdoors = metal::max(wear.veil, wear.caked * wear.band) > 0.0F ? soiled() : module;
    const auto framed = [&] {
        const Dual<2> lip = unit_coverage(-panel.state.edge - frame.width);
        const Dual<2> top = panel.state.coat + thickness + frame.rise;
        return outdoors.replaced(frame.metal.surface(), lip, material_photovoltaic_constituent_frame)
            .with<&Surface_state::height, &Surface_state::coat>(mix(outdoors.height, top, lip), mix(outdoors.coat, top, lip));
    };
    const Surface_state whole = mounted && frame.width > 0.0F ? framed() : outdoors;
    return mounted ? panel.clipped(whole.with<&Surface_state::edge, &Surface_state::unit>(panel.state.edge, panel.state.unit)) : whole;
}

#endif
