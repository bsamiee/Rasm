#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/materials/structure/solids.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/materials/tooling/impressions.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/flakes.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 1.0F) SUBJECT(form) material_snow {
    material_matrix snow MEANING("Face of its grains with the specks of dirt on it, white where the snow is clean. Dark ground under thin snow adds to the water in its pores");
    material_roughness swell MEANING("Rise and fall of its face as it came to lie, before crests, feet and thaw") PER_SURFACE;
    material_constituent ice MEANING("Ice inside the grains, whose faces scatter light by themselves");
    float fall PARAMETER(parameter_unit_meter, 0.0F, 20.0F, "Depth of the snow as it fell on open, level ground, or of a crust laid over softer snow") USUAL(0.001F, 0.6F);
    field_response density PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Share of its volume that is ice, by the years since it fell. 1 for a clear glaze of rain or sun")
        FOLLOWS(parameter_unit_year, 0.0F, 100.0F);
    field_response radius PARAMETER(parameter_unit_meter, 0.00001F, 0.01F, "Radius of the spheres of ice with as much surface as its grains, by those years")
        FOLLOWS(parameter_unit_year, 0.0F, 100.0F);
    float age PARAMETER(parameter_unit_year, -100.0F, 100.0F, "Years since it fell, 0.003 for a day, below 0 while it is yet to fall") USUAL(0.0F, 0.3F);
    float leveling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the relief beneath narrower than twice its depth that it fills, 0 for a crust that follows it") USUAL(0.6F, 0.95F);
    float drifting PARAMETER(parameter_unit_one, 0.0F, 10.0F, "How far wind moved it from slopes that face the wind to those behind them") USUAL(0.0F, 2.0F);
    float wind PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Way that wind blew");
    float shelter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the fall that whatever stands over the ground kept off it");
    float repose PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Steepest slope it lies on, 0 for any") USUAL(0.8F, 1.2F);
    packed_float3 up PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Direction that was up as it fell, out of the face for level ground, 0 for the way the object stands");
    float hoar PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Size of the crystals a clear night grew on its face, 0 for none") USUAL(0.001F, 0.012F);
    packed_float3 dirt PARAMETER(parameter_unit_per_meter, 0.0F, 10000.0F, "Light that soot, dust and soil in the fresh snow absorb per channel, gathering at the face as it melts") USUAL(0.0F, 30.0F);
    float freezing PARAMETER(parameter_unit_one,
        0.0F,
        1.0F,
        "Share of it that frost makes of water already there, a crust no thicker than the wet snow it forms in and clear ice alone on wet ground, none where all is dry. 0 for what falls on "
        "everything");
#ifdef __METAL_VERSION__
    MEANING("Meters of relief it wants evened out under it") auto spanned() const -> float { return leveling > 0.0F ? 2.0F * fall : 0.0F; }
#endif
    STAGE
} material_snow;

typedef struct ROLE(wear, 1.0F) SUBJECT(age) material_thaw {
    material_figure cups MEANING("Bowls sun and wind melted deeper than the face around them, meeting in ridges");
    float melt PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Depth of water that ran out of dry, loose snow, so thin snow bares its ground first") USUAL(0.0F, 0.05F);
    float ripening PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Further share of that depth where water already fills the pores") USUAL(0.0F, 4.0F);
    float holding PARAMETER(parameter_unit_one,
        0.0F,
        1.0F,
        "How far thaw needs the air in the snow, what feet and wheels packed outlasting the rest and clear ice never thawing at 1. A leaf or grit on it or in it comes down with it");
    float wetness PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Share of its water still there: 1 while the pores of what it bared are full and the snow it left holds all it can, 0 once that dried or ran off");
    float hollow PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Depth the ground lies here below the ground around it, above it under 0") USUAL(-0.1F, 0.1F);
    float gathering PARAMETER(parameter_unit_meter,
        0.0F,
        10.0F,
        "Depth of such a hollow in which water that ran there from higher ground fills the pores of all its snow, so that it lies bare before a crest whose snow is thinner. 0 where the ground drains")
        USUAL(0.0F, 0.1F);
    uint32_t seed SEED("Draw of the bowls");
    WEAR
} material_thaw;

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float clinging_water MEANING("Share of the volume of melting snow that is water its grains hold against its weight") = 0.045F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Uneven_depth {
    struct Left {
        Dual<2> mean MEANING("Mean depth left, 0 in bare places");
        float share MEANING("Part of the texel it still lies on") = 0.0F;
    };

    Dual<2> middle MEANING("Depth halfway from the shallowest place to the deepest, the mean where snow lies everywhere");
    float span MEANING("Meters from the shallowest place to the deepest, every depth between them as common. A depth below 0 is a bare place");

    MEANING("Depths of a fall, which lies everywhere, once later thaws narrowed them") static auto of(const Dual<2> depth, const float variance, const float blend = 0.0F, const float narrowed = 1.0F)
        -> Uneven_depth {
        return {depth, narrowed * metal::min(metal::sqrt(metal::length_squared(depth.slope) + 12.0F * variance + blend * blend), 2.0F * metal::max(depth.value, 0.0F))};
    }

    MEANING("Depths of snow that lies on that share of a texel, by its mean depth over the whole of it") static auto met(const Dual<2> depth, const float variance, const float share) -> Uneven_depth {
        const auto bared = [&]() -> Uneven_depth {
            const float deepest = 2.0F * depth.value / share;
            const float whole = deepest / share;
            return {depth.mapped(deepest - 0.5F * whole, 1.0F / share), whole};
        };
        return share > 0.0F && share < 1.0F ? bared() : of(depth, variance);
    }

    MEANING("Mean depth left once that much is gone wherever so much lay") auto after(const Dual<2> gone) const -> Dual<2> {
        const Dual<2> lower = middle - gone;
        const float deepest = lower.value + 0.5F * span;
        const float share = safe_div(deepest, span);
        return deepest <= 0.0F ? Dual<2>() : deepest < span ? lower.mapped(0.5F * deepest * share, share, 1.0F / span) : lower;
    }

    MEANING("What is left where more goes from some depths than from others. The loss is told by the distance from the middle, and runs straight from one turn to the next") template <typename Gone>
    [[gnu::always_inline]] auto thawed(const float2 turns, const Gone gone) const -> Left {
        const float farthest = 0.5F * span;
        const metal::array<float, 4> edges{{-farthest, metal::clamp(turns.x, -farthest, farthest), metal::clamp(turns.y, -farthest, farthest), farthest}};
        const auto kept = [&](const uint edge) __attribute__((always_inline)) { return (middle + edges[edge] - gone(edges[edge])).without_unresolved_variance(); };
        return fold(Steps<3U>(), Left{}, [&](const uint part, const Left held) __attribute__((always_inline)) -> Left {
            const Dual<2> one = kept(part);
            const Dual<2> other = kept(part + 1U);
            const Dual<2> low = min(one, other);
            const Dual<2> high = max(one, other);
            const float width = safe_div(edges[part + 1U] - edges[part], span, float(part == 0U));
            const auto crossing = [&]() -> Left {
                const Dual<2> lies = high / (high - low);
                return {0.5F * high * lies, lies.value};
            };
            const auto lain = [&]() -> Left { return low.value < 0.0F ? crossing() : Left{0.5F * (low + high), 1.0F}; };
            const Left own = high.value > 0.0F ? lain() : Left{};
            return {held.mean + own.mean * width, held.share + own.share * width};
        });
    }

    MEANING("Span of the depths left over this one, which gives back both the share that lies and its mean depth") auto narrowing(const Left left) const -> float {
        constexpr float whole = 1.0F - 0x1p-16F;
        const float mean = metal::max(left.mean.value, 0.0F);
        return safe_div(left.share < whole ? safe_div(2.0F * mean, left.share * left.share, span) : metal::min(span, 2.0F * mean), span, 1.0F);
    }

    MEANING("Share of the texel it still lies on where that mean depth is left") auto lying(const Dual<2> left) const -> Dual<2> {
        return left.value <= 0.0F ? Dual<2>() : 2.0F * left.value < span ? sqrt(left * (2.0F / span)) : Dual<2>(1.0F);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SNOW]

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
    constexpr float airtight = 0.9F;
    const auto& around = ground.surroundings;
    const float settled = density(age).x;
    const float grain = radius(age).x;
    const material_constituent grains = ice.solved();
    const Snowpack older = Snowpack::of(ground, ground.coat);
    const bool snowed = older.depth.value > 0.0F;
    const Dual<2> firm = snowed ? ground.bed : ground.coat;
    const bool evened = around.spanned > 0.0F;
    const Dual<2> level = around.level.field();

    const float2 slope = evened ? metric_relief(ground.site, level).slope : ground.shape(fall).slope;
    const float3 above = metal::any(float3(up) != 0.0F) ? safe_normalize(float3(up)) : ground.upright()[1];
    const float3 normal = slope_normal(slope);
    const float upward = metal::max(metal::dot(normal, above), FLT_EPSILON);
    const float steepness = metal::sqrt(metal::max(1.0F - upward * upward, 0.0F)) / upward;
    const float3 climb = surface_axes(ground.site) * float3(-normal.xy, 0.0F);
    const float lee = metal::exp(-drifting * metal::dot(climb.xy, bearing(wind)));
    const float resting = repose > 0.0F && repose < M_PI_2_F ? 1.0F - metal::smoothstep(0.8F, 1.0F, steepness / metal::tan(repose)) : 1.0F;
    const float open = metal::mix(1.0F, ground.sky_visibility().value, shelter);
    const float landed = age < 0.0F ? 0.0F : safe_div(fall * density(0.0F).x * metal::saturate(above.z) * lee * resting * open, settled);
    const float soaked = metal::saturate(ground.moisture.value * metal::max(ground.pores.value / clinging_water, 1.0F));
    const float lying = metal::mix(landed, soaked * (settled < airtight ? metal::min(landed, older.depth.value) : landed), freezing);
    const auto laid = [&] {
        const Dual<2> depth = max(lying + swell(ground.site, branch(snow.seed, 3U)), finest * lying);
        const float resolved = frequency_clamp(ground.site.footprint() / (narrow * fall));
        const Dual<2> relief = evened ? ground.coat - level : mix(ground.coat - ground.coat.without_unresolved_variance(), firm, resolved);
        const Dual<2> beneath = relief / depth;
        const float bend = metal::precise::tanh(beneath.value);
        const float rate = 1.0F - bend * bend;
        return depth * (1.0F - leveling * beneath.mapped(bend, rate, -2.0F * bend * rate));
    };
    const Dual<2> thickness = lying > 0.0F ? laid() : Dual<2>();
    const Dual<2> left = thickness - max(around.worn, 0.0F);
    const Dual<2> whole = older.depth + thickness;
    const Dual<2> mass = older.ice * older.depth + thickness * settled;
    const Dual<2> fallen = safe_div(mass, whole + older.pressed);
    const Surface_state host =
        ground.with<&Surface_state::surroundings, &Surface_state::bed, &Surface_state::ice, &Surface_state::overburden>(with<&Surface_surroundings::loose>(around, around.loose + thickness),
            firm,
            snowed && ground.ice.value > 0.0F ? ground.ice : Differential(-fallen),
            snowed ? ground.overburden : Differential());

    const auto covering = [&]() __attribute__((always_inline)) {
        const Surface_state bare =
            ground.with<&Surface_state::height, &Surface_state::coat, &Surface_state::recess, &Surface_state::moisture, &Surface_state::wear, &Surface_state::pieces, &Surface_state::age>(
                Dual<2>(), Dual<2>(), older.pressed, Dual<2>(), 0.0F, Surface_pieces{}, age);
        const float crystal = metal::max(0.5F * hoar, grain);
        const float spacing = 2.0F * crystal * metal::rsqrt(settled);
        const Dual<2> tips = undulation(ground.site, float3(spacing), branch(snow.seed, 4U)) * (crystal * (1.0F - settled) * (1.0F - snow.moisture));
        const Surface_state face = snow.formed(bare).surface().raised(tips);
        const Dual<2> standing = left + face.height;
        const Dual<2> seen_on = Uneven_depth::of(thickness, thickness.variance, metal::min(2.0F * seam, thickness.value), around.narrowed).lying(standing);
        const float depth = metal::max(safe_div(standing.value, seen_on.value), 0.0F);
        const float gathered = metal::clamp(thickness.value / metal::max(depth, finest), 1.0F, dirtiest);
        const float washed = metal::any(float3(dirt) > 0.0F) && swell.active() ? surface_tone(ground, swell.wavelength, (thickness.value - lying) / swell.amplitude, snow.moisture) : 1.0F;
        const float3 absorption = float3(grains.absorption) * settled + float3(dirt) * (gathered / washed);
        const float boundaries = shadow * settled / grain;
        const float3 inclusions = float3(grains.scattering) * settled;
        const float inside = metal::dot(inclusions, float3(1.0F / 3.0F));
        const float forward = metal::mix(asymmetry, grains.asymmetry, safe_div(inside, inside + boundaries));
        const material_constituent pack = grains.attenuating(absorption, inclusions + boundaries, forward).solved();
        const auto body = pack.filling(face.surface, depth);
        const auto lit =
            with<&shading_surface_properties::transmission>(recolored(body, pack.over(shading_surface_color(ground.surface), depth) * face.surface.base.rgb), float4(body.transmission.rgb, 0.0F));
        const auto beneath = with<&shading_surface_properties::roughness, &shading_surface_properties::ior, &shading_surface_properties::haze>(ground.surface, lit.roughness, lit.ior, lit.haze);
        const float facets = hoar > 0.0F ? grown : metal::saturate(faceted / grain);
        const float warmed = (1.0F - luminance(shading_surface_color(ground.surface))) * metal::exp(-thickness.value / sunlit);
        const auto seen = phase_mixed(phase_mixed(lit, face.surface, facets), beneath, pack.transmitted(depth).a);
        const auto flakes = graphics::shading::Flakes::of(facets / (M_PI_F * crystal * crystal), metal::mix(0.05F, 0.4F, snow.moisture));
        const Surface_state pored = face.with<&Surface_state::pores, &Surface_state::pore_depth, &Surface_state::pore_light, &Surface_state::moisture, &Surface_state::flakes>(
            1.0F - mass / whole, whole, 0.0F, (older.depth * ground.moisture.field() + thickness * metal::saturate(snow.moisture * (1.0F + warmed))) / whole, flakes);
        const Dual<2> surface = added(ground.coat, thickness, -1.0F) + face.height;
        const Surface_state skin =
            pored.with<&Surface_state::surface, &Surface_state::surroundings, &Surface_state::bed, &Surface_state::ice, &Surface_state::overburden, &Surface_state::height, &Surface_state::coat>(seen,
                with<&Surface_surroundings::loose, &Surface_surroundings::matter>(around, (snowed ? around.loose : Dual<2>()) + thickness, metal::saturate(float3(snow.body.solved().color))),
                firm,
                fallen,
                host.overburden,
                surface,
                surface);
        const auto lain = [&]() __attribute__((always_inline)) {
            return covered(host, skin, seen_on).with<&Surface_state::ice, &Surface_state::lying>(skin.ice, snowed ? metal::max(ground.lying, seen_on.value) : seen_on.value);
        };
        return standing.value > Snowpack::thinnest ? lain() : host;
    };
    return thickness.value <= 0.0F || settled * grain <= 0.0F ? ground : left.value > -snow.crest() ? covering() : host;
}

// --- [THAW]

[[gnu::always_inline]] inline auto material_thaw::lost(const Surface_state held) const -> Surface_loss {
    constexpr float water_of_ice = 0.917F;
    const Snowpack snow = Snowpack::of(held, held.coat);
    const auto melted = [&]() __attribute__((always_inline)) -> Surface_loss {
        const Dual<2> bowls = metal::all(float2(cups.pitch) > 0.0F) ? max(-cups(held.site, seed), 0.0F) : Dual<2>();
        const Dual<2> even = (1.0F - snow.ice * holding) * melt / (snow.ice * water_of_ice);
        const Dual<2> wet = held.moisture.field();
        const Uneven_depth lain = Uneven_depth::met(snow.depth, snow.unevenness, held.lying);
        const auto gone_by = [&](const Dual<2> soaked) { return (1.0F + soaked * ripening) * even + bowls; };
        const auto gathered = [&]() __attribute__((always_inline)) {
            const float2 turns = gathering * float2(metal::saturate(wet.value), 1.0F) - hollow;
            return lain.thawed(turns, [&](const float apart) __attribute__((always_inline)) { return gone_by(max(wet, metal::saturate((hollow + apart) / gathering))); });
        };
        const Uneven_depth::Left left = gathering > 0.0F ? gathered() : Uneven_depth::Left{lain.after(gone_by(wet)), 1.0F};
        const Dual<2> gone = snow.depth - max(left.mean, finest_relief).without_unresolved_variance();
        const auto lowered_by = [&]() __attribute__((always_inline)) -> Surface_loss {
            return {gone * (1.0F + snow.pressed / snow.depth) + held.overburden.field(), 1.0F, {}, gathering > 0.0F ? lain.narrowing(left) : 1.0F};
        };
        return gone.value > 0.0F ? lowered_by() : Surface_loss(0.0F);
    };
    return snow.ice.value > 0.0F && held.ice.value > 0.0F && snow.ice.value * holding < 1.0F && snow.depth.value > finest_relief ? melted() : Surface_loss(0.0F);
}

[[gnu::always_inline]] inline auto material_thaw::operator()(const Surface_state held, const Dual<2> taken) const -> Surface_state {
    const auto sunk = [&]() __attribute__((always_inline)) {
        const Snowpack snow = Snowpack::of(held, held.coat + taken);
        const Dual<2> laid = held.overburden.field();
        const Dual<2> gone = snow.depth.value > 0.0F ? (taken - laid) / (1.0F + snow.pressed / snow.depth) : taken - laid;
        const Dual<2> left = held.ice.value > 0.0F ? max(snow.depth - gone, 0.0F) : Dual<2>();
        const bool lies = left.value > Snowpack::thinnest;
        const bool lay = lies || (held.ice.value < 0.0F && held.surroundings.worn.value > 0.0F);
        const Dual<2> rise = (held.bed + laid + (lies ? left : Dual<2>()) - held.coat).without_unresolved_variance();
        const float full = lies ? metal::min(safe_div(clinging_water, held.pores.value), 1.0F) : 1.0F;
        return held.with<&Surface_state::surroundings,
            &Surface_state::moisture,
            &Surface_state::bed,
            &Surface_state::ice,
            &Surface_state::overburden,
            &Surface_state::lying,
            &Surface_state::height,
            &Surface_state::coat,
            &Surface_state::recess>(with<&Surface_surroundings::loose>(held.surroundings, max(held.surroundings.loose - (lies ? gone : taken - laid), 0.0F)),
            max(held.moisture.field(), wetness * full),
            lay ? held.bed : Dual<2>(-INFINITY),
            lay ? held.ice : Differential(),
            lay ? held.overburden : Differential(),
            lay ? held.lying : 1.0F,
            lies ? min(held.height + taken.without_unresolved_variance(), held.coat + rise) : held.height + rise,
            held.coat + rise,
            lies ? held.recess * left / snow.depth : held.recess);
    };
    return taken.value > 0.0F && metal::isfinite(held.bed.value) ? sunk() : held;
}

#endif
