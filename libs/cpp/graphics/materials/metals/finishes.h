#pragma once

#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/tool_marks.h"
#include "graphics/shading/fields/rows.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.1F) material_metal_finish {
    material_waviness_rows waves MEANING("Waves the rolls, the mold or the mop left, which every later tool follows");
    material_tool_marks tool;
    material_marks_rows dents MEANING("Hammer, shot, grit, sand grains and gas pores, struck once the tool has cut");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness inside the finest mark") USUAL(0.03F, 0.6F);
    float mottle PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Halvings and doublings of that roughness between patches") USUAL(0.0F, 0.3F);
    float mottle_size PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance between patches across the lay, up to 3 times that along a single direction of work") USUAL(0.005F, 0.1F);
    float haze PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light a wider lobe scatters");
    float haze_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of that lobe between the roughness and 1");
    float loss PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Fraction of the clean metal's reflected light lost in the grooves, 0 for a bright finish") USUAL(0.0F, 0.4F);
    float rebound PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Times light strikes the metal again among the grooves before it leaves, each deepening the color as gold, copper and titanium show")
        USUAL(0.0F, 0.8F);
    float etch PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the grain relief the pass leaves open, 0 smearing the grains under");
    uint32_t seed SEED("Draw of the pass");
#ifdef __METAL_VERSION__
    auto over(const struct Finished_face met, const struct Surface_location at, const float film, const Pattern_period period) const -> struct Finished_face;
    auto through(const struct Surface_state coated, const struct Surface_state ground, const float thickness) const -> struct Surface_state;

    auto spacings() const -> metal::array<Pattern_steps, 1> { return {{tool.steps()}}; }
#endif
    WEAR
} material_metal_finish;

ROWS(material_metal_finish);

typedef struct ROLE(finish, 0.1F) material_parting_line {
    material_waviness waver MEANING("Stray of the line, its waves measured along it");
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the flash at its foot, 0 for none") USUAL(0.001F, 0.006F);
    float height PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Height of the flash where the halves of a mold met") USUAL(0.0002F, 0.002F);
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance from one line to the next, 0 for a single one");
    float offset PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Distance of the line from the middle of the piece") USUAL(-0.5F, 0.5F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the line runs in");
    uint32_t seed SEED("Draw of the stray");
#ifdef __METAL_VERSION__
    auto rise() const -> float { return width > 0.0F ? height : 0.0F; }

    auto flash(const struct Surface_location at, const Pattern_period period) const -> Dual<2>;

    auto over(const struct Worked_relief met, const Dual<2> standing) const -> struct Worked_relief;

    auto spacings() const -> metal::array<Pattern_steps, 1> { return {{Pattern_steps{float2(rise() > 0.0F ? pitch : 0.0F, 0.0F), float2(0.0F), direction + M_PI_2_F}}}; }
#endif
    STAGE
} material_parting_line;

typedef struct ROLE(finish, 0.1F) material_finish {
    material_parting_line parting MEANING("Flash of a casting, standing above its skin until a pass grinds it back");
    material_metal_finish_rows passes MEANING("Tools in the order they were used, each cutting through the marks before it");
#ifdef __METAL_VERSION__
    auto worked(const struct Surface_state held, const float grain = 0.0F) const -> struct Worked_metal;
#endif
    STAGE
} material_finish;

#ifdef __METAL_VERSION__

struct Finished_face {
    metal_surface_properties surface;
    Worked_relief relief MEANING("Face the tools met and left, over the ground earlier marks were cut into"){};
    Dual<2> form MEANING("Meters the waves raise the face") = 0.0F;
    float3 metal MEANING("Color of the bare metal, linear Rec.709") = 1.0F;
    Band_spectrum bare MEANING("Reflectance of the bare metal in 8 bands"){};
    Band_spectrum conductor MEANING("That reflectance as the tools left it"){};
    float clean MEANING("Share of its light the bare metal returns") = 1.0F;
    float grain MEANING("Facets the face showed before the first pass, as roughness squared") = 0.0F;
    float open MEANING("Share of the grain relief left open") = 1.0F;
    Dual<2> taken MEANING("Meters the tools took off, dents left out, as they push metal down and take none") = 0.0F;
    float intact MEANING("Share of the film left") = 1.0F;
    float untouched MEANING("Share of the face no tool reached") = 1.0F;
    float facets MEANING("Dents that can flash, per square meter") = 0.0F;
    float facet_roughness = 0.0F;

    static auto of(const Surface_state held, const float grain) -> Finished_face {
        return {
            .surface = held.surface,
            .relief = Worked_relief::found(held),
            .metal = held.surface.conductor.rgb,
            .bare = held.conductor,
            .conductor = held.conductor,
            .clean = held.surface.conductor_weight,
            .grain = grain,
            .facets = held.glint_density,
            .facet_roughness = held.glint_roughness
        };
    }

    auto applied(const Surface_state held, const Dual<2> lowered = Dual<2>()) const -> Surface_state {
        const float removed = held.surface.conductor.a > 0.0F ? (1.0F - intact) * metal::min(held.oxide, 1.0F - held.surface.conductor.a) : 0.0F;
        const auto shown = with<&metal_surface_properties::conductor>(surface, float4(surface.conductor.rgb, held.surface.conductor.a + removed));
        const Dual<2> moved = (form + relief.height + held.recess + lowered).without_unresolved_variance();
        const float hidden = metal::max(form.variance + relief.height.variance - held.recess.variance, 0.0F);
        return relief.left(held)
            .with<&Surface_state::surface, &Surface_state::conductor, &Surface_state::oxide, &Surface_state::taken, &Surface_state::glint_density, &Surface_state::glint_roughness>(
                shown, conductor, held.oxide - removed, held.taken + taken.value - lowered.value, facets, facet_roughness)
            .raised(with<&Dual<2>::variance, &Dual<2>::slope_covariance>(moved, hidden, form.slope_covariance));
    }
};

struct Worked_metal {
    Surface_state state;
    float open MEANING("Share of the grain relief left open");
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PASS]

[[gnu::always_inline]] inline auto material_metal_finish::over(const Finished_face met, const Surface_location at, const float film, const Pattern_period period) const -> Finished_face {
    struct Striking {
        float depth = 0.0F;
        float size = 0.0F;
        float raised = 0.0F;
        float facets = 0.0F;
    };

    constexpr float finest = 1.0e-7F;
    constexpr float patch_stretch = 3.0F;
    const Worked_face contact = tool.over(met.relief, at, seed, film, 1.0F, period);
    const Striking blows = fold(Steps<material_mark_causes>(dents.count), Striking{}, [&](const uint index, const Striking held) -> Striking {
        const device material_marks& cause = dents.first[index];
        const float narrowing = metal::exp2(cause.stretch);
        const float deep = metal::abs(cause.depth) * cause.size / narrowing;
        return {
            metal::max(held.depth, deep),
            deep > held.depth ? cause.size : held.size,
            metal::max(held.raised, cause.depth < 0.0F ? deep : 0.0F),
            held.facets + cause.share * narrowing / (M_PI_4_F * cause.size * cause.size)
        };
    });
    const bool striking = blows.depth > 0.0F;
    const Impression struck = striking ? landed(dents, rolled(at, tool.lay), tool.lay.direction) : Impression{};
    const Dual<2> covered(tool.share, float2(0.0F), metal::float2x2(0.0F), tool.share * (1.0F - tool.share));
    const Dual<2> landing = striking ? loaded(contact.relief.standing(blows.size), metal::max(blows.depth, finest)) * covered : Dual<2>();
    const float beaten = landing.value * struck.pressed.value;
    const bool marking = tool.cut.feed > 0.0F || tool.grit.active() || !striking;
    const float area = metal::max(marking ? contact.area : 0.0F, beaten);
    const float trapped = metal::saturate(safe_div(contact.pressed.value * contact.grooved, area));
    const float intact = contact.intact * (blows.depth > film ? 1.0F - beaten : 1.0F);

    const auto mottled = [&] {
        const float stretch = metal::mix(1.0F, patch_stretch, tool.grit.alignment() * metal::abs(metal::cos(tool.grit.grooves.crossing)));
        const Dual<2> patches = undulating(at, tool.lay.direction + tool.grit.grooves.orientation, mottle_size, stretch, branch(seed, 16U), period) * mottle;
        return metal::saturate(roughness * metal::exp2(patches.value + 2.0F * M_LN2_F * patches.variance));
    };
    const float smooth = mottle > 0.0F && mottle_size > 0.0F ? mottled() : roughness;
    const float bared = met.grain * etch;
    const float uncoated = 1.0F - met.surface.coat.a;
    const float deepening = 1.0F + rebound * trapped * uncoated;
    const Dual<2> relief = contact.relief.height + struck.rise * landing;
    const auto tooled = with<&metal_surface_properties::conductor,
        &metal_surface_properties::roughness,
        &metal_surface_properties::coat_roughness,
        &metal_surface_properties::anisotropy,
        &metal_surface_properties::conductor_weight,
        &metal_surface_properties::film_weight>(met.surface,
        float4(metal::powr(metal::max(met.metal, 0.0F), deepening), met.surface.conductor.a),
        mixed_roughness(met.surface.roughness, smooth, uncoated),
        smooth,
        float2(0.0F),
        met.clean * (met.surface.conductor.a > 0.0F ? 1.0F - loss * trapped * uncoated : 1.0F),
        met.surface.film_weight * metal::saturate(1.0F - safe_div(1.0F - intact, area)));
    const auto finished = hazed(widened(tooled, hidden(relief.slope_covariance * safe_div(1.0F, area)) + at.hidden(bared * bared), at), haze, haze_spread);
    const Dual<2> bare(relief.value, relief.slope, relief.curvature, relief.variance);
    return {
        .surface = phase_mixed(met.surface, finished, area),
        .relief = contact.relief.marked(bare, 0.0F, blows.raised * tool.share, blows.depth * tool.share, blows.size),
        .form = fold(Steps<field_rows_limit>(waves.count),
            met.form,
            [&](const uint index, const Dual<2> sum) { return sum + undulating(at, tool.lay.direction, waves.first[index], branch(seed, 32U + index), period); }),
        .metal = met.metal,
        .bare = met.bare,
        .conductor = mix(met.conductor, met.bare.mapped([&](const float4 band) { return metal::powr(band, deepening); }), area),
        .clean = met.clean,
        .grain = met.grain,
        .open = metal::mix(met.open, etch, area),
        .taken = met.taken + (met.relief.height - contact.relief.height).without_unresolved_variance(),
        .intact = met.intact * intact,
        .untouched = met.untouched * (1.0F - area),
        .facets = metal::mix(met.facets, blows.facets, area),
        .facet_roughness = metal::mix(met.facet_roughness, smooth, area)
    };
}

inline auto material_metal_finish::lost(const Surface_state held) const -> Dual<2> {
    const auto cut = [&] {
        const Worked_relief met = Worked_relief::found(held);
        return max(met.height - tool.over(met, held.stock, seed, 0.0F, 1.0F, held.period).relief.height, 0.0F).without_unresolved_variance();
    };
    return tool.share > 0.0F ? cut() : Dual<2>();
}

inline auto material_metal_finish::operator()(const Surface_state held, const Dual<2> taken) const -> Surface_state {
    const float grain = held.surface.roughness * held.surface.roughness * held.surface.conductor.a;
    return tool.share > 0.0F ? over(Finished_face::of(held, grain), held.stock, held.surface.film_thickness * 1.0e-6F, held.period).applied(held, taken) : held;
}

[[gnu::always_inline]] inline auto material_metal_finish::through(const Surface_state coated, const Surface_state ground, const float thickness) const -> Surface_state {
    const Finished_face made = over(Finished_face::of(ground.with<&Surface_state::recess>(Dual<2>()), 0.0F), coated.stock, thickness, coated.period);
    const float dulled = 1.0F - made.untouched;
    const float opened = 1.0F - made.intact;
    const auto dull = [&](const float held) { return mixed_roughness(held, metal::max(held, roughness), dulled); };
    const auto rubbed = with<&metal_surface_properties::roughness, &metal_surface_properties::haze_roughness, &metal_surface_properties::coat_roughness>(
        coated.surface, dull(coated.surface.roughness), dull(coated.surface.haze_roughness), dull(coated.surface.coat_roughness));
    return coated
        .with<&Surface_state::surface, &Surface_state::conductor, &Surface_state::oxide, &Surface_state::recess, &Surface_state::taken>(
            rubbed, made.conductor, metal::mix(coated.oxide, ground.oxide, opened), made.relief.crest - made.relief.height, coated.taken + made.taken.value)
        .replaced(made.surface, opened, ground.constituent)
        .raised(made.relief.height);
}

// --- [PARTING_LINE]

inline auto material_parting_line::flash(const Surface_location at, const Pattern_period period) const -> Dual<2> {
    const auto flashed = [&] {
        const Dual<2> beside = plane_axis(at, metal::transpose(Tool_frame::fitted(spacings()[0], period).stated)[0]);
        const Dual<2> across = beside - offset + undulating(at, direction + M_PI_2_F, waver, seed, period);
        return Crease_profile{.width = 0.5F * width, .repeat = pitch}(across)*height;
    };
    return rise() > 0.0F ? flashed() : Dual<2>();
}

inline auto material_parting_line::over(const Worked_relief met, const Dual<2> standing) const -> Worked_relief {
    return met.marked(met.height + standing.without_unresolved_variance(), 0.0F, rise(), rise(), width);
}

inline auto material_parting_line::operator()(const Surface_state held) const -> Surface_state {
    const Dual<2> standing = flash(held.stock, held.period);
    return over(Worked_relief::found(held), standing).left(held).raised(standing);
}

// --- [FINISH]

[[gnu::always_inline]] inline auto material_finish::worked(const Surface_state held, const float grain) const -> Worked_metal {
    const float film = held.surface.film_thickness * 1.0e-6F;
    const Finished_face met = Finished_face::of(held, grain);
    const Finished_face stock = with<&Finished_face::relief>(met, parting.over(met.relief, parting.flash(held.stock, held.period)));
    const Finished_face made = fold(Steps<field_rows_limit>(passes.count), stock, [&](const uint index, const Finished_face before) -> Finished_face {
        const material_metal_finish pass = passes.first[index];
        return pass.tool.share > 0.0F ? pass.over(before, held.stock, film, held.period) : before;
    });
    return {made.applied(held), made.open};
}

inline auto material_finish::operator()(const Surface_state held) const -> Surface_state { return worked(held, held.surface.roughness * held.surface.roughness * held.surface.conductor.a).state; }

#endif
