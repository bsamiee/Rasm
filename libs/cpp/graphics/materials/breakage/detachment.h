#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/materials/weathering/fronts.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(relief) material_sheet_curl {
    material_loss_sizes sizes MEANING("Lengths of tears that leave a flap, from the shortest that can turn to the longest");
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Mean spacing of the largest flaps");
    float radius PARAMETER(parameter_unit_one, 0.0F, 10000.0F, "Radius to the middle of the bent sheet in multiples of its thickness, 0 for no roll");
    float length PARAMETER(parameter_unit_one, 0.0F, 10000.0F, "Length freed from the ground in multiples of the thickness, continuing over the face after a half turn");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Way the edge rolls into the sheet, from right toward down");
    float bias PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Preference for that direction, 0 for every edge alike and 1 for those facing the pull");
    float relaxation PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time after release to reach half the free length, 0 for the full length at once");
#ifdef __METAL_VERSION__
    auto active() const -> bool { return radius * length * sizes.most * spacing > 0.0F; }
    auto following(const Surface_state& held, const Surface_location& at, const Dual<2> remaining, const float thickness, const float years, const float raggedness, const uint seed) const
        -> struct Sheet_roll;
    auto turned(const Surface_state& held, const Surface_location& at, const float thickness, const float years, const float raggedness, const uint seed) const -> struct Sheet_roll;
#endif
} material_sheet_curl;

#ifdef __METAL_VERSION__

struct Sheet_roll {
    Dual<2> lip MEANING("Height of the attached side of the bend above its bed");
    Dual<2> share MEANING("Share of the remaining face hidden by the returning strip");
    Dual<2> rise MEANING("Height of that strip above the unbent face");

    Dual<2> outside MEANING("Distance outside the patch the returning flap uncovered") = INFINITY;

    auto joined(const Sheet_roll& other) const -> Sheet_roll {
        return {max(lip, other.lip), max(share, other.share), other.share.value > share.value ? other.rise : rise, min(outside, other.outside)};
    }

    static auto arc(const Dual<2> inside, const Dual<2> radius, const Dual<2> free_length) -> Sheet_roll {
        const auto curved = [&]() -> Sheet_roll {
            const Dual<2> turn = min(free_length / radius, M_PI_F);
            const Dual<2> span = sin(min(turn, M_PI_2_F));
            const Dual<2> across = saturate(span - max(inside, 0.0F) / radius);
            const Dual<2> height = sqrt(max(1.0F - squared(across), 0.0F));
            const Dual<2> below = radius * (1.0F - height);
            const auto returned = [&]() -> Sheet_roll {
                const Dual<2> reach = radius * (1.0F - sin(turn)) + max(free_length - M_PI_F * radius, 0.0F);
                const Dual<2> kept = shape_coverage(-inside);
                const Dual<2> covered = saturate(kept - shape_coverage(reach - inside));
                return {below, covered, radius * (1.0F + height)};
            };
            return turn.value > M_PI_2_F ? returned() : Sheet_roll{.lip = below};
        };
        return metal::min(radius.value, free_length.value) > 0.0F && metal::isfinite(inside.value) ? curved() : Sheet_roll{};
    }

    auto over(const Surface_state& ground, const shading_surface_properties& reverse, const float thickness, const Dual<2> kept) const -> Surface_state {
        const Surface_state curved = ground.raised(lip * kept);
        return share.value > 0.0F ? curved.supporting(reverse, ground.surface, ground.coat.value + rise.value, thickness, share.value * kept.value) : curved;
    }
};

[[gnu::noinline]] inline auto material_sheet_curl::following(
    const Surface_state& held, const Surface_location& at, const Dual<2> remaining, const float thickness, const float years, const float raggedness, const uint seed) const -> Sheet_roll {
    const float freed = length * thickness * (relaxation > 0.0F ? years / (years + relaxation) : 1.0F);
    const auto curled = [&]() __attribute__((always_inline)) {
        const auto normal = slope_field(at, remaining);
        const Dual<2> gradient = sqrt(length_squared(normal));
        const Dual<2> distance = remaining / max(gradient, 1.0F);
        const float2 toward = safe_normalize(normal.value());
        const auto edge = at.moved(float3(toward, 0.0F), -distance);
        const float facing = metal::mix(1.0F, metal::saturate(metal::dot(toward, bearing(direction))), bias);
        const float density = sizes.most / spacing;
        const float share = -metal::expm1(-M_PI_F * density * density);
        const Dual<2> loosened = sizes.level(held, edge, seed, 1.0F - metal::saturate(raggedness)) + normal_quantile(share);
        const Dual<2> tip = smoothstep(-1.0F, 1.0F, loosened) * (facing * metal::min(freed, sizes.most));
        const Sheet_roll strip = Sheet_roll::arc(distance, metal::max(radius, 0.5F) * thickness, tip);
        return Sheet_roll{.lip = strip.lip * shape_coverage(-remaining), .share = strip.share, .rise = strip.rise};
    };
    return active() && freed > 0.0F && metal::isfinite(remaining.value) && remaining.value >= -at.footprint() ? curled() : Sheet_roll{};
}

inline auto material_sheet_curl::turned(const Surface_state& held, const Surface_location& at, const float thickness, const float years, const float raggedness, const uint seed) const -> Sheet_roll {
    const auto torn = [&]() __attribute__((always_inline)) {
        const float relaxed = relaxation > 0.0F ? years / (years + relaxation) : 1.0F;
        const float freed = length * thickness * relaxed;
        const float bent = metal::max(radius, 0.5F) * thickness;
        const auto lifted = [&](const Sheet_roll before, const Boolean_element<2> place) __attribute__((always_inline)) {
            const float turn = direction + (1.0F - bias) * M_PI_F * (2.0F * place.draw.y - 1.0F);
            const auto local = metal::transpose(rotation(turn)) * place.local;
            const float reach = metal::min(freed, 0.76F * place.radius);
            const float breadth = metal::mix(0.28F, 0.58F, place.draw.z);
            const Dual<2> across = local[1] / breadth;
            const Dual<2> fold_line = (local[0] + squared(across) * (0.12F * (place.draw.w - 0.5F))) * place.radius;
            const auto crease = at.moved(float3(bearing(turn), 0.0F), -fold_line);
            const float fringe = metal::min(0.05F * breadth * place.radius, 0.25F * reach);
            const Dual<2> torn_edge = metal::min(raggedness, 1.0F) * fringe * min(max(rough(crease, reach, brownian, place.words.x), -1.0F), 1.0F);
            const Dual<2> tip = min((1.0F - squared(across) * (0.65F + 0.35F * place.draw.x)) * reach + torn_edge, reach);
            const Dual<2> edge = (abs(local[1]) - breadth) * place.radius - torn_edge * saturate(abs(fold_line) / reach);
            const Dual<2> missing = max(0.19F * reach - torn_edge, 0.0F);
            const Dual<2> side = local[1] * place.radius;
            const Dual<2> opened = sqrt(squared(fold_line + reach) + squared(side)) - missing;
            const Dual<2> torn_at = reach - sqrt(max(squared(missing) - squared(side), 0.0F));
            const Dual<2> outside = min(opened, max(max(fold_line, edge), -fold_line - tip));
            const Sheet_roll strip = Sheet_roll::arc(fold_line, bent, min(tip, torn_at));
            const Dual<2> inside = shape_coverage(edge);
            return before.joined({strip.lip * inside * shape_coverage(-fold_line), strip.share * inside, strip.rise, outside});
        };
        const auto merged = [](const Sheet_roll before, const Sheet_roll found, const Boolean_level level) {
            return before.joined({found.lip * level.seen, found.share * level.seen, found.rise, found.outside});
        };
        return sizes.scattered<boolean_layer_visits>(held, at, spacing, 0.0F, seed, Sheet_roll{}, lifted, merged);
    };
    return active() && thickness > 0.0F && (relaxation == 0.0F || years > 0.0F) ? torn() : Sheet_roll{};
}

struct Layer_hold {
    Dual<2> thickness MEANING("Thickness here over the mean of the layer") = 1.0F;
    Dual<2> rate MEANING("How much faster the layer lets go here, for what it alone knows") = 1.0F;
};

struct Layer_loss {
    Dual<2> share MEANING("Area lost, with the variance a texel hides") = 0.0F;
    Dual<2> inside MEANING("Meters to the broken edge, negative where the layer is gone, infinite where nothing near has broken open") = INFINITY;
    Dual<2> lift MEANING("Meters the layer stands off its ground") = 0.0F;
    float since MEANING("Years since the face was bared, infinite where it never was") = INFINITY;
    Dual<2> loosened MEANING("Share of the area standing off, broken or not") = 0.0F;
    Dual<2> standing MEANING("Years since it lifted here, 0 where it still holds") = 0.0F;
    float pace MEANING("Meters its broken edge moves in a year here, 0 for one that stays") = 0.0F;

    auto beside(const float reach) const -> Dual<2> { return reach > 0.0F && metal::isfinite(inside.value) ? exp(max(inside, 0.0F) * (-1.0F / reach)) : Dual<2>(); }

    [[gnu::always_inline]] auto joined(const Layer_loss other) const -> Layer_loss {
        const bool twice = metal::isfinite(since) && metal::isfinite(other.since);
        return {
            1.0F - (1.0F - share) * (1.0F - other.share),
            min(inside, other.inside),
            max(lift, other.lift),
            twice ? metal::max(since, other.since) : metal::min(since, other.since),
            max(loosened, other.loosened),
            max(standing, other.standing),
            other.inside.value < inside.value ? other.pace : pace
        };
    }

    [[gnu::always_inline]] auto before(const float years) const -> Layer_loss {
        return by_reference([&]() __attribute__((always_inline)) -> Layer_loss {
            constexpr float mean_age = 0.25F;
            const Dual<2> edge = inside + pace * years;
            const float grown = metal::saturate(1.0F - safe_div(mean_age * years, standing.value, 1.0F));
            const auto shrunk = [&](const Dual<2> area) { return 1.0F - powr(max(1.0F - area, FLT_MIN), grown * grown * grown); };
            const auto receded = [&]() __attribute__((always_inline)) -> Layer_loss {
                return {
                    min(shape_coverage(edge), shrunk(share)),
                    edge,
                    lift,
                    since >= years ? since - years : INFINITY,
                    min(positive_share(standing - years), shrunk(loosened)),
                    max(standing - years, 0.0F),
                    pace
                };
            };
            return pace * years > 0.0F ? receded() : since < years ? Layer_loss{} : *this;
        });
    }
};

#endif

typedef struct SUBJECT(relief) material_blisters {
    float spacing PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between places where a layer can stand off its ground");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those places that lifted");
    material_loss_sizes sizes MEANING("Radii of places lifted from the wall");
    float rise PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance the layer stands off at the middle of it") USUAL(0.0002F, 0.005F);
    float mouth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the radius a broken one opened to");
    float burst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the lifted places that broke open");
#ifdef __METAL_VERSION__
    auto operator()(const Surface_state& ground, const Surface_location at, const uint seed) const -> Layer_loss;
#endif
} material_blisters;

typedef struct SUBJECT(age) material_detachment {
    material_fronts fronts MEANING("Where bare places start and how far they spread in a year. Its preference names the borders, crests, hollows, damp and running water that hurry them");
    material_tears torn MEANING("Places torn away at once when its age began, by a form, a blow or frost, their border the width over which such a break thins out");
    float age PARAMETER(parameter_unit_year, 0.0F, 1000000.0F, "Time the layer has been letting go, 0 for one that holds") USUAL(0.0F, 60.0F);
    float border_delay PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time before the layer lifts along the border of its piece, 0 for a sealed border");
    float key PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Grip of a rough or open-pored ground, as the logarithm of the rate it takes away") USUAL(0.0F, 3.0F);
    float refuge PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Layer outlasts where it lies thick above 0 and where it lies thin below it");
    float clinging PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its depth below the face of the ground that stays behind in joints and pores");
    float holding PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time a lifted place stays closed before the layer breaks over it, 0 where it breaks as it lifts") USUAL(0.0F, 10.0F);
    float holding_spread PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Octaves from the median of that time to the shortest and longest, drawn for each place") USUAL(0.0F, 2.0F);
    float breakage PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Layer wears away along its fronts at 0 and leaves in whole plates between its cracks at 1");
    float scatter PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance ahead of a front at which weak plates leave and strong ones stay behind it") USUAL(0.0F, 0.03F);
    float crazing PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance around a bare place over which the layer came loose, so it cracks and stands off there, 0 for cracks all over")
        USUAL(0.0F, 0.3F);
    float lift PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Height it stands off its ground at a broken edge, falling to 1/e over that distance") USUAL(0.0F, 0.03F);
    float edge PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Width over which its broken edge slopes or rolls back, over the thickness of the layer, 0 for a square break") USUAL(0.0F, 2.0F);
    float crumbling PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Size of the crumbs that edge breaks in, 0 for a clean one") USUAL(0.0F, 0.004F);
    float sheet PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Thickness of one sheet where the layer leaves sheet by sheet, 0 where it leaves whole") USUAL(0.0F, 0.002F);
    float tread PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance each sheet draws back from the one beneath it") USUAL(0.0005F, 0.02F);
    uint32_t seed SEED("Draw of the plates and crumbs");
#ifdef __METAL_VERSION__
    auto active() const -> bool { return age > 0.0F || torn.share > 0.0F; }

    auto sheeted() const -> bool { return metal::min(sheet, tread) > 0.0F; }

    auto crazed(const Layer_loss& gone) const -> Dual<2> { return crazing > 0.0F ? gone.beside(crazing) : Dual<2>(1.0F); }

    auto bared(const Layer_loss& gone, const Dual<2> thickness) const -> Dual<2> { return sheeted() ? positive_share(sheets(gone) - thickness) : gone.share; }

    auto removed(const Layer_loss& gone, const Dual<2> thickness) const -> Dual<2> { return thickness - profile(gone, thickness) * (1.0F - bared(gone, thickness)); }

    auto lost(const Surface_state ground, const Layer_hold hold = {}) const -> Layer_loss;
    auto profile(const Layer_loss& gone, const Dual<2> thickness, const Dual<2> rim = INFINITY) const -> Dual<2>;
    auto sheets(const Layer_loss& gone) const -> Dual<2>;
#endif
} material_detachment;

#ifdef __METAL_VERSION__

struct Layer_section {
    Dual<2> area MEANING("Share of a pixel the layer still covers");
    Dual<2> thickness MEANING("Meters it stands there");

    MEANING("What of a layer of that height a pixel shows, the relief it hides counted, below 0 where nothing is left") static auto remaining(const Dual<2> height) -> Layer_section {
        const Dual<2> seen = height.without_unresolved_variance();
        const Dual<2> width = length(length(gradient(seen)), Dual<2>(metal::sqrt(12.0F * height.variance)));
        const auto partial = [&] {
            const Dual<2> position = seen / width + 0.5F;
            const float t = position.value;
            const float inverse = 1.0F / (3.0F - 2.0F * t);
            const float square = inverse * inverse;
            const Dual<2> mean = width * position.mapped(t * (1.0F - 0.5F * t) * inverse, (3.0F - t * (3.0F - t)) * square, 3.0F * square * inverse);
            return Layer_section{smoothstep(0.0F, 1.0F, position), with<&Dual<2>::variance, &Dual<2>::slope_covariance>(mean, height.variance * t, height.slope_covariance)};
        };
        return height.value <= -0.5F * width.value ? Layer_section{} : height.value >= 0.5F * width.value ? Layer_section{1.0F, height} : partial();
    }

    MEANING("The same with a share of it cut down to a floor") auto grooved(const Dual<2> gap, const Layer_section& floor) const -> Layer_section {
        const Dual<2> lower = gap * floor.area;
        const Dual<2> kept = (1.0F - gap) * area + lower;
        return gap.value >= 1.0F                                  ? floor
               : metal::min(area.value, floor.area.value) >= 1.0F ? Layer_section{1.0F, mix(thickness, floor.thickness, gap)}
                                                                  : Layer_section{kept, lower.value > 0.0F ? mix(thickness, floor.thickness, lower / kept) : thickness};
    }
};

struct Layer_remains {
    Layer_loss own MEANING("What the layer lost by itself");
    Layer_loss gone MEANING("That with what a layer over it or under it took along");
    Dual<2> crazed MEANING("Share of its cracks that show, which are all or those around a place it let go from");
    Dual<2> height MEANING("Meters it still stands beside such a place, its broken edge rolled and what later events took left out");
};

#endif

static_assert(sizeof(material_blisters) == 44U && sizeof(material_detachment) == sizeof(material_fronts) + sizeof(material_tears) + 64U && alignof(material_detachment) == 8U);

typedef struct ROLE(wear, 0.5F) SUBJECT(age) material_rind {
    packed_float3 tint TINT("Color of the outer skin that still stands, over that of the matter beneath");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Depth to which matter lets go, through every coat within it, baring what lies there") USUAL(0.0001F, 0.02F);
    material_detachment loss MEANING("How it goes, its plates those the cracks before it left");
    MARKS
} material_rind;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BLISTERS]

[[gnu::always_inline]] inline auto material_blisters::operator()(const Surface_state& ground, const Surface_location at, const uint seed) const -> Layer_loss {
    const float radius = sizes.most;
    constexpr float narrowest = 0.5F;
    constexpr float mean_mouth = 7.0F / 12.0F;
    const auto strewed = [&]() __attribute__((always_inline)) {
        const float slope = rise / radius;
        const Dual<2> opened = mouth * burst > 0.0F ? saturate(mouth * (1.0F + rough(at, patch_wavelength * radius, brownian, branch(seed, 1U)) / farthest_deviation)) : Dual<2>();
        const auto lifted = [&](const Layer_loss held, const Boolean_element<2> place) __attribute__((always_inline)) {
            const Dual<2> away = length(place.local);
            const Dual<2> opening = opened * metal::mix(narrowest, 1.0F, place.draw.y);
            const Dual<2> edge = place.draw.z < burst && opening.value > 0.0F ? (away - opening) * place.radius : Dual<2>(INFINITY);
            return held.joined({.share = shape_coverage(edge), .inside = edge, .lift = squared(max(1.0F - squared(away), 0.0F)) * (slope * place.radius)});
        };
        const auto merged = [&](const Layer_loss before, const Layer_loss found, const Boolean_level level) __attribute__((always_inline)) {
            const Dual<2> domes = level.share * level.radius * slope * (1.0F - level.seen) / 3.0F + at.unresolved_slopes(4.0F / 3.0F * level.share * slope * slope, level.seen);
            return before.joined(
                with<&Layer_loss::share, &Layer_loss::lift>(found, found.share * level.seen + level.covered(burst * mean_mouth * opened.value * opened.value), found.lift * level.seen + domes));
        };
        return sizes.scattered<boolean_layer_visits>(ground, at, spacing * metal::rsqrt(share), 0.0F, seed, Layer_loss{}, lifted, merged);
    };
    return share * radius > 0.0F ? strewed() : Layer_loss{};
}

// --- [SHEETS]

inline auto material_detachment::sheets(const Layer_loss& gone) const -> Dual<2> {
    const Dual<2> steps = max(-gone.inside, 0.0F) * (1.0F / tread) + 1.0F;
    const float whole = metal::rint(steps.value);
    const float center = steps.value - whole;
    const float span = metal::length(steps.slope);
    const float width = metal::clamp(edge * sheet / tread, FLT_EPSILON, 1.0F);
    const auto averaged = [&] {
        const auto integral = [&](const float place) {
            const float below = metal::rint(place);
            const float offset = place - below;
            const float riser = metal::saturate(0.5F + offset / width);
            const float climbed = width * riser * riser * riser * (1.0F - 0.5F * riser) + metal::max(offset - 0.5F * width, 0.0F);
            return float4(climbed - 0.5F * offset * (1.0F + offset), below + riser * riser * (3.0F - 2.0F * riser), 6.0F * riser * (1.0F - riser) / width, below + smootherstep(riser));
        };
        const float4 mean = (integral(center + 0.5F * span) - integral(center - 0.5F * span)) / span;
        return steps.mapped(steps.value - 0.5F + mean.x, mean.y, mean.z) + unresolved_slopes(steps, metal::max(mean.w * (6.0F / (5.0F * width)) - mean.y * mean.y, 0.0F));
    };
    return (span > FLT_EPSILON ? averaged() : shape_coverage(whole - steps, width) + (whole - 1.0F)) * sheet * gone.share;
}

// --- [LOSS]

[[gnu::always_inline]] inline auto material_detachment::lost(const Surface_state ground, const Layer_hold hold) const -> Layer_loss {
    return by_reference([&]() __attribute__((always_inline)) -> Layer_loss {
        enum Stream : uint { plates = 2U, crumbs = 3U };

        constexpr float quarter_wave = 0.25F / patch_distance;
        constexpr float uniform = 12.0F;
        const bool failing = age > 0.0F && (fronts.active() || metal::min(fronts.sites.speed, border_delay) > 0.0F);
        const auto receded = [&]() __attribute__((always_inline)) {
            const Surface_location site = ground.site;
            const Surface_piece plate = ground.pieces.finest();
            const float seen = plate.shaped() ? frequency_clamp(metal::rsqrt(uniform * metal::min(plate.spread[0], plate.spread[1]))) : 1.0F;
            const float whole = plate.key != 0U ? breakage * seen : 0.0F;
            const float loose = 1.0F - whole;
            const Surface_location anchor = site.widened(loose).shifted((site.dx * plate.middle[0] + site.dy * plate.middle[1]) * whole);
            const float smooth = 1.0F - ground.surface.roughness * ground.surface.roughness;
            const float grip = 1.0F - metal::saturate(1.0F - ground.pores.value) * smooth;
            const Dual<2> thicker = (hold.thickness - 1.0F) / max(hold.thickness, 1.0F);
            const Dual<2> rate = hold.rate * exp(thicker * (-refuge * loose) - key * grip);
            const Dual<2> crumbled = crumbling > 0.0F ? rough(site, 2.0F * crumbling, brownian, branch(seed, crumbs)) * (0.5F * crumbling * loose) : Dual<2>();
            const float stays = whole > 0.0F ? whole * scatter * normal_quantile(unit_draws(plate.key, seed, plates).x) : 0.0F;
            return fronts(whole > 0.0F ? ground.with<&Surface_state::site>(anchor) : ground, age * rate + (crumbled - stays) * safe_div(1.0F, fronts.sites.speed), border_delay);
        };
        const Front front = failing ? receded() : Front{};
        const float closed = holding * metal::exp2(holding_spread * (2.0F * front.draws.z - 1.0F));
        const Dual<2> pace = front.depth.value * front.age.value > FLT_MIN ? front.depth / front.age : Dual<2>(fronts.sites.speed);
        const Dual<2> broken = closed > 0.0F ? front.covered * positive_share(front.age - closed) : front.covered;
        const Layer_loss worn{
            .share = broken,
            .inside = failing ? closed * pace - front.depth : Dual<2>(INFINITY),
            .since = broken.value > 0.0F ? metal::max(front.age.value - closed, 0.0F) : INFINITY,
            .loosened = front.covered,
            .standing = max(front.age, 0.0F),
            .pace = pace.value
        };
        const auto parted = [&]() __attribute__((always_inline)) {
            const Dual<2> level = torn.level(ground, ground.stock);
            const Dual<2> share = torn.covered(level);
            return worn.joined(
                {.share = share,
                    .inside = (level + normal_quantile(torn.share)) * (-quarter_wave * torn.sizes.most),
                    .since = share.value > 0.0F ? age : INFINITY,
                    .loosened = share,
                    .standing = share.value > 0.0F ? age : 0.0F});
        };
        const Layer_loss gone = torn.share * torn.sizes.most > 0.0F ? parted() : worn;
        return lift > 0.0F ? with<&Layer_loss::lift>(gone, gone.beside(crazing) * (1.0F - gone.share) * lift) : gone;
    });
}

inline auto material_detachment::profile(const Layer_loss& gone, const Dual<2> thickness, const Dual<2> rim) const -> Dual<2> {
    const Dual<2> inside = sheeted() ? rim : min(rim, gone.inside);
    const auto rolled = [&] {
        const Dual<2> along = saturate(inside / (edge * thickness));
        return thickness * sqrt(along.mapped(along.value * (2.0F - along.value), 2.0F * (1.0F - along.value), -2.0F));
    };
    const Dual<2> standing = edge * thickness.value > 0.0F && metal::isfinite(inside.value) ? rolled() : thickness;
    return sheeted() ? standing - min(sheets(gone), thickness) : standing;
}

// --- [RIND]

[[gnu::always_inline]] inline auto material_rind::lost(const Surface_state held) const -> Surface_loss {
    const auto parted = [&]() __attribute__((always_inline)) -> Surface_loss {
        const Layer_loss gone = loss.lost(held);
        return {loss.removed(gone, thickness), gone.share.value};
    };
    return thickness > 0.0F ? parted() : Dual<2>();
}

[[gnu::always_inline]] inline auto material_rind::operator()(const Surface_state held, const Local_loss taken) const -> Surface_state {
    const auto skin = recolored(held.surface, tinted(held.surface.base.rgb, float3(tint)));
    const auto standing = [&](const Dual<2> lost) { return saturate(1.0F - lost * safe_div(1.0F, thickness)); };
    const Dual<2> stands = standing(taken.here());
    const Dual<2> mean = standing(taken.depth);
    const Dual<2> lifted = loss.lift > 0.0F && mean.value > 0.0F ? loss.lost(held).lift * mean : Dual<2>();
    return held.replaced(skin, stands, held.constituent, held.pores, held.color_ior).with<&Surface_state::soaked>(held.soaked).raised(lifted);
}

#endif
