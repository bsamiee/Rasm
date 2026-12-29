#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/climate.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"
#ifdef __cplusplus
#include "graphics/shading/weather.h"
#endif
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/surfaces/location.h"
#else
#include <stddef.h>
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(age) material_place {
    shading_climate climate MEANING("Mean year of the air it stood in");
    float since PARAMETER(parameter_unit_year, -100000.0F, 100000.0F, "Calendar year it came to stand there, that of its building in the first row, below 0 before the common era");
    float until PARAMETER(parameter_unit_year, -100000.0F, 100000.0F, "Calendar year it left, that in which it is seen in the last row. Moving that one ages all that still goes on");
    packed_float3 north PARAMETER(
        parameter_unit_one, -1.0F, 1.0F, "Direction to the north in the coordinates of an object, of a drawn floor or of a roof, 0 for an upright drawn wall, which takes its bearing");
    float bearing PARAMETER(parameter_unit_radian, -6.2831853F, 6.2831853F, "Where an upright drawn wall looks, clockwise from north. Rain and drying take whatever states no north for such a wall");
    float shelter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the driven rain that what stands around keeps off, 0.6 in a town") USUAL(0.0F, 0.8F);
} material_place;

ROWS(material_place);

typedef struct material_standing {
    material_place place;
    shading_climate_year year;
} material_standing;

ROWS(material_standing);

typedef enum __attribute__((enum_extensibility(closed))) material_setting_quantity : uint32_t {
    material_setting_quantity_years MEANING("Years of the span in x, years since it ended in y, 0 while it goes on, and its days of rain in z"),
    material_setting_quantity_light
    MEANING("Light on the face over open daylight, 90 Mlx h a year, in x, the share of the ultraviolet kept from it in y, and midsummer over its mean in z, as a share of it"),
    material_setting_quantity_drying
    MEANING("Meters of water a year the air takes from the wet face in x and from the one that looks the other way in y, and midsummer over that rate in z, as a share of it"),
    material_setting_quantity_rain MEANING("Meters of rain a year on the face in x, days a year that bring it in y, the share of the loose dust one of them takes in z, half with each millimeter, and "
                                           "midsummer over their mean in w, as a share of it"),
    material_setting_quantity_storm
    MEANING("Rain of one such day on an upright face, on an object the mean of all around it: meters it moves to the right in x and down in y for each meter it comes "
            "closer, meters of water the air takes meanwhile in z, and in w the depth it brings to open ground, 0.405 of it over y landing on an upright face, as the rest come from behind it"),
    material_setting_quantity_frost MEANING("Days a year that freeze and thaw a face wet by the air or by rain in x, and all such days in y"),
    material_setting_quantity_air
    MEANING("Kelvin in x, relative humidity in y, in z the share of the year the air alone keeps a face wet and free of frost, and midsummer over its mean in w, as a share of it"),
    material_setting_quantity_fallout
    MEANING("What settles, in mg/m2 a day: sulfur dioxide in x, sea salt chloride in y and dust on a level face in z. Hydrogen sulfide in w, as a share of the volume of the air")
} material_setting_quantity;

typedef struct ROLE(field, 1.0F) SUBJECT(age) material_setting {
    material_place_rows places MEANING("Where the object stood, from its building on, one row after another");
    material_standing_rows standings SUPPLIED("The same with what a year brings there. Made from the places");
    material_setting_quantity quantity MEANING("What it answers, in up to four lanes. All but years are the mean of the span");
    packed_float2 span PARAMETER(parameter_unit_year,
        -100000.0F,
        100000.0F,
        "Calendar years it counts from and to, 0 from the building on and 0 while it still goes on, as no calendar has a year 0. A layer laid later counts from its own year");
    float season PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Time of the year the air and the drying are read at: 1 midsummer, -1 midwinter, 0 their mean");
    float relief PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of the relief that turns a face to its light, 0 for all of it. A cover as wide as this looks one way") USUAL(0.0F, 0.1F);
    uint32_t surface SURFACE("Surface that stands there");
#ifdef __cplusplus
    template <typename Year>
    auto on(const material_place& place, packed_float3 normal, Year annual) const -> packed_float4;
#endif
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} material_setting;

static_assert(sizeof(material_place) == 128U && sizeof(material_standing) == 224U);
static_assert(sizeof(material_setting) == 56U && alignof(material_setting) == 8U && __builtin_offsetof(material_setting, relief) == 48U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline float material_place_years(const float since, const float until, const packed_float2 span) {
    const float start = span.x != 0.0F && span.x > since ? span.x : since;
    const float end = span.y != 0.0F && span.y < until ? span.y : until;
    return end > start ? end - start : 0.0F;
}

#ifdef __cplusplus
template <typename Year>
inline auto material_setting::on(const material_place& place, const packed_float3 normal, const Year annual) const -> packed_float4 {
    const auto& climate = place.climate;
    switch (quantity) {
    case material_setting_quantity_light: {
        const auto year = annual();
        const float daylight_year = 2.95e9F;
        const float summer = shading_climate_light_on(shading_climate_light_in(year, 1.0F), normal);
        const float winter = shading_climate_light_on(shading_climate_light_in(year, -1.0F), normal);
        const float whole = summer + winter;
        return {shading_climate_light_on(year.light, normal) / daylight_year, climate.filtered, whole > 0.0F ? (summer - winter) / whole : 0.0F, 0.0F};
    }
    case material_setting_quantity_drying: {
        const auto year = annual();
        const float swing = 1.0F + season * year.drying_season;
        const packed_float3 behind = {-normal.x, -normal.y, -normal.z};
        const float rate = shading_climate_drying_on(year, normal);
        return {rate * swing, shading_climate_drying_on(year, behind) * swing, year.drying_season, rate};
    }
    case material_setting_quantity_rain: {
        const float days = climate.rain_days;
        const float fallen = shading_climate_rain_on(climate, normal, shading_weather_wind_height).depth * (1.0F - place.shelter);
        return {fallen, days, days > 0.0F ? 1.0F - __builtin_expf(-693.1472F * fallen / days) : 0.0F, climate.rain_season};
    }
    case material_setting_quantity_years:
    case material_setting_quantity_storm:
    case material_setting_quantity_frost:
    case material_setting_quantity_air:
    case material_setting_quantity_fallout:
        return {};
    }
}
#endif

MEANING("What each lane of an answer is a share of, 1 for an amount. Years at several places add up amounts, and shares times these") static inline packed_float4 material_setting_weights(
    const material_setting_quantity quantity, const packed_float4 answer) {
    const float lit = quantity == material_setting_quantity_light ? answer.x : 1.0F;
    const float dried = quantity == material_setting_quantity_drying ? answer.w : lit;
    const float rained = quantity == material_setting_quantity_rain ? answer.x : 1.0F;
    const packed_float4 weights = {1.0F, lit, quantity == material_setting_quantity_rain ? answer.y : dried, quantity == material_setting_quantity_air ? answer.z : rained};
    return weights;
}

static inline packed_float4 material_setting_mean(const material_setting_quantity quantity, const packed_float4 mean) {
    const packed_float4 weights = material_setting_weights(quantity, mean);
    const packed_float4 answer = {
        mean.x, weights.y > 0.0F ? mean.y / weights.y : 0.0F, weights.z > 0.0F ? mean.z / weights.z : 0.0F, quantity != material_setting_quantity_drying && weights.w > 0.0F ? mean.w / weights.w : 0.0F
    };
    return answer;
}

#ifndef __METAL_VERSION__

#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]] MEANING("Makes the standings of a setting from its places") field_made material_setting_made(const void* _Nonnull setting, void* _Nullable bytes);

[[gnu::nothrow]] MEANING("Gives the answer of a setting that is the same all over, and 0 where the face decides it: light by its relief, drying and rain on an object") uint32_t
material_setting_constant(const void* _Nonnull setting, const packed_float4* _Nullable inputs, size_t count, packed_float4* _Nonnull value);

#ifdef __cplusplus
}
#endif

#else

template <typename Read>
[[gnu::always_inline]] inline auto material_setting::operator()(const Field_site, const Read read) const -> Field_sample {
    const device material_standing* const rows = read.rows(standings);
    const Surface_state held = read.surface(surface);
    const float3 normal = quantity == material_setting_quantity_light ? slope_normal(relief > 0.0F ? held.shape(relief).slope : metric_relief(held.site, held.height).slope) : float3(0.0F, 0.0F, 1.0F);
    const metal::float3x3 level = held.upright();
    const float3 up = level[1];
    const auto facing = [&](const material_place& place) {
        const auto drawn = [&] {
            const float2 turn = bearing(place.bearing);
            const float3 ahead = level * float3(turn.y, 0.0F, turn.x);
            return metal::float3x3(ahead, up, metal::cross(up, ahead) * held.surroundings.rightward);
        };
        const auto stood = [&] {
            const metal::float3x3 axes = surface_axes(held.site);
            const float3 above = axes * up;
            const float side = -held.surroundings.rightward * held.site.outward;
            const float3 aside = side * safe_normalize(metal::cross(float3(place.north), above));
            return metal::float3x3((side * metal::cross(above, aside)) * axes, up, aside * axes);
        };
        return packed_float3(normal * (metal::any(float3(place.north) != 0.0F) ? stood() : drawn()));
    };
    const auto counted = fold(Steps<field_rows_limit>(standings.count), metal::float2x4(0.0F), [&](const uint index, const metal::float2x4 sum) {
        const auto& place = rows[index].place;
        const float years = material_place_years(place.since, place.until, span);
        const auto weighed = [&] {
            const auto answer = on(place, facing(place), [&] { return rows[index].year; });
            return float4(answer) * float4(material_setting_weights(quantity, answer));
        };
        return years > 0.0F ? metal::float2x4(sum[0] + years * weighed(), sum[1] + years) : sum;
    });
    const float4 mean = safe_div(counted[0], counted[1]);
    return Field_sample(float4(material_setting_mean(quantity, packed_float4(mean))));
}

#endif
