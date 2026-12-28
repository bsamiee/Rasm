#pragma once

#include "graphics/materials/aggregates/heap.h"
#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/crests.h"
#include "graphics/materials/structure/detachment.h"
#include "graphics/materials/structure/relief.h"
#include "graphics/materials/structure/shrinkage.h"
#include "graphics/shading/fields/response.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/materials/metals/treated.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 1.0F) material_lava {
    material_matrix crust MEANING("Chilled skin, its sand and grit the gas bubbles that broke through");
    material_rind glass MEANING("Glassy film over that skin, letting go through the years since it went cold, a thickness of 0 for none");
    material_fracture_walls swell MEANING("Rise and fall of the sheet beneath its ropes");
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
    float renewal PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Natural logarithm of that time over the time since the youngest toe broke out") USUAL(0.0F, 8.0F);
    float age PARAMETER(parameter_unit_year, 0.0F, 1000000.0F, "Years since it went cold") USUAL(0.0F, 1000.0F);
    float sheen PARAMETER(parameter_unit_micrometer, 0.0F, 2.0F, "Thickness of the oxide that colors a fresh glassy skin, 0 for none") USUAL(0.05F, 0.4F);
    uint32_t seed SEED("Draw of the flow");
    STAGE
} material_lava;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_lava::operator()(const Surface_state substrate) const -> Surface_state {
    constexpr float hour = 3600.0F;
    constexpr float apart = 10.0F;
    constexpr float thinnest = 0.4F;
    constexpr float halo = 0.15F;
    constexpr float oxide = 1.6F;
    const Surface_location at = substrate.stock;
    const Heap_reach reach = toe.reach(0.0F);
    const Heap heap = toes.laid(Heap{}, at, reach, 0U, [&](const Heaped piece, const Dual<2> along, const Dual<2> across) { return toe.section(piece, along, across); });
    const uint count = heap.shown();
    const uint sheets = heap.sealed(count) ? 0U : 1U;
    const float2 heading = bearing(folds.direction);
    const Heaped sheet{.point = at.point.xy * rotation(heading), .heading = heading, .size = 1.0F};
    const float hidden_toes = -expm1(-toes.unseen(at, reach));
    const auto skin_temperature = [&](const float hours) {
        constexpr float hourly = 515.0F;
        constexpr float decade = 268.0F;
        constexpr float air = 288.0F;
        return metal::clamp(hourly - decade * metal::log10(metal::max(hours, 1.0F / hour)), air, metal::max(core, air));
    };

    const auto flowing = [&](const uint index, const Surface_state beneath) -> Surface_state {
        constexpr float cracking = 0.11F;
        constexpr float setting = 0.0779F;
        const bool spread = index < sheets;
        const Heaped piece = spread ? sheet : heap.pieces[count + sheets - 1U - index];
        const Dual<2> along = piece.along(at);
        const Dual<2> across = piece.across(at);
        const float renewed = metal::exp(-renewal * safe_div(piece.foot, toes.depth));
        const float hours = cooling * renewed / hour;
        const float younger = metal::sqrt(renewed);
        const Dual<2> streamed = spread ? (lobe * drag > 0.0F ? undulation(at, float3(lobe), branch(seed, 1U)) : Dual<2>()) : max(1.0F - squared(across * (2.0F / (reach.width * piece.size))), 0.0F);
        const Dual<2> carried = along - streamed * drag;
        const Surface_location flow = flat_location(carried, across, spread ? float3(0.0F) : apart * piece.drawn(4U).xyz);
        const metal::float3x3 bend(float3(carried.curvature[0][0], 0.0F, 0.0F), float3(carried.curvature[0][1], 0.0F, 0.0F), float3(carried.curvature[1][1], 0.0F, 0.0F));
        const auto ropes = with<&material_crests::wavelength, &material_crests::direction, &material_crests::seed>(folds, folds.wavelength * younger, 0.0F, branch(folds.seed, piece.name));
        const Dual<2> crest = ropes.active() ? ropes(flow, bend) : Dual<2>(1.0F);
        const auto refolded = [&] {
            const auto broad = with<&material_crests::wavelength, &material_crests::seed>(ropes, ropes.wavelength * refolding, branch(ropes.seed, 1U));
            return broad(flow, bend) * broad.height();
        };
        const Dual<2> roped = crest * ropes.height() + (ropes.active() && refolding > 0.0F ? refolded() : Dual<2>());

        const float weathered = age * (1.0F + crest.value);
        const auto body = color.knots.count > 0U ? with<&material_constituent::color>(crust.body, color(weathered).rgb) : crust.body;
        const auto made = with<&material_matrix::body, &material_matrix::seed>(crust, body, branch(crust.seed, piece.name));
        const auto filmed = [&](const Surface_state skin) {
            const auto film = with<&material_rind::loss>(glass, with<&material_detachment::age>(glass.loss, age));
            const auto colored =
                with<&metal_surface_properties::film_weight, &metal_surface_properties::film_thickness, &metal_surface_properties::film_ior>(skin.surface, float(sheen > 0.0F), sheen, oxide);
            return film.over(skin.with<&Surface_state::surface>(colored));
        };
        const float depth = metal::min(cracking * metal::sqrt(hours), cracks.depth);
        const auto shrunk = with<&material_shrinkage::depth, &material_shrinkage::seed>(cracks, depth, branch(cracks.seed, piece.name));
        const bool cracked = shrunk.active();
        const Surface_state bare = beneath.with<&Surface_state::stock, &Surface_state::height, &Surface_state::coat, &Surface_state::wear>(flow, Dual<2>(), Dual<2>(), 0.0F);
        const material_fractures network = shrunk.cracks();
        const Fractured found = cracked ? fractures(network, flow, 1.0F) : Fractured{.edge = INFINITY, .stock = flow};
        const auto skinned = [&](const Surface_state plate) {
            const Surface_state chilled = made.formed(plate, {.bend = bend + found.bend}).surface();
            return glass.thickness > 0.0F ? filmed(chilled) : chilled;
        };
        const Surface_state cooled = cracked ? fractured(network, found, bare, skinned) : skinned(bare);

        const float thinned = metal::mix(thinnest, 1.0F, crest.value);
        const float face = skin_temperature(hours * thinned * thinned);
        const float floor = metal::mix(face, metal::max(core, face), metal::saturate(safe_div(depth, setting * metal::sqrt(hours))));
        const float opened = cracked ? found.presence.value * metal::exp(-safe_div(metal::max(found.edge.value, 0.0F), halo * depth)) : 0.0F;
        const float warm = metal::mix(face, floor, opened);
        const Surface_state glowing = cooled >> material_glow{.heat = {.temperature = warm, .ambient = warm}};

        const Heaped_section shape = toe.section(piece, along, across);
        const auto swelled = [&] {
            const Dual<2> waves = swell.amplitude * swell.reach > 0.0F ? ::along(broken_face(swell, at, branch(seed, 2U)), at) : Dual<2>();
            const float steepness = safe_div(4.0F * toe.thickness, reach.width);
            return beneath.height + waves + hidden_toes * 0.5F * toes.depth + at.hidden(hidden_toes * steepness * steepness);
        };
        const auto rested = [&] { return max(beneath.coat * toes.draping + piece.foot + shape.rise, beneath.coat); };
        const Dual<2> height = (spread ? swelled() : rested()) + roped + glowing.height;
        const Dual<2> edge = shape.edge + toe.broken(piece, flow);
        const Surface_state laid =
            glowing.with<&Surface_state::stock, &Surface_state::height, &Surface_state::coat, &Surface_state::edge, &Surface_state::age, &Surface_state::element, &Surface_state::constituent>(
                at, height, height, spread ? beneath.edge : edge, age, spread ? beneath.element : piece.name, 0U);
        return spread ? laid : covered(beneath, laid, coverage(edge) * reach.seen(at));
    };
    return fold(Steps<material_heap_layers + 1>(count + sheets), substrate, flowing);
}

#endif
