#pragma once

#include "../../shading/primitives.h"
#include "../aggregates/matrix.h"
#include "../stage.h"
#include "../structure/fractures.h"
#include "../structure/layering.h"
#include "../weathering/growth.h"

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
    material_fractures furrows MEANING("Cracks the growing stem opens along it, spaced around it and then along it, no divisions and no sheets for a smooth bark");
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
    auto furrowed(const Dual<2> outside) const -> Dual<2>;

    auto scaled(const Dual<2> loss, const Dual<2> around, const Dual<2> up, const uint plate) const -> struct Bark_scale;
#endif
    STAGE
} material_bark;

#ifdef __METAL_VERSION__

#include "log.h"

struct Bark_scale {
    Dual<2> depth;
    float broken;
    float fresh;
    float shade;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_bark::furrowed(const Dual<2> outside) const -> Dual<2> {
    return swept(
        [this](const float at) {
            const float deep = metal::saturate(safe_div(-at, batter, float(at < 0.0F)));
            return crown * metal::exp(-safe_div(metal::max(at, 0.0F), reach, INFINITY)) + (relief - crown) * deep * (2.0F - deep);
        },
        outside);
}

inline auto material_bark::scaled(const Dual<2> loss, const Dual<2> around, const Dual<2> up, const uint plate) const -> Bark_scale {
    const auto parted = [&]() -> Bark_scale {
        const metal::float2x3 pixel(float3(1.0F, 0.0F, 0.0F), float3(0.0F, 1.0F, 0.0F));
        const auto seated = [&](const Dual<2> at) { return Dual<3>(at.value, pixel * at.slope, metal::float3x3(pixel * at.curvature[0], pixel * at.curvature[1], float3(0.0F)), at.variance); };
        const Layer scale = layer(periderms.rhythm, Layer_grading::of(periderms.shade), Strata_point{seated(around), seated(loss), seated(up), 0.0F, pixel}, branch(seed, 2U));
        const Dual<2> place = along(scale.place, pixel[0], pixel[1]);
        const float thickness = safe_div(scale.height.value, scale.place.value);
        const float grade = metal::sqrt(safe_div(metal::length_squared(loss.slope), 0.5F * (metal::length_squared(around.slope) + metal::length_squared(up.slope))));
        const float ramp = metal::clamp(safe_div(grade, steepness, 1.0F), FLT_EPSILON, 1.0F);
        const float width = metal::max(metal::length(place.slope), FLT_EPSILON);
        const auto stair = [&](const float at) {
            const float whole = metal::floor(at);
            const float past = metal::max(at - whole - 1.0F + ramp, 0.0F) / ramp;
            return float2(whole * (at - 0.5F * (whole + 1.0F - ramp)) + 0.5F * ramp * past * past, whole + past);
        };
        const float2 step = (stair(place.value + 0.5F * width) - stair(place.value - 0.5F * width)) / width;
        const float unresolved = metal::max(step.y * (1.0F / ramp - step.y), 0.0F) * metal::length_squared(loss.slope);
        const float free = safe_div(thickness, grade * curl_reach, INFINITY);
        const Dual<2> lift = swept(
            [&](const float at) {
                const float held = metal::fract(at);
                return held * (1.0F - stair(held).y) * metal::exp(-free * (1.0F - held));
            },
            place);
        const auto draw = unit_draws(uint2(scale.key, plate));
        const float aging = safe_div(interval * lognormal(unevenness, normal_quantile(draw.x)), turning);
        const float mean = safe_div(1.0F - metal::exp(-aging), aging, 1.0F);
        return {
            .depth = loss + place.mapped(thickness * (step.x - place.value), thickness * (step.y - 1.0F)) + Dual<2>(0.0F, float2(0.0F), metal::float2x2(0.0F), 0.0F, unresolved) - lift * curl,
            .broken = step.y * ramp,
            .fresh = metal::mix(mean * mean, metal::exp(-aging * (draw.y + place.value)), scale.resolved),
            .shade = scale.grade.x
        };
    };
    return periderms.rhythm.thickness > 0.0F ? parted() : Bark_scale{loss, 0.0F, 0.0F, 1.0F};
}

inline auto material_bark::operator()(const Surface_state held) const -> Surface_state {
    const float2 upward = bearing(heading);
    const Surface_location stem = metal::float3x3(float3(upward.x, -upward.y, 0.0F), float3(upward.y, upward.x, 0.0F), float3(0.0F, 0.0F, 1.0F)) * held.stock;
    const material_fractures cracks = furrows;
    const Fractured crack = fractures(cracks, stem);
    const uint plate = cracks.divisions > 0U ? crack.piece : held.element;
    const bool split = crack.edge.value < INFINITY;
    const float open = split ? crack.within(crack.opening).value : 0.0F;

    const metal::float3x3 axes(1.0F);
    const Strata_point fallen = unfolded(shedding, Strata_point::framed(metal::float3x3(axes[1], axes[2], axes[0]), stem), branch(seed, 1U));
    const Dual<2> loss = along(fallen.depth, stem) + (split ? furrowed(crack.edge) : Dual<2>());
    const Bark_scale scale = scaled(loss, plane_axis(stem, float2(0.0F, 1.0F)), plane_axis(stem, float2(1.0F, 0.0F)), plate);

    const Surface_state bed = held.with<&Surface_state::stock>(stem);
    const Surface_state face = bed >> skin;
    const float bare = 1.0F - (1.0F - open) * (1.0F - scale.broken);
    const float recent = scale.fresh * (1.0F - open);
    const float depth = scale.shade * metal::exp(variety * triangular_quantile(unit_draws(int4(as_type<int>(plate), 0, 0, 0), seed).x));
    const auto toned = [&](const metal_surface_properties surface, const float3 further, const float roughness) {
        const float3 absorbed = depth * metal::max(absorption_ratio(surface.base.rgb) + further, 0.0F);
        return with<&metal_surface_properties::base, &metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness>(
            surface, float4(deep_reflectance(absorbed, float3(1.0F)), 1.0F), roughness, roughness);
    };
    const auto weathered = toned(face.surface, recent * (absorption_ratio(float3(fresh)) - absorption_ratio(float3(skin.color))), fourth_mean(face.surface.roughness, fresh_roughness, recent));
    const Surface_state sound = face.with<&Surface_state::surface, &Surface_state::stock, &Surface_state::edge, &Surface_state::element, &Surface_state::constituent>(
        weathered, held.stock, max(held.edge, -crack.edge), plate, uint(material_bark_part_scale));
    const auto torn = [&] {
        const Surface_state inside = bed >> cork;
        return sound.replaced(toned(inside.surface, float3(0.0F), inside.surface.roughness), bare, material_bark_part_break).raised((inside.height - face.height) * bare);
    };
    return (bare > 0.0F ? torn() : sound).raised(-scale.depth) >> growth;
}

#endif
