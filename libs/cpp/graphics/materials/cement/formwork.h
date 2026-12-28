#pragma once

#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/aggregates/packing.h"
#include "graphics/materials/layouts/joints.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/chipping.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/materials/wood/finishing.h"
#include "graphics/materials/wood/log.h"
#include "graphics/materials/wood/sawing.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/coatings/dye.h"
#include "graphics/materials/composition.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/gaussian_field.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_lifts {
    float height PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Mean height placed at once, 0 for a single pour") USUAL(0.005F, 1.0F);
    float variation PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Spread of that height over the mean");
    float slump PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Height of the swells along the top of a lift") USUAL(0.0F, 0.15F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between those swells");
    float tone PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of tone between lifts") USUAL(0.0F, 0.1F);
    float bleed PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Gain at the top of a lift, of tone in earth and of water in concrete, where the water rose through the pour") USUAL(-0.2F, 0.4F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Height over which that change fades") USUAL(0.01F, 0.1F);
    float seam PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Depth of the seam where a lift met one already stiff");
    uint32_t seed SEED("Draw of the lifts");
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<Pattern_steps, 1> { return {{{float2(0.0F, height), float2(0.0F), 0.0F}}}; }

    auto laid(const Surface_location at, const Pattern_period period = {}) const -> struct Lift;

    auto operator()(const Surface_state held) const -> Surface_state;
#endif
} material_lifts;

typedef struct material_ties {
    simd_float2 spacing PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between ties across and up, 0 for none") USUAL(0.3F, 1.2F);
    simd_float2 origin PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Place of the first tie");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Radius of the cone at the face") USUAL(0.0095F, 0.0225F);
    float taper PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Radius at the bottom of the cone over that at the face");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Depth of the cone") USUAL(0.01F, 0.05F);
    float tolerance PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of a tie's place");
    float sleeve PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Radius of the hole behind the shelf over that at the bottom of the cone, 0 for none") USUAL(0.4F, 0.8F);
    float sleeve_depth PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Depth of that hole behind the shelf") USUAL(0.0F, 0.05F);
    material_chipping chips MEANING("Chips the cone tore from its mouth");
    material_matrix plug MEANING("Mortar pressed into the hole, matching the cast face where none is stated");
    float plug_rise PARAMETER(parameter_unit_meter, -0.1F, 0.1F, "Height of the plug over the cast face, below 0 for a recessed one") USUAL(-0.01F, 0.002F);
    float plugged PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the holes it closes");
    uint32_t seed SEED("Draw of the ties");
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<Pattern_steps, 1> { return {{{float2(spacing.x, 0.0F), float2(0.0F, spacing.y), 0.0F}}}; }

    auto placed(const Surface_location at, const Pattern_period period = {}) const -> struct Tie_site;

    auto laid() const -> bool { return metal::all(spacing > 0.0F) && radius > 0.0F; }

    auto operator()(const Surface_state held) const -> Surface_state;
#endif
} material_ties;

typedef struct material_formwork {
    material_units panels MEANING("Boards, sheets or climbing forms the wall was pressed against, or the bays of a fabric held between ties");
    material_joint joint MEANING("Section of the fin or groove where a joint stood open");
    float opened PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the length of the joints that stood open and let paste run, a tight one leaving only the step between its boards")
        USUAL(0.05F, 0.7F);
    float run PARAMETER(parameter_unit_meter, 0.001F, 100.0F, "Distance along a joint between open places") USUAL(0.1F, 1.5F);
    float leak PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its water the skin lost at an open joint or a tie") USUAL(0.0F, 0.3F);
    float leakage PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance from there over which it was lost") USUAL(0.003F, 0.02F);
    float washout PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Depth of the paste that ran out beside it, baring the sand") USUAL(0.0F, 0.01F);
    material_sawing sawing MEANING("The cut of the timber lining the form");
    material_log lumber MEANING("The timber whose pores and grain touch the wall");
    material_tooling tooling MEANING("Tool marks on the face of the lining");
    material_strands folds MEANING("Wrinkles of a lining of fabric or film");
    simd_float2 weave PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between the yarns of a fabric lining across and up, 0 for a smooth one") USUAL(0.0F, 0.003F);
    float crossing PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height a yarn stands over the one it crosses") USUAL(0.0F, 0.0006F);
    float transfer PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the relief of the lining the wall takes") USUAL(0.5F, 1.0F);
    float uses PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Pours the lining has served, this one among them. Its thirst, its stain and the depth of its grain fall with each") USUAL(1.0F, 50.0F);
    float thirst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the water in the skin that a new lining drinks, one of timber where its wood is soft") USUAL(0.0F, 0.3F);
    float batch PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the share of water drawn between boards or sheets") USUAL(0.0F, 0.1F);
    float stain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the extractives of new wood that bled into the skin") USUAL(0.0F, 0.05F);
    float gloss PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its roughness a dense skin lost against the lining") USUAL(0.0F, 0.5F);
    float release PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the bond between lining and skin the release agent took away") USUAL(0.0F, 1.0F);
    float film PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Depth of the agent where it pooled") USUAL(0.0F, 0.00006F);
    material_patches pools MEANING("Where it pooled on the lining, dulling and denting the skin");
    float stripped PARAMETER(parameter_unit_second, 0.0F, 31557600.0F, "Time the form stood after the pour, 0 for one day. A skin stripped later has the strength to stay whole")
        USUAL(43200.0F, 1209600.0F);
    float adhesion PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Standard deviation of the hold between one board and the next, each coming away in a pull of its own") USUAL(0.0F, 1.5F);
    float prying PARAMETER(parameter_unit_one, 0.0F, 8.0F, "How much sooner the skin fails beside a joint, in standard deviations of its hold") USUAL(0.0F, 3.0F);
    float fibers PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the contact covered by wood fibers left behind as the form came away") USUAL(0.0F, 0.1F);
#ifdef __METAL_VERSION__
    auto pressed(const Surface_state held, const Dual<2> tied = INFINITY) const -> struct Formed_face;
#endif
} material_formwork;

#ifdef __METAL_VERSION__

struct Lift {
    Dual<2> below MEANING("Meters under the top of the lift");
    Dual<2> above MEANING("Meters over its foot");
    float standard MEANING("Standard normal draw of the lift");
    uint key MEANING("That lift");
    int course MEANING("Its place up the wall, the same in every repeat of a tile");

    auto fraction() const -> Dual<2> { return saturate(above / (above + below)); }

    auto visibility(const Surface_location at) const -> Dual<2> { return frequency_clamp(safe_div(at.footprint(), above + below)); }

    auto gathered(const material_lifts& lifts, const Surface_location at) const -> float {
        const float mean = safe_div(lifts.depth, lifts.height) * -expm1(-safe_div(lifts.height, lifts.depth, INFINITY));
        return lifts.bleed * metal::mix(mean, metal::exp(-safe_div(metal::max(below.value, 0.0F), lifts.depth, INFINITY)), visibility(at).value);
    }
};

struct Tie_site {
    Dual<2> across;
    Dual<2> above;
    uint key;
};

struct Formed_face {
    Surface_state state MEANING("The wall as the lining left it, its relief and borders pressed in and its substance as it was");
    Dual<2> datum MEANING("Height of the wall without the relief of its lining");
    Surface_location board MEANING("Place in the frame of the board, x along it");
    uint draw MEANING("That board, 0 for one lining all over");
    float standard MEANING("Standard normal draw of the board");
    Dual<2> drawn MEANING("Share of the water in the skin the lining and its joints drew off") = 0.0F;
    Dual<2> weakness MEANING("Standard deviations of its hold the skin had lost when the board came away") = 0.0F;
    Dual<2> washed MEANING("Meters of paste gone beside an open joint or a tie") = 0.0F;
    Band_spectrum stain MEANING("Absorption over scattering the wood added") = 0.0F;
    float gloss MEANING("Share of its roughness the skin lost") = 0.0F;
    metal_surface_properties timber;
    Dual<2> timber_pores;
    Dual<2> left MEANING("Share of the face under fibers of the lining") = 0.0F;
    uint kind = 0U;

    auto finished(const Surface_state body, const Dual<2> skin = 1.0F) const -> Surface_state;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LIFTS]

inline auto material_lifts::laid(const Surface_location at, const Pattern_period period) const -> Lift {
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
    const float guess = metal::floor(level.value / pitch);
    const Dual<2> lower = top(guess);
    const Dual<2> upper = top(guess + 1.0F);
    const auto layer = [&](const float index, const Dual<2> bottom, const Dual<2> ceiling) {
        const uint4 words = hashed(int4(named(index), 1, 0, 0), seed);
        return Lift{ceiling - level, level - bottom, normal_quantile(unit_draws(words).x), words.y, named(index)};
    };
    return level.value < lower.value ? layer(guess - 1.0F, top(guess - 1.0F), lower) : level.value > upper.value ? layer(guess + 1.0F, upper, top(guess + 2.0F)) : layer(guess, lower, upper);
}

[[gnu::always_inline]] inline auto material_lifts::operator()(const Surface_state held) const -> Surface_state {
    const auto placed = [&] {
        const Lift lift = laid(held.site, held.period);
        const Dual<2> gap = min(lift.below, lift.above);
        const Dual<2> seen = lift.visibility(held.site);
        const Dual<2> width = max(2.0F * seam, length(gradient(gap.without_unresolved_variance())));
        const Dual<2> groove = seam > 0.0F ? exp(-max(gap, 0.0F) / width) * -seam : Dual<2>();
        const float shade = lognormal(tone * seen.value, lift.standard) * (1.0F + lift.gathered(*this, held.site));
        return held.with<&Surface_state::surface>(recolored(held.surface, held.surface.base.rgb * shade)).raised(groove * seen);
    };
    return height > 0.0F ? placed() : held;
}

// --- [LINING]

[[gnu::always_inline]] inline auto material_formwork::pressed(const Surface_state held, const Dual<2> tied) const -> Formed_face {
    enum Stream : uint { sheets, openings, crumbs };

    const bool divided = metal::all(panels.size > 0.0F);
    const bool boarded = lumber.wood.ring > 0.0F && metal::max3(transfer, metal::max(thirst, stain), metal::max(gloss, fibers)) > 0.0F;
    const Surface_state blank = held.with<&Surface_state::height, &Surface_state::coat>(Dual<2>(), Dual<2>());
    const Surface_state mold = divided ? Surface_state(panels.laid(blank)) : blank.with<&Surface_state::unit>(with<&Surface_unit::within>(blank.unit, held.stock * wall_axes));
    const Surface_state cast =
        divided
            ? mold.with<&Surface_state::height, &Surface_state::coat, &Surface_state::bed, &Surface_state::unit>(
                  held.height - mold.height, held.coat - mold.coat, held.height - mold.bed, with<&Surface_unit::broken, &Surface_unit::break_depth>(mold.unit, held.unit.broken, held.unit.break_depth))
            : held;
    const Surface_location board = mold.unit.within;
    const uint key = divided ? mold.element : 0U;
    const float standard = divided ? normal_quantile(unit_draws(key, panels.seed, sheets).x) : 0.0F;
    const float fresh = 1.0F / metal::max(uses, 1.0F);

    // --- [CONTACT]

    const auto lined = [&] {
        const Surface_state liner = unformed(held.stock).with<&Surface_state::unit, &Surface_state::element>(mold.unit, key);
        return tooling(liner, sawing, lumber, divided && mold.edge.value < 0.0F ? mold.height : Dual<2>());
    };
    const Wood_sample wood = boarded ? lined() : Wood_sample{};
    const Dual<2> soft = boarded ? saturate(wood.softness() + wood.pore.share) : Dual<2>();
    const Dual<2> pooled = film > 0.0F ? pools(board) * (1.0F - soft) : Dual<2>();
    const auto woven = [&] {
        constexpr float steepness = 0.25F * M_PI_F * M_PI_F;
        const Dual<2> warp = plane_axis(held.site, float2(1.0F, 0.0F)) / weave.x;
        const Dual<2> weft = plane_axis(held.site, float2(0.0F, 1.0F)) / weave.y;
        const Dual<2> seen = frequency_clamp(max(length(gradient(warp)), length(gradient(weft))));
        return (cospi(warp) * cospi(weft) * seen + hidden(warp, steepness, seen.value) + hidden(weft, steepness, seen.value)) * (0.5F * crossing);
    };
    const Dual<2> textile = crossing > 0.0F && metal::all(weave > 0.0F) ? woven() : Dual<2>();
    const Dual<2> wrinkles = folds.active() ? folds.relief(straight_guide(held.site, 0.0F, held.period)) : Dual<2>();
    const Dual<2> lining = boarded ? wood.state.height * metal::sqrt(fresh) : Dual<2>();
    const Dual<2> imprint = (textile + wrinkles - lining) * transfer - pooled * film;

    // --- [LEAKS]

    const auto parted = [&] {
        const float3 pitch = run * float3(panels.size / metal::max(panels.size.x, panels.size.y), 1.0F);
        return patches(undulation(held.site, pitch, branch(panels.seed, openings)), opened);
    };
    const Dual<2> open = divided ? parted() : Dual<2>();
    const auto near = [&](const Dual<2> distance) { return exp(max(distance, 0.0F) / -metal::max(leakage, finest_relief)); };
    const Dual<2> beside = divided ? near(-mold.edge) : Dual<2>();
    const Dual<2> bored = metal::isfinite(tied.value) ? near(tied) : Dual<2>();
    const Dual<2> lost = max(open * beside, bored);
    const Dual<2> drunk = (boarded ? soft : Dual<2>(1.0F)) * (thirst * fresh);

    // --- [STRIPPING]

    constexpr float day = 86400.0F;
    const auto strength = [](const float days) { return days / (4.0F + 0.85F * days); };
    const float set = stripped > 0.0F ? metal::log(strength(1.0F) / strength(stripped / day)) : 0.0F;
    const float hold = set + metal::log(metal::max(1.0F - release, FLT_EPSILON));

    const Surface_state skin = cast.raised(imprint);
    const auto joined = [&] {
        const Dual<2> broken = saturate(0.5F + ruggedness(held.site, metal::max(leakage, finest_relief), metal::exp2(-brownian), branch(panels.seed, crumbs)) * 0.5F);
        const Dual<2> standing = joint.recess < 0.0F ? open * broken : open;
        const Surface_state filling = joint.bedded(cast).raised((1.0F - standing) * joint.recess);
        return pierced(pointed(skin, filling.with<&Surface_state::surface>(held.surface))).with<&Surface_state::stock, &Surface_state::period>(held.stock, held.period);
    };
    return {
        .state = divided ? joined() : skin,
        .datum = cast.height,
        .board = board,
        .draw = key,
        .standard = standard,
        .drawn = saturate(drunk + lost * leak + batch * standard),
        .weakness = hold + adhesion * standard + prying * max(beside, bored) + drunk,
        .washed = lost * washout,
        .stain = Pigment::from(float3(lumber.wood.extractive)).absorption * (stain * fresh * soft.value),
        .gloss = gloss * (1.0F - soft.value) * (1.0F - lost.value) * (1.0F - pooled.value),
        .timber = wood.state.surface,
        .timber_pores = wood.pore.share,
        .left = boarded ? Dual<2>(fibers) : Dual<2>(),
        .kind = wood.state.constituent
    };
}

[[gnu::always_inline]] inline auto Formed_face::finished(const Surface_state body, const Dual<2> skin) const -> Surface_state {
    const Surface_state stained = redyed(body, [&](const Band_spectrum own) { return own + stain * skin.value; });
    const Surface_state pressed = stained.with<&Surface_state::surface>(with<&metal_surface_properties::roughness>(stained.surface, stained.surface.roughness * (1.0F - gloss * skin.value)));
    const Dual<2> covered = left * skin;
    return covered.value > 0.0F ? pressed.replaced(timber, covered, kind, timber_pores) : pressed;
}

// --- [TIES]

inline auto material_ties::placed(const Surface_location at, const Pattern_period period) const -> Tie_site {
    const Repeating_lattice grid = repeating(spacings()[0], period);
    const float2 field = metal::rint(grid.inverse * (at.point.xy - origin));
    const auto tied = [&](const float2 cell) {
        const int4 name(grid.wrapped(int2(cell)), 0, 0);
        const float2 allowance = metal::min(float2(2.0F * tolerance), spacing * 0.5F);
        const float2 center = origin + grid.cell * cell + metal::clamp(normal_quantile(unit_draws(name, seed)).xy * tolerance, -allowance, allowance);
        return Tie_site{plane_axis(at, float2(1.0F, 0.0F)) - center.x, center.y - plane_axis(at, float2(0.0F, 1.0F)), hashed(name + int4(0, 0, 1, 0), seed).x};
    };
    const Tie_site near = tied(field);
    const auto nearest = [&](const uint index, const Tie_site held) {
        const Tie_site next = tied(field + float2(index % 3U, index / 3U) - 1.0F);
        const float2 a(held.across.value, held.above.value);
        const float2 b(next.across.value, next.above.value);
        return metal::length_squared(b) < metal::length_squared(a) ? next : held;
    };
    return tolerance > 0.0F ? fold(Steps<9U>(), near, nearest) : near;
}

[[gnu::always_inline]] inline auto material_ties::operator()(const Surface_state held) const -> Surface_state {
    const auto bored = [&] {
        const Tie_site tie = placed(held.site, held.period);
        const Dual<2> distance = length(tie.across, tie.above);
        const Dual<2> mouth = shape_coverage(distance - radius);
        const float bottom = radius * taper;
        const float slope = radius - bottom;
        const Dual<2> cone = slope > 0.0F ? saturate(0.5F + (0.5F * (radius + bottom) - distance) * (1.0F / metal::max(slope, metal::length(distance.slope)))) : mouth;
        const float bore = bottom * sleeve;
        const Dual<2> hole = cone * depth + (bore * sleeve_depth > 0.0F ? shape_coverage(distance - bore) * sleeve_depth : Dual<2>());
        const Chipped torn = chips.lost(radius - distance, 1.0F - mouth, held.site, tie.key);
        const Dual<2> rise = -max(hole, torn.loss);
        const Dual<2> filled = unit_draws(uint2(tie.key, 0U)).x < plugged ? min(mouth, shape_coverage(rise - plug_rise)) : Dual<2>();
        const Surface_state open = held.with<&Surface_state::wear>(metal::max(held.wear, torn.share.value)).raised(mix(rise, plug_rise, filled));
        const auto closed = [&] { return blended(open, plug.formed(open.with<&Surface_state::constituent>(2U + uint(material_particle_kinds))).surface(), filled); };
        return filled.value > 0.0F ? closed() : open;
    };
    return laid() ? bored() : held;
}

#endif
