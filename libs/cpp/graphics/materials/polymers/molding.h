#pragma once

#include "compounds.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/fields/rows.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/ridges.h"
#include "graphics/materials/weathering/fronts.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/gaussian_field.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [MOLD]

typedef struct material_mold_component {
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
#ifdef __METAL_VERSION__
    auto from(const Dual_vector<2, 2> place, const Pattern_period period, const float2 beyond = 0.0F) const -> Dual_vector<2, 2>;
#endif
} material_mold_component;

ROWS(material_mold_component);

typedef struct material_mold_ribs {
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between ribs behind the face, 0 for none") USUAL(0.01F, 0.1F);
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Thickness of a rib at its root") USUAL(0.0005F, 0.003F);
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction across the ribs");
} material_mold_ribs;

typedef struct material_mold_split {
    packed_float2 center PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Middle of a parting line");
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between parting lines that run on, 0 for one");
    float length PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length of a line that ends, as around an insert, 0 for lines that run on");
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction along the line");
    float gap PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of the line, 0 for none") USUAL(0.00005F, 0.0005F);
    float flash PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Mean height of the plastic squeezed into it") USUAL(0.0F, 0.0005F);
    float torn PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of that height along the line, 0 where it was trimmed");
    float mismatch PARAMETER(parameter_unit_meter, -0.005F, 0.005F, "Step between the two halves") USUAL(0.0F, 0.0001F);
} material_mold_split;

// --- [SHOT]

typedef struct material_jetting {
    float length PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length of the thread that shot in before the cavity filled, 0 for a front that spread") USUAL(0.01F, 0.1F);
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Width of that thread") USUAL(0.001F, 0.004F);
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction it shot in from its gate");
    float swing PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Farthest it folded to either side") USUAL(0.001F, 0.008F);
    float fold PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance along that direction from fold to fold") USUAL(0.003F, 0.02F);
    float dulling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the thread's cold skin over that of the face");
} material_jetting;

typedef struct ROLE(finish, 0.2F) material_molding {
    material_mold_component_rows components MEANING("Gates that feed the cavity, pins that push the part out and cores that leave holes, in any order");
    material_mold_ribs ribs;
    material_mold_split split;
    float wall PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Thickness of the wall") USUAL(0.001F, 0.004F);
    float shrinkage PARAMETER(parameter_unit_one, 0.0F, 0.05F, "Length the plastic loses as it cools") USUAL(0.002F, 0.025F);
    float packing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that loss the holding pressure made up");
    float warp PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of the part from flat") USUAL(0.0F, 0.002F);
    float span PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance over which it bows") USUAL(0.05F, 0.6F);
    float freezing PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Travel over which the cooling front comes to copy 0.37 of the relief of the mold, 0 where pressure pressed it in everywhere")
        USUAL(0.1F, 2.0F);
    float surge PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance the front moved between two stalls, 0 for an even flow") USUAL(0.002F, 0.03F);
    float ripple PARAMETER(parameter_unit_meter, 0.0F, 0.0005F, "Height of the marks a stall leaves") USUAL(0.0F, 0.000002F);
    float dulling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness a stalled front adds");
    float straying PARAMETER(parameter_unit_one, 1.0F, 64.0F, "Distance over which a stalled front or a torn line wanders, over the surge or the gap") USUAL(4.0F, 16.0F);
    float weld_width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Half the width of the notch where two fronts meet") USUAL(0.00005F, 0.0005F);
    float weld_depth PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth of that notch where they meet head on") USUAL(0.000001F, 0.00003F);
    float weld_loss PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its flakes and of its gloss the plastic loses along that line, as flakes turn on edge");
    material_strands splay MEANING("Bubbles of steam or gas drawn out from each gate, none at a density of 0");
    float silvering PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Light those bubbles scatter over what the sound body does") USUAL(0.0F, 4.0F);
    material_jetting jet MEANING("Thread each gate threw in");
    uint32_t seed MEANING("Draw of the shot");
    STAGE
#ifdef __METAL_VERSION__
    auto reached(const Dual_vector<2, 2> place, const Pattern_period period) const -> struct Melt_fronts;
#endif
} material_molding;

#ifdef __METAL_VERSION__

struct Melt_front {
    Dual<2> time = INFINITY;
    Dual_vector<2, 2> offset MEANING("Meters from the gate it came from, to the right and down");
    float rate = 1.0F;
    uint gate = 0U;

    auto poured() const -> bool { return metal::isfinite(time.value); }

    auto direction() const -> Dual_vector<2, 2> { return offset * safe_div(1.0F, length(offset)); }
};

struct Melt_fronts {
    Melt_front first;
    Melt_front second;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FILLING]

inline auto material_mold_component::from(const Dual_vector<2, 2> place, const Pattern_period period, const float2 beyond) const -> Dual_vector<2, 2> {
    const float2 stated(pitch);
    return from_nearest(place - float2(position), metal::select(period.length, Lattice_repeat::fitted(period, stated).pitch, stated > 0.0F), beyond);
}

inline auto material_molding::reached(const Dual_vector<2, 2> place, const Pattern_period period) const -> Melt_fronts {
    constexpr uint copies = 4U;
    return fold(Steps<field_rows_limit>(components.count), Melt_fronts{}, [&](const uint index, const Melt_fronts found) {
        const material_mold_component gate = components.first[index];
        const auto entered = [&] {
            return fold(Steps<copies>(), found, [&](const uint copy, const Melt_fronts ahead) {
                const float2 beyond(uint2(copy, copy >> 1U) & 1U);
                const auto offset = gate.from(place, period, beyond);
                const Melt_front front{length(offset) / gate.rate + gate.delay, offset, gate.rate, index};
                const bool stands = metal::all(metal::max(period.length, float2(gate.pitch)) >= FLT_MIN * beyond);
                const auto met = [&] { return front.time.value < ahead.second.time.value ? Melt_fronts{ahead.first, front} : ahead; };
                return !stands ? ahead : front.time.value < ahead.first.time.value ? Melt_fronts{front, ahead.first} : met();
            });
        };
        return gate.rate > 0.0F ? entered() : found;
    });
}

[[gnu::always_inline]] inline auto material_molding::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location at = held.site;
    const float pixel = at.footprint();
    const auto place = in_plane(at);
    const Melt_fronts melt = reached(place, held.period);
    const Melt_front filling = melt.first;
    const auto toward = filling.direction();
    const auto wave = [&](const float size, const uint stream, const float octaves = 1.0F) { return ground_noise(at, held.period.length, float2(size), brownian, branch(seed, stream), octaves); };

    // --- [SHAPE]

    const auto sunken = [&] {
        const Repeating_guide standing = straight_guide(at, ribs.turn, float2(ribs.pitch, 0.0F), held.period);
        const float excess = 0.25F * ribs.thickness * ribs.thickness / wall;
        return Crease_profile{wall + 0.5F * ribs.thickness, standing.step.x}(standing.path.along - 0.5F * standing.step.x) * (-3.0F * shrinkage * (1.0F - packing) * excess);
    };
    const auto parted = [&] {
        const auto middle = from_nearest(place - float2(split.center), held.period.length).value();
        const Surface_location beside = with<&Surface_location::point>(at, float3(middle, at.point.z));
        const float halves = split.mismatch != 0.0F ? 2.0F : 1.0F;
        const Repeating_guide lines = straight_guide(beside, split.turn, float2(0.0F, split.length > 0.0F ? 0.0F : halves * split.spacing), held.period);
        const float spacing = lines.step.y / halves;
        const float number = metal::rint(safe_div(lines.path.across.value, spacing));
        const float odd = float(int(number) & 1);
        const Dual<2> from = lines.path.across - number * spacing;
        const Dual<2> squeezed = uneven(wave(straying * metal::max(split.gap, pixel), 3U, 12.0F), split.torn) * split.flash;
        const Dual<2> whole = split.length > 0.0F ? shape_coverage(abs(lines.path.along) - 0.5F * split.length, 2.0F * split.gap) : Dual<2>(1.0F);
        return (mound(from, split.gap, pixel) * squeezed + (shape_coverage(-from, split.gap) * (1.0F - 2.0F * odd) + odd) * split.mismatch) * whole;
    };

    // --- [SKIN]

    const auto chilled = [&] {
        const Dual<2> kept = exp(filling.time * (-1.0F / freezing));
        return held.with<&Surface_state::height, &Surface_state::coat>(held.height * kept, held.coat * kept);
    };
    const auto stalled = [&](const Surface_state so) {
        const Dual<2> front = filling.time / surge + wave(straying * surge, 1U);
        const Dual<2> seen = frequency_clamp(length(gradient(front.without_unresolved_variance())));
        const float strength = unit_draws(as_type<uint>(int(metal::rint(front.value))), seed, 2U).x;
        const Dual<2> stall = (cospi(front * 2.0F) + 1.0F) * (0.5F * strength);
        const Dual<2> relief = mix(Dual<2>(0.25F), stall, seen) + hidden(front, M_PI_F * M_PI_F / 6.0F, seen.value);
        return so.with<&Surface_state::surface>(dulled(so.surface, dulling, metal::mix(0.125F, stall.value * stall.value, seen.value))).raised(relief * ripple);
    };
    const auto welded = [&](const Surface_state so, const Dual<2> line) {
        const float lost = weld_loss * line.value;
        const auto turned = with<&metal_surface_properties::conductor>(so.surface, float4(so.surface.conductor.rgb, so.surface.conductor.a * (1.0F - lost)));
        return so.with<&Surface_state::surface, &Surface_state::flakes>(dulled(turned, 0.25F * weld_loss, line.value), so.flakes.thinned(1.0F - lost)).raised(line * -weld_depth);
    };
    const auto joined = [&](const Surface_state so) {
        const auto against = melt.second.direction();
        const Dual<2> grade = length(against * (1.0F / melt.second.rate) - toward * (1.0F / filling.rate));
        return welded(so, mound(safe_div(melt.second.time - filling.time, grade), weld_width, pixel) * 0.5F * (1.0F - dot(toward, against)));
    };
    const auto silvered = [&](const Surface_state so) {
        const auto thrown = with<&material_strands::seed>(splay, branch(splay.seed, filling.gate));
        const Strand_contact streaks = thrown.contact(round_guide(at, at.point.xy - filling.offset.value()));
        return so.with<&Surface_state::surface>(turbid(so.surface, float3(0.0F), silvering * streaks.coverage())).raised(streaks.height);
    };
    const auto jetted = [&](const Surface_state so) {
        const auto path = filling.offset.turned<2>(bearing(-jet.turn));
        const Dual<2> phase = path[0] * (2.0F / jet.fold);
        const Dual<2> steep = cospi(phase) * (math_tau * jet.swing / jet.fold);
        const Dual<2> beside = abs((path[1] - cospi(phase - 0.5F) * jet.swing) / sqrt(1.0F + squared(steep))) - 0.5F * jet.width;
        const Dual<2> shot = shape_coverage(-path[0]) * shape_coverage(path[0] - jet.length, jet.fold);
        return so.with<&Surface_state::surface>(dulled(so.surface, jet.dulling, (shape_coverage(beside) * shot).value)).raised(mound(beside, weld_width, pixel) * shot * -weld_depth);
    };

    // --- [COMPONENTS]

    const auto left = [&](const uint index, const Surface_state so) {
        constexpr float faint = 4.0F;
        const material_mold_component part = components.first[index];
        const auto offset = part.from(place, held.period);
        const Dual<2> beyond = length(offset) - part.radius;
        const auto trailed = [&] {
            const Dual<2> along = dot(offset, toward);
            const float square = part.radius * part.radius;
            const Dual<2> across = offset[1] * toward[0] - offset[0] * toward[1];
            return welded(so, mound(across, weld_width, pixel) * shape_coverage(-along, part.radius) * (square / (squared(along) + square)));
        };
        const auto marked = [&](const Surface_state face) {
            const Dual<2> round = shape_coverage(beyond, part.clearance);
            const Dual<2> tooth = part.raggedness > 0.0F ? 1.0F + wave(0.5F * part.radius, 16U + index) * (0.5F * part.raggedness) : Dual<2>(1.0F);
            const float strained = mound(max(beyond, 0.0F), part.halo, pixel).value;
            const auto pale = turbid(dulled(face.surface, part.dulling, strained), float3(0.0F), part.scattering * strained + part.raggedness * round.value);
            return face.with<&Surface_state::surface>(with<&metal_surface_properties::opacity>(pale, pale.opacity * (1.0F - part.opening * round.value)))
                .raised(round * tooth * part.step + mound(beyond, part.clearance, pixel) * part.fin);
        };
        const Surface_state flowed = part.opening * part.radius * weld_width > 0.0F && filling.poured() ? trailed() : so;
        const bool near = part.radius > 0.0F && beyond.value < faint * metal::length(float3(part.halo, part.clearance, pixel));
        const Surface_state face = near ? marked(flowed) : flowed;
        return part.opening * part.radius > 0.0F
                   ? face.with<&Surface_state::edge, &Surface_state::boundary_distance>(max(face.edge, -beyond), metal::min(face.boundary_distance, metal::abs(beyond.value)))
                   : face;
    };

    const Dual<2> shape = (ribs.pitch * ribs.thickness * wall > 0.0F ? sunken() : Dual<2>()) + (split.gap > 0.0F ? parted() : Dual<2>()) + (warp > 0.0F ? wave(span, 4U) * warp : Dual<2>());
    const Surface_state copied = freezing > 0.0F && filling.poured() ? chilled() : held;
    const Surface_state flowed = surge > 0.0F && filling.poured() ? stalled(copied) : copied;
    const Surface_state met = weld_width > 0.0F && melt.second.poured() ? joined(flowed) : flowed;
    const Surface_state streaked = splay.active() && filling.poured() ? silvered(met) : met;
    const Surface_state filled = jet.length * jet.width > 0.0F && filling.poured() ? jetted(streaked) : streaked;
    return fold(Steps<field_rows_limit>(components.count), filled.raised(shape), left);
}

#endif
