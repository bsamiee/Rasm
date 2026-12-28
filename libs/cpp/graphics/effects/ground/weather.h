#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/weather.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/sheets.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

typedef enum __attribute__((enum_extensibility(closed))) effect_ground_weather_role : uint32_t {
    effect_ground_weather_role_picture MEANING("The scene after the weather"),
    effect_ground_weather_role_scene MEANING("Light of the dry scene, premultiplied, which the caller gives"),
    effect_ground_weather_role_depth MEANING("Depth of the scene, coded as the view states. Without it the ground is level, at the height the scene states"),
    effect_ground_weather_role_normals MEANING("Unit normals of the scene, y up, which the caller gives. Without them they follow from the depth"),
    effect_ground_weather_role_sky MEANING("Share of the sky each place sees, in red. Without it the sky is open"),
    effect_ground_weather_role_sunlight MEANING("Share of the sun's light that reaches each place, as the sky's picture gives it. Without it nothing stands in its way"),
    effect_ground_weather_role_shelter MEANING("Depth seen along the fall from above, coded as the shelter view states. What lies behind it stays dry"),
    effect_ground_weather_role_cover MEANING("Share of the weather each place takes, in red, which the caller gives"),
    effect_ground_weather_role_surroundings MEANING("Light around the scene past the edges of the picture, as metal_environment.radiance holds it"),
    effect_ground_weather_role_settled MEANING("What lies on each place: fill of the pores, then millimeters of film, of standing water and of snow")
} effect_ground_weather_role;

typedef struct effect_ground_soil {
    float porosity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Open share of the ground, which darkens as water fills it") USUAL(0.02F, 0.45F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Depth that has to soak before water runs off") USUAL(0.001F, 0.1F);
    float seepage PARAMETER(parameter_unit_millimeter_per_hour, 0.0F, 10000.0F, "Water that drains away through soaked ground. 0 for concrete, 10 for loam, 200 for sand") USUAL(0.0F, 200.0F);
    float roughness PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height of its grit, which stands out of a thin film or a dusting of snow") USUAL(0.0002F, 0.01F);
    float hollows PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Deviation of its height, whose hollows hold puddles") USUAL(0.0F, 0.02F);
    float spacing PARAMETER(parameter_unit_meter, 0.01F, 1000.0F, "Distance from one hollow to the next") USUAL(0.3F, 5.0F);
    float run PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Length of slope above a place whose water runs past it") USUAL(0.5F, 20.0F);
    uint32_t seed SEED("Draw of the hollows");
} effect_ground_soil;

typedef struct effect_ground_snow {
    float density PARAMETER(parameter_unit_kilogram_per_cubic_meter, 10.0F, 917.0F, "Mass of a cubic meter as it lies. 60 fresh, 200 settled, 400 old") USUAL(50.0F, 400.0F);
    packed_float2 repose PARAMETER(parameter_unit_radian, 0.0F, 1.5707963F, "Slope at which it starts to slide, and slope that holds none") USUAL(0.4F, 1.2F);
    float drifting PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Snow a strong wind moves from exposed places to the lee, over what fell") USUAL(0.0F, 1.5F);
    float drift PARAMETER(parameter_unit_meter, 0.01F, 1000.0F, "Distance from one drift to the next") USUAL(0.5F, 10.0F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Unevenness of the edge where it ends") USUAL(0.0F, 0.5F);
    float melt_height PARAMETER(parameter_unit_meter, -100000.0F, 100000.0F, "Height below which it has melted. The least for none");
    float feather PARAMETER(parameter_unit_meter, 0.001F, 10000.0F, "Height over which it thins out above that") USUAL(0.1F, 100.0F);
    packed_float3 color REFLECTANCE("Share of light clean snow sends back");
    float relief PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Slope of its own small waves") USUAL(0.0F, 0.4F);
    float sparkle PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Light of a facet that flashes, over that of the snow around it") USUAL(0.0F, 10.0F);
    float facets PARAMETER(parameter_unit_per_square_meter, 0.0F, 1.0e8F, "Facets that could flash on a square meter") USUAL(1.0e3F, 1.0e6F);
} effect_ground_snow;

typedef struct effect_ground_weather {
    shading_weather_wind wind;
    shading_weather_precipitation fall;
    float duration PARAMETER(parameter_unit_second, 0.0F, 1.0e9F, "Time it has fallen, or fell in all once it ended") USUAL(60.0F, 36000.0F);
    float since PARAMETER(parameter_unit_second, 0.0F, 1.0e9F, "Time since it ended, 0 while it falls") USUAL(0.0F, 36000.0F);
    float drying PARAMETER(parameter_unit_millimeter_per_hour, 0.0F, 10.0F, "Water the air takes from a wet face. 0.05 on a still night, 0.8 in sun and wind") USUAL(0.05F, 0.8F);
    float turbidity PARAMETER(parameter_unit_per_meter, 0.0F, 1000.0F, "Light standing water loses along a meter to what it stirred up") USUAL(1.0F, 100.0F);
    effect_ground_soil soil;
    effect_ground_snow snow;
} effect_ground_weather;

typedef struct effect_ground_storm {
    effect_ground_weather weather;
    packed_float2 rain_slant MEANING("Meters the rain crosses along x and z for each meter fallen");
    packed_float2 snow_slant MEANING("The same for its snow");
    float spread MEANING("Deviation of either over its mean");
    float rain MEANING("Depth of rain level ground receives each second, in m/s");
    float snowed MEANING("Depth of snow on open level ground, in meters");
    float blowing MEANING("Share of loose snow that the wind lifts");
} effect_ground_storm;

typedef struct effect_ground_light {
    packed_float3 direction MEANING("Unit direction toward the sun, y up");
    packed_float3 sun PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Value of the picture that a white matte face turned to the sun takes from it alone");
    packed_float3 sky PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Value that face takes from the whole sky alone");
} effect_ground_light;

typedef struct effect_ground_weather_frame {
    metal_environment surroundings;
    shading_camera_view view;
    shading_camera_view shelter;
    packed_float2 corner MEANING("Pixel of the whole picture at the corner of this one");
    packed_float2 pitch MEANING("Pixels of the whole picture along one of this one");
    effect_ground_storm storm;
    effect_ground_light light;
    float level;
    float moment MEANING("Seconds, for the rings of rain");
    uint32_t steps;
    shading_color_encoding encoding;
} effect_ground_weather_frame;

static_assert(sizeof(effect_ground_soil) == 32U && alignof(effect_ground_soil) == 4U);
static_assert(sizeof(effect_ground_snow) == 56U && alignof(effect_ground_snow) == 4U && __builtin_offsetof(effect_ground_snow, color) == 32U);
static_assert(sizeof(effect_ground_weather) == 156U && alignof(effect_ground_weather) == 4U && __builtin_offsetof(effect_ground_weather, soil) == 68U);
static_assert(sizeof(effect_ground_storm) == 188U && alignof(effect_ground_storm) == 4U && sizeof(effect_ground_light) == 36U);
static_assert(sizeof(effect_ground_weather_frame) == 624U && alignof(effect_ground_weather_frame) == 8U && __builtin_offsetof(effect_ground_weather_frame, storm) == 384U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline effect_ground_storm effect_ground_storm_of(const effect_ground_weather weather) {
    const float hour = 3.6e6F;
    const float water = 998.0F;
    const float calm = 4.0F;
    const float strong = 12.0F;
    const shading_weather_precipitation fall = weather.fall;
    const shading_weather_precipitation rain = {fall.rate, 0.0F, fall.temperature, fall.mist, fall.seed};
    const shading_weather_precipitation snow = {fall.rate, 1.0F, fall.temperature, fall.mist, fall.seed};
    const shading_weather_approach rained = shading_weather_slant(weather.wind, rain, 2.0F);
    const shading_weather_approach snowed = shading_weather_slant(weather.wind, snow, 2.0F);
    const float speed = __builtin_sqrtf(weather.wind.velocity.x * weather.wind.velocity.x + weather.wind.velocity.z * weather.wind.velocity.z);
    const float lifted = (speed - calm) / (strong - calm);
    const effect_ground_storm storm = {
        weather,
        rained.slant,
        snowed.slant,
        fall.frozen < 0.5F ? rained.spread : snowed.spread,
        fall.rate * (1.0F - fall.frozen) / hour,
        fall.rate * fall.frozen / hour * weather.duration * water / weather.snow.density,
        lifted < 0.0F   ? 0.0F
        : lifted < 1.0F ? lifted
                        : 1.0F
    };
    return storm;
}

#ifndef __METAL_VERSION__

typedef struct effect_ground_weather_scene {
    effect_ground_weather weather;
    double time PARAMETER(parameter_unit_second, -__DBL_MAX__, __DBL_MAX__, "Moment of the picture, by which rings of rain move");
    shading_camera_view view MEANING("Camera with y up, in meters. Its lens states the whole picture");
    packed_float4 part MEANING("First pixel and size of the piece of that picture this one holds, all 0 for the whole");
    shading_camera_view shelter MEANING("Camera that looks along the fall, for the picture of its depth");
    metal_environment surroundings MEANING("Turn and gain of the light past the edges of the picture");
    effect_ground_light light MEANING("Light the scene stands in, by which its colors are told from its shade and snow is lit");
    float level PARAMETER(parameter_unit_meter, -100000.0F, 100000.0F, "Height of the ground where no depth is given") USUAL(-10.0F, 10.0F);
    uint32_t steps PARAMETER(parameter_unit_one, 1, 128, "Steps a reflection takes through the scene") USUAL(16, 48);
    shading_color_encoding encoding MEANING("Encoding of the finished picture. The scene is linear");
} effect_ground_weather_scene;

[[gnu::nothrow]] MEANING("Passes that wet, flood, dry or snow under a scene, in the form of scheduling_plan. Answers the bytes the plan takes, 0 for weather it cannot draw") size_t
    effect_ground_weather_plan(
        const effect_ground_weather_scene* _Nonnull scene, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

struct Ground_place {
    float3 point;
    float3 normal;
    float footprint;
    float sky = 1.0F;
    float2 reached = float2(1.0F);
};

struct Settled {
    float moisture;
    float film;
    float puddle;
    float snow;
    float snowy;
    float flooded;
    float3 water_normal;
    float water_variance;
    float3 snow_normal;

    auto shining(const float roughness) const -> float { return metal::max(flooded, metal::smoothstep(0.1F, 0.6F, safe_div(film, 0.1F * roughness, film > 0.0F ? 1.0F : 0.0F))); }

    auto wet(const thread metal_surface_properties& dry, const effect_ground_soil soil) const -> metal_surface_properties {
        constexpr float water = 1.333F;
        const metal_surface_properties soaked = shading::wetted(dry, soil.porosity, moisture, water);
        const float open = shining(soil.roughness);
        return with<&metal_surface_properties::coat, &metal_surface_properties::coat_ior, &metal_surface_properties::coat_roughness, &metal_surface_properties::coat_thickness>(soaked,
            float4(metal::mix(soaked.coat.rgb, 1.0F, open), metal::max(soaked.coat.a, open)),
            metal::mix(soaked.coat_ior, water, open),
            metal::mix(soaked.coat_roughness, metal::powr(water_variance, 0.25F), open),
            metal::max(soaked.coat_thickness, film + puddle));
    }

    auto snowed(const effect_ground_snow lying) const -> metal_surface_properties {
        const metal_surface_properties plain = metal_surface_properties_dielectric;
        return with<&metal_surface_properties::base,
            &metal_surface_properties::roughness,
            &metal_surface_properties::ior,
            &metal_surface_properties::subsurface,
            &metal_surface_properties::subsurface_radius>(plain, float4(float3(lying.color), 1.0F), 0.75F, 1.31F, float4(float3(lying.color), 0.8F), float4(0.02F, 0.012F, 0.008F, 0.0F));
    }
};

struct Ground_storm {
    effect_ground_storm held;

    static constexpr constant float gravity = 9.81F;
    static constexpr constant float viscosity = 1.0e-6F;
    static constexpr constant float hour = 3.6e6F;

    static auto received(const float3 normal, const packed_float2 slant) -> float { return metal::max(normal.y - metal::dot(float2(slant), normal.xz), 0.0F); }

    // --- [WATER]

    auto watered(const Ground_place at, const float height) const -> float4 {
        constexpr float level_slope = 0.002F;
        constexpr float clinging = 5.0e-5F;
        constexpr float skin = 0.004F;
        const effect_ground_weather weather = held.weather;
        const effect_ground_soil soil = weather.soil;
        const float rain = held.rain * received(at.normal, held.rain_slant) * at.reached.x;
        const float seepage = soil.seepage / hour;
        const float air = weather.drying / hour * metal::mix(0.35F, 1.0F, at.sky) * metal::clamp(1.0F + 0.4F * height, 0.4F, 1.8F);
        const float capacity = soil.porosity * soil.depth;
        const float kept = metal::sqrt(metal::sqrt(metal::min(safe_div(rain, seepage, 1.0F), 1.0F)));
        const float filled = rain > 0.0F ? kept * metal::min(safe_div(rain * weather.duration, capacity, 1.0F), 1.0F) : 0.0F;
        const float excess = metal::fdim(rain, seepage) * metal::smoothstep(0.85F, 1.0F, filled);
        const float steep = metal::max(metal::sqrt(metal::max(1.0F - at.normal.y * at.normal.y, 0.0F)), level_slope);
        const float running = metal::powr(3.0F * viscosity * excess * soil.run / (gravity * steep), 1.0F / 3.0F);
        const float since = weather.since;
        const float drained = since > 0.0F ? metal::min(running, metal::sqrt(viscosity * soil.run / (gravity * steep * since))) : running;

        const float tilt = safe_div(steep * soil.spacing, M_PI_F * soil.hollows, INFINITY);
        const float held_back = metal::exp(-tilt * tilt) * metal::saturate(at.normal.y);
        const float supplied = excess * weather.duration;
        const float full = metal::saturate(safe_div(supplied, 0.4F * soil.hollows, 0.0F));
        const float surface = metal::mix(-3.0F, -0.5F, metal::powr(full, 0.3F));
        const float stood = full > 0.0F ? held_back * soil.hollows * metal::max(surface - height, 0.0F) : 0.0F;
        const float lost = (seepage + air) * since;
        const float standing = metal::max(stood - lost, 0.0F);
        const float film = metal::max(drained - air * since, 0.0F);
        const float bare = metal::max(since - safe_div(stood + metal::min(running, clinging), seepage + air, INFINITY), 0.0F);
        const float moisture = filled * metal::saturate(1.0F - safe_div(bare * air, soil.porosity * metal::min(soil.depth, skin), bare > 0.0F ? 1.0F : 0.0F));
        return float4(moisture, film, standing, metal::smoothstep(0.0F, 0.3F * metal::max(soil.roughness, clinging), standing));
    }

    // --- [SNOW]

    auto drifted(const Ground_place at, const float height) const -> float2 {
        const effect_ground_weather weather = held.weather;
        const effect_ground_snow snow = weather.snow;
        const uint seed = branch(weather.fall.seed, 1U);
        const float2 wind(weather.wind.velocity.x, weather.wind.velocity.z);
        const float2 ahead = metal::any(wind != 0.0F) ? metal::normalize(wind) : float2(1.0F, 0.0F);
        const float2 ground(metal::dot(at.point.xz, ahead), wedge(ahead, at.point.xz));
        const float seen = frequency_clamp(at.footprint / snow.drift);
        const float ridge = seen > 0.0F ? seen * gradient_noise(float2(0.4F, 1.0F) * ground / snow.drift, seed) / noise_deviation : 0.0F;
        const float ragged = snow.raggedness * (seen > 0.0F ? seen * gradient_noise(at.point * (3.0F / snow.drift), branch(seed, 1U)) / noise_deviation : 0.0F);
        const float lee = metal::dot(at.normal.xz, ahead);
        const float gathered = metal::max(1.0F + snow.drifting * held.blowing * (1.5F * lee + 0.5F * ridge - 0.4F * height), 0.0F);
        const float holds = metal::smoothstep(metal::cos(snow.repose.y), metal::cos(snow.repose.x), at.normal.y + 0.1F * ragged);
        const float above = metal::smoothstep(0.0F, 1.0F, 0.5F + 0.5F * (at.point.y - snow.melt_height) / snow.feather + 0.5F * ragged);
        const float landed = metal::min(received(at.normal, held.snow_slant), 1.5F);
        const float depth = held.snowed * landed * at.reached.y * gathered * holds * above;
        const float grit = weather.soil.roughness;
        const float fine = grit > 0.0F ? frequency_clamp(at.footprint / (4.0F * grit)) : 0.0F;
        const float stone = fine > 0.0F ? fine * gradient_noise(at.point / (4.0F * grit), branch(seed, 2U)) / noise_deviation : 0.0F;
        const float over = safe_div(depth, grit, depth > 0.0F ? INFINITY : 0.0F);
        const float cover = (1.0F - normal_survival((over - 1.0F - 0.5F * stone) / metal::mix(0.6F, 0.2F, fine))) * metal::saturate(4.0F * over);
        return float2(depth, metal::isfinite(over) ? cover : 1.0F);
    }

    // --- [PLACE]

    auto operator()(const Ground_place at, const float time) const -> Settled {
        const effect_ground_weather weather = held.weather;
        const effect_ground_soil soil = weather.soil;
        const auto uneven = [&](const float finer, const uint octave) {
            const float seen = frequency_clamp(at.footprint * finer / soil.spacing);
            return seen > 0.0F ? seen * gradient_noise(at.point.xz * (finer / soil.spacing), branch(soil.seed, octave)) / noise_deviation : 0.0F;
        };
        const float height = 0.85F * uneven(1.0F, 0U) + 0.45F * uneven(2.7F, 1U) + 0.25F * uneven(7.1F, 2U);
        const float4 water = watered(at, height);
        const float2 snow = held.snowed > 0.0F ? drifted(at, height) : float2(0.0F);

        constexpr float ringing = 3.0e-4F;
        const bool struck = weather.since == 0.0F && held.rain > 0.0F && at.reached.x > 0.0F && water.y + water.z > ringing;
        const auto rings = [&] { return Rain_rings::of(weather.fall)(at.point.xz, time, at.footprint); };
        const Dual<2> rippled = struck ? rings() : Dual<2>();
        const float speed = metal::length(float2(weather.wind.velocity.x, weather.wind.velocity.z));
        const float3 flat = metal::normalize(metal::mix(at.normal, float3(0.0F, 1.0F, 0.0F), water.w));
        const float2 leaning = flat.xz / metal::max(flat.y, 1e-3F) - rippled.slope;
        const float calm = water.w * (5.0e-4F * speed) + rippled.slope_variance();

        const effect_ground_snow lying = weather.snow;
        const float waved = lying.relief > 0.0F ? lying.relief * frequency_clamp(2.0F * at.footprint / lying.drift) : 0.0F;
        const float3 waves = waved > 0.0F ? waved * gradient_noise<float4>(at.point * (2.0F / lying.drift), branch(weather.fall.seed, 4U)).yzw : float3(0.0F);
        return {
            water.x,
            water.y,
            water.z,
            snow.x,
            snow.y,
            water.w,
            struck || water.w > 0.0F ? metal::normalize(float3(leaning.x, 1.0F, leaning.y)) : at.normal,
            calm,
            metal::normalize(at.normal - waves + at.normal * metal::dot(waves, at.normal))
        };
    }
};

#endif
