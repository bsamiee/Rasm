#pragma once

#include "data/parameters/parameter.h"
#include "graphics/materials/aggregates/heap.h"
#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/breakage/fractures.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/crests.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/metals/alloys.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 1.0F) SUBJECT(form) material_lava {
    material_matrix crust MEANING("Chilled skin, its spots the gas bubbles that broke through");
    material_roughness swell MEANING("Rise and fall of the sheet beneath its ropes");
    material_crests folds MEANING("Ropes the oldest skin wrinkled into, directed the way the lava ran, closer on a younger and thinner skin");
    material_shrinkage cracks MEANING("Cracks of the cooling skin, their depth following the time it has cooled up to the one stated");
    material_piece toe MEANING("Toe, slab or block of clinker that came to rest over the sheet");
    material_heap toes MEANING("How many there are, the last to break out on top");
    field_response color COLOR("Color of the skin, by the years since it went cold. That of the crust where it holds no point") FOLLOWS(parameter_unit_year, 0.0F, 1000000.0F);
    float refolding PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Wavelength of the second set of ropes over that of the first, which it folded, 0 for none") USUAL(2.5F, 4.0F);
    float drag PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance the middle of a flow carried its ropes ahead of its sides") USUAL(0.0F, 0.3F);
    float lobe PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Width of one stream within the sheet, across which its ropes bow") USUAL(0.2F, 2.0F);
    float core PARAMETER(parameter_unit_kelvin, 0.0F, 2000.0F, "Temperature of the melt under the skin") USUAL(293.0F, 1450.0F);
    float cooling PARAMETER(parameter_unit_second, 0.0F, 1.0e9F, "Time since the oldest skin met the air, which sets how deep it has set and cracked and how hot it looks") USUAL(10.0F, 1.0e6F);
    float renewal PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Natural logarithm of that time over the time since the youngest toe or stretch of exposed skin broke out") USUAL(0.0F, 8.0F);
    float age PARAMETER(parameter_unit_year, 0.0F, 1000000.0F, "Years since it went cold") USUAL(0.0F, 1000.0F);
    float sheen PARAMETER(parameter_unit_micrometer, 0.0F, 2.0F, "Thickness of the oxide that colors a fresh glassy skin, 0 for none") USUAL(0.05F, 0.4F);
    uint32_t seed SEED("Draw of the flow");
    STAGE
} material_lava;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_lava::operator()(const Surface_state substrate) const -> Surface_state {
    constexpr float hour = 3600.0F;
    constexpr float apart = 10.0F;

    constexpr float halo = 0.15F;
    constexpr float oxide = 1.6F;
    const Surface_location at = substrate.stock;
    const Heap_reach reach = toe.reach(0.0F);
    const float2 heading = bearing(folds.direction);
    const Surface_location sheet_flow = at.mapped([&](const float3 step) { return float3(step.xy * rotation(heading), 0.0F); }, 1.0F);
    const float smallest = toes.share > 0.0F ? metal::max(folds.wavelength, reach.width * toes.least) : folds.wavelength;
    const auto carried = [&] { return rough<6U>(sheet_flow, float3(4.0F * lobe, lobe, lobe), swell.hurst, branch(seed, 1U), smallest); };
    const Dual<2> stream = lobe * drag > 0.0F ? carried() : Dual<2>();
    const Surface_location bed = at.moved(float3(-drag * heading, 0.0F), stream);
    const Heap heap = toes.laid(Heap{}, bed, reach, 0U, [&](const Heaped& piece, const Dual<2> along, const Dual<2> across) {
        return with<&Heaped_section::whole>(toe.section(piece, along, across), toes.draping == 0.0F);
    });
    const uint count = heap.shown();
    const uint sheets = heap.sealed(count) ? 0U : 1U;
    const Heaped sheet{.point = sheet_flow.point.xy, .heading = heading, .size = 1.0F};
    const float hidden_toes = -expm1(-toes.unseen(bed, reach));
    const auto skin_temperature = [&](const float hours) {
        constexpr float hourly = 515.0F;
        constexpr float decade = 268.0F;
        constexpr float air = 288.0F;
        const float molten = metal::powr(10.0F, (hourly - metal::max(core, air)) / decade);
        return metal::max(air, hourly - decade * metal::log10(hours + molten));
    };

    const auto flowing = [&](const uint index, const Surface_state beneath) __attribute__((always_inline)) -> Surface_state {
        constexpr float cracking = 0.11F;
        constexpr float setting = 0.0779F;
        const bool spread = index < sheets;
        const Heaped piece = spread ? sheet : heap.pieces[count + sheets - 1U - index];
        const Dual<2> along = piece.along(bed);
        const Dual<2> across = piece.across(bed);
        const float renewed = metal::exp(-renewal * safe_div(piece.foot, toes.depth));
        const float hours = cooling * renewed / hour;
        const Surface_location local = spread ? sheet_flow : Surface_location::of({{{along, across, Dual<2>()}}}).shifted(apart * piece.drawn(4U).xyz);
        const Heaped_section shape = spread ? Heaped_section{} : toe.section(piece, along, across);
        const float thickness = toe.thickness * piece.size;
        const Dual<2> crown = spread || thickness == 0.0F ? Dual<2>(1.0F) : saturate(shape.rise / thickness);
        const Dual<2> streamed = spread ? stream : squared(crown);
        const Surface_location flow = local.moved(float3(-drag, 0.0F, 0.0F), streamed);
        const auto ropes =
            with<&material_crests::wavelength, &material_crests::direction, &material_crests::seed>(folds, folds.wavelength * metal::sqrt(renewed), 0.0F, branch(folds.seed, piece.name));
        const Pattern_period period = substrate.period.on(flow);
        const auto refolded = [&] {
            const auto broad = with<&material_crests::wavelength, &material_crests::seed>(ropes, ropes.wavelength * refolding, branch(ropes.seed, 1U));
            const Dual<2> compression = 1.0F + streamed * safe_div(drag, lobe + drag);
            return broad(flow, period) * broad.height() * max(compression, 0.0F);
        };
        const Dual<2> buckle = ropes.active() && refolding > 0.0F ? refolded() : Dual<2>();
        const Surface_location folded = flow.moved(float3(-1.0F, 0.0F, 0.0F), buckle);
        const Dual<2> crest = ropes(folded, period);
        const Dual<2> gathered = buckle * safe_div(1.0F, ropes.height() * refolding);
        const Dual<2> roped = (crest * ropes.height() * (1.0F + gathered) + buckle) * crown;

        const float exposure_time = spread ? metal::exp(-toes.share) : streamed.value;
        const float exposed_age = age * exposure_time * metal::max(1.0F + gathered.value, 0.0F) * metal::max(1.0F + crest.value, 0.0F);
        const auto chilled = with<&material_matrix::seed>(color.knots.count > 0U ? crust.colored(color(exposed_age).rgb) : crust, branch(crust.seed, piece.name));
        const auto skinned = [&](const Surface_state& plate) __attribute__((always_inline)) {
            const Surface_state skin = chilled(plate);
            return skin.with<&Surface_state::surface>(
                with<&shading_surface_properties::film_weight, &shading_surface_properties::film_thickness, &shading_surface_properties::film_ior>(skin.surface, float(sheen > 0.0F), sheen, oxide));
        };
        const float depth = metal::min(cracking * metal::sqrt(hours), cracks.depth);
        const bool cracked = cracks.active(depth);
        const Surface_state bare =
            beneath.with<&Surface_state::stock, &Surface_state::height, &Surface_state::coat, &Surface_state::wear, &Surface_state::pieces>(folded, Dual<2>(), Dual<2>(), 0.0F, Surface_pieces{});
        const material_fractures network = cracked ? cracks.cracks(depth, piece.name) : material_fractures{};
        const Fractured found = cracked ? cracks.split(network, bare, 1.0F) : Fractured{.edge = INFINITY, .stock = flow};
        const Surface_state cooled = cracked ? network.sealed(skinned(network.parted(bare, found)), bare, filled(network, found)) : skinned(bare);

        const auto exposed = [&] {
            const float span = metal::max(ropes.wavelength, lobe);
            const float run = ropes.run > 0.0F ? metal::min(span, ropes.wavelength * ropes.run) : span;
            const float3 patch(ropes.wavelength * metal::max(1.0F, refolding), run, span);
            const float torn = rough<6U>(folded, patch, brownian, branch(seed, 3U)).value;
            return metal::exp(-renewal * normal_survival(torn + streamed.value * safe_div(drag, span)));
        };
        const float exposure = spread && renewal > 0.0F && ropes.active() ? exposed() : 1.0F;
        const float strain = M_PI_F * ropes.steepness * (gathered.value - crest.value);
        const float thinning = metal::exp(strain);
        const float face = skin_temperature(hours * exposure * thinning * thinning);
        const float floor = metal::mix(face, metal::max(core, face), metal::saturate(safe_div(depth, setting * metal::sqrt(hours))));
        const float opened = cracked ? found.presence.value * metal::exp(-safe_div(metal::max(found.edge.value, 0.0F), halo * depth)) : 0.0F;
        const float warm = metal::mix(face, floor, opened);
        const Surface_state glowing = cooled >> material_glow{.heat = {.temperature = warm, .ambient = warm}};
        const Surface_state top = glowing.with<&Surface_state::height, &Surface_state::age, &Surface_state::constituent>(glowing.height + roped, age, 0U);

        const auto swelled = [&]() __attribute__((always_inline)) {
            const float steepness = safe_div(4.0F * toe.thickness, reach.width);
            const Dual<2> height = beneath.height + swell(at, branch(seed, 2U)) + hidden_toes * 0.5F * toes.depth + at.unresolved_slopes(hidden_toes * steepness * steepness) + top.height;
            return top.with<&Surface_state::stock, &Surface_state::height, &Surface_state::coat>(at, height, height);
        };
        const auto rested = [&]() __attribute__((always_inline)) {
            const Heaped_section lying = with<&Heaped_section::edge>(shape, shape.edge + toe.broken(piece, flow));
            const float contact = toes.draping * metal::min(ropes.wavelength, thickness);
            const Dual<2> area = shape_coverage(lying.edge + 0.5F * contact, contact);
            return piece.over(beneath, top, toes, lying, area * reach.seen(bed));
        };
        return spread ? swelled() : rested();
    };
    return fold(Steps<material_heap_layers + 1>(count + sheets), substrate, flowing);
}

#endif
