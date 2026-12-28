#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/crystals.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/star_crack.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) material_photovoltaic_constituent : uint32_t {
    material_photovoltaic_constituent_cell,
    material_photovoltaic_constituent_metal,
    material_photovoltaic_constituent_backing
} material_photovoltaic_constituent;

typedef struct SUBJECT(form) material_electrode {
    packed_float3 color REFLECTANCE("Reflectance of the metal head-on, linear Rec.709");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the metal");
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Width of a line, 0 for none") USUAL(0.00002F, 0.006F);
    float rise PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Height of a line above the cell") USUAL(0.00001F, 0.0003F);
    uint32_t count PARAMETER(parameter_unit_one, 0, 400, "Lines across a cell");
    float overhang PARAMETER(parameter_unit_meter, -0.1F, 0.1F, "Length a line runs on past the edge of the cell, below 0 where it stops short") USUAL(-0.002F, 0.02F);
#ifdef __METAL_VERSION__
    auto line(const Dual<2> across, const Dual<2> along, const float2 extent) const -> Dual<2>;
#endif
} material_electrode;

typedef struct SUBJECT(form) material_wafer {
    shading_conductor absorber MEANING("Measured index and extinction of the crystal or film that takes the light");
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
    uint32_t seed SEED("Draw of the films and crystals");
#ifdef __METAL_VERSION__
    auto etched(const Surface_location& at, const uint cell) const -> float;
    auto reflected(const float coating, const float etching, const float ambient) const -> float3;
#endif
} material_wafer;

typedef struct SUBJECT(age) material_module_wear {
    float cracked PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the cells with cracks through the wafer");
    field_star_crack cracks MEANING("Cracks a load on the glass sent through a wafer, its place counted from where it met the cell");
    float opening PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Width such a crack shows") USUAL(0.00002F, 0.0002F);
    packed_float3 stain COLOR("Share of light silver keeps where a snail trail runs, linear Rec.709");
    float trail PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Distance from a crack or the edge of a cell over which the silver turned brown, 0 for none") USUAL(0.0025F, 0.0045F);
    float trailed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the silver that turned within that distance");
    packed_float3 browned COLOR("Light sealant over the middle of a cell lets through once, linear Rec.709");
    float browning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that browning reached so far");
    float bleached PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Distance from an edge or a crack over which air keeps the sealant clear") USUAL(0.003F, 0.01F);
    uint32_t seed SEED("Draw of the wear");
} material_module_wear;

typedef struct ROLE(substance, 1.0F) SUBJECT(form) material_photovoltaic {
    material_units modules MEANING("Modules and the gaps between them, cells without end where no size is given");
    material_units cells MEANING("Cells and the gaps between them");
    uint32_t columns PARAMETER(parameter_unit_one, 0, 400, "Cells across a module, 0 without end");
    uint32_t rows PARAMETER(parameter_unit_one, 0, 400, "Cells down a module, 0 without end");
    float parting PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Further gap across the middle, where the two halves of a module are joined") USUAL(0.0F, 0.03F);
    material_wafer wafer;
    material_electrode fingers MEANING("Fine lines that gather the current");
    material_electrode busbars MEANING("Ribbons or wires across them that lead it from cell to cell");
    material_electrode collectors MEANING("Ribbons across both ends and the middle of a module that join its strings, the overhang giving their distance from the last cell");
    material_constituent backing MEANING("Sheet behind the cells, or the glass that lets light through between them");
    float backing_thickness PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Thickness of that sheet") USUAL(0.0003F, 0.006F);
    float ambient PARAMETER(parameter_unit_one, 1.0F, 2.0F, "Index of refraction of what lies on the cells, 1 for bare ones and 1.49 for sealant under a cover");
    material_module_wear wear;
    STAGE
} material_photovoltaic;

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ELECTRODES]

inline auto material_electrode::line(const Dual<2> across, const Dual<2> along, const float2 extent) const -> Dual<2> {
    const float gap = safe_div(extent.x, float(count));
    const auto drawn_in = [&] {
        const Dual<2> place = across + 0.5F * extent.x;
        const Dual<2> away = place - (metal::floor(place.value / gap) + 0.5F) * gap;
        return mix(Dual<2>(width / gap), outline_coverage(away, width), frequency_clamp(metal::length(place.slope) / gap));
    };
    const Dual<2> lines = width < gap ? drawn_in() : Dual<2>(1.0F);
    return gap > 0.0F && width > 0.0F ? lines * shape_coverage(abs(across) - 0.5F * extent.x) * shape_coverage(abs(along) - (0.5F * extent.y + overhang)) : Dual<2>();
}

// --- [CRYSTAL_AND_FILM]

inline auto material_wafer::etched(const Surface_location& at, const uint cell) const -> float {
    constexpr float uneven_bands = 0.8F;
    const material_crystals block{.confluent = 1U, .seed = branch(seed, cell)};
    const auto lying = [&](const float draw) __attribute__((always_inline)) { return metal::saturate(texture + crystal_spread * normal_quantile(draw)); };
    const auto share = [&](const Crystallite& grain) {
        const float4 draw = unit_draws(grain.key, 1U);
        const auto banded = [&] {
            const Lamella band = grain.lamella(float3(bearing(M_PI_F * draw.x), 0.0F) * grain.frame, twin, uneven_bands, 0.0F, at);
            const float2 pair(lying(draw.z), lying(draw.w));
            return metal::mix(0.5F * (pair.x + pair.y), (band.index & 1) != 0 ? pair.y : pair.x, band.resolved * (2.0F * shape_coverage(-band.contact).value - 1.0F));
        };
        const float seen = draw.y < twinned && twin > 0.0F ? banded() : lying(draw.z);
        return metal::mix(texture, seen, metal::rsqrt(grain.population));
    };
    const auto sawn = [&] {
        return grown<2, 1U>(
            block,
            [&](const uint) { return material_crystal_phase{.habit = crystal, .population = {.share = 1.0F}}; },
            at,
            Crystal_setting{float3(0.0F, 0.0F, 1.0F)},
            texture,
            [&](const float before, const Crystallite& grain, const Dual<2> cover) { return metal::mix(before, share(grain), cover.value); });
    };
    return crystal.size > 0.0F && crystal_spread > 0.0F ? sawn() : texture;
}

inline auto material_wafer::reflected(const float coating, const float etching, const float ambient) const -> float3 {
    constexpr float2 pyramid_cosines(0.57735F, 0.96225F);
    const shading_thin_film layer{.thickness = coating, .index = film_ior};
    return observed(shading_spectrum_samples(shading_spectrum_samples_visible), shading_spectrum_daylight_d65, [&](const Wavelengths at) {
        const Phasor substrate(absorber.index(at), absorber.extinction(at));
        const auto facet = [&](const float cosine) { return film_light(cosine, at, layer, substrate, ambient).reflected; };
        const float4 once = facet(1.0F);
        return etching > 0.0F ? metal::mix(once, facet(pyramid_cosines.x) * facet(pyramid_cosines.y), etching) : once;
    }).reflectance();
}

// --- [MODULE_ASSEMBLY]

[[gnu::always_inline]] inline auto material_photovoltaic::operator()(const Surface_state held) const -> Surface_state {
    const bool mounted = modules.size.x > 0.0F;
    const Surface_state panel = recessed(modules.laid(held));
    const Surface_location middle = mounted ? panel.unit.within * wall_axes : held.site;
    const float2 counts = float2(columns, rows);
    const float2 pitch = cells.size + cells.joint;
    const float2 field = 0.5F * counts * pitch;
    const float across_middle = metal::copysign(metal::min(metal::abs(middle.point.y), 0.5F * parting), middle.point.y);
    const float2 place = middle.point.xy - float2(0.0F, across_middle) + field;
    const float down = rows > 0U ? metal::clamp(place.y, finest_relief, 2.0F * field.y - finest_relief) : place.y;
    const Surface_location in_field{float3(place.x, down, middle.point.z), middle.dx, middle.dy, middle.outward};
    const Surface_state bare = cells.laid(mounted ? panel.with<&Surface_state::site, &Surface_state::period>(in_field, Pattern_period{}) : held).with<&Surface_state::site>(held.site);
    const Surface_location at = bare.unit.within * wall_axes;
    const uint cell = mounted ? branch(panel.element, bare.element) : bare.element;
    const auto within = [&](const float3 center) {
        const float2 middle_of = (center * wall_axes).xy;
        return counts == 0.0F || (middle_of > 0.0F && middle_of < 2.0F * field);
    };
    const bool2 inside = within(float3(bare.unit.center));
    const bool present = metal::all(inside) && place.y == down && metal::abs(middle.point.y) >= 0.5F * parting;
    const float2 extent = 2.0F * float3(bare.unit.half_extent).xy;
    const Dual<2> x = plane_axis(at, float2(1.0F, 0.0F));
    const Dual<2> y = plane_axis(at, float2(0.0F, 1.0F));
    const bool neighbored = bare.gap.value > 0.0F && metal::all(within(float3(bare.unit.neighbor_center)));
    const Dual<2> beside = neighbored ? unit_coverage(bare.gap - max(bare.edge, 0.0F)) : Dual<2>();
    const Dual<2> on_cell = present ? min(unit_coverage(bare.edge) + beside, 1.0F) : Dual<2>();

    const float2 draw = unit_draws(cell, wafer.seed, 3U).xy;
    const auto broken = [&]() __attribute__((always_inline)) {
        const uint key = branch(wear.seed, cell);
        const float2 strayed = 0.7F * extent * (unit_draws(key, 1U).xy - 0.5F);
        return wear.cracks.at(key, at.shifted(float3(-strayed, 0.0F)));
    };
    const bool cracked = present && wear.cracks.radials > 0U && wear.cracks.active() && draw.x < wear.cracked;
    const Crack_place star = cracked ? by_reference(broken) : Crack_place{};
    const Dual<2> crack = cracked ? star.nearest().distance : Dual<2>(INFINITY);
    const float sheltered = metal::min(-bare.edge.value, crack.value);

    const float aged = present ? wear.browning * smootherstep(0.0F, wear.bleached, sheltered) : 0.0F;
    const float3 passed = metal::mix(float3(1.0F), float3(wear.browned) * float3(wear.browned), aged);
    const auto strung = [&](const Surface_state before, const material_electrode ribbon, const Dual<2> cover, const float3 stained) __attribute__((always_inline)) {
        const auto conductor = material_constituent{.color = float3(ribbon.color) * passed * stained, .metalness = 1.0F, .roughness = ribbon.roughness}.surface();
        return before.replaced(conductor, cover, material_photovoltaic_constituent_metal).raised(cover * ribbon.rise);
    };
    const auto celled = [&]() __attribute__((always_inline)) {
        const float side = metal::max(extent.x, extent.y);
        const float drift = wafer.film_drift > 0.0F && side > 0.0F ? rough<2U>(at, patch_wavelength * side, brownian, branch(branch(wafer.seed, cell), 4U)).value : 0.0F;
        const float coating = wafer.film * metal::max(1.0F + wafer.film_spread * normal_quantile(draw.y) + wafer.film_drift * drift, 0.0F);
        const Surface_state sound = bare.with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::element>(
            material_constituent{.color = wafer.reflected(coating, wafer.etched(at, cell), ambient) * passed, .metalness = 1.0F, .roughness = wafer.roughness}.surface(),
            uint(material_photovoltaic_constituent_cell),
            cell);
        const float turned = wear.trail > 0.0F ? wear.trailed * (1.0F - smootherstep(0.6F * wear.trail, wear.trail, sheltered)) : 0.0F;
        const Surface_state gathered = strung(sound, fingers, fingers.line(y, x, extent.yx), metal::mix(float3(1.0F), float3(wear.stain), turned));
        const Dual<2> split = cracked ? outline_coverage(crack, wear.opening) : Dual<2>();
        return gathered.replaced(dielectric_surface(float3(0.0F), 1.0F), split, material_photovoltaic_constituent_cell);
    };
    const auto back = backing.filling(dielectric_surface(float3(1.0F), backing.roughness), backing_thickness);
    const Surface_state open = panel.with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::site>(back, uint(material_photovoltaic_constituent_backing), held.site);
    const Surface_state wafered = on_cell.value > 0.0F ? celled() : open;
    const Surface_state joined = (on_cell.value >= 0.5F ? wafered : open)
                                     .with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat>(
                                         phase_mixed(back, wafered.surface, on_cell.value), mix(open.height, wafered.height, on_cell), mix(open.coat, wafered.coat, on_cell));

    const Dual<2> from_middle = abs(plane_axis(middle, float2(0.0F, 1.0F)));
    const Dual<2> from_last = from_middle - (field.y + 0.5F * parting + collectors.overhang);
    const Dual<2> reaching = mounted && rows > 0U ? shape_coverage(from_last) : Dual<2>(1.0F);
    const Surface_state ribboned = metal::all(inside) ? strung(joined, busbars, busbars.line(x, y, extent) * reaching, 1.0F) : joined;
    const auto collected = [&]() __attribute__((always_inline)) {
        const Dual<2> end = outline_coverage(from_last, collectors.width);
        const Dual<2> center = parting > collectors.width ? outline_coverage(from_middle, collectors.width) : Dual<2>();
        return strung(ribboned, collectors, max(end, center) * shape_coverage(abs(plane_axis(middle, float2(1.0F, 0.0F))) - field.x), 1.0F);
    };
    const Surface_state wired = mounted && collectors.width > 0.0F && metal::all(counts > 0.0F) ? collected() : ribboned;
    return pierced(wired.with<&Surface_state::edge, &Surface_state::bed, &Surface_state::unit>(panel.edge, panel.bed, panel.unit));
}

#endif
