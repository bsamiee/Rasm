#pragma once

#include "data/parameters/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/climate.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/weather.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

CONSTANT uint32_t volume_steam_steps = 32U;

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(light) effect_steam {
    float temperature PARAMETER(
        parameter_unit_kelvin, 0.0F, 2000.0F, "Temperature of moist gas where it leaves its source. Hotter gas stays clear for longer. 0 for a density that is drawn as it is given")
        USUAL(300.0F, 530.0F);
    float water PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its mass that is water vapor, 1 for pure steam") USUAL(0.03F, 1.0F);
    float humidity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Water in the air around it over what that air can hold. Drops last longer in damp air") USUAL(0.3F, 1.0F);
    float undiluted PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Density given where no air has mixed in yet, over which any density is the share of that gas");
} effect_steam;

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Steam_mixing {
    static constexpr constant float freezing = 273.15F;
    static constexpr constant float pressure = 101325.0F;
    static constexpr constant float lightness = 0.622F;
    static constexpr constant float latent = 2.501e6F;

    float3 gas MEANING("Degrees over freezing, share of water and heat in J/kg");
    float3 air;

    static auto vapor(const float over, const float water) -> float {
        const float saturated = shading_climate_vapor_pressure(over + freezing);
        const float room = pressure - saturated;
        return room > 0.0F ? metal::min(water, (1.0F - water) * lightness * saturated / room) : water;
    }

    static auto heat(const float over, const float water) -> float {
        const float clear = vapor(over, water);
        return (1.0F - water) * 1006.0F * over + clear * (1860.0F * over + latent) + (water - clear) * 4186.0F * over;
    }

    static auto of(const effect_steam steam, const float air) -> Steam_mixing {
        const float held = steam.humidity * shading_climate_vapor_pressure(air);
        const float damp = lightness * held / (pressure - (1.0F - lightness) * held);
        const float2 over = float2(steam.temperature, air) - freezing;
        return {float3(over.x, steam.water, heat(over.x, steam.water)), float3(over.y, damp, heat(over.y, damp))};
    }

    static auto place(const float level, const float undiluted) -> float { return metal::sqrt(metal::saturate(level / undiluted)) * float(volume_steam_steps); }

    MEANING("Water in drops in kg/m3 and the rise in K from their latent heat") auto condensed(const float share) const -> float2 {
        constexpr uint halvings = 20U;
        const float3 mixed = metal::mix(air, gas, share);
        const Bisection<float> span{metal::min(air.x, gas.x), metal::max(air.x, gas.x)};
        const float over = bisected<halvings>(span, [&](const float at) { return heat(at, mixed.y) < mixed.z; }).after;
        const float clear = vapor(over, mixed.y);
        const float white = mixed.y - clear;
        const float lighter = metal::max(1.0F + (1.0F / lightness - 1.0F) * clear - white, 1e-3F);
        return float2(white * pressure / (287.05F * (over + freezing) * lighter), white * latent / shading_weather_air_heat_capacity);
    }
};

#endif
