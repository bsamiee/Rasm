#pragma once

#include "graphics/shading/parameter.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/simulation/domain.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
constexpr constant float stefan_boltzmann = 5.670374e-8F;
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

    auto oxygen(const combustion_step air) const -> float { return metal::max(0.0F, metal::fma(-air.fuel.oxygen, burned, air.ambient_oxygen * (1.0F - fuel - burned))); }
};

struct Burning {
    Burning_gas gas;
    float dilation;
    float released;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto radiated(const float temperature, const float loss, const float surroundings) -> float {
    const float cooled = temperature * metal::powr(metal::fma(loss, temperature * temperature * temperature, 1.0F), -1.0F / 3.0F);
    return metal::max(cooled, metal::min(temperature, surroundings));
}

static inline auto burned(const combustion_step step, const Burning_gas gas) -> Burning {
    constexpr float soot_reference_temperature = 2000.0F;
    constexpr float soot_reference_absorption = 1232.4F;
    constexpr float soot_absorption_rise = 4.8e-4F;
    constexpr float slab_radiation = 12.0F;
    const combustion_fuel fuel = step.fuel;
    const float before = step.ambient_temperature + gas.excess;
    const float lit = metal::min(1.0F, metal::exp(fuel.activation * (1.0F / fuel.ignition - 1.0F / before))) * step.interval;
    const float oxygen = gas.oxygen(step);
    const float spent = metal::min(gas.fuel, safe_div(oxygen, fuel.oxygen, gas.fuel)) * shading::removed_share(fuel.rate * lit);
    const float hot = before + fuel.heat / fuel.heat_capacity * spent;
    const float density = step.ambient_density * step.ambient_temperature / hot;
    const float opacity = metal::fma(gas.soot, soot_reference_absorption * metal::max(1.0F + soot_absorption_rise * (hot - soot_reference_temperature), 0.0F), fuel.gas_absorption);
    const float cooled = radiated(hot, slab_radiation * stefan_boltzmann * opacity * step.interval / (density * fuel.heat_capacity), step.ambient_temperature);
    const float remaining = gas.fuel - spent;
    const float excess = metal::max(metal::fma(-fuel.oxygen, spent, oxygen), 0.0F);
    const float left = gas.soot * before / cooled * metal::exp(-fuel.soot_burning * lit * safe_div(excess, step.ambient_oxygen));
    const float grown = metal::max(density * fuel.soot_yield * remaining - left, 0.0F) * shading::removed_share(fuel.soot_growth * lit);
    return {{cooled - step.ambient_temperature, remaining, left + grown, gas.burned + spent}, (cooled - before) / (before * step.interval), density * spent / step.interval};
}

#endif
