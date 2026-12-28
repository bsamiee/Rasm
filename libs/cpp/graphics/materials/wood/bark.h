#pragma once

#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/materials/structure/layering.h"
#include "graphics/materials/weathering/growth.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_bark_part : uint32_t { material_bark_part_scale, material_bark_part_break } material_bark_part;

typedef struct material_periderms {
    material_rhythm rhythm;
    material_variation shade MEANING("Change of the depth of color from layer to layer");
} material_periderms;

typedef struct ROLE(substance, 1.0F) material_bark {
    material_matrix skin MEANING("Weathered face of a scale, its grit being lenticels, which the growing stem stretches around it");
    material_matrix cork MEANING("Broken cork in a furrow and on the edge of a scale");
    packed_float3 fresh COLOR("Color of a face the scale above has just left, linear Rec.709");
    float fresh_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of that face") USUAL(0.4F, 0.95F);
    material_fracture_network furrows MEANING("Cracks the growing stem opens along it, spaced around it and then along it, no divisions and no sheets for a smooth bark");
    material_fracture_motion motion MEANING("Movement of the plates and lift of their lips along the furrows");
    material_periderms periderms MEANING("Layers of cork laid down one under another, a thickness of 0 for bark in one layer");
    material_fold shedding MEANING("Depth to which scales have fallen, its wavelength running around the stem and its hinge along it");
    material_growth growth MEANING("Moss, lichen or algae on the finished bark, an age of 0 for none");
    float heading PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the stem on the surface, 1.57 for a standing tree");
    float relief PARAMETER(parameter_unit_meter, 0.0F, 0.3F, "Depth of a furrow open to its floor") USUAL(0.005F, 0.04F);
    float batter PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance from the lip of a furrow to its floor, a narrower furrow closing to a V above it") USUAL(0.002F, 0.02F);
    float crown PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Part of that depth a ridge loses before its lip") USUAL(0.0F, 0.015F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance from the lip over which a ridge rounds, 0 leaving it flat") USUAL(0.003F, 0.03F);
    float steepness PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Slope of the broken edge of a scale, 0 for scales worn into one slope") USUAL(0.5F, 4.0F);
    float curl PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Height the free edge of a scale lifts") USUAL(0.0F, 0.004F);
    float curl_reach PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance from its edge over which it lifts") USUAL(0.001F, 0.01F);
    float interval PARAMETER(parameter_unit_year, 0.0F, 200.0F, "Time in which one scale leaves the whole of a place") USUAL(0.5F, 10.0F);
    float turning PARAMETER(parameter_unit_year, 0.0F, 200.0F, "Time in which light and rain turn a fresh face to a weathered one, 0 where it stays") USUAL(0.3F, 5.0F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Deviation of the logarithm of that interval between scales") USUAL(0.3F, 1.5F);
    float variety PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of absorption between plates") USUAL(0.0F, 0.4F);
    uint32_t seed MEANING("Draw of the stem");
#ifdef __METAL_VERSION__
    auto furrowed(const Fractured& crack) const -> Dual<2>;

    auto scaled(const Strata_point point, const uint plate) const -> struct Bark_scale;
#endif
    STAGE
} material_bark;

#ifdef __METAL_VERSION__

#include "graphics/materials/composition.h"
#include "log.h"

struct Bark_scale {
    Dual<2> depth;
    Dual<2> broken;
    float fresh;
    float shade;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_bark::furrowed(const Fractured& crack) const -> Dual<2> {
    return swept(
        [&](const Dual<2> at) {
            const Dual<2> deep = batter > 0.0F ? saturate(-at / batter) : Dual<2>(float(at.value < 0.0F));
            return crown * with<&Fractured::edge>(crack, at).influence(reach) + (relief - crown) * deep * (2.0F - deep);
        },
        crack.edge);
}

inline auto material_bark::scaled(const Strata_point point, const uint plate) const -> Bark_scale {
    const auto projected = [&](const Dual<3> axis) { return along(axis, point.pixel[0], point.pixel[1]); };
    const Dual<2> loss = projected(point.depth);
    const auto parted = [&]() -> Bark_scale {
        const Layer scale = layer(periderms.rhythm, Layer_grading::of(periderms.shade), point, branch(seed, 2U) ^ periderms.rhythm.seed);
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
        const auto curled = [&] {
            const Dual<2> free = thickness / (grade * curl_reach);
            return swept(
                [&](const Dual<2> at) {
                    const Dual<2> held = at - metal::floor(at.value);
                    return held * min((1.0F - held) / ramp, 1.0F) * exp(-free * (1.0F - held));
                },
                place);
        };
        const Dual<2> lift = curl * grade.value * curl_reach > 0.0F ? curl * curled() : Dual<2>();
        const auto draw = unit_draws(uint2(scale.key, plate));
        const float aging = safe_div(interval * lognormal(unevenness, normal_quantile(draw.x)), turning);
        const float mean = safe_div(1.0F - metal::exp(-aging), aging, 1.0F);
        return {
            .depth = loss + thickness * (area / width - start - 0.5F * width) + Dual<2>(0.0F, float2(0.0F), metal::float2x2(0.0F), 0.0F, unresolved) - lift,
            .broken = broken,
            .fresh = metal::mix(mean * mean, metal::exp(-aging * (draw.y + place.value)), scale.resolved.value),
            .shade = scale.grade[0].value
        };
    };
    return periderms.rhythm.thickness > 0.0F ? parted() : Bark_scale{loss, 0.0F, 0.0F, 1.0F};
}

inline auto material_bark::operator()(const Surface_state held) const -> Surface_state {
    const float2 upward = bearing(heading);
    const Surface_location stem = metal::float3x3(float3(upward.x, -upward.y, 0.0F), float3(upward.y, upward.x, 0.0F), float3(0.0F, 0.0F, 1.0F)) * held.stock;
    const Fractured crack = fractures(material_fractures{.network = furrows, .motion = motion}, stem, 1.0F, crown > 0.0F ? -metal::log(least_share) * reach : 0.0F);
    const uint plate = furrows.divides() ? crack.piece : held.element;
    const bool split = crack.edge.value < INFINITY;
    const Dual<2> open = split ? crack.within(crack.opening) : Dual<2>();
    const Dual<2> lift = crack.lift(motion, 1.0F - open);

    const auto point = Wood_cut::coordinates(crack.stock, crack.bend);
    const metal::float2x3 pixel(float3(1.0F, 0.0F, 0.0F), float3(0.0F, 1.0F, 0.0F));
    const auto seated = [&](const Dual<2> at) { return at.pulled_back(metal::transpose(pixel)); };
    const Strata_point fallen = unfolded(shedding, {seated(point[1]), seated(point[2]), seated(point[0]), 0.0F, pixel}, branch(seed, 1U));
    const Dual<3> loss = split ? fallen.depth + seated(furrowed(crack)) : fallen.depth;
    const Bark_scale scale = scaled(with<&Strata_point::depth>(fallen, loss), plate);

    const Surface_state bed = held.with<&Surface_state::stock>(crack.stock);
    const Surface_state face = skin.formed(bed, bed.wear, 1.0F, crack.bend);
    const Dual<2> bare = 1.0F - (1.0F - open) * (1.0F - scale.broken);
    const float recent = scale.fresh * (1.0F - open.value);
    const float depth = scale.shade * metal::exp(variety * triangular_quantile(unit_draws(int4(as_type<int>(plate), 0, 0, 0), seed).x));
    const auto toned = [&](const metal_surface_properties surface, const float3 further, const float roughness) {
        const float3 absorbed = depth * metal::max(kubelka_munk_ratio(surface.base.rgb) + further, 0.0F);
        return with<&metal_surface_properties::base, &metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness>(
            surface, float4(kubelka_munk_reflectance(absorbed, float3(1.0F)), 1.0F), roughness, roughness);
    };
    const auto weathered = toned(face.surface, recent * (kubelka_munk_ratio(float3(fresh)) - kubelka_munk_ratio(float3(skin.color))), fourth_mean(face.surface.roughness, fresh_roughness, recent));
    const Surface_state sound = face.with<&Surface_state::surface, &Surface_state::constituent>(weathered, uint(material_bark_part_scale));
    const auto torn = [&] {
        const Surface_state inside = held.with<&Surface_state::stock>(stem) >> cork;
        const auto broken = toned(inside.surface, float3(0.0F), inside.surface.roughness);
        return blended(sound, inside.with<&Surface_state::surface, &Surface_state::constituent>(broken, uint(material_bark_part_break)), bare);
    };
    const Surface_state exposed = bare.value > 0.0F ? torn() : sound;
    const Surface_state bark = exposed.with<&Surface_state::stock, &Surface_state::edge, &Surface_state::element>(held.stock, max(held.edge, -crack.edge), plate).raised(lift - scale.depth);
    const float pitch = metal::max3(skin.pitch, cork.pitch, periderms.rhythm.thickness);
    const float detail = noise_visibility(safe_div(growth.fronts.preference.reach, pitch));
    return growth.over(bark, mix(held.height + lift - along(loss, pixel[0], pixel[1]), bark.height, detail));
}

#endif
