#pragma once

#include "fractures.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/weathering/fronts.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "constituents.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/gaussian_field.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __METAL_VERSION__

struct Layer_hold {
    Dual<2> thickness MEANING("Thickness here over the mean of the layer") = 1.0F;
    Dual<2> rate MEANING("How much faster the layer lets go here, for what it alone knows") = 1.0F;
    Dual<2> weakness MEANING("Standard deviations of its hold lost here, for a tear") = 0.0F;
    Dual<2> broken MEANING("Share of the ground that broke away after the layer was laid") = 0.0F;
    uint draw MEANING("Piece that lets go by itself") = 0U;
};

struct Layer_loss {
    Dual<2> share MEANING("Area lost, with the variance a texel hides") = 0.0F;
    Dual<2> inside MEANING("Meters to the broken edge, negative where the layer is gone") = INFINITY;
    Dual<2> lift MEANING("Meters the layer curls or stands off") = 0.0F;
    Dual<2> removed MEANING("Meters gone from its top where it leaves in sheets, infinite where it leaves whole") = INFINITY;
    Dual<2> crazed MEANING("Weight of its cracks here") = 1.0F;
    float since MEANING("Years since the face was bared") = INFINITY;
    Dual<2> loosened MEANING("Share of the area standing off, broken or not") = 0.0F;
    Dual<2> standing MEANING("Years since it lifted here, 0 where it still holds") = 0.0F;

    auto beside(const float reach) const -> Dual<2> { return reach > 0.0F && metal::isfinite(inside.value) ? exp(max(inside, 0.0F) * (-1.0F / reach)) : Dual<2>(); }

    auto joined(const Layer_loss other) const -> Layer_loss {
        return {
            1.0F - (1.0F - share) * (1.0F - other.share),
            min(inside, other.inside),
            max(lift, other.lift),
            select(removed, other.removed, other.share.value > share.value),
            crazed * other.crazed,
            metal::min(since, other.since),
            max(loosened, other.loosened),
            max(standing, other.standing)
        };
    }
};

#endif

typedef struct material_blisters {
    float spacing PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between places where a layer can stand off its ground");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those places that lifted");
    float radius PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Radius of the largest place") USUAL(0.001F, 0.3F);
    float rise PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance the layer stands off at the middle of it") USUAL(0.0002F, 0.005F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Halvings from the largest place to the smallest");
    float mouth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the radius a broken one opened to");
    float burst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the lifted places that broke open");
#ifdef __METAL_VERSION__
    auto operator()(const Surface_location at, const metal::float3x3 bend, const uint seed) const -> Layer_loss;
#endif
} material_blisters;

typedef struct material_detachment {
    material_fronts fronts MEANING("Where bare places start and how far they spread in a year. Its preference names the borders, crests, hollows, damp and running water that hurry them");
    float age PARAMETER(parameter_unit_year, 0.0F, 1000000.0F, "Time the layer has been letting go, 0 for one that holds") USUAL(0.0F, 60.0F);
    float border_delay PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time before the layer lifts along the border of its piece, 0 for a sealed border");
    float holding PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time a lifted place stays closed before the layer breaks over it, 0 where it breaks as it lifts") USUAL(0.0F, 10.0F);
    float holding_spread PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Octaves from the median of that time to the shortest and longest, drawn for each place") USUAL(0.0F, 2.0F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share torn away at once, by a form, a blow or frost, where nothing weakens or strengthens its hold");
    packed_float2 size PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length and width of the largest patch torn so") USUAL(0.005F, 0.3F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Departure of its border each halving of that size keeps") USUAL(0.4F, 0.75F);
    float breakage PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Layer wears away along its fronts at 0 and leaves in whole plates between its cracks at 1");
    float scatter PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance ahead of a front at which weak plates leave and strong ones stay behind it") USUAL(0.0F, 0.03F);
    float crazing PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance around a bare place over which the layer cracked, 0 for cracks all over") USUAL(0.0F, 0.3F);
    float key PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Grip of a rough or open-pored ground, as the logarithm of the rate it takes away") USUAL(0.0F, 3.0F);
    float refuge PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Layer outlasts where it lies thick above 0 and where it lies thin below it");
    float chipping PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the layer that left with the broken places of its ground, 0 for one laid over them");
    float clinging PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its depth below the face of the ground that stays behind in joints and pores");
    float edge PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Width over which its broken edge slopes or rolls back, over the thickness of the layer, 0 for a square break") USUAL(0.0F, 2.0F);
    float crumbling PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Size of the crumbs that edge breaks in, 0 for a clean one") USUAL(0.0F, 0.004F);
    float sheet PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Thickness of one sheet where the layer leaves sheet by sheet, 0 where it leaves whole") USUAL(0.0F, 0.002F);
    float tread PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance each sheet draws back from the one beneath it") USUAL(0.0005F, 0.02F);
    uint32_t seed MEANING("Draw of the plates and patches");
#ifdef __METAL_VERSION__
    auto torn(const Surface_location place, const Dual<2> weakness = 0.0F, const uint draw = 0U) const -> Layer_loss;
    auto lost(const Surface_state ground, const Layer_hold hold = {}) const -> Layer_loss;
    auto lost(const Surface_state ground, const material_fractures& cracks, const Fractured crack, const Layer_hold hold = {}) const -> Layer_loss;
    auto profile(const Layer_loss found, const Dual<2> thickness) const -> Dual<2>;
    auto sheets(const Dual<2> behind) const -> Dual<2>;
#endif
} material_detachment;

static_assert(sizeof(material_blisters) == 28U && sizeof(material_detachment) == 400U && alignof(material_detachment) == 8U);

typedef struct ROLE(wear, 0.5F) material_rind {
    packed_float3 tint TINT("Color of a thin outer skin over that of the body beneath");
    float thickness PARAMETER(parameter_unit_meter, -0.05F, 0.05F, "Height the skin stands above the body where it broke away") USUAL(0.0F, 0.002F);
    material_fractures cracks MEANING("Cracks the skin curls along");
    material_detachment loss;
#ifdef __METAL_VERSION__
    auto over(const Surface_state held, const Dual<2> formed = 1.0F, const Dual<2> broken = 0.0F) const -> Surface_state;
#endif
    STAGE
} material_rind;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BLISTERS]

inline auto material_blisters::operator()(const Surface_location at, const metal::float3x3 bend, const uint seed) const -> Layer_loss {
    struct Raised {
        Dual<2> inside = INFINITY;
        Dual<2> lift;
        Dual<2> intact = 1.0F;
    };

    constexpr float narrowest = 0.5F;
    const Dual<2> pixel = at.footprint(bend);
    const auto ragged = [&] {
        const auto places = unit_fields(at, radius, brownian, branch(seed, 1U));
        const Dual<2> jagged = places[0] + pixel.mapped(0.0F, places.field.blur_rate.x * places.scale);
        return saturate(mouth * (1.0F + jagged / farthest_deviation));
    };
    const Dual<2> opened = mouth * burst > 0.0F ? ragged() : Dual<2>();
    const float slope = rise / radius;
    const auto lifted = [&](const Raised held, const Boolean_element<2> place) {
        const auto local = Dual_vector<2, 2>::made([&](const int axis) {
            const metal::float2x2 curvature(bend[0][axis], bend[1][axis], bend[1][axis], bend[2][axis]);
            return with<&Dual<2>::curvature>(place.local[axis], curvature * (1.0F / place.radius));
        });
        const Dual<2> square = length_squared(local);
        const Dual<2> dome = max(1.0F - square, 0.0F);
        const Dual<2> opening = opened * metal::mix(narrowest, 1.0F, place.draw.y);
        const bool broken = place.draw.z < burst && opening.value > 0.0F;
        const auto hole = [&] {
            const auto normalized = local * (1.0F / opening);
            return disc_moments(normalized[0], normalized[1]).covered();
        };
        return Raised{
            broken ? min(held.inside, (sqrt(square) - opening) * place.radius) : held.inside,
            max(held.lift, squared(dome) * (slope * place.radius)),
            broken ? held.intact * (1.0F - hole()) : held.intact
        };
    };
    const auto merged = [&](const Raised before, const Raised found, const Boolean_level level) {
        const Dual<2> rim = min(before.inside, found.inside);
        const auto unresolved = [&] {
            constexpr float4 orders(3.0F, 5.0F, 7.0F, 9.0F);
            const float4 moments = burst * (1.0F - metal::powr(float4(narrowest), orders)) / (orders * (1.0F - narrowest));
            const Dual<2> area = squared(opened);
            const Dual<2> volume = 1.0F - area * (3.0F * moments.x - area * (3.0F * moments.y - area * moments.z));
            const float square = area.value * area.value;
            const float energy = 1.0F - square * (6.0F * moments.y - area.value * (8.0F * moments.z - 3.0F * area.value * moments.w));
            const Dual<2> seen = frequency_clamp(pixel / level.size);
            const Dual<2> mean = (level.share * level.radius * slope / 3.0F) * (1.0F - seen) * volume;
            const float power = (4.0F / 3.0F) * level.share * slope * slope * energy;
            const Dual<2> holes = area * (level.share * moments.x);
            const float passed = metal::exp(-holes.value);
            const float taken = -expm1(-holes.value, passed);
            const Dual<2> missing = with<&Dual<2>::variance>(holes.mapped(taken, passed, -passed) * (1.0F - seen), taken * passed * level.hidden());
            const Dual<2> intact = 1.0F - missing - (1.0F - found.intact) * seen;
            return Raised{rim, before.lift + found.lift * seen + mean + at.hidden(power, level.seen), before.intact * intact};
        };
        return level.seen < 1.0F ? unresolved() : Raised{rim, before.lift + found.lift, before.intact * found.intact};
    };
    const auto strewed = [&] {
        const Raised all =
            boolean_fold<2, boolean_layer_visits>(Boolean_model{.size = 2.0F * radius, .least = metal::exp2(-spread), .spacing = spacing * metal::rsqrt(share)}, at, seed, Raised{}, lifted, merged);
        return Layer_loss{.share = 1.0F - all.intact, .inside = all.inside, .lift = all.lift};
    };
    return share * radius > 0.0F ? strewed() : Layer_loss{};
}

// --- [TEARS]

inline auto material_detachment::torn(const Surface_location place, const Dual<2> weakness, const uint draw) const -> Layer_loss {
    constexpr float quarter_wave = 0.25F;
    const float narrow = metal::min(size[0], size[1]);
    const auto parted = [&] {
        const Dual<2> excess = ruggedness(place, float3(size[0], size[1], narrow), raggedness, branch(branch(seed, 1U), draw)) + weakness + normal_quantile(share);
        return Layer_loss{.share = positive_share(excess), .inside = excess * (-quarter_wave * narrow)};
    };
    return share * narrow > 0.0F ? parted() : Layer_loss{};
}

// --- [SHEETS]

inline auto material_detachment::sheets(const Dual<2> behind) const -> Dual<2> {
    const Dual<2> steps = max(behind, 0.0F) * (1.0F / tread) + 1.0F;
    const float whole = metal::rint(steps.value);
    const float center = steps.value - whole;
    const float span = metal::length(steps.slope);
    const float width = metal::clamp(edge * sheet / tread, FLT_EPSILON, 1.0F);
    const auto averaged = [&] {
        const auto integral = [&](const float place) {
            const float below = metal::rint(place);
            const float offset = place - below;
            const float riser = metal::saturate(0.5F + offset / width);
            const float rise = width * riser * riser * riser * (1.0F - 0.5F * riser) + metal::max(offset - 0.5F * width, 0.0F);
            return float4(rise - 0.5F * offset * (1.0F + offset), below + riser * riser * (3.0F - 2.0F * riser), 6.0F * riser * (1.0F - riser) / width, below + smootherstep(riser));
        };
        const float4 mean = (integral(center + 0.5F * span) - integral(center - 0.5F * span)) / span;
        return steps.mapped(steps.value - 0.5F + mean.x, mean.y, mean.z) + hidden(steps, metal::max(mean.w * (6.0F / (5.0F * width)) - mean.y * mean.y, 0.0F));
    };
    return (span > FLT_EPSILON ? averaged() : shape_coverage(whole - steps, width) + (whole - 1.0F)) * sheet;
}

// --- [LOSS]

inline auto material_detachment::lost(const Surface_state ground, const material_fractures& cracks, const Fractured crack, const Layer_hold hold) const -> Layer_loss {
    const auto& set = cracks.network;
    const bool divided = set.divides();
    const bool failing = age > 0.0F && (fronts.active() || metal::min(fronts.sites.speed, border_delay) > 0.0F);
    const float whole = divided ? breakage * frequency_clamp(ground.site.footprint() / metal::min(set.spacing, set.length)) : 0.0F;
    const float4 pose = divided ? unit_draws(int4(as_type<int>(crack.piece), 0, 0, 0), branch(seed, 2U)) : float4(0.5F);
    const auto receded = [&] {
        const auto anchored = [&] {
            const float3 normal = set.attitude()[2];
            const auto shift = [&](const float3 offset) { return whole * (set.depth > 0.0F ? offset : offset - normal * metal::dot(normal, offset)); };
            const Surface_location site = ground.site;
            return ground.with<&Surface_state::site>(Surface_location{site.point + shift(crack.center - site.point), site.dx - shift(site.dx), site.dy - shift(site.dy)});
        };
        const float smooth = 1.0F - ground.surface.roughness * ground.surface.roughness;
        const float grip = 1.0F - metal::saturate(1.0F - ground.pores.value) * smooth;
        const Dual<2> thicker = (hold.thickness - 1.0F) / max(hold.thickness, 1.0F);
        const Dual<2> rate = hold.rate * exp(thicker * (-refuge * (1.0F - whole)) - key * grip);
        const Dual<2> crumbs = crumbling > 0.0F ? ruggedness(ground.site, 2.0F * crumbling, metal::exp2(-brownian), branch(seed, 3U)) * (0.5F * crumbling * (1.0F - whole)) : Dual<2>();
        const float stays = whole * scatter * normal_quantile(pose.x);
        const Dual<2> elapsed = age * rate + (crumbs - stays) * safe_div(1.0F, fronts.sites.speed);
        return elapsed.value > 0.0F ? fronts(whole > 0.0F ? anchored() : ground, elapsed, border_delay) : Front{};
    };
    const Front front = failing ? receded() : Front{};
    const float closed = holding * metal::exp2(holding_spread * (2.0F * front.draws.z - 1.0F));
    const Dual<2> pace = front.age.value > FLT_MIN ? front.depth / front.age : Dual<2>(fronts.sites.speed);
    const Dual<2> inside = failing ? closed * pace - front.depth : Dual<2>(INFINITY);
    const Dual<2> broken = closed > 0.0F ? front.covered * positive_share(front.age - closed) : front.covered;
    const Dual<2> rim = min(crack.edge, inside);
    const auto curled = [&] {
        const auto toward = Dual_vector<2, 2>::made([&](const int axis) { return Dual<2>(crack.center[axis] - ground.site.point[axis], -float2(ground.site.dx[axis], ground.site.dy[axis])); });
        const float reach = cracks.motion.curl_reach;
        const Dual<2> facing = 0.5F + 0.5F * dot(toward, bearing(math_tau * pose.y)) / sqrt(length_squared(toward) + reach * reach);
        const Dual<2> loosened = failing && scatter > 0.0F ? exp(max(inside, 0.0F) * (-1.0F / scatter)) : Dual<2>(1.0F);
        const Dual<2> lifted = exp(max(rim, 0.0F) * (-1.0F / reach)) * cracks.motion.curl;
        return divided ? lifted * facing * loosened : lifted;
    };
    const Layer_loss spread{
        .share = broken,
        .inside = inside,
        .lift = cracks.motion.curl * cracks.motion.curl_reach > 0.0F && metal::isfinite(rim.value) ? curled() : Dual<2>(),
        .removed = metal::min(sheet, tread) > 0.0F ? sheets(-inside) * broken : Dual<2>(INFINITY),
        .crazed = failing && crazing > 0.0F ? exp(max(inside, 0.0F) * (-1.0F / crazing)) : Dual<2>(1.0F),
        .since = broken.value > 0.0F ? metal::max(front.age.value - closed, 0.0F) : INFINITY,
        .loosened = front.covered,
        .standing = max(front.age, 0.0F)
    };
    return spread.joined(torn(ground.site, hold.weakness, hold.draw)).joined({.share = chipping * hold.broken});
}

inline auto material_detachment::lost(const Surface_state ground, const Layer_hold hold) const -> Layer_loss {
    const material_fractures none{};
    return lost(ground, none, Fractured{.edge = INFINITY, .stock = ground.site}, hold);
}

inline auto material_detachment::profile(const Layer_loss found, const Dual<2> thickness) const -> Dual<2> {
    const auto rolled = [&] {
        const Dual<2> along = saturate(found.inside / (edge * thickness));
        return thickness * sqrt(along.mapped(along.value * (2.0F - along.value), 2.0F * (1.0F - along.value), -2.0F));
    };
    return edge * thickness.value > 0.0F && metal::isfinite(found.inside.value) ? rolled() : thickness;
}

// --- [RIND]

inline auto material_rind::over(const Surface_state held, const Dual<2> formed, const Dual<2> broken) const -> Surface_state {
    const material_fractures split = cracks;
    const Surface_state body = held.with<&Surface_state::site>(held.stock);
    const Fractured crack = split.network.active() ? fractures(split, held.stock) : Fractured{.edge = INFINITY, .stock = held.stock};
    const Layer_loss gone = loss.lost(body, split, crack, Layer_hold{.thickness = formed}).joined({.share = broken});
    const Dual<2> gap = metal::isfinite(crack.edge.value) ? crack.within(crack.opening) * gone.crazed : Dual<2>();
    const Dual<2> kept = formed * (1.0F - gone.share) * (1.0F - gap);
    const auto skin = recolored(held.surface, tinted(held.surface.base.rgb, float3(tint)));
    return held.replaced(skin, kept, held.constituent, held.pores).raised((loss.profile(gone, thickness) + gone.lift) * kept);
}

inline auto material_rind::operator()(const Surface_state held) const -> Surface_state { return over(held); }

#endif
