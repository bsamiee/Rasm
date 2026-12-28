#pragma once

#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/materials/structure/solids.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 1.0F) SUBJECT(form) material_snow {
    material_matrix snow MEANING("Face of its grains with the specks of dirt on it, white where the snow is clean. Dark ground under thin snow adds to the water in its pores");
    material_roughness swell MEANING("Rise and fall of its face as it came to lie, before crests, feet and thaw") PER_SURFACE;
    material_constituent ice MEANING("Ice inside the grains, whose faces scatter light by themselves");
    field_response density PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Share of its volume that is ice, by the years since it fell. 1 for a clear glaze of rain or sun")
        FOLLOWS(parameter_unit_year, 0.0F, 100.0F);
    field_response radius PARAMETER(parameter_unit_meter, 0.00001F, 0.01F, "Radius of the spheres of ice with as much surface as its grains, by those years")
        FOLLOWS(parameter_unit_year, 0.0F, 100.0F);
    float fall PARAMETER(parameter_unit_meter, 0.0F, 20.0F, "Depth of the snow as it fell on open, level ground, or of a crust laid over softer snow") USUAL(0.001F, 0.6F);
    float age PARAMETER(parameter_unit_year, 0.0F, 100.0F, "Years since it fell, 0.003 for a day") USUAL(0.0F, 0.3F);
    float leveling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the relief beneath narrower than twice its depth that it fills, 0 for a crust that follows it") USUAL(0.6F, 0.95F);
    float drifting PARAMETER(parameter_unit_one, 0.0F, 10.0F, "How far wind moved it from slopes that face the wind to those behind them") USUAL(0.0F, 2.0F);
    float wind PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Way that wind blew");
    float shelter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the fall that whatever stands over the ground kept off it");
    float repose PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Steepest slope it lies on, 0 for any") USUAL(0.8F, 1.2F);
    float hoar PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Size of the crystals a clear night grew on its face, 0 for none") USUAL(0.001F, 0.012F);
    packed_float3 dirt PARAMETER(parameter_unit_per_meter, 0.0F, 10000.0F, "Light that soot, dust and soil in the fresh snow absorb per channel, gathering at the face as it melts") USUAL(0.0F, 30.0F);
    STAGE
} material_snow;

typedef struct ROLE(wear, 1.0F) SUBJECT(age) material_thaw {
    material_figure cups MEANING("Bowls sun and wind melted deeper than the face around them, meeting in ridges");
    float melt PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Depth of water that ran out of dry, loose snow, so thin snow bares its ground first") USUAL(0.0F, 0.05F);
    float ripening PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Further share of that depth where water already fills the pores") USUAL(0.0F, 4.0F);
    float holding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far thaw needs the air in the snow, what feet and wheels packed outlasting the rest at 1. A leaf or grit on it comes down with it");
    uint32_t seed SEED("Draw of the bowls");
    WEAR
} material_thaw;

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float thinnest_snow MEANING("Meters of snow too thin to tell from none") = 3.0e-4F;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SNOW]

static inline auto snow_shows(const thread Surface_state& held) -> bool {
    constexpr float index = 1.31F;
    constexpr float alike = 0.01F;
    return metal::abs(held.surface.ior - index) < alike;
}

MEANING("Meters of snow and of what fell on it over the firm ground, up to a height its face stood at") static inline auto snowed_under(const thread Surface_state& held, const Dual<2>& top)
    -> Dual<2> {
    const auto stacked = [&] { return max(top - held.bed, 0.0F).without_unresolved_variance(); };
    return held.surroundings.loose.value > 0.0F && metal::isfinite(held.bed.value) ? stacked() : Dual<2>();
}

MEANING("Meters a leaf or a grain of grit stands over the snow beneath it, as much as it took off the depth that lies loose") static inline auto lying_on_snow(
    const thread Surface_state& held, const Dual<2>& stack) -> Dual<2> {
    return snow_shows(held) ? Dual<2>() : max((stack - held.surroundings.loose) * 0.5F, 0.0F);
}

[[gnu::always_inline]] inline auto material_snow::operator()(const Surface_state ground) const -> Surface_state {
    constexpr float asymmetry = 0.89F;
    constexpr float shadow = 1.5F;
    constexpr float seam = 0.002F;
    constexpr float sunlit = 0.08F;
    constexpr float finest = 0.001F;
    constexpr float dirtiest = 16.0F;
    constexpr float faceted = 1.2e-6F;
    constexpr float grown = 0.25F;
    constexpr float narrow = 0.125F;
    const auto& around = ground.surroundings;
    const float settled = density(age).x;
    const float grain = radius(age).x;
    const material_constituent grains = ice.solved();
    const Dual<2> older = snowed_under(ground, ground.coat);
    const Dual<2> firm = older.value > 0.0F ? ground.bed : ground.coat;
    const bool evened = around.spanned > 0.0F;
    const Dual<2> level = evened ? around.level.field() : ground.site.footprint() < narrow * fall ? older : ground.coat.without_unresolved_variance();

    const float2 slope = evened ? metric_relief(ground.site, level).slope : ground.shape(fall).slope;
    const float3 climb = surface_axes(ground.site) * float3(slope, 0.0F);
    const float lee = metal::exp(-drifting * metal::dot(climb.xy, bearing(wind)));
    const float resting = repose > 0.0F ? 1.0F - metal::smoothstep(0.8F * metal::tan(repose), metal::tan(repose), metal::length(slope)) : 1.0F;
    const float open = metal::mix(1.0F, around.visibility.value * ground.local_visibility, shelter);
    const float lying = safe_div(fall * density(0.0F).x * lee * resting * open, settled);
    const auto laid = [&] {
        const Dual<2> depth = max(lying + swell(ground.site, branch(snow.seed, 3U)), finest * lying);
        const Dual<2> beneath = (ground.coat - level) / depth;
        const float bend = metal::precise::tanh(beneath.value);
        const float rate = 1.0F - bend * bend;
        return depth * (1.0F - leveling * beneath.mapped(bend, rate, -2.0F * bend * rate));
    };
    const Dual<2> thickness = lying > 0.0F ? laid() : Dual<2>();
    const Dual<2> left = thickness - max(around.worn, 0.0F);
    const Dual<2> loose = older + thickness;
    const Surface_state host =
        ground.with<&Surface_state::surroundings, &Surface_state::bed>(with<&Surface_surroundings::loose, &Surface_surroundings::matter>(around, loose, float3(snow.body.solved().color)), firm);

    const auto covering = [&] {
        const Surface_state bare =
            ground.with<&Surface_state::height, &Surface_state::coat, &Surface_state::recess, &Surface_state::moisture, &Surface_state::wear, &Surface_state::pieces, &Surface_state::age>(
                Dual<2>(), Dual<2>(), older.value > 0.0F ? ground.recess : Dual<2>(), Dual<2>(), 0.0F, Surface_pieces{}, age);
        const Surface_state face = snow.formed(bare).surface();
        const Dual<2> standing = left + face.height;
        const float edge = metal::min(seam, 0.5F * thickness.value);
        const float gathered = metal::clamp(thickness.value / metal::max(standing.value, finest), 1.0F, dirtiest);
        const float3 absorption = float3(grains.absorption) * settled + float3(dirt) * gathered;
        const float boundaries = shadow * settled / grain;
        const float3 inclusions = float3(grains.scattering) * settled;
        const float inside = metal::dot(inclusions, float3(1.0F / 3.0F));
        const float forward = metal::mix(asymmetry, grains.asymmetry, safe_div(inside, inside + boundaries));
        const float depth = metal::max(standing.value, 0.0F);
        const material_constituent pack = grains.attenuating(absorption, inclusions + boundaries, forward).solved();
        const auto body = pack.filling(face.surface, depth);
        const auto lit = with<&metal_surface_properties::transmission>(recolored(body, pack.over(surface_color(ground.surface), depth) * face.surface.base.rgb), float4(body.transmission.rgb, 0.0F));
        const auto beneath = with<&metal_surface_properties::roughness, &metal_surface_properties::ior, &metal_surface_properties::haze>(ground.surface, lit.roughness, lit.ior, lit.haze);
        const float crystal = metal::max(0.5F * hoar, grain);
        const float facets = hoar > 0.0F ? grown : metal::saturate(faceted / grain);
        const float warmed = (1.0F - luminance(surface_color(ground.surface))) * metal::exp(-thickness.value / sunlit);
        const auto seen = phase_mixed(phase_mixed(lit, face.surface, facets), beneath, body.transmission.a);
        const auto flakes = shading::Flakes::of(facets / (M_PI_F * crystal * crystal), metal::mix(0.05F, 0.4F, snow.moisture));
        const Surface_state pored = face.with<&Surface_state::pores, &Surface_state::pore_depth, &Surface_state::moisture, &Surface_state::flakes>(
            (older * ground.pores + thickness * (1.0F - settled)) / loose, loose, (older * ground.moisture.field() + thickness * metal::saturate(snow.moisture * (1.0F + warmed))) / loose, flakes);
        const Surface_state skin = pored.with<&Surface_state::surface, &Surface_state::surroundings, &Surface_state::bed, &Surface_state::height, &Surface_state::coat>(
            seen, host.surroundings, firm, firm + face.height, added(ground.coat, thickness, -1.0F) + face.height);
        return standing.value > thinnest_snow ? covered(host, skin, shape_coverage(0.5F * edge - standing, edge)) : host;
    };
    return thickness.value <= 0.0F || settled * grain <= 0.0F ? ground : left.value > -snow.crest() ? covering() : host;
}

// --- [THAW]

inline auto material_thaw::lost(const Surface_state held) const -> Dual<2> {
    constexpr float lightest = 0.01F;
    constexpr float covered_pores = 0.75F;
    const Dual<2> stack = snowed_under(held, held.coat);
    const Dual<2> cover = lying_on_snow(held, stack);
    const bool shown = snow_shows(held);
    const auto melted = [&] {
        const Dual<2> pores = shown ? held.pores : Dual<2>(covered_pores);
        const Dual<2> bowls = metal::all(float2(cups.pitch) > 0.0F) ? max(-cups(held.site, seed), 0.0F) : Dual<2>();
        const Dual<2> water = (1.0F + held.moisture.field() * ripening) * mix(Dual<2>(1.0F), pores, holding) * melt;
        const Dual<2> gone = min(water / max(1.0F - pores, lightest) + bowls, stack - cover - finest_relief);
        return gone.value > 0.0F ? gone * (1.0F + (shown ? held.recess / stack : Dual<2>())) + cover : Dual<2>();
    };
    return stack.value > cover.value ? melted() : Dual<2>();
}

inline auto material_thaw::operator()(const Surface_state held, const Dual<2> taken) const -> Surface_state {
    const Dual<2> stack = snowed_under(held, held.coat + taken);
    const auto sunk = [&] {
        const Dual<2> cover = lying_on_snow(held, stack);
        const Dual<2> pressed = snow_shows(held) ? held.recess : Dual<2>();
        const Dual<2> fallen = stack + pressed;
        const Dual<2> share = max(1.0F - taken / fallen, 0.0F);
        const Dual<2> kept = stack * share;
        const bool lies = kept.value > thinnest_snow;
        const Dual<2> rise = (lies ? taken * pressed / fallen + cover : held.bed + cover - held.coat).without_unresolved_variance();
        return held.with<&Surface_state::surroundings, &Surface_state::bed, &Surface_state::height, &Surface_state::coat, &Surface_state::recess>(
            with<&Surface_surroundings::loose>(held.surroundings, lies ? kept : Dual<2>()),
            lies ? held.bed : Dual<2>(-INFINITY),
            lies && snow_shows(held) ? held.bed : held.height + rise,
            held.coat + rise,
            held.recess - pressed * (1.0F - share));
    };
    return taken.value > 0.0F && stack.value > 0.0F ? sunk() : held;
}

#endif
