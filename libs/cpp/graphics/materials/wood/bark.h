#pragma once

#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/materials/structure/layering.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/materials/weathering/growth.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_bark_part : uint32_t { material_bark_part_scale, material_bark_part_break, material_bark_part_climber } material_bark_part;

typedef struct material_girth {
    float radius PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Radius of the wood under the bark") USUAL(0.02F, 1.0F);
    float ring PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Growth of that radius in a year") USUAL(0.0005F, 0.006F);
    float years PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Age of the outermost cork still on the stem") USUAL(1.0F, 80.0F);
    float laid PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Cork laid under it in a year") USUAL(0.0001F, 0.003F);
    float stretch PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Width cork gains around the stem before it splits, over its own") USUAL(0.0F, 2.0F);
#ifdef __METAL_VERSION__
    auto widened() const -> float { return 1.0F / metal::max(1.0F - ring * years / radius, FLT_EPSILON); }

    auto stretched() const -> float { return metal::min(widened(), 1.0F + stretch); }

    auto split(const material_fracture_network furrows) const -> struct Split_cork;
#endif
} material_girth;

typedef struct material_bark_scales {
    material_rhythm rhythm MEANING("Layers of cork laid down one under another, a thickness of 0 for bark in one layer");
    material_variation shade MEANING("Change of the depth of color from layer to layer");
    material_fold shedding MEANING("Depth to which scales have fallen, its wavelength running around the stem and its hinge along it");
    float steepness PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Slope of the broken edge of a scale, 0 for scales worn into one slope") USUAL(0.5F, 4.0F);
    float fallen PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Farthest a whole plate between the furrows has fallen below its neighbors, each by a draw of its own") USUAL(0.0F, 0.004F);
    float curl PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Height the free edge of a scale lifts") USUAL(0.0F, 0.004F);
    float curl_reach PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance from its edge over which it lifts") USUAL(0.001F, 0.01F);
    float interval PARAMETER(parameter_unit_year, 0.0F, 200.0F, "Time in which one scale leaves the whole of a place") USUAL(0.5F, 10.0F);
    float turning PARAMETER(parameter_unit_year, 0.0F, 200.0F, "Time in which light and rain turn a fresh face, and turn it again to a weathered one, 0 where it stays") USUAL(0.3F, 5.0F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Deviation of the logarithm of that interval between scales") USUAL(0.3F, 1.5F);
#ifdef __METAL_VERSION__
    auto shed(const Strata_point point, const uint plate, const uint field) const -> struct Shed_bark;
#endif
} material_bark_scales;

typedef struct material_bark_rings {
    material_rhythm rhythm MEANING("Scars of fallen leaves or bands of cork that circle the stem one above another, a thickness of 0 for none");
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of a ring along the stem") USUAL(0.002F, 0.02F);
    float rise PARAMETER(parameter_unit_meter, -0.02F, 0.02F, "Height it stands, a groove below 0") USUAL(-0.003F, 0.003F);
    float torn PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of it that shows broken cork");
    float gathering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the lenticels between the rings that gather in them instead");
#ifdef __METAL_VERSION__
    auto around(const Strata_point stem, const float pixel, const uint field) const -> Dual<2>;
#endif
} material_bark_rings;

typedef struct material_branch_scars {
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between the places where branches fell, 0 for none") USUAL(0.1F, 1.0F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those places that hold a scar");
    float size PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Height of a scar along the stem, growth widening it around") USUAL(0.01F, 0.08F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Halvings and doublings their sizes reach either side of that") USUAL(0.0F, 1.0F);
    float collar PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Height of the collar that heals over it, over the size of the scar") USUAL(0.0F, 0.3F);
    float flow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far ridges and layers draw aside to pass it");
    float brow PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Length of the two folds of bark that hang from it, over its size, 0 for none") USUAL(0.0F, 4.0F);
    float droop PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Angle between those folds and the stem below") USUAL(0.5F, 1.3F);
#ifdef __METAL_VERSION__
    auto healed(const Surface_location stem, const float widened, const uint field) const -> struct Healed_bark;
#endif
} material_branch_scars;

typedef struct material_climbers {
    material_strands stems MEANING("Stems that climb along the trunk, a density of 0 for none");
    packed_float3 color COLOR("Color of their own bark, linear Rec.709");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of that bark") USUAL(0.5F, 0.95F);
    float variety PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of absorption between stems") USUAL(0.0F, 0.5F);
#ifdef __METAL_VERSION__
    auto over(const Surface_state held, const Surface_location stem) const -> Surface_state;
#endif
} material_climbers;

typedef struct ROLE(substance, 1.0F) material_bark {
    material_girth girth MEANING("Growth of the stem, which stretches its lenticels and sets how wide and deep the furrows open");
    material_matrix skin MEANING("Weathered face of a scale");
    material_matrix cork MEANING("Broken cork in a furrow and on the edge of a scale");
    material_tone fresh MEANING("Face the scale above has just left");
    material_tone turned MEANING("What that face turns to before it weathers to the skin");
    material_spots lenticels MEANING("Breathing pores of the skin, their shape on a shoot, which the growing stem stretches around it");
    material_fracture_network furrows MEANING(
        "Cracks the growing stem opens along it, spaced around it and then along it, no divisions and no sheets for a smooth bark. Their aperture is what drying alone would open");
    material_fracture_motion motion MEANING("Movement of the plates and lift of their lips along the furrows");
    material_bark_scales scales;
    material_strands strings MEANING("Strings that part from fibrous bark along the stem, a density of 0 for none");
    material_bark_rings rings;
    material_branch_scars scars;
    material_growth growth MEANING("Moss, lichen or algae on the finished bark, an age of 0 for none");
    material_climbers climbers;
    float heading PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction down the stem on the surface, 1.57 for a standing tree");
    float crown PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth rain wears from a ridge before its lip") USUAL(0.0F, 0.015F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance from the lip over which a ridge rounds, 0 leaving it flat") USUAL(0.003F, 0.03F);
    float variety PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of absorption between plates") USUAL(0.0F, 0.4F);
    uint32_t seed MEANING("Draw of the stem");
#ifdef __METAL_VERSION__
    auto furrowed(const Fractured& crack, const struct Split_cork cork_split) const -> Dual<2>;
#endif
    STAGE
} material_bark;

#ifdef __METAL_VERSION__

#include "graphics/materials/composition.h"
#include "log.h"

struct Split_cork {
    float opening;
    float depth;
};

struct Shed_bark {
    Dual<2> depth;
    Dual<2> broken = 0.0F;
    float2 recent = 0.0F;
    float shade = 1.0F;
    float seen = 1.0F;
};

struct Healed_bark {
    Dual_vector<3, 2> point;
    Dual<2> cover = 0.0F;
    Dual<2> rise = 0.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GROWTH]

inline auto material_girth::split(const material_fracture_network furrows) const -> Split_cork {
    constexpr float driest = 0.5F;
    const float tension = (1.0F + stretch) * (1.0F - metal::min(safe_div(furrows.aperture, furrows.across), driest));
    const float whole = metal::max(safe_div(radius, ring) * (1.0F - 1.0F / tension), 0.0F);
    return {furrows.across * metal::saturate(1.0F - tension / widened()), metal::min(laid * metal::max(years - whole, 0.0F), radius)};
}

inline auto material_bark::furrowed(const Fractured& crack, const Split_cork cork_split) const -> Dual<2> {
    const float batter = 0.5F * cork_split.opening;
    const float worn = metal::min(crown, cork_split.depth);
    return swept(
        [&](const Dual<2> at) {
            const Dual<2> deep = batter > 0.0F ? saturate(-at / batter) : Dual<2>(float(at.value < 0.0F));
            return worn * with<&Fractured::edge>(crack, at).influence(reach) + (cork_split.depth - worn) * deep * (2.0F - deep);
        },
        crack.edge);
}

inline auto material_branch_scars::healed(const Surface_location stem, const float widened, const uint field) const -> Healed_bark {
    const auto point = Wood_cut::coordinates(stem);
    const bool scarred = metal::min3(spacing, share, size) > 0.0F;
    const float2 first = scarred ? metal::floor(stem.point.xy / spacing) - 1.0F : float2(0.0F);
    const float2 slant = bearing(droop);
    return fold(Steps<9U>(scarred ? 9U : 0U), Healed_bark{point}, [&](const uint index, const Healed_bark held) {
        constexpr float jitter = 0.6F;
        constexpr float narrow = 0.35F;
        const float2 cell = first + float2(index % 3U, index / 3U);
        const float4 draw = unit_draws(int4(int2(cell), 0, 0), field);
        const float2 center = (cell + 0.5F + jitter * (draw.xy - 0.5F)) * spacing;
        const auto drawn_aside = [&]() -> Healed_bark {
            const float radius = 0.5F * size * metal::exp2(spread * triangular_quantile(draw.z));
            const Dual<2> below = point[0] - center.x;
            const Dual<2> beside = point[1] - center.y;
            const Dual<2> across = beside / widened;
            const Dual<2> away = length(below, across);
            const Dual<2> window = smootherstep(saturate(2.0F - away * (2.0F / spacing)));
            const Dual<2> rim = (away - radius) / radius;
            const Dual<2> parted = window * (flow * radius * radius) / (squared(away) + radius * radius);
            const Dual<2> crease = abs(across) * slant.x - below * slant.y;
            const auto hanging = [&] { return band_coverage(crease, narrow * radius * saturate(1.0F - below / (2.0F * brow * radius))); };
            const Dual<2> folds = brow > 0.0F && below.value > 0.0F ? hanging() : Dual<2>();
            return {
                {{{held.point[0], held.point[1] - beside * parted, held.point[2]}}},
                max(held.cover, max(coverage(away - radius), folds * window)),
                held.rise + window * exp(-squared(rim)) * (2.0F * collar * radius)
            };
        };
        return draw.w < share ? drawn_aside() : held;
    });
}

// --- [SHEDDING]

inline auto material_bark_scales::shed(const Strata_point point, const uint plate, const uint field) const -> Shed_bark {
    const auto projected = [&](const Dual<3> axis) { return along(axis, point.pixel[0], point.pixel[1]); };
    const Dual<2> loss = projected(point.depth);
    const auto parted = [&]() -> Shed_bark {
        const Layer scale = layer(rhythm, Layer_grading::of(shade), point, field ^ rhythm.seed);
        const Dual<2> place = projected(scale.place);
        const Dual<2> thickness = projected(scale.span);
        const auto span = [](const Dual<2> axis) { return length(gradient(axis.without_unresolved_variance())); };
        const Dual<2> stride = M_SQRT1_2_F * length(span(projected(point.along)), span(projected(point.strike)));
        const Dual<2> grade = stride.value > 0.0F ? span(loss) / stride : Dual<2>();
        const Dual<2> ramp = steepness > 0.0F ? max(FLT_EPSILON, min(grade / steepness, 1.0F)) : Dual<2>(1.0F);
        const Dual<2> width = max(span(place), FLT_EPSILON);
        const Dual<2> left = place.without_unresolved_variance() - 0.5F * width;
        const Dual<2> start = left - metal::floor(left.value);
        const Dual<2> end = start + width;
        const float count = metal::floor(end.value);
        const Dual<2> tail = min(1.0F - start, ramp);
        const Dual<2> head = max(end - count - 1.0F + ramp, 0.0F);
        const Dual<2> run = count > 0.0F ? tail + (count - 1.0F) * ramp + head : min(head, width);
        const Dual<2> area =
            count > 0.0F ? tail * (1.0F - 0.5F * tail / ramp) + 0.5F * (count - 1.0F) * (count + ramp) + count * (end - count) + 0.5F * squared(head) / ramp : run * (head - 0.5F * run) / ramp;
        const Dual<2> broken = saturate(run / width);
        const float unresolved = broken.value * (1.0F - broken.value) * metal::length_squared(loss.slope) / (ramp.value * ramp.value);
        const bool lifted = curl * grade.value * curl_reach > 0.0F;
        const auto curled = [&] {
            const Dual<2> free = thickness / (grade * curl_reach);
            return swept(
                [&](const Dual<2> at) {
                    const Dual<2> held = at - metal::floor(at.value);
                    return held * min((1.0F - held) / ramp, 1.0F) * exp(-free * (1.0F - held));
                },
                place);
        };
        const Dual<2> lift = lifted ? curl * curled() : Dual<2>();
        const auto shadowed = [&] {
            const float beyond = metal::fract(place.value) * thickness.value / grade.value;
            return 0.5F * (1.0F - beyond * metal::rsqrt(beyond * beyond + curl * curl)) * scale.resolved.value;
        };
        const auto draw = unit_draws(uint2(scale.key, plate));
        const float aging = safe_div(interval * lognormal(unevenness, normal_quantile(draw.x)), turning);
        const float kept = metal::exp(-aging);
        const float mean = safe_div(1.0F - kept, aging, 1.0F);
        const float gone = aging * (draw.y + metal::fract(place.value));
        const float remaining = metal::exp(-gone);
        return {
            .depth = loss + thickness * (area / width - start - 0.5F * width) + Dual<2>(0.0F, float2(0.0F), metal::float2x2(0.0F), 0.0F, unresolved) - lift,
            .broken = broken,
            .recent = metal::mix(mean * float2(mean, 2.0F * (mean - kept)), remaining * float2(1.0F, gone), scale.resolved.value),
            .shade = scale.grade[0].value,
            .seen = lifted ? 1.0F - shadowed() : 1.0F
        };
    };
    return rhythm.thickness > 0.0F ? parted() : Shed_bark{loss};
}

inline auto material_bark_rings::around(const Strata_point stem, const float pixel, const uint field) const -> Dual<2> {
    const auto circled = [&] {
        const Layer internode = layer(rhythm, Layer_grading{}, stem, field ^ rhythm.seed);
        const auto projected = [&](const Dual<3> axis) { return along(axis, stem.pixel[0], stem.pixel[1]); };
        const float mean = metal::min(metal::sqrt(M_PI_F) * width / rhythm.thickness, 1.0F);
        return mix(mean, mound(projected(internode.contact), width, pixel), projected(internode.resolved));
    };
    return metal::min(rhythm.thickness, width) > 0.0F ? circled() : Dual<2>();
}

// --- [CLIMBERS]

inline auto material_climbers::over(const Surface_state held, const Surface_location stem) const -> Surface_state {
    const auto climbed = [&] {
        const Strand_sample vine = stems.drawn<material_strand_tooled>(straight_guide(stem, 0.0F));
        const Dual<2> share = saturate(vine.area());
        const float shade = metal::exp(variety * triangular_quantile(unit_draws(uint2(vine.element)).x));
        const auto rind = roughened(dielectric_surface(kubelka_munk_reflectance(kubelka_munk_ratio(float3(color)) * shade, float3(1.0F)), roughness), vine.spread, stem);
        return held.replaced(rind, share, uint(material_bark_part_climber)).with<&Surface_state::element>(held.dominated_by(rind, share.value) ? vine.element : held.element).raised(vine.height);
    };
    return stems.active() ? climbed() : held;
}

// --- [SURFACE_SAMPLING]

inline auto material_bark::operator()(const Surface_state held) const -> Surface_state {
    const float2 down = bearing(heading);
    const Surface_location stem = metal::float3x3(float3(down.x, -down.y, 0.0F), float3(down.y, down.x, 0.0F), float3(0.0F, 0.0F, 1.0F)) * held.stock;
    const Healed_bark scar = scars.healed(stem, girth.stretched(), branch(seed, 3U));
    const Split_cork cork_split = girth.split(furrows);
    const auto network = with<&material_fracture_network::aperture>(furrows, cork_split.opening);
    const Surface_location grown = Wood_cut{scar.point, 0U}.location();
    const Fractured crack = fractures(material_fractures{.network = network, .motion = motion}, grown, 1.0F, crown > 0.0F ? -metal::log(least_share) * reach : 0.0F);
    const uint plate = furrows.divides() ? crack.piece : held.element;
    const bool split = crack.edge.value < INFINITY;
    const Dual<2> open = split ? crack.within(crack.opening) : Dual<2>();

    // --- [LAYERS]

    const auto point = Wood_cut::coordinates(crack.stock, crack.bend);
    const metal::float2x3 pixel(float3(1.0F, 0.0F, 0.0F), float3(0.0F, 1.0F, 0.0F));
    const auto seated = [&](const Dual<2> at) { return at.pulled_back(metal::transpose(pixel)); };
    const Strata_point fallen = unfolded(scales.shedding, {seated(point[1]), seated(point[2]), seated(point[0]), 0.0F, pixel}, branch(seed, 1U));
    const float drop = scales.fallen * unit_draws(int4(as_type<int>(plate), 1, 0, 0), seed).x;
    const auto dropped = [&] { return drop * saturate(max(crack.edge, 0.0F) * safe_div(metal::max(scales.steepness, 1.0F), drop)); };
    const Dual<3> loss = split ? fallen.depth + seated(furrowed(crack, cork_split) + dropped()) : fallen.depth;
    const Shed_bark scale = scales.shed(with<&Strata_point::depth>(fallen, loss), plate, branch(seed, 2U));
    const Dual<2> ring = rings.around({seated(point[1]), seated(point[0]), seated(point[2]), 0.0F, pixel}, crack.stock.footprint(), branch(seed, 4U));
    const Strand_sample string = strings.active() ? strings.drawn<material_strand_tooled>(straight_guide(crack.stock, 0.0F)) : empty_strands();
    const Dual<2> swell = crack.lift(motion, 1.0F - open) + scar.rise + ring * rings.rise + string.height * (1.0F - open);

    // --- [COLOR]

    const Surface_state bed = held.with<&Surface_state::stock>(crack.stock);
    const material_spots pores = with<&material_spots::running>(lenticels, (1.0F + lenticels.running) * girth.stretched() - 1.0F);
    const Surface_state face = pores.settled(skin.formed(bed, {.bend = crack.bend}).surface(), 1.0F - rings.gathering * (1.0F - ring));
    const Dual<2> bare = 1.0F - (1.0F - open) * (1.0F - scale.broken) * (1.0F - scar.cover) * (1.0F - ring * rings.torn);
    const float pulled = string.coverage() * unit_draws(uint2(string.element)).x;
    const float2 recent = metal::mix(scale.recent, float2(1.0F, 0.0F), pulled) * (1.0F - open.value);
    const float depth = scale.shade * metal::exp(variety * triangular_quantile(unit_draws(int4(as_type<int>(plate), 0, 0, 0), seed).x));
    const auto toned = [&](const metal_surface_properties surface, const float3 further, const float roughness) {
        const float3 absorbed = depth * metal::max(kubelka_munk_ratio(surface.base.rgb) + further, 0.0F);
        return with<&metal_surface_properties::base, &metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness>(
            surface, float4(kubelka_munk_reflectance(absorbed, float3(1.0F)), 1.0F), roughness, roughness);
    };
    const auto since = [&](const material_tone tone) { return kubelka_munk_ratio(float3(tone.color)) - kubelka_munk_ratio(float3(skin.body.color)); };
    const float greened = fourth_mean(face.surface.roughness, turned.roughness, safe_div(recent.y, 1.0F - recent.x));
    const auto weathered = toned(face.surface, recent.x * since(fresh) + recent.y * since(turned), fourth_mean(greened, fresh.roughness, recent.x));
    const Surface_state sound = face.with<&Surface_state::surface, &Surface_state::constituent>(roughened(weathered, string.spread, crack.stock), uint(material_bark_part_scale));
    const auto torn = [&] {
        const Surface_state inside = held.with<&Surface_state::stock>(stem) >> cork;
        const auto broken = toned(inside.surface, float3(0.0F), inside.surface.roughness);
        return blended(sound, inside.with<&Surface_state::surface, &Surface_state::constituent>(broken, uint(material_bark_part_break)), bare);
    };

    // --- [SURFACE]

    const Surface_state exposed = bare.value > 0.0F ? torn() : sound;
    const Surface_state bark = exposed
                                   .with<&Surface_state::stock, &Surface_state::edge, &Surface_state::element, &Surface_state::local_visibility>(
                                       held.stock, max(held.edge, -crack.edge), plate, held.local_visibility * scale.seen)
                                   .raised(swell - scale.depth);
    const float pitch = metal::max3(skin.pitch, cork.pitch, scales.rhythm.thickness);
    const float detail = noise_visibility(safe_div(growth.fronts.preference.reach, pitch));
    return climbers.over(growth.over(bark, mix(held.height + swell - along(loss, pixel[0], pixel[1]), bark.height, detail)), stem);
}

#endif
