#pragma once

#include "blows.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/tool_marks.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_undulation_count = 3, material_finish_passes = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_pass {
    material_tool_marks tool;
    material_blows blows MEANING("Hammer, shot, grit, sand grains or gas pores, struck once the tool has cut");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness inside the finest mark") USUAL(0.03F, 0.6F);
    float mottle PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Halvings and doublings of that roughness between patches") USUAL(0.0F, 0.3F);
    float mottle_size PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance between patches across the lay, up to 3 times that along a single direction of work") USUAL(0.005F, 0.1F);
    float haze PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light a wider lobe scatters");
    float haze_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of that lobe between the roughness and 1");
    float loss PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Fraction of the clean metal's reflected light lost in the grooves, 0 for a bright finish") USUAL(0.0F, 0.4F);
    float rebound PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Times light strikes the metal again among the grooves before it leaves, each deepening the color as gold, copper and titanium show")
        USUAL(0.0F, 0.8F);
    float etch PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the grain relief the pass leaves open, 0 smearing the grains under");
#ifdef __METAL_VERSION__
    auto over(const struct Finished_face met, const struct Surface_location at, const uint32_t seed, const float film) const -> struct Finished_face;
    auto through(const struct Surface_state coated, const struct Surface_state ground, const float thickness, const uint32_t seed) const -> struct Surface_state;
#endif
} material_pass;

typedef struct material_parting_line {
    material_undulation waver MEANING("Stray of the line, its waves measured along it");
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the flash at its foot, 0 for none") USUAL(0.001F, 0.006F);
    float height PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Height of the flash where the halves of a mold met") USUAL(0.0002F, 0.002F);
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance from one line to the next, 0 for a single one");
    float offset PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Distance of the line from the middle of the piece") USUAL(-0.5F, 0.5F);
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the line");
} material_parting_line;

typedef struct ROLE(finish, 0.1F) material_finish {
    material_undulation undulations MEANING("Waves of the stock, which every tool follows")[material_undulation_count];
    material_parting_line parting MEANING("Flash of a casting, standing above its skin until a pass grinds it back");
    material_pass passes MEANING("Tools in the order they were used, each cutting through the marks before it")[material_finish_passes];
    uint32_t seed MEANING("Draw of the workpiece");
#ifdef __METAL_VERSION__
    auto swell(const struct Surface_location at) const -> Dual<2>;
    auto worked(const struct Surface_state held, const Dual<2> waves, const float grain = 0.0F) const -> struct Worked_metal;
#endif
    STAGE
} material_finish;

#ifdef __METAL_VERSION__

struct Finished_face {
    metal_surface_properties surface;
    Worked_relief relief{};
    float3 metal MEANING("Color of the bare metal, linear Rec.709") = 1.0F;
    float clean MEANING("Share of its light the bare metal returns") = 1.0F;
    float grain MEANING("Facets the face showed before the first pass, as roughness squared") = 0.0F;
    float open MEANING("Share of the grain relief left open") = 0.0F;
    float intact MEANING("Share of the film left") = 1.0F;
    float untouched MEANING("Share of the face no tool reached") = 1.0F;
    float facets MEANING("Dents that can flash, per square meter") = 0.0F;
    float facet_roughness = 0.0F;
};

struct Worked_metal {
    Surface_state state;
    Dual<2> relief MEANING("Meters above the highest place the tools left, 0 or below");
    float open;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PASSES]

[[gnu::always_inline]] inline auto material_pass::over(const Finished_face met, const Surface_location at, const uint seed, const float film) const -> Finished_face {
    constexpr float finest = 1.0e-7F;
    constexpr float patch_stretch = 3.0F;
    const Worked_face contact = tool.over(met.relief, at, seed, film);
    const float dent = blows.active() ? blows.depth() : 0.0F;
    const auto beaten = [&] { return struck(blows, rolled(at, tool.lay), branch(seed, 8U), tool.lay.angle); };
    const Tooled_relief dents = dent > 0.0F ? beaten() : Tooled_relief{};
    const Dual<2> landing = dent > 0.0F ? loaded(contact.relief.standing(blows.size), metal::max(dent, finest)) * tool.share : Dual<2>();
    const float beaten_area = dent > 0.0F ? landing.value * shading::removed_share(blows.share * blows.crowding()) : 0.0F;
    const bool marking = tool.cut.feed > 0.0F || tool.grit.active() || dent == 0.0F;
    const float area = metal::max(marking ? contact.area : 0.0F, beaten_area);

    const auto mottled = [&] {
        const material_strands grooves = tool.grit.grooves;
        const float stretch = metal::mix(1.0F, patch_stretch, tool.grit.alignment() * metal::abs(metal::cos(grooves.crossing)));
        const Dual<2> patches = undulating(straight_guide(at, tool.lay.angle + grooves.orientation), mottle_size, stretch, branch(seed, 16U)) * mottle;
        return metal::saturate(roughness * metal::exp2(patches.value + 2.0F * M_LN2_F * patches.variance));
    };
    const float smooth = mottle > 0.0F && mottle_size > 0.0F ? mottled() : roughness;
    const float bared = met.grain * etch;
    const float trapped = metal::saturate(safe_div(contact.pressed.value * contact.grooved, area));
    const float3 spread = contact.spread + dents.spread * (landing.value * landing.value);
    const float intact = contact.intact * (dent > film ? 1.0F - beaten_area : 1.0F);
    const auto tooled = with<&metal_surface_properties::conductor,
        &metal_surface_properties::roughness,
        &metal_surface_properties::anisotropy,
        &metal_surface_properties::conductor_weight,
        &metal_surface_properties::film_weight>(met.surface,
        float4(metal::powr(metal::max(met.metal, 0.0F), 1.0F + rebound * trapped), met.surface.conductor.a),
        smooth,
        float2(0.0F),
        met.clean * (met.surface.conductor.a > 0.0F ? 1.0F - loss * trapped : 1.0F),
        met.surface.film_weight * metal::saturate(1.0F - safe_div(1.0F - intact, area)));
    const auto finished = hazed(roughened(tooled, spread * safe_div(1.0F, area) + even_spread(at, bared * bared), at), haze, haze_spread);
    const float raised = blows.slope < 0.0F ? dent * tool.share : 0.0F;
    return {
        .surface = phase_mixed(met.surface, finished, area),
        .relief = dent > 0.0F ? contact.relief.marked(contact.relief.height + dents.height * landing, 0.0F, raised, dent * tool.share, blows.size) : contact.relief,
        .metal = met.metal,
        .clean = met.clean,
        .grain = met.grain,
        .open = metal::mix(met.open, etch, area),
        .intact = met.intact * intact,
        .untouched = met.untouched * (1.0F - area),
        .facets = metal::mix(met.facets, dent > 0.0F ? blows.share * blows.narrowing() / (M_PI_4_F * blows.size * blows.size) : 0.0F, area),
        .facet_roughness = metal::mix(met.facet_roughness, smooth, area)
    };
}

[[gnu::always_inline]] inline auto material_pass::through(const Surface_state coated, const Surface_state ground, const float thickness, const uint seed) const -> Surface_state {
    const Finished_face made = over(Finished_face{.surface = ground.surface, .metal = ground.surface.conductor.rgb, .clean = ground.surface.conductor_weight}, coated.stock, seed, thickness);
    const float dulled = 1.0F - made.untouched;
    const float opened = 1.0F - made.intact;
    const auto rubbed = with<&metal_surface_properties::roughness, &metal_surface_properties::coat_roughness>(coated.surface,
        metal::mix(coated.surface.roughness, metal::max(coated.surface.roughness, roughness), dulled),
        metal::mix(coated.surface.coat_roughness, metal::max(coated.surface.coat_roughness, roughness), dulled));
    return coated.with<&Surface_state::surface, &Surface_state::oxide>(rubbed, metal::mix(coated.oxide, ground.oxide, opened))
        .replaced(made.surface, opened, ground.constituent)
        .raised(made.relief.height);
}

// --- [FINISH]

inline auto material_finish::swell(const Surface_location at) const -> Dual<2> {
    const Strand_guide straight = straight_guide(at, passes[0].tool.lay.angle);
    return unrolled<0, material_undulation_count>(Dual<2>(0.0F), [&](const int index, const Dual<2> sum) { return sum + undulating(straight, undulations[index], branch(seed, 1U + uint(index))); });
}

[[gnu::always_inline]] inline auto material_finish::worked(const Surface_state held, const Dual<2> waves, const float grain) const -> Worked_metal {
    const Surface_location at = held.stock;
    const float film = held.surface.film_thickness * 1.0e-6F;
    const auto flashed = [&]() -> Worked_relief {
        const Strand_guide line = straight_guide(at, parting.angle);
        const Dual<2> across = line.across - parting.offset + undulating(Strand_guide{line.across, line.along, false}, parting.waver, branch(seed, 5U));
        const Dual<2> flash = Crease_profile{.width = 0.5F * parting.width, .repeat = parting.spacing}(across)*parting.height;
        return {flash.without_unresolved_variance(), parting.height, parting.height, parting.width};
    };
    const Finished_face stock{
        .surface = held.surface,
        .relief = parting.width * parting.height > 0.0F ? flashed() : Worked_relief{},
        .metal = held.surface.conductor.rgb,
        .clean = held.surface.conductor_weight,
        .grain = grain,
        .open = 1.0F,
        .facets = held.glint_density,
        .facet_roughness = held.glint_roughness
    };
    const Finished_face made = fold(Steps<material_finish_passes>(), stock, [&](const uint index, const Finished_face met) -> Finished_face {
        return passes[index].tool.share > 0.0F ? passes[index].over(met, at, branch(seed, 24U + index), film) : met;
    });
    const float removed = held.surface.conductor.a > 0.0F ? (1.0F - made.intact) * metal::min(held.oxide, 1.0F - held.surface.conductor.a) : 0.0F;
    const auto surface = with<&metal_surface_properties::conductor>(made.surface, float4(made.surface.conductor.rgb, held.surface.conductor.a + removed));
    const auto state =
        held.with<&Surface_state::surface, &Surface_state::oxide, &Surface_state::glint_density, &Surface_state::glint_roughness>(surface, held.oxide - removed, made.facets, made.facet_roughness);
    return {state.raised(waves + made.relief.height), made.relief.height - made.relief.crest, made.open};
}

inline auto material_finish::operator()(const Surface_state held) const -> Surface_state {
    const float grain = held.surface.roughness * held.surface.roughness * held.surface.conductor.a;
    return worked(held, swell(held.stock), grain).state;
}

#endif
