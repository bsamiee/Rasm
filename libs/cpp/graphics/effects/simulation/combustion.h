#pragma once

#include "../../shading/parameter.h"
#include "domain.h"

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
constexpr constant float stefan_boltzmann = 5.670374e-8F;
constexpr constant float soot_material_density = 1800.0F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct combustion_fuel {
    float heat PARAMETER("J/kg", 0.0F, __FLT_MAX__, "Heat one kilogram of fuel releases") USUAL(1e7F, 1.2e8F);
    float heat_capacity PARAMETER("J/(kg.K)", 1.0F, __FLT_MAX__, "Heat that warms one kilogram of hot gas by one kelvin") USUAL(1000.0F, 1500.0F);
    float oxygen PARAMETER("1", 0.0F, 20.0F, "Mass of oxygen one mass of fuel burns with") USUAL(1.0F, 8.0F);
    float ignition PARAMETER("K", 0.0F, 3000.0F, "Temperature at which the mixture burns freely") USUAL(500.0F, 1000.0F);
    float activation PARAMETER("K", 0.0F, 50000.0F, "How sharply burning stops below ignition") USUAL(5000.0F, 20000.0F);
    float rate PARAMETER("1/s", 0.0F, __FLT_MAX__, "How quickly mixed fuel and oxygen burn") USUAL(20.0F, 400.0F);
    float soot_yield PARAMETER("1", 0.0F, 1.0F, "Share of unburned hot fuel that can turn to soot") USUAL(0.0F, 0.1F);
    float soot_growth PARAMETER("1/s", 0.0F, __FLT_MAX__, "How quickly soot forms in hot fuel");
    float soot_burning PARAMETER("1/s", 0.0F, __FLT_MAX__, "How quickly oxygen burns hot soot away");
    float gas_absorption PARAMETER("1/m", 0.0F, 100.0F, "Heat radiated by the gas without soot") USUAL(0.0F, 5.0F);
} combustion_fuel;

typedef struct combustion_step {
    combustion_fuel fuel;
    float ambient_temperature PARAMETER("K", 1.0F, 1000.0F, "Temperature of the air");
    float ambient_density PARAMETER("kg/m3", 0.0F, 100.0F, "Density of the air");
    float ambient_oxygen PARAMETER("1", 0.0F, 1.0F, "Mass share of oxygen in the air");
    float interval;
} combustion_step;

static_assert(sizeof(combustion_fuel) == 40U && alignof(combustion_fuel) == 4U);
static_assert(sizeof(combustion_step) == 56U && alignof(combustion_step) == 4U);

#ifdef __METAL_VERSION__

struct Burning_gas {
    float excess;
    float fuel;
    float soot;
    float burned;

    static auto of(const float4 quantity) -> Burning_gas { return {quantity.x, quantity.y, quantity.z, quantity.w}; }

    auto packed() const -> float4 { return {excess, fuel, soot, burned}; }

    auto density(const combustion_step air) const -> float { return air.ambient_density * air.ambient_temperature / (air.ambient_temperature + excess); }

    auto oxygen(const combustion_step air) const -> float { return metal::max(0.0F, metal::fma(-air.fuel.oxygen, burned, air.ambient_oxygen * (1.0F - fuel - burned))); }
};

struct Burning {
    Burning_gas gas;
    float dilation;
    float released;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto soot_absorption(const float temperature) -> float { return 1232.4F * (1.0F + 4.8e-4F * (temperature - 2000.0F)); }

static inline auto thermally_active(const float activation, const float onset, const float temperature) -> float {
    return metal::min(1.0F, metal::exp(activation * (1.0F / onset - 1.0F / temperature)));
}

static inline auto burned(const combustion_step step, const Burning_gas gas) -> Burning {
    const combustion_fuel fuel = step.fuel;
    const float before = step.ambient_temperature + gas.excess;
    const float lit = thermally_active(fuel.activation, fuel.ignition, before);
    const float oxygen = gas.oxygen(step);
    const float spent = metal::min(gas.fuel, oxygen / metal::max(fuel.oxygen, FLT_MIN)) * (1.0F - metal::exp(-fuel.rate * lit * step.interval));
    const float hot = before + fuel.heat / fuel.heat_capacity * spent;
    const float density = step.ambient_density * step.ambient_temperature / hot;
    const float opacity = metal::fma(gas.soot, metal::max(soot_absorption(hot), 0.0F), fuel.gas_absorption);
    const float cooling = 12.0F * stefan_boltzmann * opacity * step.interval / (density * fuel.heat_capacity);
    const float cooled = metal::max(metal::powr(metal::fma(cooling, hot * hot * hot, 1.0F), -1.0F / 3.0F) * hot, metal::min(hot, step.ambient_temperature));
    const float remaining = gas.fuel - spent;
    const float grown = density * fuel.soot_yield * remaining * (1.0F - metal::exp(-fuel.soot_growth * lit * step.interval));
    const float eaten = metal::exp(-fuel.soot_burning * lit * step.interval * (oxygen - fuel.oxygen * spent) / step.ambient_oxygen);
    return {{cooled - step.ambient_temperature, remaining, gas.soot * eaten + grown, gas.burned + spent}, (cooled - before) / (before * step.interval), density * spent / step.interval};
}

#endif
