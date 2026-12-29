#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "primitives.h"
#include "weather.h"

// --- [VALUES] --------------------------------------------------------------------------

CONSTANT float shading_climate_year_hours = 365.25F * 24.0F;

// --- [TYPES] ---------------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [PLACE]

typedef struct SUBJECT(age) shading_climate {
    float latitude PARAMETER(parameter_unit_radian, -1.5707963F, 1.5707963F, "Latitude, below 0 south of the equator");
    float elevation PARAMETER(parameter_unit_meter, -500.0F, 9000.0F, "Height above sea level");
    float temperature PARAMETER(parameter_unit_kelvin, 220.0F, 320.0F, "Mean of the year");
    float temperature_season PARAMETER(parameter_unit_kelvin_difference, -5.0F, 40.0F, "Midsummer over that mean") USUAL(1.0F, 15.0F);
    float temperature_day PARAMETER(parameter_unit_kelvin_difference, 0.0F, 20.0F, "Half the way from the coldest hour of a day to the warmest, mean of the year") USUAL(2.0F, 8.0F);
    float temperature_spread PARAMETER(parameter_unit_kelvin_difference, 0.1F, 20.0F, "Deviation of a day from its season, which decides how often it freezes and thaws") USUAL(2.0F, 5.0F);
    float humidity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Relative humidity, mean of the year") USUAL(0.25F, 0.9F);
    float humidity_season PARAMETER(parameter_unit_one, -0.5F, 0.5F, "Midsummer over that mean, below 0 where summers are dry") USUAL(-0.2F, 0.1F);
    float rain PARAMETER(parameter_unit_meter, 0.0F, 12.0F, "Depth of water that falls in a year, snow melted. 0 in a room") USUAL(0.05F, 2.5F);
    float rain_season PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Midsummer over the mean, as a share of it. -1 for dry summers, whose rain meets the frosts");
    float rain_days PARAMETER(parameter_unit_one, 0.0F, 366.0F, "Days a year that bring 1 mm or more, each taken as one storm") USUAL(10.0F, 200.0F);
    float rain_rate PARAMETER(parameter_unit_millimeter_per_hour, 0.01F, 500.0F, "Mean rate while it rains. The rain of a year over it gives the hours of rain") USUAL(0.8F, 5.0F);
    float rain_wind PARAMETER(parameter_unit_meter_per_second, 0.0F, 50.0F, "Mean speed of the wind 10 m above the ground while it rains") USUAL(1.0F, 10.0F);
    float rain_bearing PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Where that wind comes from, clockwise from north, which decides the wall that gets wet and the side snow drifts to")
        USUAL(-3.1415927F, 3.1415927F);
    float rain_constancy PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far it keeps to that bearing, as the length of the mean of all its directions, 0 from every side alike") USUAL(0.2F, 0.6F);
    float sunshine PARAMETER(parameter_unit_one, 0.0F, 8784.0F, "Hours of bright sunshine in a year") USUAL(1200.0F, 3600.0F);
    float sunshine_season PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Midsummer over the mean, as a share of it");
    float daylight PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the open light that reaches the place: 1 outdoors, 0.17 beside a window, 0.0017 in a gallery");
    float filtered PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ultraviolet kept from it, near half by window glass and all by a museum's filter");
    float wind PARAMETER(parameter_unit_meter_per_second, 0.0F, 50.0F, "Mean speed of the year 10 m above the ground, or of the air of a room") USUAL(1.0F, 8.0F);
    float roughness PARAMETER(parameter_unit_meter, 0.00001F, 10.0F, "Height at which the mean wind ends. 0.0002 over open water, 0.03 over grass, 1 in a town") USUAL(0.0002F, 1.0F);
    float dust PARAMETER(parameter_unit_milligram_per_square_meter_day, 0.0F, 100000.0F, "Dust that settles in a day on a level face") USUAL(1.0F, 400.0F);
    float sulfur PARAMETER(parameter_unit_milligram_per_square_meter_day, 0.0F, 300.0F, "Sulfur dioxide that settles, mean over the life of what stands there") USUAL(0.7F, 150.4F);
    float sulfide PARAMETER(parameter_unit_one, 0.0F, 0.000001F, "Hydrogen sulfide in the air as a share of its volume, which tarnishes silver and copper") USUAL(5.0e-11F, 6.0e-10F);
    float chloride PARAMETER(parameter_unit_milligram_per_square_meter_day, 0.0F, 1500.0F, "Sea salt chloride that settles") USUAL(0.4F, 760.5F);
} shading_climate;

typedef struct SUBJECT(light) shading_haze {
    float latitude PARAMETER(parameter_unit_radian, -1.5707964F, 1.5707964F, "Latitude of the place");
    float longitude PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Longitude east of Greenwich");
    float depth MEANING("Vertical optical depth of aerosols at 500 nm, January through December")[12];
} shading_haze;

// --- [YEAR]

typedef struct shading_climate_light {
    float beam MEANING("Light straight from the sun in a year on a face that always turns to it, in J/m2");
    packed_float2 toward MEANING("The same light times the way it comes from, to the north and up");
    packed_float3 across MEANING("Times the products of that way: north twice, north and up, up twice");
    float sky MEANING("Light of the sky on a level face");
    float ground MEANING("Light the ground sends up");
} shading_climate_light;

typedef struct shading_climate_year {
    shading_climate_light light;
    shading_climate_light swing MEANING("Midsummer over the mean of each part of that light, at the rate of a year");
    float drying MEANING("Meters of water moving air alone takes from a wet face");
    float drying_light MEANING("Meters more for each J/m2 of light on the face");
    float drying_sky MEANING("Meters less where the face radiates to the whole sky");
    float drying_season MEANING("Midsummer over the mean of an upright face, as a share of it");
    float frosts MEANING("Days that freeze and thaw");
    float frosts_wet MEANING("Those of them that find a face wet by the air or by rain, the season of both counted");
    float wet MEANING("Share of the year with humidity over 0.8 and no frost, when the air alone keeps a face wet");
    float wet_season MEANING("Midsummer over the mean of that share, as a share of it, below 0 where winter is the damp half");
} shading_climate_year;

typedef struct shading_climate_rain {
    float depth MEANING("Meters of water a year brings to the face");
    packed_float3 way MEANING("Meters its drops move to the north, up and to the east for each meter they come toward the face, their mean");
} shading_climate_rain;

static_assert(sizeof(shading_climate) == 100U && alignof(shading_climate) == 4U && __builtin_offsetof(shading_climate, sunshine) == 60U);
static_assert(sizeof(shading_climate_light) == 32U && sizeof(shading_climate_year) == 96U && sizeof(shading_climate_rain) == 16U);

// --- [PRESETS]

PRESET(shading_haze, london) SOURCE(
    "AERONET V3 Level 2 optical depth at 500 nm, mean of monthly means of daily values. London-UCL-UAO, Bayfordbury and NPL_Teddington, 2009 to 2025, each station-month counted once") = {
    .latitude = 0.89897372F, .longitude = -0.00223053F, .depth = {0.07238F, 0.09774F, 0.12231F, 0.15587F, 0.16482F, 0.15717F, 0.18037F, 0.15318F, 0.14339F, 0.10147F, 0.0844F, 0.07174F}
};

PRESET(shading_haze, rome) SOURCE("AERONET V3 Level 2 optical depth at 500 nm, mean of monthly means of daily values. Rome_Tor_Vergata, 2013 to 2025") = {
    .latitude = 0.73023791F, .longitude = 0.22073760F, .depth = {0.11304F, 0.12781F, 0.15663F, 0.16156F, 0.14237F, 0.17919F, 0.19214F, 0.20023F, 0.15639F, 0.14729F, 0.11067F, 0.10089F}
};

PRESET(shading_haze, hamburg) SOURCE("AERONET V3 Level 2 optical depth at 500 nm, mean of monthly means of daily values. Hamburg, 2002 to 2021") = {
    .latitude = 0.93494379F, .longitude = 0.17406750F, .depth = {0.11728F, 0.17656F, 0.20886F, 0.24832F, 0.20935F, 0.19984F, 0.22441F, 0.2296F, 0.19329F, 0.19695F, 0.1327F, 0.11865F}
};

PRESET(shading_haze, tehran) SOURCE(
    "AERONET V3 Level 2 optical depth at 500 nm, mean of monthly means of daily values. Tehran estimated from IASBS at Zanjan, 2009 to 2018, log interpolation of each day at 440 and 675 nm") = {
    .latitude = 0.62289405F, .longitude = 0.89690725F, .depth = {0.09772F, 0.10926F, 0.15732F, 0.19186F, 0.21715F, 0.24452F, 0.25476F, 0.22801F, 0.18303F, 0.18525F, 0.12346F, 0.08735F}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [AIR]

static inline float shading_climate_vapor_pressure(const float temperature) {
    const float over = temperature - 273.15F;
    return 610.94F * __builtin_expf(17.625F * over / (over + 243.04F));
}

static inline float shading_climate_dew_point(const float temperature, const float humidity) {
    const float over = temperature - 273.15F;
    const float driest = 0.001F;
    const float level = __builtin_logf(humidity > driest ? humidity : driest) + 17.625F * over / (over + 243.04F);
    return 273.15F + 243.04F * level / (17.625F - level);
}

static inline float shading_climate_pressure(const float elevation) { return 101300.0F * __builtin_powf(1.0F - 0.0065F * elevation / 293.0F, 5.26F); }

static inline float shading_climate_evaporation(const float temperature, const float deficit, const float pressure, const float wind, const float absorbed) {
    const float over = temperature - 35.85F;
    const float slope = 4098.0F * shading_climate_vapor_pressure(temperature) / (over * over);
    const float balance = 0.000665F * pressure;
    const float warmed = 4.08e-10F * slope * absorbed;
    const float carried = 3.03e-11F * balance * (1.0F + 0.536F * wind) * deficit;
    return (warmed + carried) / (slope + balance);
}

// --- [FACES]

static inline float shading_climate_beam_on(const shading_climate_light light, const packed_float3 normal) {
    const float north = normal.x;
    const float up = normal.y;
    const float east = normal.z;
    const float straight = light.toward.x * north + light.toward.y * up;
    const float sideways = light.beam - light.across.x - light.across.z;
    const float squared = light.across.x * north * north + 2.0F * light.across.y * north * up + light.across.z * up * up + sideways * east * east;
    return 0.25F * light.beam + 0.5F * straight + 0.15625F * (3.0F * squared - light.beam);
}

MEANING("Light of a year on a face, whose normal is stated to the north, up and to the east") MEMBER(shading_climate_light, received(self:facing:)) static inline float shading_climate_light_on(
    const shading_climate_light light, const packed_float3 normal) {
    const float up = normal.y;
    const float struck = shading_climate_beam_on(light, normal);
    return (struck > 0.0F ? struck : 0.0F) + 0.5F * (light.sky * (1.0F + up) + light.ground * (1.0F - up));
}

MEANING("Light at the rate of one time of the year: 1 midsummer, -1 midwinter, 0 their mean") static inline shading_climate_light shading_climate_light_in(
    const shading_climate_year year, const float season) {
    const shading_climate_light light = year.light;
    const shading_climate_light swing = year.swing;
    const shading_climate_light then = {
        .beam = light.beam + season * swing.beam,
        .toward = {light.toward.x + season * swing.toward.x, light.toward.y + season * swing.toward.y},
        .across = {light.across.x + season * swing.across.x, light.across.y + season * swing.across.y, light.across.z + season * swing.across.z},
        .sky = light.sky + season * swing.sky,
        .ground = light.ground + season * swing.ground
    };
    return then;
}

MEANING("Meters of water the air takes in a year from a wet face, whose normal is stated to the north, up and to the east") MEMBER(shading_climate_year, dried(self:facing:)) static inline float
shading_climate_drying_on(const shading_climate_year year, const packed_float3 normal) {
    const float warmed = year.drying_light * shading_climate_light_on(year.light, normal) - 0.5F * year.drying_sky * (1.0F + normal.y);
    return year.drying + (warmed > 0.0F ? warmed : 0.0F);
}

static inline float shading_climate_arc(const float cosine) {
#ifdef __METAL_VERSION__
    return metal::acos(cosine);
#else
    return __builtin_acosf(cosine);
#endif
}

MEANING("Driving rain on a face, whose normal is stated to the north, up and to the east, from winds spread around their bearing as a cosine, but for a share that "
        "blows straight from it, the square of how far they keep to it") MEMBER(shading_climate, driven(self:toward:at:)) static inline shading_climate_rain
shading_climate_rain_on(const shading_climate climate, const packed_float3 normal, const float height) {
    const float least = 0.000001F;
    const shading_weather_wind wind = {.velocity = {climate.rain_wind, 0.0F, 0.0F}, .roughness = climate.roughness};
    const float slant = shading_weather_rain_drift(climate.rain_rate) * shading_weather_wind_at(wind, height).x;
    const float level = __builtin_sqrtf(normal.x * normal.x + normal.z * normal.z);
    const float north = level > 0.0F ? normal.x / level : 1.0F;
    const float east = level > 0.0F ? normal.z / level : 0.0F;
    const float reach = slant * level;
    const float inside = reach > 0.0F ? normal.y / reach : normal.y > 0.0F ? 1.0F : -1.0F;
    const float cosine = inside < 1.0F ? (inside > -1.0F ? -inside : 1.0F) : -1.0F;
    const float turned = shading_climate_arc(cosine);
    const float sine = __builtin_sqrtf((1.0F - cosine) * (1.0F + cosine));
    const float sine_cosine = sine * cosine;
    const float cube = 0.6666667F * sine * sine * sine;
    const float straight = climate.rain_constancy * climate.rain_constancy;
    const float swing = 2.0F * climate.rain_constancy / (1.0F + climate.rain_constancy);
#ifdef __METAL_VERSION__
    const float2 direction = bearing(climate.rain_bearing);
#else
    const packed_float2 direction = {__builtin_cosf(climate.rain_bearing), __builtin_sinf(climate.rain_bearing)};
#endif
    const float facing = north * direction.x + east * direction.y;
    const float across = north * direction.y - east * direction.x;
    const float ahead = swing * facing;
    const float struck = normal.y + reach * facing;
    const float steady = struck > 0.0F ? 6.2831853F * straight * struck : 0.0F;
    const float met = steady + (1.0F - straight) * (2.0F * normal.y * (turned + ahead * sine) + reach * (2.0F * sine + ahead * (turned + sine_cosine)));
    const float arriving = met > least ? met : least;
    const float closing = normal.y * (2.0F * sine + ahead * (turned + sine_cosine)) + reach * (turned + sine_cosine + ahead * (2.0F * sine - cube));
    const float toward = -slant * (steady * facing + (1.0F - straight) * closing) / arriving;
    const float beside = -slant * across * (steady + (1.0F - straight) * swing * (normal.y * (turned - sine_cosine) + reach * cube)) / arriving;
    const float grazing = 0.01F;
    const float approach = normal.y - toward * level;
    const float shortest = approach > grazing ? approach : grazing;
    const shading_climate_rain rain = {
        .depth = climate.rain * (met > 0.0F ? met : 0.0F) * 0.1591549F, .way = {(toward * north - beside * east) / shortest, -1.0F / shortest, (toward * east + beside * north) / shortest}
    };
    return rain;
}

// --- [YEARS]

#ifndef __METAL_VERSION__

[[gnu::nothrow]] MEANING("What a year brings to a place, summed over its months: light from every side, how fast water dries, frosts and wet hours")
PROPERTY(shading_climate, year) shading_climate_year shading_climate_year_of(const shading_climate* _Nonnull climate);

[[gnu::nothrow]] MEANING("Meters of water the air takes in a year, averaged over all upright faces") float shading_climate_drying_around(const shading_climate_year* _Nonnull year);

[[gnu::nothrow]] MEANING("The storm of one day of rain in its mean year, at midsummer for a season of 1 and midwinter for -1, in a scene where north lies this far from -z toward x")
MEMBER(shading_climate, storm(self:season:north:seed:)) shading_weather_spell
shading_climate_storm_of(const shading_climate* _Nonnull climate, float season, float north, uint32_t seed);

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif
