#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/climate.h"
#include "graphics/shading/fields/rows.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/field.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/surfaces/location.h"
#else
#include "graphics/shading/fields/lowering.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_place {
    shading_climate climate MEANING("Mean year of the air it stood in");
    float since PARAMETER(parameter_unit_year, -100000.0F, 100000.0F, "Calendar year it came to stand there, that of its building in the first row, below 0 before the common era");
    float until PARAMETER(parameter_unit_year, -100000.0F, 100000.0F, "Calendar year it left, that in which it is seen in the last row. Moving that one ages all that still goes on");
    packed_float3 north PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Direction to the north in the coordinates of the object, 0 for a drawing, which takes its bearing");
    float bearing PARAMETER(parameter_unit_radian, -6.2831853F, 6.2831853F, "Where a drawn wall looks, or where the top of a drawn floor points, clockwise from north");
    float shelter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the driven rain that what stands around keeps off, 0.6 in a town") USUAL(0.0F, 0.8F);
    float overhang PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "How far a roof stands out over a drawn face, 0 for none and for an object that has its own") USUAL(0.0F, 1.5F);
    float roof PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Height of that roof over the origin of the material");
} material_place;

ROWS(material_place);

typedef struct material_standing {
    material_place place;
    shading_climate_year year;
} material_standing;

ROWS(material_standing);

typedef struct material_span {
    float start PARAMETER(parameter_unit_year, -100000.0F, 100000.0F, "Calendar year it begins, 0 for when the face was laid, as no calendar has a year 0");
    float end PARAMETER(parameter_unit_year, -100000.0F, 100000.0F, "Calendar year it ends, 0 for one that still goes on");
} material_span;

typedef enum __attribute__((enum_extensibility(closed))) material_setting_quantity : uint32_t {
    material_setting_quantity_years MEANING("Years of the span"),
    material_setting_quantity_past MEANING("Years since the span ended, 0 while it goes on"),
    material_setting_quantity_light MEANING("Light on the face over open daylight, 90 Mlx h a year"),
    material_setting_quantity_filtered MEANING("Share of the ultraviolet kept from it"),
    material_setting_quantity_drying MEANING("Meters of water a year the air takes from the wet face"),
    material_setting_quantity_drying_behind MEANING("The same for the face that looks the other way"),
    material_setting_quantity_drying_season MEANING("Midsummer over that rate, as a share of it"),
    material_setting_quantity_rain MEANING("Meters of rain a year on the face, before what the object itself keeps off"),
    material_setting_quantity_storms MEANING("Storms of the span that reach the face"),
    material_setting_quantity_rains MEANING("Days of rain a year"),
    material_setting_quantity_washed MEANING("Share of the loose dust on the face one such day takes, half of it with each millimeter"),
    material_setting_quantity_frosts MEANING("Times it froze and thawed while air or rain kept it wet, over the span"),
    material_setting_quantity_wet MEANING("Share of the time the air alone keeps it wet"),
    material_setting_quantity_temperature MEANING("Kelvin"),
    material_setting_quantity_humidity MEANING("Relative humidity"),
    material_setting_quantity_sulfur MEANING("Sulfur dioxide that settles, in mg/m2 a day"),
    material_setting_quantity_sulfide MEANING("Hydrogen sulfide in the air as a share of its volume"),
    material_setting_quantity_chloride MEANING("Sea salt chloride that settles, in mg/m2 a day"),
    material_setting_quantity_dust MEANING("Dust that settles on a level face, in mg/m2 a day")
} material_setting_quantity;

typedef struct ROLE(field, 1.0F) material_setting {
    material_place_rows places MEANING("Where the object stood, from its building on, one row after another");
    material_standing_rows standings SUPPLIED("The same with what a year brings there. Made from the places");
    material_setting_quantity quantity MEANING("What a control that follows it takes. Rates and shares are means over the span, storms and frosts their sum");
    material_span span MEANING("Years it counts, cut to those the face was there");
    float season PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Time of the year temperature, humidity and drying are read at: 1 midsummer, -1 midwinter, 0 their mean");
    uint32_t surface SURFACE("Surface that stands there");
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} material_setting;

static_assert(sizeof(material_place) == 144U && sizeof(material_standing) == 204U && sizeof(material_span) == 8U);
static_assert(sizeof(material_setting) == 56U && alignof(material_setting) == 8U && __builtin_offsetof(material_setting, quantity) == 32U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]] MEANING("Makes the standings of a setting from its places") field_made material_setting_made(const void* _Nonnull setting, void* _Nullable bytes);

#ifdef __cplusplus
}
#endif

#else

struct Face_bearings {
    float3 north;
    float3 up;

    static auto of(const Surface_state held, const material_place place) -> Face_bearings {
        const float3 facing = held.surroundings.facing;
        const float3 up = facing * float3(-1.0F, -1.0F, 1.0F);
        const float3 outward = float3(0.0F, 0.0F, 1.0F) - up * up.z;
        const bool standing = metal::length_squared(outward) > 0x1p-12F;
        const float3 ahead = safe_normalize(standing ? outward : float3(0.0F, -1.0F, 0.0F));
        const float2 turned = bearing(place.bearing);
        const bool drawn = metal::all(float3(place.north) == 0.0F);
        const float3 toward = drawn ? ahead * turned.x + metal::cross(ahead, up) * turned.y : metal::transpose(surface_axes(held.site)) * float3(place.north);
        return {safe_normalize(toward - up * metal::dot(toward, up)), up};
    }

    auto looking(const float3 normal) const -> packed_float3 { return packed_float3(metal::dot(normal, north), metal::dot(normal, up), metal::dot(normal, metal::cross(up, north))); }
};

template <typename Read>
[[gnu::always_inline]] inline auto material_setting::operator()(const Field_site, const Read read) const -> Field_sample {
    constexpr uint most = 16U;
    constexpr float daylight_year = 2.95e9F;
    const Surface_state held = read.surface(surface);
    const auto brought = [&](const material_standing standing) {
        const auto& [place, year] = standing;
        const Face_bearings bearings = Face_bearings::of(held, place);
        const packed_float3 face = bearings.looking(float3(0.0F, 0.0F, 1.0F));
        const float height = 10.0F;
        const auto rained = [&] {
            const float open = shading_climate_rain_on(place.climate, face, height);
            const float2 gravity = held.surroundings.facing.xy;
            const float beneath = place.roof + metal::dot(held.site.point.xy, gravity);
            const float slant = safe_div(open, place.climate.rain) * M_PI_F;
            const float reached = place.overhang > 0.0F ? metal::exp(-safe_div(place.overhang, metal::max(beneath, 0.0F) * slant, INFINITY)) : 1.0F;
            return open * (1.0F - place.shelter) * reached;
        };
        switch (quantity) {
        case material_setting_quantity_years:
        case material_setting_quantity_past:
            return 1.0F;
        case material_setting_quantity_light:
            return shading_climate_light_on(year.light, bearings.looking(slope_normal(metric_relief(held.site, held.height).slope))) / daylight_year;
        case material_setting_quantity_filtered:
            return place.climate.filtered;
        case material_setting_quantity_drying:
            return shading_climate_drying_on(year, face) * (1.0F + season * year.drying_season);
        case material_setting_quantity_drying_behind:
            return shading_climate_drying_on(year, packed_float3(-float3(face))) * (1.0F + season * year.drying_season);
        case material_setting_quantity_drying_season:
            return year.drying_season;
        case material_setting_quantity_rain:
            return rained();
        case material_setting_quantity_storms:
            return place.climate.rain_days * metal::saturate(safe_div(rained(), shading_climate_rain_on(place.climate, face, height)));
        case material_setting_quantity_rains:
            return place.climate.rain_days;
        case material_setting_quantity_washed:
            return 1.0F - metal::exp2(-1000.0F * safe_div(rained(), place.climate.rain_days));
        case material_setting_quantity_frosts:
            return year.frosts * metal::max(year.wet, metal::saturate(place.climate.rain_days / 365.25F));
        case material_setting_quantity_wet:
            return year.wet;
        case material_setting_quantity_temperature:
            return place.climate.temperature + season * place.climate.temperature_season;
        case material_setting_quantity_humidity:
            return metal::saturate(place.climate.humidity + season * place.climate.humidity_season);
        case material_setting_quantity_sulfur:
            return place.climate.sulfur;
        case material_setting_quantity_sulfide:
            return place.climate.sulfide;
        case material_setting_quantity_chloride:
            return place.climate.chloride;
        case material_setting_quantity_dust:
            return place.climate.dust;
        }
    };
    const Steps<most> rows(standings.count);
    const float seen = rows.count > 0U ? standings.first[rows.count - 1U].place.until : 0.0F;
    const float built = rows.count > 0U ? standings.first[0].place.since : 0.0F;
    const float laid = seen - metal::min(held.age, seen - built);
    const float2 lasting(span.start != 0.0F ? metal::max(span.start, laid) : laid, span.end != 0.0F ? metal::min(span.end, seen) : seen);
    const float2 counted = fold(rows, float2(0.0F), [&](const uint index, const float2 sum) {
        const material_standing standing = standings.first[index];
        const float years = metal::max(metal::min(standing.place.until, lasting.y) - metal::max(standing.place.since, lasting.x), 0.0F);
        return years > 0.0F ? sum + float2(years, years * brought(standing)) : sum;
    });
    const bool summed = quantity == material_setting_quantity_years || quantity == material_setting_quantity_storms || quantity == material_setting_quantity_frosts;
    const float answered = quantity == material_setting_quantity_past ? metal::max(seen - lasting.y, 0.0F) : summed ? counted.y : safe_div(counted.y, counted.x);
    return Field_sample(float4(answered, 0.0F, 0.0F, 0.0F));
}

#endif
