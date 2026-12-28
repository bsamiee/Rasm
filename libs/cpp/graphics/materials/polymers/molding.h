#pragma once

#include "compounds.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/ridges.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_mold_gates = 4, material_mold_cores = 2 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [MOLD]

typedef struct material_mold_gate {
    packed_float2 position PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Place the melt enters the cavity");
    float rate PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Speed of the front from here over that of a gate at 1, 0 for a closed gate");
    float delay PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Travel of a front at 1 before this gate opens");
} material_mold_gate;

typedef struct material_gate_scar {
    float radius PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Radius of the stub left where the runner broke off, 0 for none") USUAL(0.0004F, 0.003F);
    float height PARAMETER(parameter_unit_meter, -0.005F, 0.005F, "Height of that stub, negative where it tore out or was cut below the face") USUAL(-0.0003F, 0.0005F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Unevenness and paling of the broken plastic, 0 for a clean cut");
    float blush PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Reach of the dull halo where the first cold skin was sheared") USUAL(0.002F, 0.015F);
    float dulling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness that halo adds beside the gate");
} material_gate_scar;

typedef struct material_mold_core {
    packed_float2 position PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Middle of a pin that leaves a hole");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius of the hole, 0 for none") USUAL(0.001F, 0.02F);
} material_mold_core;

typedef struct material_mold_ribs {
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between ribs behind the face, 0 for none") USUAL(0.01F, 0.1F);
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Thickness of a rib at its root") USUAL(0.0005F, 0.003F);
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction across the ribs");
} material_mold_ribs;

typedef struct material_mold_split {
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between parting lines that run on, 0 for none");
    packed_float2 center PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Middle of a parting line, or the place between two of them");
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction along the line");
    float length PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length of a line that ends, as around an insert, 0 for lines that run on");
    float gap PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of the line") USUAL(0.00005F, 0.0005F);
    float flash PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Mean height of the plastic squeezed into it") USUAL(0.0F, 0.0005F);
    float torn PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of that height along the line, 0 where it was trimmed");
    float mismatch PARAMETER(parameter_unit_meter, -0.005F, 0.005F, "Step between the two halves") USUAL(0.0F, 0.0001F);
} material_mold_split;

typedef struct material_ejectors {
    packed_float2 origin PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Middle of one pin that pushed the part out");
    packed_float2 pitch PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between pins") USUAL(0.02F, 0.2F);
    float radius PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Radius of a pin, 0 for none") USUAL(0.001F, 0.006F);
    float step PARAMETER(parameter_unit_meter, -0.005F, 0.005F, "Height of the round it left, negative where the pin stood into the part") USUAL(-0.0001F, 0.0001F);
    float clearance PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Width of the gap around the pin") USUAL(0.00001F, 0.0001F);
    float fin PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Height of the ring of plastic squeezed into that gap") USUAL(0.0F, 0.0001F);
    float bruise PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Light the strained plastic around a pin scatters over what the sound body does") USUAL(0.0F, 2.0F);
} material_ejectors;

// --- [SHOT]

typedef struct material_jetting {
    float length PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length of the thread that shot in before the cavity filled, 0 for a front that spread") USUAL(0.01F, 0.1F);
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Width of that thread") USUAL(0.001F, 0.004F);
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction it shot in from the first gate");
    float swing PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Farthest it folded to either side") USUAL(0.001F, 0.008F);
    float fold PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance along that direction from fold to fold") USUAL(0.003F, 0.02F);
    float dulling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the thread's cold skin over that of the face");
} material_jetting;

typedef struct ROLE(finish, 0.2F) material_molding {
    material_mold_gate gates MEANING("Gates feeding the cavity, the first also throwing jets and splay")[material_mold_gates];
    material_gate_scar scar MEANING("What is left at each gate");
    material_mold_core cores[material_mold_cores];
    material_mold_ribs ribs;
    material_mold_split split;
    material_ejectors ejectors;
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
    material_strands splay MEANING("Bubbles of steam or gas drawn out from the first gate, none at a density of 0");
    float silvering PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Light those bubbles scatter over what the sound body does") USUAL(0.0F, 4.0F);
    material_jetting jet;
    uint32_t seed MEANING("Draw of the shot");
    STAGE
#ifdef __METAL_VERSION__
    auto reached(const Dual_vector<2, 2> position) const -> struct Melt_fronts;
    auto sink() const -> float;
#endif
} material_molding;

#ifdef __METAL_VERSION__

struct Melt_front {
    Dual<2> time;
    Dual_vector<2, 2> direction;
    float rate;
};

struct Melt_fronts {
    Melt_front first;
    Melt_front second;

    auto poured() const -> bool { return metal::isfinite(first.time.value); }

    auto met() const -> bool { return metal::isfinite(second.time.value); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FILLING]

inline auto material_molding::reached(const Dual_vector<2, 2> position) const -> Melt_fronts {
    const Melt_front none{INFINITY, {}, 1.0F};
    return fold(Steps<material_mold_gates>(), Melt_fronts{none, none}, [&](const uint index, const Melt_fronts ahead) {
        const material_mold_gate inlet = gates[index];
        const auto entered = [&]() -> Melt_fronts {
            const auto offset = position - float2(inlet.position);
            const Dual<2> radius = length(offset);
            const Melt_front front{radius / inlet.rate + inlet.delay, offset * safe_div(1.0F, radius), inlet.rate};
            return front.time.value < ahead.first.time.value ? Melt_fronts{front, ahead.first} : Melt_fronts{ahead.first, front.time.value < ahead.second.time.value ? front : ahead.second};
        };
        return inlet.rate > 0.0F ? entered() : ahead;
    });
}

inline auto material_molding::sink() const -> float {
    const float excess = safe_div(0.25F * ribs.thickness * ribs.thickness, wall);
    return 3.0F * shrinkage * (1.0F - packing) * excess;
}

[[gnu::always_inline]] inline auto material_molding::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location at = held.site;
    const float pixel = at.footprint();
    const Dual_vector<2, 2> position{{{plane_axis(at, float2(1.0F, 0.0F)), plane_axis(at, float2(0.0F, 1.0F))}}};
    const Melt_fronts melt = reached(position);

    // --- [SHAPE]

    const auto sunken = [&] {
        const Repeating_guide standing = straight_guide(at, ribs.turn, float2(ribs.pitch, 0.0F), held.period);
        return Crease_profile{wall + 0.5F * ribs.thickness, standing.step.x}(standing.path.along - 0.5F * standing.step.x) * -sink();
    };
    const auto parted = [&] {
        const Surface_location beside = at.moved(float3(float2(split.center), 0.0F), -1.0F);
        const auto squeezed = [&](const Dual<2> from, const float odd) {
            const Dual<2> ragged = uneven(at, straying * metal::max(split.gap, pixel), split.torn, branch(seed, 3U));
            return mound(from, split.gap, pixel) * (split.flash * ragged) + (shape_coverage(-from, split.gap) * (1.0F - 2.0F * odd) + odd) * split.mismatch;
        };
        const auto ended = [&] {
            const Strand_guide line = straight_guide(beside, split.turn);
            return squeezed(line.across, 0.0F) * shape_coverage(abs(line.along) - 0.5F * split.length, 2.0F * split.gap);
        };
        const auto repeated = [&] {
            const float halves = split.mismatch != 0.0F ? 2.0F : 1.0F;
            const Repeating_guide lines = straight_guide(beside, split.turn, float2(0.0F, halves * split.spacing), held.period);
            const float spacing = lines.step.y / halves;
            const float index = metal::floor(lines.path.across.value / spacing);
            return squeezed(lines.path.across - (index + 0.5F) * spacing, float(int(index) & 1));
        };
        return split.length > 0.0F ? ended() : repeated();
    };

    // --- [WELD_LINES]

    const auto joined = [&] {
        const Dual<2> meeting = 0.5F * (1.0F - dot(melt.first.direction, melt.second.direction));
        const Dual<2> grade = length(melt.second.direction * (1.0F / melt.second.rate) - melt.first.direction * (1.0F / melt.first.rate));
        return mound(safe_div(melt.second.time - melt.first.time, grade), weld_width, pixel) * meeting;
    };
    const auto rejoined = [&](const uint index, const Dual<2> line) {
        const material_mold_core pin = cores[index];
        const auto trailing = [&] {
            const float2 middle(pin.position);
            const float2 heading = reached({{{Dual<2>(middle.x), Dual<2>(middle.y)}}}).first.direction.value();
            const auto offset = position - middle;
            const Dual<2> along = offset[0] * heading.x + offset[1] * heading.y;
            const Dual<2> across = offset[1] * heading.x - offset[0] * heading.y;
            const float square = pin.radius * pin.radius;
            return max(line, mound(across, weld_width, pixel) * shape_coverage(-along, pin.radius) * (square / (squared(along) + square)));
        };
        return pin.radius > 0.0F && melt.poured() ? trailing() : line;
    };
    const Dual<2> weld = weld_width > 0.0F ? fold(Steps<material_mold_cores>(), melt.met() ? joined() : Dual<2>(), rejoined) : Dual<2>();

    // --- [SKIN]

    const auto stalled = [&](const Surface_state so) {
        const Dual<2> front = melt.first.time / surge + undulation(at, float3(straying * surge), branch(seed, 1U));
        const Dual<2> seen = frequency_clamp(length(gradient(front.without_unresolved_variance())));
        const float strength = unit_draws(as_type<uint>(int(metal::rint(front.value))), seed, 2U).x;
        const Dual<2> stall = (cospi(front * 2.0F) + 1.0F) * (0.5F * strength);
        const Dual<2> relief = mix(Dual<2>(0.25F), stall, seen) + hidden(front, M_PI_F * M_PI_F / 6.0F, seen.value);
        return so.with<&Surface_state::surface>(dulled(so.surface, dulling, metal::mix(0.125F, stall.value * stall.value, seen.value))).raised(relief * ripple);
    };
    const auto welded = [&](const Surface_state so) {
        const float lost = weld_loss * weld.value;
        const auto turned = with<&metal_surface_properties::conductor>(so.surface, float4(so.surface.conductor.rgb, so.surface.conductor.a * (1.0F - lost)));
        return so.with<&Surface_state::surface, &Surface_state::glint_density>(dulled(turned, 0.25F * weld_loss, weld.value), so.glint_density * (1.0F - lost)).raised(weld * -weld_depth);
    };
    const auto silvered = [&](const Surface_state so) {
        const Strand_contact streaks = splay.contact(round_guide(at, float2(gates[0].position)));
        return so.with<&Surface_state::surface>(turbid(so.surface, float3(0.0F), silvering * streaks.coverage())).raised(streaks.height);
    };
    const auto jetted = [&](const Surface_state so) {
        const Strand_guide path = straight_guide(at.moved(float3(float2(gates[0].position), 0.0F), -1.0F), jet.turn);
        const Dual<2> phase = path.along * (2.0F / jet.fold);
        const Dual<2> steep = cospi(phase) * (math_tau * jet.swing / jet.fold);
        const Dual<2> beside = abs((path.across - cospi(phase - 0.5F) * jet.swing) / sqrt(1.0F + squared(steep))) - 0.5F * jet.width;
        const Dual<2> shot = shape_coverage(-path.along) * shape_coverage(path.along - jet.length, jet.fold);
        return so.with<&Surface_state::surface>(dulled(so.surface, jet.dulling, (shape_coverage(beside) * shot).value)).raised(mound(beside, weld_width, pixel) * shot * -weld_depth);
    };

    // --- [MARKS]

    const auto broken = [&](const uint index, const Surface_state so) {
        const material_mold_gate inlet = gates[index];
        const auto scarred = [&] {
            const Dual<2> from = length(position - float2(inlet.position));
            const Dual<2> stub = scar.radius > 0.0F ? shape_coverage(from - scar.radius, 0.25F * scar.radius) : Dual<2>();
            const Dual<2> tooth = scar.raggedness > 0.0F ? 1.0F + undulation(at, float3(0.5F * scar.radius), branch(seed, 16U + index)) * (0.5F * scar.raggedness) : Dual<2>(1.0F);
            const auto halo = dulled(so.surface, scar.dulling, mound(from, scar.blush, pixel).value);
            return so.with<&Surface_state::surface>(turbid(halo, float3(0.0F), scar.raggedness * stub.value)).raised(stub * tooth * scar.height);
        };
        return inlet.rate > 0.0F ? scarred() : so;
    };
    const auto pushed = [&](const Surface_state so) {
        const float2 pitch = Lattice_repeat::fitted(held.period, float2(ejectors.pitch)).pitch;
        const auto placed = position - float2(ejectors.origin);
        const Dual<2> from = length(placed - metal::rint(placed.value() / pitch) * pitch) - ejectors.radius;
        const float bruised = ejectors.bruise * mound(from, 0.5F * ejectors.radius, pixel).value;
        return so.with<&Surface_state::surface>(turbid(so.surface, float3(0.0F), bruised))
            .raised(shape_coverage(from, ejectors.clearance) * ejectors.step + mound(from, ejectors.clearance, pixel) * ejectors.fin);
    };
    const auto pierced = [&](const uint index, const Surface_state so) {
        const material_mold_core pin = cores[index];
        const auto opened = [&] {
            const Dual<2> inside = pin.radius - length(position - float2(pin.position));
            const auto cut = with<&metal_surface_properties::opacity>(so.surface, so.surface.opacity * (1.0F - shape_coverage(-inside).value));
            return so.with<&Surface_state::surface, &Surface_state::edge, &Surface_state::boundary_distance>(cut, max(so.edge, inside), metal::min(so.boundary_distance, metal::abs(inside.value)));
        };
        return pin.radius > 0.0F ? opened() : so;
    };

    const auto chilled = [&] {
        const Dual<2> kept = exp(melt.first.time * (-1.0F / freezing));
        return held.with<&Surface_state::height, &Surface_state::coat>(held.height * kept, held.coat * kept);
    };
    const Dual<2> shape = (ribs.pitch * ribs.thickness * wall > 0.0F ? sunken() : Dual<2>()) + (split.spacing + split.length > 0.0F ? parted() : Dual<2>())
                          + (warp > 0.0F ? undulation(at, float3(span), branch(seed, 4U)) * warp : Dual<2>());
    const Surface_state copied = freezing > 0.0F && melt.poured() ? chilled() : held;
    const Surface_state flowed = welded(surge > 0.0F && melt.poured() ? stalled(copied) : copied);
    const Surface_state streaked = splay.active() ? silvered(flowed) : flowed;
    const Surface_state filled = (jet.length * jet.width > 0.0F ? jetted(streaked) : streaked).raised(shape);
    const Surface_state freed = fold(Steps<material_mold_gates>(), filled, broken);
    return fold(Steps<material_mold_cores>(), ejectors.radius > 0.0F ? pushed(freed) : freed, pierced);
}

#endif
