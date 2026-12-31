#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"

#ifndef __METAL_VERSION__
#include <stdint.h>
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(motion) simulation_air {
    float temperature PARAMETER(parameter_unit_kelvin, 1.0F, 6000.0F, "Temperature of what fills the box at rest") USUAL(250.0F, 310.0F);
    float density PARAMETER(parameter_unit_kilogram_per_cubic_meter, 1e-3F, 20000.0F, "Its mass per volume, 1.2 for air and 1000 for water") USUAL(1.0F, 1000.0F);
    float oxygen PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Its mass share of oxygen, 0.232 for air");
    float expansion PARAMETER(parameter_unit_per_kelvin, 0.0F, 1.0F, "Share its volume grows by for each kelvin, 0.0002 for water. 0 for a gas, which grows as its absolute temperature does")
        USUAL(0.0F, 0.001F);
} simulation_air;

typedef struct SUBJECT(motion) simulation_matter {
    float temperature PARAMETER(parameter_unit_kelvin, 0.0F, 6000.0F, "Temperature");
    float fuel PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mass share of the gas that can still burn");
    float smoke PARAMETER(parameter_unit_kilogram_per_cubic_meter, 0.0F, 1000.0F, "Mass of smoke, dust or dye per volume") USUAL(0.0F, 0.01F);
    float products PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mass share of the gas that has burned, which takes the place of oxygen");
    packed_float3 color TINT("Color of the smoke. 1 leaves it as its medium states");
} simulation_matter;

typedef struct SUBJECT(motion) simulation_matter_rates {
    float temperature PARAMETER(parameter_unit_per_second, 0.0F, __FLT_MAX__, "How quickly the temperature changes") USUAL(0.0F, 200.0F);
    float fuel PARAMETER(parameter_unit_per_second, 0.0F, __FLT_MAX__, "How quickly the fuel changes") USUAL(0.0F, 200.0F);
    float smoke PARAMETER(parameter_unit_per_second, 0.0F, __FLT_MAX__, "How quickly the smoke changes") USUAL(0.0F, 200.0F);
    float products PARAMETER(parameter_unit_per_second, 0.0F, __FLT_MAX__, "How quickly the share of burned gas changes") USUAL(0.0F, 200.0F);
    float color PARAMETER(parameter_unit_per_second, 0.0F, __FLT_MAX__, "How quickly smoke that stands there changes color") USUAL(0.0F, 200.0F);
} simulation_matter_rates;

typedef enum __attribute__((enum_extensibility(closed))) simulation_supply : uint32_t {
    simulation_supply_toward MEANING("Matter inside reaches the values, each at its rate"),
    simulation_supply_added
    MEANING("Each value times its rate is added every second. The temperature is then a rise, and fuel and burned gas are counted against gas as heavy as the air at rest, so a burner gives "
            "the same mass however thin its own flame has made the gas there"),
    simulation_supply_total
    MEANING("Each value of fuel, smoke and burned gas times its rate is the kilograms the whole shape gives every second, whatever its size, as a burner is measured. What a field and a wall "
            "leave of the shape inside the box gives all of it. The temperature rises as it does when added")
} simulation_supply;

static_assert(sizeof(simulation_air) == 16U && alignof(simulation_air) == 4U);
static_assert(sizeof(simulation_matter) == 28U && alignof(simulation_matter) == 4U && __builtin_offsetof(simulation_matter, color) == 16U);
static_assert(sizeof(simulation_matter_rates) == 20U && alignof(simulation_matter_rates) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline float simulation_matter_volume(const simulation_air air, const float excess, const float lighter) {
    const float densest = 0x1p-6F;
    const float grown = 1.0F + excess * (air.expansion > 0.0F ? air.expansion : 1.0F / air.temperature);
    return (grown > densest ? grown : densest) * (1.0F + lighter);
}

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Matter {
    float excess;
    float fuel;
    float smoke;
    float products;

    static auto of(const float4 lanes) -> Matter { return {lanes.x, lanes.y, lanes.z, lanes.w}; }

    auto lanes() const -> float4 { return {excess, fuel, smoke, products}; }

    auto bounded() const -> Matter {
        const float left = metal::saturate(products);
        return {excess, metal::clamp(fuel, 0.0F, 1.0F - left), metal::max(smoke, 0.0F), left};
    }
};

struct Gas {
    simulation_air air;
    float lightness;

    auto volume(const Matter matter) const -> float { return simulation_matter_volume(air, matter.excess, lightness * matter.fuel); }

    auto surplus(const Matter matter) const -> float { return 1.0F / volume(matter) - 1.0F + matter.smoke / air.density; }
};

#endif
