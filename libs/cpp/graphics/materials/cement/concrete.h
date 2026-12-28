#pragma once

#include "graphics/materials/aggregates/packing.h"
#include "graphics/materials/layouts/joints.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/application.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/materials/wood/finishing.h"
#include "graphics/materials/wood/log.h"
#include "graphics/materials/wood/sawing.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.5F) material_paste {
    material_constituent cement MEANING("Hardened paste");
    packed_float3 shade COLOR("Color of paste that kept less water");
    float shaded PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mean share of the face that paste takes");
    float cloud PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Size of the largest patch of one shade") USUAL(0.1F, 1.5F);
    float stretch PARAMETER(parameter_unit_one, 0.05F, 20.0F, "Height of a patch over its width") USUAL(0.3F, 3.0F);
    float contrast PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Sharpness of the border between shades") USUAL(0.0F, 0.7F);
    float flour PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of tone between grains of cement and filler") USUAL(0.0F, 0.1F);
    float grain PARAMETER(parameter_unit_meter, 0.00001F, 0.01F, "Distance between those grains") USUAL(0.0002F, 0.001F);
    float relief PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Standard deviation of the skin's height over them");
    float laitance PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face under weak pale fines that bled up");
    uint32_t seed MEANING("Draw of the pour");
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/coverage.h"
    auto formed(const Surface_state held) const -> Particle_bed;
#endif
    STAGE
} material_paste;

typedef struct ROLE(finish, 3.0F) material_lifts {
    float height PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Mean height placed at once, 0 for a single pour") USUAL(0.3F, 1.0F);
    float variation PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Spread of that height over the mean");
    float slump PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Height of the swells along the top of a lift") USUAL(0.02F, 0.15F);
    float reach PARAMETER(parameter_unit_meter, 0.01F, 10.0F, "Distance between those swells");
    float tone PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of tone between lifts") USUAL(0.0F, 0.1F);
    float bleed PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Change of tone at the top of a lift, where fines and water gathered") USUAL(-0.4F, 0.2F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Height over which that change fades") USUAL(0.01F, 0.1F);
    float seam PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Depth of the seam where a lift met one already stiff");
    uint32_t seed MEANING("Draw of the lifts");
#ifdef __METAL_VERSION__
    auto laid(const Surface_location at) const -> struct Lift;
#endif
    STAGE
} material_lifts;

typedef struct ROLE(finish, 1.5F) material_concrete_form {
    material_units panels MEANING("Boards or sheets of the form, with the fin or groove cast between them");
    material_joint joint;
    material_constituent fin MEANING("Paste that ran into the joints, the cast face where none is stated");
    float fin_rise PARAMETER(parameter_unit_meter, -0.1F, 0.1F, "Height it stands out of the joint") USUAL(0.0F, 0.005F);
    float fin_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far its color departs from that of the face toward its own");
    material_sawing sawing MEANING("The cut of the timber lining the form");
    material_log lumber MEANING("The timber whose pores and grain touch the paste");
    material_tooling tooling MEANING("Tool marks on the face of the liner");
    material_strands folds MEANING("Pleats where stiffening paste slipped away from the lining and gathered at its sides");
    float transfer PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the liner relief the paste takes");
    float thirst PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Change of tone where soft wood drank water") USUAL(-0.3F, 0.3F);
    float batch PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of tone between sheets") USUAL(0.0F, 0.15F);
    float leakage PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance from a joint over which lost water darkened the face") USUAL(0.0F, 0.05F);
    float leak PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Change of tone where water escaped at a joint or fold");
    float release PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Gloss a dense face takes from the form");
    float film PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Depth of the thickest pockets of release agent left on the liner") USUAL(0.0F, 0.00005F);
    simd_float2 spread PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Distance between those pockets across and down the liner, 0 for an even coat");
    float retained_fiber_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the contact area covered by wood fibers left in the paste when the form is stripped");
    STAGE
} material_concrete_form;

typedef struct ROLE(finish, 3.0F) material_ties {
    simd_float2 spacing PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between ties across and up, 0 for none") USUAL(0.3F, 1.2F);
    simd_float2 origin PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Place of the first tie");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Radius of the cone at the face") USUAL(0.01F, 0.02F);
    float taper PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Radius at the bottom of the cone over that at the face");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Depth of the cone") USUAL(0.005F, 0.04F);
    float halo PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance over which water lost at the hole darkened the face");
    float tone PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Change of tone at the rim of the hole");
    float tolerance PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of a tie's place");
    float sleeve PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Radius of the hole behind the shelf over that at the bottom of the cone, 0 for none") USUAL(0.4F, 0.8F);
    float sleeve_depth PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Depth of that hole behind the shelf") USUAL(0.0F, 0.05F);
    material_chipping chips MEANING("Chips the cone tore from its mouth");
    material_constituent plug MEANING("Mortar pressed into the hole, matching the cast face where none is stated");
    float plug_rise PARAMETER(parameter_unit_meter, -0.1F, 0.1F, "Height of the plug over the cast face, below 0 for a recessed one") USUAL(-0.01F, 0.002F);
    float plugged PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the holes it closes");
    uint32_t seed MEANING("Draw of the ties");
#ifdef __METAL_VERSION__
    auto placed(const Surface_location at) const -> struct Tie_site;

    auto laid() const -> bool { return metal::all(spacing > 0.0F) && radius > 0.0F; }
#endif
    STAGE
} material_ties;

typedef struct ROLE(finish, 1.0F) material_trowel {
    material_application passes MEANING("Last passes of the blade or float, continuous marks where no pass size is given, empty for a face left as cast");
    float burnish PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Change of tone where the heaviest pass closed the skin") USUAL(-0.5F, 0.0F);
    float gloss PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the roughness that pass removes");
    STAGE
} material_trowel;

typedef struct ROLE(finish, 0.5F) material_dressing {
    material_aggregate aggregate MEANING("Stone and sand in the paste");
    material_exposure exposure MEANING("Paste washed from between them and what falls out");
    material_packing air MEANING("Bubbles trapped against the form");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Depth below the cast face of the plane it is struck or ground to, places lying deeper keeping their skin, 0 where nothing is cut")
        USUAL(0.001F, 0.008F);
    float relief PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Standard deviation of the face a hammer leaves, 0 where it is ground flat");
    float pitch PARAMETER(parameter_unit_meter, 0.0005F, 0.2F, "Distance between blows") USUAL(0.004F, 0.02F);
    float persistence PARAMETER(parameter_unit_one, 0.1F, 0.95F, "Relief each halving of that distance keeps") USUAL(0.4F, 0.7F);
    float bruise PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Gain of tone where a blow crushed the face");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face that lost its skin");
    float patch PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Size of the largest patch of stripped or washed paste");
    float fray PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Variation in adhesion each halving of the patch size keeps, smooth at 0") USUAL(0.4F, 0.7F);
    float tearing PARAMETER(parameter_unit_one, 0.0F, 8.0F, "How much sooner the skin fails beside a joint of the form, in standard deviations of its strength") USUAL(0.0F, 3.0F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of stripping, washing or tool travel");
    float draw PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Stretch of stripped patches, wash and tool marks along that direction");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the unabraded rind of exposed stone") USUAL(0.5F, 0.9F);
    float polish PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the roughness the last abrasive took") USUAL(0.0F, 0.8F);
    uint32_t seed MEANING("Draw of stripping, wash and blows");
    float scour PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the wash depth over its mean") USUAL(0.0F, 0.3F);
#ifdef __METAL_VERSION__
    auto over(const Particle_bed bed, const metal_surface_properties substrate) const -> Surface_state;
#endif
    STAGE
} material_dressing;

typedef struct ROLE(substance, 1.5F) material_concrete {
    material_paste paste;
    material_lifts lifts;
    material_concrete_form form;
    material_ties ties;
    material_trowel trowel;
    material_dressing dressing;
    STAGE
} material_concrete;

#ifdef __METAL_VERSION__

#include "graphics/materials/aggregates/matrix.h"
#include "graphics/shading/fields/gaussian_field.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

struct Lift {
    Dual<2> below;
    Dual<2> above;
    float standard;

    auto fraction() const -> Dual<2> { return saturate(above / (above + below)); }

    auto visibility(const Surface_location at) const -> Dual<2> { return frequency_clamp(safe_div(at.footprint(), above + below)); }
};

struct Tie_site {
    Dual<2> across;
    Dual<2> above;
    float standard;
    uint key;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PASTE]

static inline auto patch_coverage(const Unevenness<float> field, const float share, const float contrast) -> float {
    const auto bordered = [&] {
        const float blend = (1.0F - contrast) * (1.0F - contrast);
        return normal_survival(-(normal_quantile(share) * metal::sqrt(1.0F + blend) + field.standard) * metal::rsqrt(blend + 1.0F - field.seen + FLT_EPSILON));
    };
    return share > 0.0F && share < 1.0F ? bordered() : share;
}

inline auto material_paste::formed(const Surface_state held) const -> Particle_bed {
    constexpr float hurst = 0.55F;
    constexpr float mottling = 0.12F;
    constexpr float densified = 0.25F;
    constexpr float bleached = 0.35F;
    constexpr float powdered = 0.2F;
    constexpr float coarsest = 4.0F;
    constexpr float porous = 0.5F;
    const Surface_location at = held.site * float3(1.0F, 1.0F / stretch, 1.0F);
    const Wander clouds = wander(at.point, cloud, hurst, 1.0F, at.footprint(), seed);
    const float share = patch_coverage(clouds.uneven(0), shaded, contrast);
    const float milk = patch_coverage(clouds.uneven(1), laitance, contrast);
    const auto granulated = [&] {
        const Dual<2> clump = undulation(held.site, grain * coarsest, branch(seed, 1U));
        const Dual<2> fines = undulation(held.site, grain, branch(seed, 2U));
        return (clump + fines * brownian) * metal::rsqrt(1.0F + brownian * brownian);
    };
    const Dual<2> speck = flour + relief > 0.0F ? granulated() : Dual<2>();
    const float3 tone = metal::mix(float3(cement.solved().color), float3(shade), share) * (uneven(speck, flour).value * clouds.uneven(2)(mottling * share));
    const auto skin = with<&metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness>(
        recolored(cement.surface(), metal::mix(tone, metal::sqrt(tone), bleached * milk)), metal::saturate(cement.roughness * (1.0F - densified * share) + powdered * milk), porous);
    return {held.with<&Surface_state::surface, &Surface_state::constituent>(skin, 0U), speck * relief};
}

inline auto material_paste::operator()(const Surface_state held) const -> Surface_state { return formed(held).surface(); }

// --- [LIFTS]

inline auto material_lifts::laid(const Surface_location at) const -> Lift {
    constexpr float farthest = 3.0F;
    const float swell = metal::min(slump, height * (1.0F - variation) / (2.0F * farthest));
    const Dual<2> level = plane_axis(at, float2(0.0F, 1.0F));
    const auto top = [&](const float index) -> Dual<2> {
        const float strayed = variation * (unit_draws(int4(int(index), 0, 0, 0), seed).x - 0.5F);
        return undulation(at * float3(1.0F, 0.0F, 0.0F), reach, branch(seed, as_type<uint>(int(index)))) * swell + (index + strayed) * height;
    };
    const float guess = metal::floor(level.value / height);
    const Dual<2> lower = top(guess);
    const Dual<2> upper = top(guess + 1.0F);
    const auto layer = [&](const float index, const Dual<2> bottom, const Dual<2> ceiling) {
        return Lift{ceiling - level, level - bottom, normal_quantile(unit_draws(int4(int(index), 1, 0, 0), seed).x)};
    };
    return level.value < lower.value ? layer(guess - 1.0F, top(guess - 1.0F), lower) : level.value > upper.value ? layer(guess + 1.0F, upper, top(guess + 2.0F)) : layer(guess, lower, upper);
}

inline auto material_lifts::operator()(const Surface_state held) const -> Surface_state {
    const auto placed = [&] {
        const Lift lift = laid(held.site);
        const Dual<2> gap = min(lift.below, lift.above);
        const Dual<2> seen = lift.visibility(held.site);
        const float fines =
            bleed * metal::mix(safe_div(depth, height) * -expm1(-safe_div(height, depth, INFINITY)), metal::exp(-safe_div(metal::max(lift.below.value, 0.0F), depth, INFINITY)), seen.value);
        const Dual<2> width = max(2.0F * seam, length(gradient(gap.without_unresolved_variance())));
        const Dual<2> groove = seam > 0.0F ? exp(-max(gap, 0.0F) / width) * -seam : Dual<2>();
        return held.with<&Surface_state::surface>(recolored(held.surface, held.surface.base.rgb * (lognormal(tone * seen.value, lift.standard) * (1.0F + fines)))).raised(groove * seen);
    };
    return height > 0.0F ? placed() : held;
}

// --- [FORMWORK]

inline auto material_concrete_form::operator()(const Surface_state held) const -> Surface_state {
    const bool divided = metal::all(panels.size > 0.0F);
    const bool timber = lumber.wood.ring > 0.0F && (transfer > 0.0F || thirst != 0.0F || release > 0.0F || film > 0.0F || retained_fiber_share > 0.0F);
    const auto printed = [&] {
        const Surface_state blank = held.with<&Surface_state::height, &Surface_state::coat>(Dual<2>(), Dual<2>());
        const Surface_state mold = panels.laid(blank);
        const Surface_state cast =
            divided ? mold.with<&Surface_state::height, &Surface_state::coat, &Surface_state::bed>(held.height - mold.height, held.coat - mold.coat, held.height - mold.bed) : held;
        const Surface_location stock = mold.stock;
        const Surface_location within = mold.unit.within * wall_axes;
        const Surface_location face{float3(within.point.xy, stock.point.z), float3(within.dx.xy, stock.dx.z), float3(within.dy.xy, stock.dy.z)};
        const uint key = mold.element;
        const float standard = normal_quantile(unit_draws(key, 3U, 5U).x);
        const auto lined = [&] {
            const Surface_state liner = unformed(held.stock).with<&Surface_state::unit, &Surface_state::element>(mold.unit, key);
            const Dual<2> profile = divided ? mold.height - mold.bed : Dual<2>();
            return tooling(liner, sawing, lumber, profile);
        };
        const Wood_sample wood = timber ? lined() : Wood_sample{};
        const Dual<2> uptake = timber ? saturate(wood.softness() + wood.pore.share) : Dual<2>();
        const auto slipped = [&] {
            const float drift = 0.5F * folds.width * metal::sin(metal::min(folds.orientation_spread, M_PI_2_F));
            const Dual<2> sag = ruggedness(held.site, folds.length, metal::exp2(-brownian), branch(folds.seed, 1U)) * drift;
            return folds.relief(straight_guide(held.site, 0.0F).steered(sag));
        };
        const Dual<2> pleats = folds.active() ? slipped() : Dual<2>();
        const Dual<2> parting = saturate(-pleats * safe_div(1.0F, metal::abs(folds.depth)));
        const Dual<2> contact = 1.0F - parting;
        const float seam = divided && leakage > 0.0F ? metal::exp(metal::min(mold.edge.value, 0.0F) / leakage) : 0.0F;
        const float lost = metal::mix(seam, 1.0F, parting.value);
        const float tone = lognormal(batch, standard) * (1.0F + thirst * uptake.value * contact.value) * (1.0F + leak * lost);
        const auto pooled = [&] {
            const Dual<2> deposit = undulation(face, spread.xyx, branch(key, panels.seed));
            return smootherstep(saturate(0.5F + deposit * (0.5F / farthest_deviation)));
        };
        const Dual<2> oil = film > 0.0F ? (metal::all(spread > 0.0F) ? pooled() : Dual<2>(1.0F)) * (1.0F - uptake) : Dual<2>();
        const float polished = release * (1.0F - uptake.value) * (1.0F - lost) * (1.0F - oil.value);
        const Dual<2> imprint = pleats - (wood.state.height * transfer + film * oil) * contact;
        const Surface_state paste = cast.with<&Surface_state::surface>(recolored(held.surface, held.surface.base.rgb * tone, polished)).raised(imprint);
        const auto stripped = [&] {
            const Dual<2> retained = contact * retained_fiber_share;
            return paste.replaced(wood.state.surface, retained, 3U + uint(material_particle_kinds) + wood.state.constituent).with<&Surface_state::pores>(mix(paste.pores, wood.pore.share, retained));
        };
        const Surface_state pressed = timber && retained_fiber_share > 0.0F ? stripped() : paste;
        const auto joined = [&] {
            const auto run = fin.stated() ? recolored(fin.surface(held.surface), metal::mix(paste.surface.base.rgb, float3(fin.solved().color), fin_share)) : paste.surface;
            return pointed(pressed, joint.bedded(cast).with<&Surface_state::surface>(run).raised(fin_rise)).with<&Surface_state::stock, &Surface_state::period>(held.stock, held.period);
        };
        return divided ? pierced(joined()) : pressed;
    };
    return divided || timber || release > 0.0F || film > 0.0F || folds.active() ? printed() : held;
}

// --- [FORM_TIES]

inline auto material_ties::placed(const Surface_location at) const -> Tie_site {
    const float2 field = metal::rint((at.point.xy - origin) / spacing);
    const auto tied = [&](const float2 cell) {
        const float4 set = normal_quantile(unit_draws(int4(int2(cell), 0, 0), seed));
        const float2 allowance = metal::min(float2(2.0F * tolerance), spacing * 0.5F);
        const float2 center = origin + cell * spacing + metal::clamp(set.xy * tolerance, -allowance, allowance);
        return Tie_site{plane_axis(at, float2(1.0F, 0.0F)) - center.x, plane_axis(at, float2(0.0F, 1.0F)) - center.y, set.z, hashed(int4(int2(cell), 1, 0), seed).x};
    };
    const Tie_site near = tied(field);
    return tolerance > 0.0F ? fold(Steps<9U>(),
                                  near,
                                  [&](const uint index, const Tie_site held) {
                                      const Tie_site next = tied(field + float2(index % 3U, index / 3U) - 1.0F);
                                      const float2 a(held.across.value, held.above.value);
                                      const float2 b(next.across.value, next.above.value);
                                      return metal::length_squared(b) < metal::length_squared(a) ? next : held;
                                  })
                            : near;
}

inline auto material_ties::operator()(const Surface_state held) const -> Surface_state {
    const auto bored = [&] {
        constexpr float unevenness = 0.5F;
        const Tie_site tie = placed(held.site);
        const Dual<2> x = tie.across;
        const Dual<2> y = tie.above;
        const Dual<2> distance = length(x, y);
        const Dual<2> mouth = shape_coverage(distance - radius);
        const float bottom = radius * taper;
        const float run = radius - bottom;
        const Dual<2> cone = run > 0.0F ? saturate(0.5F + (0.5F * (radius + bottom) - distance) * (1.0F / metal::max(run, metal::length(distance.slope)))) : mouth;
        const float bore = bottom * sleeve;
        const Dual<2> bored_out = cone * depth + (bore * sleeve_depth > 0.0F ? shape_coverage(distance - bore) * sleeve_depth : Dual<2>());
        const uint key = tie.key;
        const Chipped torn = chips.lost(radius - distance, 1.0F - mouth, held.site, key);
        const Dual<2> rise = -max(bored_out, torn.loss);
        const Dual<2> filled = unit_draws(uint2(key, 0U)).x < plugged ? min(mouth, shape_coverage(rise - plug_rise)) : Dual<2>();
        const float lost = halo > 0.0F ? tone * metal::exp(-metal::max(distance.value - radius, 0.0F) / halo) * lognormal(unevenness, tie.standard) : 0.0F;
        const auto exposed = recolored(held.surface, held.surface.base.rgb * (1.0F + lost * (1.0F - mouth.value)));
        const Surface_state open = held.with<&Surface_state::surface, &Surface_state::wear>(exposed, metal::max(held.wear, torn.share.value)).raised(mix(rise, plug_rise, filled));
        return filled.value > 0.0F ? open.replaced(plug.stated() ? plug.surface() : held.surface, filled, 2U + uint(material_particle_kinds)) : open;
    };
    return laid() ? bored() : held;
}

// --- [FINISHING]

inline auto material_trowel::operator()(const Surface_state held) const -> Surface_state {
    const auto worked = [&] {
        const Application_sample hand = passes.laid(held.site, 0.0F, 0.0F, held.period);
        const float closed = metal::saturate(hand.cover.value * hand.load.value / (1.0F + passes.load));
        const auto pressed = recolored(held.surface, held.surface.base.rgb * (1.0F + burnish * closed), gloss * closed);
        return held.with<&Surface_state::surface, &Surface_state::wear>(pressed, metal::max(held.wear, closed)).raised(hand.rise * hand.cover);
    };
    const bool stippled = passes.relief > 0.0F && metal::all(float2(passes.stipple) > 0.0F);
    return passes.pass.x > 0.0F || passes.marks.active() || stippled ? worked() : held;
}

inline auto material_dressing::over(const Particle_bed bed, const metal_surface_properties substrate) const -> Surface_state {
    const bool cutting = depth + relief > 0.0F;
    const Surface_state held = cutting ? bed.surface() : bed.state;
    const Aggregate_sample bubble = air.volume > 0.0F ? air.pores(held.site) : Aggregate_sample{};
    const Dual<2> grains = cutting ? bubble.relief : bed.grains + bubble.relief;
    const Dual<2> voids = bubble.occupied_share();
    const Surface_state cast = held.with<&Surface_state::height, &Surface_state::coat, &Surface_state::pores>(Dual<2>(), Dual<2>(), mix(held.pores, 1.0F, voids));
    const auto untouched = [&] { return cast.with<&Surface_state::surface>(phase_mixed(held.surface, substrate, voids.value)).raised(grains); };
    const Surface_location at = held.stock;
    const float2 heading = bearing(direction);
    const float stride = metal::exp2(4.0F * draw);
    const metal::float3x3 pull(float3(heading.x / stride, -heading.y, 0.0F), float3(heading.y / stride, heading.x, 0.0F), float3(0.0F, 0.0F, 1.0F));
    const Dual<2> blow = relief * pitch > 0.0F ? ruggedness(pull * at, pitch, persistence, seed) * relief : Dual<2>();
    const Dual<2> level = blow - depth;
    const auto detached = [&] {
        const Dual<2> weakness = ruggedness(pull * at, patch, fray, branch(seed, 1U));
        const float spread = metal::length(float2(depth, relief));
        const Dual<2> fracture = relief * pitch > 0.0F ? (depth * weakness - blow) / spread : weakness;
        const float reach = metal::min(patch, metal::max(pitch, depth));
        const auto stripped = [&] {
            const Dual<2> raised = max(held.coat - held.bed, 0.0F);
            const Dual<2> leverage = raised / (raised + metal::max(spread, finest_relief));
            return exp(-abs(held.edge) / reach) * (1.0F + leverage) * tearing;
        };
        const Dual<2> pry = tearing * reach > 0.0F && metal::isfinite(held.bed.value) ? stripped() : Dual<2>();
        return positive_share(fracture + pry + normal_quantile(share));
    };
    const Dual<2> bare = share > 0.0F && share < 1.0F && patch > 0.0F ? detached() : Dual<2>(share);
    const Dual<2> clearance = level - held.height;
    const Dual<2> reached = cutting ? bare * (clearance.variance > 0.0F ? positive_share(-clearance) : shape_coverage(clearance)) : bare;
    const auto dressed_height = [&](const Dual<2>& top) {
        const Dual<2> gap = level - top;
        const auto struck = [&] {
            const float deviation = metal::sqrt(gap.variance);
            const float standard = gap.value / deviation;
            const float contact = normal_survival(standard);
            const float density = normal_density(standard);
            const float drop = deviation * density;
            const Dual<2> faces = mix(top, level, Dual<2>(contact, 0.0F, metal::float2x2(0.0F), contact * (1.0F - contact)));
            const auto bend = faces.curvature - Dual<2>::outer(gap.slope, gap.slope * (density / deviation));
            const float variance = metal::fdim(faces.variance, drop * (drop + gap.value * (1.0F - 2.0F * contact)));
            return mix(top, Dual<2>(faces.value - drop, faces.slope, bend, variance, faces.slope_covariance), bare);
        };
        return !cutting || reached.value == 0.0F ? top : gap.variance > 0.0F ? struck() : mix(top, min(top, level), reached);
    };
    const auto dressed = [&] {
        const auto scoured = [&] {
            const Dual<3> spray = gradient_noise(branch(seed, 2U)).scaled(1.0F / patch)(pull * at);
            return exposure.recess * max(1.0F + along(spray, pull * at) * (scour / noise_deviation), 0.0F);
        };
        const Dual<2> wash = scour * patch * exposure.recess > 0.0F ? scoured() : Dual<2>(exposure.recess);
        const float crushed = relief > 0.0F ? metal::saturate(0.5F - blow.value / (2.0F * relief)) : 0.0F;
        const auto finished = [&](const metal_surface_properties& surface, const float contact) {
            return recolored(surface, surface.base.rgb * (1.0F + bruise * crushed * contact), polish * contact);
        };
        const auto shown = [&](const Particle_mineral& kind, const Aggregate_sample& sample) -> Particle_finish {
            constexpr float hemisphere_contact = 0.5F;
            const auto crown = [&] {
                const float3 slope = metric_slope(at, sample.crown);
                const float upright = metal::rsqrt(1.0F + metal::length_squared(slope.xy) + slope.z);
                return upright * metal::saturate(1.0F + sample.crown.value / wash.value);
            };
            const float projected = wash.value > 0.0F ? (sample.share.value > 0.0F ? crown() : hemisphere_contact) : 1.0F;
            const float contact = projected * (1.0F - sample.loosened);
            const float scar = roughness * roughness * metal::mix(1.0F, kind.abrasion.value, contact);
            const float rind = metal::sqrt(metal::saturate(metal::length(float2(kind.surface.roughness * kind.surface.roughness, scar))));
            return {.surface = finished(with<&metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness>(kind.surface, rind, metal::sqrt(scar)), contact)};
        };
        const float rinsed = metal::saturate(safe_div(wash.value, aggregate.packing.film, float(wash.value > 0.0F)));
        const float coarse = metal::mix(substrate.diffuse_roughness, roughness, metal::max(rinsed, crushed));
        const auto broken = with<&metal_surface_properties::diffuse_roughness>(substrate, coarse);
        const auto paste = cutting ? broken : phase_mixed(held.surface, broken, rinsed);
        const Surface_state body = cast.with<&Surface_state::surface, &Surface_state::wear>(finished(paste, 1.0F), 1.0F);
        const Surface_state opened = aggregate({body, grains}, {.settings = exposure, .depth = wash, .level = level}, shown);
        return reached.value < 1.0F ? blended(untouched(), opened, reached) : opened;
    };
    const Surface_state finish = reached.value > 0.0F ? dressed() : untouched();
    return finish.with<&Surface_state::height, &Surface_state::coat>(dressed_height(held.height) + finish.height, dressed_height(held.coat) + finish.coat);
}

inline auto material_dressing::operator()(const Surface_state held) const -> Surface_state { return over({held, {}}, held.surface); }

// --- [CONCRETE]

inline auto material_concrete::operator()(const Surface_state held) const -> Surface_state {
    const Particle_bed poured = paste.formed(held);
    const Surface_state core = poured.state >> lifts;
    return dressing.over({core >> form >> ties >> trowel, poured.grains}, core.surface);
}

#endif
