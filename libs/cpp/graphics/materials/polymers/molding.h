#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/fibers/strands.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [MOLD]

typedef struct SUBJECT(form) material_mold_component {
    packed_float2 position PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Middle of a gate, an ejector pin or a core pin");
    packed_float2 pitch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance to the next one like it, to the right and down, 0 for one alone. Each comes round with a repeating tile")
        USUAL(0.0F, 0.2F);
    float rate PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Speed of the melt that enters here over that of a gate at 1, 0 where none does");
    float delay PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Travel of a front at 1 before this gate opens");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius of what it leaves on the face, 0 for a gate out of sight") USUAL(0.0004F, 0.02F);
    float opening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "1 for a hole through the wall, 0 for a mark on it");
    float step PARAMETER(parameter_unit_meter, -0.005F, 0.005F, "Height of the round it left, below 0 where a gate tore out or a pin stood into the part") USUAL(-0.0003F, 0.0005F);
    float clearance PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Width of the gap around it, over which the edge of that round falls") USUAL(0.00001F, 0.0005F);
    float fin PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Height of the ring of plastic squeezed into that gap") USUAL(0.0F, 0.0001F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Unevenness and paling of a round broken off, 0 for a clean one");
    float halo PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Reach of the strained or sheared skin around it") USUAL(0.001F, 0.015F);
    float dulling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness that skin adds beside it");
    float scattering PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Light that skin scatters over what the sound body does") USUAL(0.0F, 2.0F);
} material_mold_component;

ROWS(material_mold_component);

typedef struct SUBJECT(pattern) material_mold_ribs {
    packed_float2 pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between ribs behind the face, then between those that cross them at right angles, 0 for none") USUAL(0.01F, 0.1F);
    packed_float2 thickness PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Thickness of each at its root") USUAL(0.0005F, 0.003F);
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction across the first ribs");
} material_mold_ribs;

// --- [SHOT]

typedef struct SUBJECT(relief) material_jetting {
    float length PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length of the thread that shot in before the cavity filled, 0 for a front that spread") USUAL(0.01F, 0.1F);
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Width of that thread") USUAL(0.001F, 0.004F);
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction it shot in from its gate");
    float swing PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Farthest it folded to either side") USUAL(0.001F, 0.008F);
    float fold PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance along that direction from fold to fold") USUAL(0.003F, 0.02F);
    float dulling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the thread's cold skin over that of the face");
} material_jetting;

typedef struct ROLE(finish, 0.2F) SUBJECT(relief) material_molding {
    material_mold_component_rows components MEANING("Gates that feed the cavity, pins that push the part out and cores that leave holes, in any order");
    material_mold_ribs ribs;
    float wall PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Thickness of the wall") USUAL(0.001F, 0.004F);
    float shrinkage PARAMETER(
        parameter_unit_one, 0.0F, 0.5F, "Share of the extra plastic over a rib the face sinks by as it freezes, 0.07 for ABS, 0.09 for polystyrene and 0.34 for polypropylene after a short hold")
        USUAL(0.05F, 0.35F);
    float packing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that loss a longer hold fed in, near 0.8 for twice the time");
    float releasing PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Share of the mold's finish the skin gives up where it sinks clear of the wall, half of it by 20 um, so a sink shines. 0.2 for high impact polystyrene")
        USUAL(0.0F, 0.3F);
    float warp PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of the part from flat") USUAL(0.0F, 0.002F);
    float span PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance over which it bows") USUAL(0.05F, 0.6F);
    float freezing PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Travel over which the cooling front comes to copy 0.37 of the relief of the mold, 0 where pressure pressed it in everywhere")
        USUAL(0.1F, 2.0F);
    float surge PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance the front moved between two stalls, 0 for an even flow") USUAL(0.002F, 0.03F);
    float ripple PARAMETER(parameter_unit_meter, 0.0F, 0.0005F, "Height of the marks a stall leaves") USUAL(0.0F, 0.000002F);
    float dulling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness a stalled front adds");
    float straying PARAMETER(parameter_unit_one, 1.0F, 64.0F, "Distance over which a stalled front wanders, over the surge") USUAL(4.0F, 16.0F);
    float weld_width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Half the width of the notch where two fronts meet") USUAL(0.00005F, 0.0005F);
    float weld_depth PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth of that notch where they meet head on") USUAL(0.000001F, 0.00003F);
    float weld_loss PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its flakes and of its gloss the plastic loses along that line, as flakes turn on edge");
    material_strands splay MEANING("Bubbles of steam or gas drawn out from each gate, none at a density of 0");
    float silvering PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Light those bubbles scatter over what the sound body does") USUAL(0.0F, 4.0F);
    material_jetting jet MEANING("Thread each gate threw in");
    uint32_t seed SEED("Draw of the shot");
    STAGE
} material_molding;

// --- [REGISTER]

typedef struct ROLE(finish, 0.3F) SUBJECT(relief) material_register {
    packed_float2 offset PARAMETER(parameter_unit_meter, -0.1F, 0.1F, "Distance a later pass lies off the first, along and across") USUAL(-0.003F, 0.003F);
    float stretch PARAMETER(parameter_unit_one, -0.1F, 0.1F, "Share the web grew between the two passes, which adds up along it") USUAL(-0.005F, 0.005F);
    float skew PARAMETER(parameter_unit_radian, -0.2F, 0.2F, "Turn of the later pass against the first") USUAL(-0.01F, 0.01F);
    STAGE
} material_register;

#ifdef __METAL_VERSION__

struct Melt_front {
    Dual<2> time = INFINITY;
    Dual_vector<2, 2> offset MEANING("Meters from the gate it came from, to the right and down");
    uint gate = 0U;

    auto poured() const -> bool { return metal::isfinite(time.value); }

    [[gnu::always_inline]] auto direction() const -> Dual_vector<2, 2> { return offset * safe_div(1.0F, length(offset)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FILLING]

[[gnu::always_inline]] static inline auto dulled(const shading_surface_properties& surface, const float added, const float share = 1.0F, const float kept = 1.0F) -> shading_surface_properties {
    const float bare = share * (1.0F - surface.coat.a);
    const auto rougher = [&](const float own, const float part) { return mixed_roughness(own, metal::min(own * kept + added, 1.0F), part); };
    return with<&shading_surface_properties::roughness, &shading_surface_properties::haze_roughness, &shading_surface_properties::coat_roughness>(
        surface, rougher(surface.roughness, bare), rougher(surface.haze_roughness, bare), rougher(surface.coat_roughness, share * surface.coat.a));
}

[[gnu::always_inline]] inline auto material_molding::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location at = held.site;
    const float pixel = at.footprint();
    const auto place = in_plane(at);
    const auto melt = fold(Steps<field_rows_limit>(components.count), metal::array<Melt_front, 2>{}, [&](const uint index, const metal::array<Melt_front, 2>& found) __attribute__((always_inline)) {
        const material_mold_component gate = components.first[index];
        const auto entered = [&]() __attribute__((always_inline)) {
            return over_copies(place - float2(gate.position),
                copy_steps(held.period, float2(gate.pitch)),
                found,
                [&](const Dual_vector<2, 2>& offset, const metal::array<Melt_front, 2>& ahead) __attribute__((always_inline)) {
                    const Melt_front front{length(offset) / gate.rate + gate.delay, offset, index};
                    const bool leads = front.time.value < ahead[0].time.value;
                    return front.time.value < ahead[1].time.value ? metal::array<Melt_front, 2>{{leads ? front : ahead[0], leads ? ahead[0] : front}} : ahead;
                });
        };
        return gate.rate > 0.0F ? entered() : found;
    });
    const Melt_front& filling = melt[0];
    const auto toward = filling.direction();
    const auto wave = [&](const float size, const uint stream) { return undulation(at, float3(size), branch(seed, stream)); };

    // --- [SHAPE]

    const auto sunken = [&](const int way) {
        const float pitch = float2(ribs.pitch)[way];
        const float thickness = float2(ribs.thickness)[way];
        const auto followed = [&] {
            const Repeating_guide standing = straight_guide(at, ribs.turn + float(way) * M_PI_2_F, float2(pitch, 0.0F), held.period);
            const float excess = 0.25F * thickness * thickness / wall;
            return Crease_profile{wall + 0.5F * thickness, standing.step.x}(standing.path.along - 0.5F * standing.step.x) * (shrinkage * (1.0F - packing) * excess);
        };
        return pitch * thickness * wall > 0.0F ? followed() : Dual<2>();
    };
    const Dual<2> sink = sunken(0) + sunken(1);

    // --- [SKIN]

    const auto copied = [&]() __attribute__((always_inline)) {
        constexpr float clear = 2.8e-5F;
        const Dual<2> touching = 1.0F + expm1(sink * (-1.0F / clear)) * releasing;
        const Dual<2> kept = freezing > 0.0F && filling.poured() ? exp(filling.time * (-1.0F / freezing)) * touching : touching;
        return held.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat>(dulled(held.surface, 0.0F, 1.0F, metal::sqrt(touching.value)), held.height * kept, held.coat * kept);
    };
    const auto stalled = [&](const Surface_state& so) __attribute__((always_inline)) {
        const Dual<2> front = filling.time / surge + wave(straying * surge, 1U);
        const Dual<2> seen = frequency_clamp(length(gradient(front.without_unresolved_variance())));
        const float strength = unit_draws(as_type<uint>(int(metal::rint(front.value))), seed, 2U).x;
        const Dual<2> stall = (cospi(front * 2.0F) + 1.0F) * (0.5F * strength);
        const Dual<2> relief = mix(Dual<2>(0.25F), stall, seen) + unresolved_slopes(front, M_PI_F * M_PI_F / 6.0F, seen.value);
        return so.with<&Surface_state::surface>(dulled(so.surface, dulling, metal::mix(0.125F, stall.value * stall.value, seen.value))).raised(relief * ripple);
    };
    const auto welded = [&](const Surface_state& so, const Dual<2> line) __attribute__((always_inline)) {
        const float lost = weld_loss * line.value;
        const auto turned = with<&shading_surface_properties::conductor>(so.surface, float4(so.surface.conductor.rgb, so.surface.conductor.a * (1.0F - lost)));
        return so.with<&Surface_state::surface, &Surface_state::flakes>(dulled(turned, 0.25F * weld_loss, line.value), so.flakes.thinned(1.0F - lost)).raised(line * -weld_depth);
    };
    const auto joined = [&](const Surface_state& so) __attribute__((always_inline)) {
        const auto against = melt[1].direction();
        const Dual<2> grade = length(against * (1.0F / components.first[melt[1].gate].rate) - toward * (1.0F / components.first[filling.gate].rate));
        return welded(so, mound(safe_div(melt[1].time - filling.time, grade), weld_width, pixel) * 0.5F * (1.0F - dot(toward, against)));
    };
    const auto silvered = [&](const Surface_state& so) __attribute__((always_inline)) {
        const auto thrown = with<&material_strands::seed>(splay, branch(splay.seed, filling.gate));
        const Strand_sample streaks = thrown.sampled(round_guide(at, at.point.xy - filling.offset.value()));
        return so.with<&Surface_state::surface>(turbid(so.surface, silvering * streaks.coverage())).raised(streaks.height);
    };
    const auto jetted = [&](const Surface_state& so) __attribute__((always_inline)) {
        const auto path = filling.offset.turned<2>(bearing(-jet.turn));
        const Dual<2> phase = path[0] * (2.0F / jet.fold);
        const Dual<2> steep = cospi(phase) * (math_tau * jet.swing / jet.fold);
        const Dual<2> beside = abs((path[1] - cospi(phase - 0.5F) * jet.swing) / sqrt(1.0F + squared(steep))) - 0.5F * jet.width;
        const Dual<2> shot = shape_coverage(-path[0]) * shape_coverage(path[0] - jet.length, jet.fold);
        return so.with<&Surface_state::surface>(dulled(so.surface, jet.dulling, (shape_coverage(beside) * shot).value)).raised(mound(beside, weld_width, pixel) * shot * -weld_depth);
    };

    // --- [COMPONENTS]

    const auto left = [&](const uint index, const Surface_state& so) __attribute__((always_inline)) {
        constexpr float faint = 4.0F;
        const material_mold_component part = components.first[index];
        const auto offset = from_nearest(place - float2(part.position), copy_steps(held.period, float2(part.pitch)));
        const Dual<2> beyond = length(offset) - part.radius;
        const auto trailed = [&]() __attribute__((always_inline)) {
            const Dual<2> along = dot(offset, toward);
            const float square = part.radius * part.radius;
            const Dual<2> across = offset[1] * toward[0] - offset[0] * toward[1];
            return welded(so, mound(across, weld_width, pixel) * shape_coverage(-along, part.radius) * (square / (squared(along) + square)));
        };
        const auto marked = [&](const Surface_state& face) __attribute__((always_inline)) {
            const Dual<2> round = shape_coverage(beyond, part.clearance);
            const Dual<2> tooth = part.raggedness > 0.0F ? 1.0F + wave(0.5F * part.radius, 16U + index) * (0.5F * part.raggedness) : Dual<2>(1.0F);
            const float strained = mound(max(beyond, 0.0F), part.halo, pixel).value;
            const auto pale = turbid(dulled(face.surface, part.dulling, strained), part.scattering * strained + part.raggedness * round.value);
            return face.with<&Surface_state::surface>(with<&shading_surface_properties::opacity>(pale, pale.opacity * (1.0F - part.opening * round.value)))
                .raised(round * tooth * part.step + mound(beyond, part.clearance, pixel) * part.fin);
        };
        const Surface_state flowed = part.opening * part.radius * weld_width > 0.0F && filling.poured() ? trailed() : so;
        const bool near = part.radius > 0.0F && beyond.value < faint * metal::length(float3(part.halo, part.clearance, pixel));
        const Surface_state face = near ? marked(flowed) : flowed;
        return part.opening * part.radius > 0.0F
                   ? face.with<&Surface_state::edge, &Surface_state::boundary_distance>(max(face.edge, -beyond), metal::min(face.boundary_distance, metal::abs(beyond.value)))
                   : face;
    };

    const Surface_state taken = copied();
    const Surface_state flowed = surge > 0.0F && filling.poured() ? stalled(taken) : taken;
    const Surface_state met = weld_width > 0.0F && melt[1].poured() ? joined(flowed) : flowed;
    const Surface_state streaked = splay.active() && filling.poured() ? silvered(met) : met;
    const Surface_state filled = jet.length * jet.width > 0.0F && filling.poured() ? jetted(streaked) : streaked;
    return fold(Steps<field_rows_limit>(components.count), filled.raised(warp > 0.0F ? wave(span, 4U) * warp - sink : -sink), left);
}

// --- [REGISTER]

[[gnu::always_inline]] inline auto material_register::operator()(const Surface_state held) const -> Surface_state {
    const float grown = 1.0F + stretch;
    return held.with<&Surface_state::stock>(((lay_axes(-skew, 1.0F) * held.stock) * float3(grown, grown, 1.0F)).shifted(float3(float2(offset), 0.0F)));
}

#endif
