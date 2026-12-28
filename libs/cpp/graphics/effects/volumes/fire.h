#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { effect_fire_most_bands = 4, effect_fire_temperatures = 512 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum effect_fire_row : uint32_t {
    effect_fire_row_soot MEANING("Light of a kilogram of soot in a cubic meter at each temperature"),
    effect_fire_row_gathered MEANING("That light summed over every temperature below"),
    effect_fire_row_blackbody,
    effect_fire_row_reaction MEANING("Light of a kilogram of fuel burned in a second, in the first texel"),
    effect_fire_rows
} effect_fire_row;

typedef struct effect_fire_band {
    float center PARAMETER(parameter_unit_micrometer, 0.36F, 0.83F, "Wavelength an excited molecule or atom shines at");
    float spread PARAMETER(parameter_unit_micrometer, 0.0F, 0.1F, "Standard deviation of the band") USUAL(0.001F, 0.03F);
    float energy PARAMETER(parameter_unit_joule_per_kilogram, 0.0F, INFINITY, "Light the band gives for a kilogram of fuel burned") USUAL(0.0F, 1.0e5F);
} effect_fire_band;

typedef struct effect_fire {
    effect_fire_band bands MEANING("Light of the burning gas itself, as CH at 0.431 um, C2 at 0.516, sodium at 0.589 and copper chloride at 0.44 give it")[effect_fire_most_bands];
    float hottest PARAMETER(parameter_unit_kelvin, 1.0F, 6000.0F, "Top of the temperatures its glow is prepared for") USUAL(1500.0F, 3500.0F);
    float brightness PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light it gives over that of a real fire") USUAL(0.0F, 4.0F);
} effect_fire;

static_assert(sizeof(effect_fire_row) == 4U && sizeof(effect_fire_band) == 12U);
static_assert(sizeof(effect_fire) == 56U && alignof(effect_fire) == 4U && __builtin_offsetof(effect_fire, hottest) == 48U);

#ifdef __METAL_VERSION__

struct Fire_glow {
    metal_table_texture table;
    uint first;
    float hottest;

    auto place(const float temperature) const -> float { return metal::saturate(temperature / hottest) * float(effect_fire_temperatures - 1); }

    auto read(const float at, const effect_fire_row row) const -> float3 {
        const uint below = metal::min(uint(at), uint(effect_fire_temperatures) - 2U);
        return metal::mix(table.read(uint2(below, first + row)).rgb, table.read(uint2(below + 1U, first + row)).rgb, at - float(below));
    }

    auto soot(const float2 temperatures) const -> float3 {
        constexpr float resolved = 2.0F;
        const float2 at(place(temperatures.x), place(temperatures.y));
        const float apart = at.y - at.x;
        const auto averaged = [&] {
            const float step = hottest / float(effect_fire_temperatures - 1);
            return (read(at.y, effect_fire_row_gathered) - read(at.x, effect_fire_row_gathered)) / (apart * step);
        };
        return metal::abs(apart) > resolved ? averaged() : read(0.5F * (at.x + at.y), effect_fire_row_soot);
    }

    auto blackbody(const float temperature) const -> float3 { return read(place(temperature), effect_fire_row_blackbody); }

    auto reaction() const -> float3 { return table.read(uint2(0U, first + effect_fire_row_reaction)).rgb; }
};

#endif
