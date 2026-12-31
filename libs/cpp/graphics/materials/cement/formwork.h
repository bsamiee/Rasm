#pragma once

#include "data/parameters/parameter.h"
#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/breakage/chipping.h"
#include "graphics/materials/layouts/fixings.h"
#include "graphics/materials/layouts/joints.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/aggregates/packing.h"
#include "graphics/materials/composition.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 3.0F) SUBJECT(joints) material_lifts {
    float height PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Mean height placed at once, 0 for a single pour") USUAL(0.005F, 1.0F);
    float variation PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Spread of that height over the mean");
    float slump PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Height of the swells along the top of a lift") USUAL(0.0F, 0.15F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between those swells");
    float tone PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation between lifts of the logarithm of tone in earth, and of the water in concrete, which its tone follows") USUAL(0.0F, 0.1F);
    float bleed PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Gain of the same at the top of a lift, where water rose through the pour") USUAL(-0.2F, 0.4F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Height over which that change fades") USUAL(0.01F, 0.1F);
    float seam PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Depth of the seam where a lift met one already stiff");
    float folded PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Height over that seam within which the skin of the lift lies in folds, 0 for none") USUAL(0.0F, 0.15F);
    material_roughness folds MEANING("Those folds, along the seam in the direction 0");
    uint32_t seed SEED("Draw of the lifts");
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<shading_pattern_steps, 1> { return {{{float2(0.0F, height), float2(0.0F), 0.0F}}}; }

    auto laid(const Surface_location& at, const Pattern_period period = {}) const -> struct Lift;
#endif
    STAGE
} material_lifts;

typedef struct ROLE(field, 1.0F) SUBJECT(joints) LANES("below", "above") material_lift_joints {
    material_lifts lifts
        MEANING("Lifts whose joints it measures from, as the step that placed them states them: the way up to the next joint, along which water and paste ran down, and the way down to the "
                "one beneath, along which damp climbs");
    uint32_t surface SURFACE("Surface placed in them, whose tile they come round with");
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(const Field_site& at, Read read) const -> Field_sample;
#endif
} material_lift_joints;

typedef struct SUBJECT(pattern) material_ties {
    material_fixings fixings MEANING("Where they stood on the wall, whatever form it was pressed against");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Radius of the cone at the face") USUAL(0.0095F, 0.0225F);
    float taper PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Radius at the bottom of the cone over that at the face");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Depth of the cone") USUAL(0.01F, 0.05F);
    float sleeve PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Radius of the hole behind the shelf over that at the bottom of the cone, 0 for none") USUAL(0.4F, 0.8F);
    float sleeve_depth PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Depth of that hole behind the shelf") USUAL(0.0F, 0.05F);
    material_chipping chips MEANING("Chips the cone tore from its mouth");
    material_matrix plug MEANING("Mortar pressed into the hole, matching the cast face where none is stated");
    float plug_rise PARAMETER(parameter_unit_meter, -0.1F, 0.1F, "Height of the plug over the cast face, below 0 for a recessed one") USUAL(-0.01F, 0.002F);
    float plugged PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the holes it closes");
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<shading_pattern_steps, 1> { return {{fixings.steps()}}; }

    auto rim(const Surface_state& held) const -> Dual<2>;

    auto operator()(const Surface_state& held) const -> Surface_state;

private:
    auto laid() const -> bool { return metal::all(float2(fixings.spacing) > 0.0F) && radius > 0.0F; }

    [[gnu::always_inline]] auto nearest(const Surface_state& held) const -> Fixing { return fixings.on(held.site, held.period, held.object).nearest(); }
#endif
} material_ties;

typedef struct SUBJECT(form) material_formwork {
    float transfer PARAMETER(parameter_unit_one,
        0.0F,
        1.0F,
        "Share of the relief beneath that the body takes in reverse, whatever made it: boards, sheets, cloth, a liner or another wall, laid out as the finished face shows them. 0 for a body that "
        "lies on what is beneath and "
        "keeps that relief") USUAL(0.5F, 1.0F);
    float uses PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Pours that lining has served, this one among them. Its thirst and its stain fall with each") USUAL(1.0F, 50.0F);
    float thirst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the water in the skin that the open pores of a new lining drink") USUAL(0.0F, 0.4F);
    float stain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its own color that a new lining bled through those pores, as the tannin of oak, soot or rust") USUAL(0.0F, 0.3F);
    float fibers PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the contact under matter of the lining that stayed behind as the form came away") USUAL(0.0F, 0.1F);
    float variety PARAMETER(
        parameter_unit_one, 0.0F, 4.0F, "Standard deviation, from one board or sheet to the next, of the logarithm of what it drinks, of the air it traps and of its hold on the skin")
        USUAL(0.0F, 1.3F);
    float film PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Depth of the release agent, which dents and dulls the skin where it pooled") USUAL(0.0F, 0.00006F);

    material_joint joint MEANING("Section of the fin or groove where a joint of the lining stood open");
    float opened PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the length of the joints that stood open and let paste run, a tight one leaving only the step between its boards")
        USUAL(0.05F, 0.7F);
    material_loss_sizes leaks MEANING("Open lengths of joint where paste escapes");
    float leak PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its water the skin lost at an open joint or a tie") USUAL(0.0F, 0.3F);
    float leakage PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance from there over which it was lost") USUAL(0.003F, 0.02F);
    float washout PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Depth of the paste that ran out beside it, baring the sand") USUAL(0.0F, 0.01F);

    material_tears tears
        MEANING("Places where the skin came away with the form, more of them the sooner it was stripped and the less it was oiled, long the way it was pulled and thinning out over their border");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth they broke to") USUAL(0.001F, 0.006F);
    float prying PARAMETER(parameter_unit_one, 0.0F, 8.0F, "How much sooner the skin fails beside a joint or a tie, in standard deviations of its hold") USUAL(0.0F, 3.0F);
    uint32_t seed SEED("Draw of the boards and of the open places");
#ifdef __METAL_VERSION__
    auto pressed(const Surface_state& held, const Dual<2> tied = INFINITY) const -> struct Formed_face;

    auto marked(const Surface_state& body, const Surface_state& lining, const Dual<2> skin) const -> Surface_state;
#endif
} material_formwork;

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Lift {
    Dual<2> below MEANING("Meters under the top of the lift");
    Dual<2> above MEANING("Meters over its foot");
    float standard MEANING("Standard normal draw of the lift");
    uint key MEANING("That lift");
    int course MEANING("Its place up the wall, the same in every repeat of a tile");

    auto fraction() const -> Dual<2> { return saturate(safe_div(above, above + below)); }

    auto visibility(const Surface_location& at) const -> Dual<2> { return frequency_clamp(safe_div(at.footprint(), above + below)); }

    auto gathered(const material_lifts& lifts, const Surface_location& at) const -> float {
        const float mean = safe_div(lifts.depth, lifts.height) * -expm1(-safe_div(lifts.height, lifts.depth, INFINITY));
        return lifts.bleed * metal::mix(mean, metal::exp(-safe_div(metal::max(below.value, 0.0F), lifts.depth, INFINITY)), visibility(at).value);
    }
};

struct Formed_face {
    Surface_state state MEANING("Wall as the lining left it, its relief, joints and tears pressed in and its substance still to form");
    uint draw MEANING("Board or sheet, 0 for one lining all over") = 0U;
    float standard MEANING("Standard normal draw of that board") = 0.0F;
    float2 drawn MEANING("Shares of water absorbed by the lining and lost through gaps") = 0.0F;
    float polish MEANING("Share of the burnish of its skin that the lining was smooth enough to give") = 1.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LIFTS]

inline auto material_lifts::laid(const Surface_location& at, const Pattern_period period) const -> Lift {
    constexpr float farthest = 3.0F;
    const Repeating_lattice courses = repeating(spacings()[0], period);
    const float pitch = metal::length(courses.cell[0]);
    const auto named = [&](const float index) { return courses.wrapped(int2(int(index), 0)).x; };
    const float swell = metal::min(slump, pitch * (1.0F - variation) / (2.0F * farthest));
    const Dual<2> level = plane_axis(at, float2(0.0F, -1.0F));
    const auto top = [&](const float index) -> Dual<2> {
        const int name = named(index);
        const float strayed = variation * (unit_draws(int4(name, 0, 0, 0), seed).x - 0.5F);
        return undulation(at * float3(1.0F, 0.0F, 0.0F), reach, branch(seed, as_type<uint>(name))) * swell + (index + strayed) * pitch;
    };
    const float guess = metal::floor(safe_div(level.value, pitch));
    const Dual<2> lower = top(guess);
    const Dual<2> upper = top(guess + 1.0F);
    const auto layer = [&](const float index, const Dual<2> bottom, const Dual<2> ceiling) {
        const int course = named(index);
        const uint4 words = hashed(int4(course, 1, 0, 0), seed);
        return Lift{ceiling - level, level - bottom, normal_quantile(unit_draws(words).x), words.y, course};
    };
    return level.value < lower.value ? layer(guess - 1.0F, top(guess - 1.0F), lower) : level.value > upper.value ? layer(guess + 1.0F, upper, top(guess + 2.0F)) : layer(guess, lower, upper);
}

[[gnu::always_inline]] inline auto material_lifts::operator()(const Surface_state held) const -> Surface_state {
    const auto placed = [&]() __attribute__((always_inline)) {
        const Lift lift = laid(held.site, held.period);
        const Dual<2> gap = min(lift.below, lift.above);
        const Dual<2> seen = lift.visibility(held.site);
        const Dual<2> width = max(2.0F * seam, gap.resolved_span());
        const Dual<2> groove = seam > 0.0F ? exp(-max(gap, 0.0F) / width) * -seam : Dual<2>();
        const auto creased = [&]() __attribute__((always_inline)) {
            const Dual<2> left = saturate(1.0F - max(held.surroundings.worn, 0.0F) / (farthest_deviation * folds.amplitude));
            return folds(held.site, branch(seed, lift.key)) * left * (1.0F - smoothstep(0.0F, folded, lift.above));
        };
        const Dual<2> relief = folded > 0.0F && folds.active() ? groove + creased() : groove;
        const float shade = lognormal(tone * seen.value, lift.standard) * (1.0F + lift.gathered(*this, held.site));
        return held.with<&Surface_state::surface>(recolored(held.surface, held.surface.base.rgb * shade)).raised(relief * seen);
    };
    return height > 0.0F ? placed() : held;
}

template <typename Read>
inline auto material_lift_joints::operator()(const Field_site& at, const Read read) const -> Field_sample {
    const auto measured = [&]() -> Field_sample {
        const Lift lift = lifts.laid(at.location(), read.surface(surface).period);
        return {max(lift.below, 0.0F), max(lift.above, 0.0F)};
    };
    return lifts.height > 0.0F ? measured() : Field_sample(Dual<2>(FLT_MAX), Dual<2>(FLT_MAX));
}

// --- [LINING]

[[gnu::always_inline]] inline auto material_formwork::pressed(const Surface_state& held, const Dual<2> tied) const -> Formed_face {
    return by_reference([&]() __attribute__((always_inline)) -> Formed_face {
        enum Stream : uint { sheets = 1U, openings, crumbs };

        const auto against = [&]() __attribute__((always_inline)) -> Formed_face {
            const Surface_state lining = faced(held);
            const bool divided = metal::isfinite(lining.bed.value);
            const uint key = lining.unit.own.element;
            const float standard = key != 0U ? normal_quantile(unit_draws(key, seed, sheets).x) : 0.0F;

            const auto near = [&](const Dual<2> distance) __attribute__((always_inline)) { return exp(max(distance, 0.0F) / -metal::max(leakage, finest_relief)); };
            const Dual<2> beside = divided ? near(-lining.edge) : Dual<2>();
            const Dual<2> bored = metal::isfinite(tied.value) ? near(tied) : Dual<2>();
            const Dual<2> parted = divided && opened > 0.0F ? patches(leaks.field(held.site, branch(seed, openings)), saturate(opened * leaks.rate(held))) : Dual<2>();
            const Dual<2> lost = max(parted * beside, bored);
            const Dual<2> drunk = lining.pores * (thirst * lognormal(variety, standard) / metal::max(uses, 1.0F));

            const Dual<2> weakness = variety * standard + prying * max(beside, bored);
            const Dual<2> torn = tears.share * depth * tears.sizes.most > 0.0F ? tears.covered(tears.level(held, divided ? lining.unit.within : held.site, key) + weakness) : Dual<2>();
            const Dual<2> fallen = max(torn * depth, lost * washout);
            const Dual<2> broken = saturate(fallen / finest_relief);

            const Dual<2> plane = (divided ? lining.bed : Dual<2>()) - lining.leveled.field();
            const Dual<2> level = -mix(plane, lining.coat, (1.0F - broken) * transfer) - film;
            const Surface_unit whole = with<&Surface_unit::broken, &Surface_unit::break_depth>(lining.unit, Differential{}, Differential{});
            const Surface_state shaped =
                unformed(site_in_view(held), held.surroundings, held.period)
                    .with<&Surface_state::height, &Surface_state::coat, &Surface_state::edge, &Surface_state::bed, &Surface_state::gap>(level, level, lining.edge, -plane, lining.gap);
            const Surface_state wall =
                shaped.with<&Surface_state::corner, &Surface_state::element, &Surface_state::lot, &Surface_state::unit, &Surface_state::object>(lining.corner, key, lining.lot, whole, held.object);
            const auto closed = [&]() __attribute__((always_inline)) {
                const Dual<2> crumbled = saturate(0.5F + 0.5F * rough(held.site, metal::max(leakage, finest_relief), brownian, branch(seed, crumbs)));
                const Dual<2> standing = joint.recess < 0.0F ? parted * crumbled : parted;
                return pointed(wall, joint.bedded(wall).raised((1.0F - standing) * joint.recess), joint);
            };
            const shading_surface_properties& sheet = lining.surface;
            const float shine = 1.0F - metal::mix(sheet.roughness, sheet.coat_roughness, sheet.coat.a);
            return {
                .state = broken_off((divided ? closed() : wall).with<&Surface_state::bed>(Dual<2>(-INFINITY)), Chipped{fallen, broken}),
                .draw = key,
                .standard = standard,
                .drawn = float2(drunk.value, lost.value * leak),
                .polish = shine * (1.0F - lining.pores.value) * (1.0F - lost.value) / (1.0F + film / finest_relief)
            };
        };
        return transfer > 0.0F ? against() : Formed_face{.state = held, .draw = held.unit.own.element};
    });
}

[[gnu::always_inline]] inline auto material_formwork::marked(const Surface_state& body, const Surface_state& lining, const Dual<2> skin) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const float bled = skin.value * lining.pores.value * stain / metal::max(uses, 1.0F);
        const Dual<2> left = skin * fibers;
        const auto dyed = [&]() __attribute__((always_inline)) {
            const Band_spectrum bath = Pigment::from(lining.surface.base.rgb).absorption * bled;
            return redyed(body, [&](const Band_spectrum own) { return own + bath; });
        };
        const auto shown = [&]() __attribute__((always_inline)) {
            const Surface_state stained = bled > 0.0F ? dyed() : body;
            return left.value > 0.0F ? stained.replaced(lining.surface, left, 3U + uint(material_particle_kinds) + lining.constituent, lining.pores) : stained;
        };
        return transfer > 0.0F ? shown() : body;
    });
}

// --- [TIES]

inline auto material_ties::rim(const Surface_state& held) const -> Dual<2> { return laid() ? nearest(held).distance() - radius : Dual<2>(INFINITY); }

[[gnu::always_inline]] inline auto material_ties::operator()(const Surface_state& held) const -> Surface_state {
    const auto bored = [&]() __attribute__((always_inline)) {
        const Fixing tie = nearest(held);
        const Dual<2> distance = tie.distance();
        const Dual<2> mouth = shape_coverage(distance - radius);
        const float bottom = radius * taper;
        const float slope = radius - bottom;
        const Dual<2> cone = slope > 0.0F ? saturate(0.5F + (0.5F * (radius + bottom) - distance) * (1.0F / metal::max(slope, metal::length(distance.slope)))) : mouth;
        const float bore = bottom * sleeve;
        const Dual<2> hole = cone * depth + (bore * sleeve_depth > 0.0F ? shape_coverage(distance - bore) * sleeve_depth : Dual<2>());
        const Chipped torn = chips.lost(radius - distance, 1.0F - mouth, held.site, tie.key.x);
        const Dual<2> rise = -max(hole, torn.loss);
        const Dual<2> filled = unit_draws(uint2(tie.key.x, 0U)).x < plugged ? min(mouth, shape_coverage(rise - plug_rise)) : Dual<2>();
        const Surface_state open = held.with<&Surface_state::wear>(metal::max(held.wear, torn.share.value)).raised(mix(rise, plug_rise, filled));
        return filled.value > 0.0F ? blended(open, plug.formed(open.with<&Surface_state::constituent>(2U + uint(material_particle_kinds))).surface(), filled) : open;
    };
    return laid() ? bored() : held;
}

#endif
