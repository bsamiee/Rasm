#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../aggregates/packing.h"
#include "../coatings/strokes.h"
#include "../layouts/joints.h"
#include "../layouts/units.h"
#include "../stage.h"
#include "../structure/fractures.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.5F) material_paste {
    material_constituent cement MEANING("Hardened paste of the skin");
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
    material_constituent fin MEANING("Paste that ran into the joints");
    float fin_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far its color departs from that of the face toward its own");
    float grain PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Relief of the wood printed in the face") USUAL(0.0F, 0.001F);
    float ring PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Distance between the hard rings of that wood") USUAL(0.002F, 0.01F);
    float knot_spacing PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Mean distance between knots along a board, 0 for clear wood") USUAL(0.4F, 2.0F);
    float knot PARAMETER(parameter_unit_meter, 0.001F, 0.2F, "Radius of the largest knot");
    float saw PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Height of the deepest saw mark across the grain");
    float saw_spacing PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Mean distance between saw marks, each board having its own") USUAL(0.002F, 0.02F);
    float thirst PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Change of tone where soft wood drank water") USUAL(-0.3F, 0.3F);
    float batch PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of tone between sheets") USUAL(0.0F, 0.15F);
    float leakage PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance from a joint over which lost water darkened the face") USUAL(0.0F, 0.05F);
    float leak PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Change of tone at the joint itself");
    float release PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Gloss a dense face takes from the form");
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
    material_breaks breaks MEANING("Chips the cone tore from its mouth");
    material_constituent plug MEANING("Mortar pressed into the hole, its relief where its face sits, negative behind the cast face");
    float plugged PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the holes it closes");
    uint32_t seed MEANING("Draw of the ties");
    STAGE
} material_ties;

typedef struct ROLE(finish, 1.0F) material_trowel {
    material_strokes passes MEANING("Last passes of the blade, those it skipped leaving the face open, no side to them for a face left as cast");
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
    float patch PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Size of the largest place that lost it");
    float fray PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How ragged the border of such a place runs, smooth at 0") USUAL(0.1F, 0.5F);
    float tearing PARAMETER(parameter_unit_one, 0.0F, 8.0F, "How much sooner the skin fails beside a joint of the form, in standard deviations of its strength") USUAL(0.0F, 3.0F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the stones where nothing polished them") USUAL(0.5F, 0.9F);
    float polish PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the roughness the last abrasive took") USUAL(0.0F, 0.8F);
    uint32_t seed MEANING("Draw of the blows");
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

#include "../aggregates/matrix.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

struct Lift {
    Dual<2> below;
    Dual<2> above;
    float standard;
};

static inline auto line_noise(const Dual<2> place, const uint field) -> Dual<2> {
    const float seen = noise_visibility(metal::length(place.slope));
    const float4 noise = gradient_noise_slope(place.value, field);
    return place.mapped(seen * noise.w, seen * noise.x);
}

static inline auto patched(const Unevenness field, const float share, const float contrast) -> float {
    const auto bordered = [&] {
        const float blend = (1.0F - contrast) * (1.0F - contrast);
        return normal_survival(-(normal_quantile(share) * metal::sqrt(1.0F + blend) + field.standard) * metal::rsqrt(blend + 1.0F - field.seen + FLT_EPSILON));
    };
    return share > 0.0F && share < 1.0F ? bordered() : share;
}

// --- [CASTING]

inline auto material_paste::operator()(const Surface_state held) const -> Surface_state {
    constexpr float hurst = 0.55F;
    constexpr float mottling = 0.12F;
    constexpr float densified = 0.25F;
    constexpr float bleached = 0.35F;
    constexpr float powdered = 0.2F;
    constexpr float persistence = 0.8F;
    constexpr float coarsest = 4.0F;
    constexpr float porous = 0.5F;
    const Surface_location at = held.site * float3(1.0F, 1.0F / stretch, 1.0F);
    const Wander clouds = wander(at.point, cloud, hurst, 1.0F, at.footprint(), seed);
    const float share = patched(clouds.uneven(0), shaded, contrast);
    const float milk = laitance * patched(clouds.uneven(1), laitance, contrast);
    const Dual<2> speck = flour + relief > 0.0F ? ruggedness(held.site, grain * coarsest, persistence, branch(seed, 1U)) : Dual<2>();
    const float3 tone = metal::mix(float3(cement.color), float3(shade), share) * (uneven(speck)(flour) * clouds.uneven(2)(mottling * share));
    const auto skin = with<&metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness>(
        recolored(surfaced(cement), metal::mix(tone, metal::sqrt(tone), bleached * milk)), metal::saturate(cement.roughness * (1.0F - densified * share) + powdered * milk), porous);
    return held.with<&Surface_state::surface, &Surface_state::constituent>(skin, 0U).raised(speck * relief);
}

inline auto material_lifts::laid(const Surface_location at) const -> Lift {
    constexpr float farthest = 3.0F;
    const float swell = metal::min(slump, height * (1.0F - variation) / (2.0F * farthest));
    const Dual<2> level = plane_axis(at, float2(0.0F, 1.0F));
    const auto top = [&](const float index) -> Dual<2> {
        const float strayed = variation * (unit_draws(int4(int(index), 0, 0, 0), seed).x - 0.5F);
        return undulation(at * float3(1.0F, 0.0F, 0.0F), reach, branch(seed, as_type<uint>(int(index)))) * swell + (index + strayed) * height;
    };
    const float guess = metal::floor(level.value / height);
    const float index = guess + float(level.value > top(guess + 1.0F).value) - float(level.value < top(guess).value);
    return {top(index + 1.0F) - level, level - top(index), normal_quantile(unit_draws(int4(int(index), 1, 0, 0), seed).x)};
}

inline auto material_lifts::operator()(const Surface_state held) const -> Surface_state {
    const auto placed = [&] {
        const Lift lift = laid(held.site);
        const Dual<2> gap = min(lift.below, lift.above);
        const float fines = bleed * metal::exp(-metal::max(lift.below.value, 0.0F) / metal::max(depth, FLT_MIN));
        const Dual<2> groove = seam > 0.0F ? exp(max(gap, 0.0F) * (-1.0F / metal::max(2.0F * seam, metal::length(gap.slope)))) * -seam : Dual<2>();
        return held.with<&Surface_state::surface>(retoned(held.surface, lognormal(tone, lift.standard) * (1.0F + fines))).raised(groove);
    };
    return height > 0.0F ? placed() : held;
}

inline auto material_concrete_form::operator()(const Surface_state held) const -> Surface_state {
    const auto printed = [&] {
        const Laid_unit panel = panels.laid(held);
        const Surface_location stock = panel.state.stock;
        const uint key = panel.state.element;
        const float standard = normal_quantile(unit_draws(pcg(uint3(key, 3U, 5U))).x);
        const auto wood = [&]() -> Dual<2> {
            constexpr float lengthening = 0.08F;
            constexpr float fiber = 0.12F;
            constexpr float fibrous = 0.35F;
            constexpr float slender = 0.45F;
            constexpr float heart = 0.05F;
            constexpr float growth_rings = 6.0F;
            constexpr float smallest = 0.4F;
            constexpr float margin = 0.2F;
            constexpr float swerve = 1.6F;
            constexpr float recovery = 1.1F;
            constexpr float rim = 0.75F;
            constexpr float bark = 0.2F;
            constexpr float2 trunks(64.0F, 16.0F);
            const Surface_location grown = stock * float3(lengthening, 1.0F, 1.0F);
            const Dual<2> bent = along(broken_face({.amplitude = 3.0F * ring, .reach = 12.0F * ring, .hurst = 0.6F, .ductility = 1.0F}, grown, key), grown);
            const Dual<2> across = plane_axis(stock, float2(0.0F, 1.0F));
            const Dual<2> lengthwise = plane_axis(stock, float2(1.0F, 0.0F));
            const auto ringed = [&](const Dual<2> pushed) {
                const Dual<2> rings = line_noise((across + bent - pushed) * (1.0F / ring) + trunks.x * standard, key);
                return rings + line_noise((across + bent) * (1.0F / (fiber * ring)) + trunks.y * standard, key + 1U) * fibrous;
            };
            const auto knotted = [&] {
                const float place = metal::floor(lengthwise.value / knot_spacing);
                const float4 spot = unit_draws(pcg(uint4(key, as_type<uint>(int(place)), 7U, 9U)));
                const float size = knot * metal::mix(smallest, 1.0F, spot.z);
                const Dual<2> x = (lengthwise - (place + metal::mix(margin, 1.0F - margin, spot.x)) * knot_spacing) * (slender / size);
                const Dual<2> y = (across - across.value + panel.local.y - (2.0F * spot.y - 1.0F) * panel.half_extent.y) * (1.0F / size);
                const Dual<2> radius = sqrt(x * x + y * y + heart);
                return mix(ringed(y * exp(radius * -recovery) * (swerve * size)), line_noise(radius * growth_rings, key + 2U), coverage(radius - rim, bark));
            };
            return knot_spacing * knot > 0.0F ? knotted() : ringed(Dual<2>());
        };
        const Dual<2> print = grain > 0.0F || thirst != 0.0F ? wood() : Dual<2>();
        const auto kerfed = [&]() -> Dual<2> {
            constexpr float blade = 0.4F;
            constexpr float lean = 0.12F;
            constexpr float variety = 0.5F;
            const float4 draw = signed_draws(pcg(uint4(key, 3U, 6U, 0U)));
            const Dual<2> up = plane_axis(stock, float2(0.0F, 1.0F)) - stock.point.y + panel.local.y;
            const Dual<2> feed = (plane_axis(stock, float2(1.0F, 0.0F)) + up * (lean * draw.x) + up * up * (0.5F * draw.y / blade)) * (1.0F / (saw_spacing * metal::exp2(variety * draw.z)));
            const float stroke = metal::floor(feed.value);
            const float within = feed.value - stroke;
            const float deep = 4.0F * noise_visibility(metal::length(feed.slope)) * unit_draws(pcg(uint3(key, as_type<uint>(int(stroke)), 7U))).x;
            return feed.mapped(deep * within * (1.0F - within), deep * (1.0F - 2.0F * within), -2.0F * deep);
        };
        const Dual<2> sawn = saw > 0.0F && saw_spacing > 0.0F ? kerfed() : Dual<2>();
        constexpr float absorbed = 1.6F;
        const float lost = leakage > 0.0F ? leak * metal::exp(metal::min(panel.state.edge.value, 0.0F) / leakage) : 0.0F;
        const float tone = lognormal(batch, standard) * (1.0F + absorbed * thirst * print.value) * (1.0F + lost);
        const Surface_state face = panel.state.with<&Surface_state::surface>(retoned(panel.state.surface, tone, release)).raised(print * grain + sawn * saw);
        const auto run = recolored(surfaced(fin, held.surface), metal::mix(face.surface.base.rgb, float3(fin.color), fin_share));
        return pointed(face, joint.bedded(panel.state).with<&Surface_state::surface>(run)).with<&Surface_state::stock>(held.stock);
    };
    return metal::all(panels.size > 0.0F) ? printed() : held;
}

inline auto material_ties::operator()(const Surface_state held) const -> Surface_state {
    const auto bored = [&] {
        constexpr float farthest = 2.0F;
        constexpr float unevenness = 0.5F;
        const float2 place = metal::rint((held.site.point.xy - origin) / spacing);
        const float4 set = normal_quantile(unit_draws(int4(int2(place), 0, 0), seed));
        const float2 center = origin + place * spacing + metal::clamp(set.xy, -farthest, farthest) * tolerance;
        const Dual<2> x = plane_axis(held.site, float2(1.0F, 0.0F)) - center.x;
        const Dual<2> y = plane_axis(held.site, float2(0.0F, 1.0F)) - center.y;
        const Dual<2> distance = length(x, y);
        const Dual<2> mouth = coverage(distance - radius);
        const Dual<2> cone = saturate((radius - distance) * (1.0F / metal::max3(radius * (1.0F - taper), metal::length(distance.slope), FLT_MIN)));
        const Dual<2> bored_out = cone * depth + (sleeve > 0.0F ? coverage(distance - radius * taper * sleeve) * sleeve_depth : Dual<2>());
        const uint key = hashed(int4(int2(place), 1, 0), seed).x;
        const bool torn = breaks.share * breaks.size > 0.0F && distance.value < radius + breaks.size;
        const Dual<2> rise = -max(bored_out, torn ? breaks.lost(radius - distance, -safe_normalize(float2(x.value, y.value)), held.site, key) : Dual<2>());
        const Dual<2> filled = unit_draws(uint2(key, 0U)).x < plugged ? min(mouth, coverage(rise - plug.relief)) : Dual<2>();
        const float lost = tone * metal::exp(-metal::max(distance.value - radius, 0.0F) / metal::max(halo, FLT_MIN)) * lognormal(unevenness, set.z);
        const Surface_state open = held.with<&Surface_state::surface>(retoned(held.surface, 1.0F + lost * (1.0F - mouth.value))).raised(mix(rise, plug.relief, filled));
        return filled.value > 0.0F ? open.replaced(surfaced(plug), filled, 2U + uint(material_packing_grades)) : open;
    };
    return metal::all(spacing > 0.0F) && radius > 0.0F ? bored() : held;
}

// --- [FINISHING]

inline auto material_trowel::operator()(const Surface_state held) const -> Surface_state {
    const auto worked = [&] {
        const Stroked hand = passes.laid(held.site, 0.0F);
        const float closed = metal::saturate(hand.cover.value * hand.load.value / (1.0F + passes.load));
        const auto pressed = retoned(roughened(held.surface, hand.spread, held.site), 1.0F + burnish * closed, gloss * closed);
        return held.with<&Surface_state::surface, &Surface_state::wear>(pressed, metal::max(held.wear, closed)).raised(hand.rise);
    };
    return passes.pass.x > 0.0F ? worked() : held;
}

inline auto material_dressing::operator()(const Surface_state held) const -> Surface_state {
    struct Struck {
        float bare;
        Dual<2> blow;
        Dual<2> level;
    };

    const auto struck = [&](const Surface_location place) -> Struck {
        constexpr float sharpness = 0.8F;
        constexpr float lip = 0.1F;
        const auto worn = [&] {
            const Unevenness strength = wander(place.point, patch, 1.0F - fray, 1.0F, place.footprint(), branch(seed, 1U)).uneven(0);
            const float torn = tearing > 0.0F ? tearing * metal::exp(metal::min(held.edge.value, 0.0F) / (lip * patch)) : 0.0F;
            return patched(Unevenness{strength.standard + torn, strength.seen}, share, sharpness);
        };
        const float bare = share > 0.0F && share < 1.0F ? worn() : share;
        const Dual<2> blow = relief * pitch > 0.0F ? ruggedness(place, pitch, persistence, seed) * relief : Dual<2>();
        return {bare, blow, min(blow - depth, 0.0F) * bare};
    };
    const Surface_location at = held.stock;
    const float3 normal = face_normal(at);
    const Struck here = struck(at);
    const Dual<2> above = here.level - held.height;
    const bool cutting = depth + relief > 0.0F;
    const Dual<2> reached = cutting ? coverage(above) : Dual<2>(1.0F);
    const float bruised = 1.0F + bruise * metal::saturate(0.5F + safe_div(here.blow.value, 2.0F * relief));
    const auto finished = [&](const metal_surface_properties surface) { return retoned(surface, bruised, polish); };
    const auto shown = [&](const metal_surface_properties stone) {
        return finished(with<&metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness>(stone, metal::max(stone.roughness, roughness), roughness));
    };
    const auto washed = [&](const float3 place) {
        const Struck there = struck({place - normal * metal::dot(place - at.point, normal), at.dx, at.dy});
        return Dual<3>(exposure.recess * there.bare + here.level.value - there.level.value);
    };
    const Packed bubble = air.pores(held.site);
    const Surface_state left = held.with<&Surface_state::pores>(bubble.taken()).raised(bubble.relief);
    const auto dressed = [&] {
        const Surface_state body = left.with<&Surface_state::surface, &Surface_state::wear>(phase_mixed(held.surface, finished(held.surface), here.bare), metal::max(held.wear, here.bare))
                                       .raised(cutting ? min(above, 0.0F) * here.bare : Dual<2>());
        return aggregate(body, at, exposure, washed, unobstructed, shown, here.level);
    };
    const Surface_state opened = here.bare * reached.value > 0.0F ? dressed() : left;
    return reached.value < 1.0F ? blended(left, opened, reached) : opened;
}

inline auto material_concrete::operator()(const Surface_state held) const -> Surface_state { return held >> paste >> lifts >> form >> ties >> trowel >> dressing; }

#endif
