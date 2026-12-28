#pragma once

#include "graphics/shading/parameter.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "matter.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
constexpr constant float stefan_boltzmann = 5.670374e-8F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(light) simulation_fuel {
    float heat PARAMETER(parameter_unit_joule_per_kilogram, 0.0F, __FLT_MAX__, "Heat one kilogram of fuel releases") USUAL(1e7F, 1.2e8F);
    float heat_capacity PARAMETER(parameter_unit_joule_per_kilogram_kelvin, 1.0F, __FLT_MAX__, "Heat that warms one kilogram of hot gas by one kelvin") USUAL(1000.0F, 1500.0F);
    float oxygen PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Mass of oxygen one mass of fuel burns with") USUAL(1.0F, 8.0F);
    float ignition PARAMETER(parameter_unit_kelvin, 1.0F, 3000.0F, "Temperature at which the mixture burns freely") USUAL(500.0F, 1000.0F);
    float activation PARAMETER(parameter_unit_kelvin, 0.0F, 50000.0F, "How sharply burning stops below ignition") USUAL(5000.0F, 20000.0F);
    float rate PARAMETER(parameter_unit_per_second, 0.0F, __FLT_MAX__, "How quickly mixed fuel and oxygen burn. 0 for a flow that never burns") USUAL(20.0F, 400.0F);
    float soot_yield PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of unburned hot fuel that can turn to soot") USUAL(0.0F, 0.1F);
    float soot_growth PARAMETER(parameter_unit_per_second, 0.0F, __FLT_MAX__, "How quickly soot forms in hot fuel");
    float soot_burning PARAMETER(parameter_unit_per_second, 0.0F, __FLT_MAX__, "How quickly oxygen burns hot soot away");
    float gas_absorption PARAMETER(parameter_unit_per_meter, 0.0F, 100.0F, "Heat radiated by the gas without soot") USUAL(0.0F, 5.0F);
    float mixing PARAMETER(parameter_unit_one,
        0.0F,
        10.0F,
        "Time fuel and air that lie unevenly in a cell take to mix before they burn, over the turn of an eddy as wide as the cell. It keeps a flame as tall on coarse cells as on fine ones. 0 burns "
        "them "
        "as they meet") USUAL(0.5F, 2.0F);
    float weight PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Weight of the fuel gas over that of air, 0.55 for methane and 1.5 for propane. 0 for as heavy as air") USUAL(0.07F, 5.0F);
} simulation_fuel;

static_assert(sizeof(simulation_fuel) == 48U && alignof(simulation_fuel) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline float simulation_fuel_lightness(const simulation_fuel fuel) { return fuel.weight > 0.0F ? 1.0F / fuel.weight - 1.0F : 0.0F; }

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Burning {
    Matter matter;
    float grown;
    float spent;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto radiated(const float temperature, const float loss, const float surroundings) -> float {
    const float cooled = temperature * metal::powr(metal::fma(loss, temperature * temperature * temperature, 1.0F), -1.0F / 3.0F);
    return metal::max(cooled, metal::min(temperature, surroundings));
}

static inline auto burned(const simulation_fuel fuel, const Gas gas, const Matter held, const float interval, const float delay) -> Burning {
    constexpr float soot_reference_temperature = 2000.0F;
    constexpr float soot_reference_absorption = 1232.4F;
    constexpr float soot_absorption_rise = 4.8e-4F;
    constexpr float slab_radiation = 12.0F;
    const simulation_air air = gas.air;
    const float before = air.temperature + held.excess;
    const float lit = metal::min(1.0F, metal::exp(fuel.activation * (1.0F / fuel.ignition - 1.0F / before))) * interval;
    const float oxygen = metal::max(0.0F, metal::fma(-fuel.oxygen, held.products, air.oxygen * (1.0F - held.fuel - held.products)));
    const float spent = metal::min(held.fuel, safe_div(oxygen, fuel.oxygen, held.fuel)) * -expm1(-fuel.rate * lit / metal::fma(delay, fuel.rate * lit / interval, 1.0F));
    const float remaining = held.fuel - spent;
    const float hot = before + fuel.heat / fuel.heat_capacity * spent;
    const float volume = gas.volume(held);
    const float swollen = gas.volume({hot - air.temperature, remaining, held.smoke, held.products + spent});
    const float absorption = soot_reference_absorption * metal::max(1.0F + soot_absorption_rise * (hot - soot_reference_temperature), 0.0F);
    const float opacity = metal::fma(held.smoke * volume / swollen, absorption, fuel.gas_absorption);
    const float cooled = radiated(hot, slab_radiation * stefan_boltzmann * opacity * interval * swollen / (air.density * fuel.heat_capacity), air.temperature);
    const float excess = metal::max(metal::fma(-fuel.oxygen, spent, oxygen), 0.0F);
    const float left = held.smoke * metal::exp(-fuel.soot_burning * lit * safe_div(excess, air.oxygen));
    const float grown = metal::max(air.density / volume * fuel.soot_yield * remaining - left, 0.0F) * -expm1(-fuel.soot_growth * lit);
    return {{cooled - air.temperature, remaining, left + grown, held.products + spent}, grown, air.density / volume * spent / interval};
}

#endif
