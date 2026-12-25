#pragma once

#include "domain.h"

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
constexpr constant float2 neighbor_widths(1.0F, 0.5F);
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Relief_weathering {
    Relief_domain domain;
    packed_float2 drift MEANING("Slope of the mean plane downhill, 0 on a floor and (0, 1) on a wall, y down");
    float rain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth of water gained per meter of travel") USUAL(0.0001F, 0.01F);
    float evaporation PARAMETER(parameter_unit_per_meter, 0.0F, 1.0e6F, "Share of water lost per meter of travel") USUAL(0.0F, 10.0F);
    float fall PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth of loose matter gained per meter of travel") USUAL(0.0F, 0.01F);
    float repose PARAMETER(parameter_unit_one, 0.0F, 1.0e6F, "Slope at which loose matter comes to rest") USUAL(0.4F, 0.8F);
    float strength PARAMETER(parameter_unit_one, 0.0F, 1.0e6F, "Slope past which the bed crumbles") USUAL(0.8F, 3.0F);
    float mobility PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the stable step taken") USUAL(0.5F, 1.0F);
    float capacity PARAMETER(parameter_unit_one, 0.0F, 1.0e6F, "Matter that a depth of water moving down a unit slope can hold, as a depth") USUAL(0.5F, 10.0F);
    float abrasion PARAMETER(parameter_unit_per_meter, 0.0F, 1.0e6F, "Share of missing load picked up per meter of travel") USUAL(1.0F, 50.0F);
    float settling PARAMETER(parameter_unit_per_meter, 0.0F, 1.0e6F, "Share of excess load dropped per meter of travel") USUAL(5.0F, 100.0F);
} Relief_weathering;

static_assert(sizeof(Relief_weathering) == 60U && alignof(Relief_weathering) == 4U);
static_assert(__builtin_offsetof(Relief_weathering, rain) == 24U && __builtin_offsetof(Relief_weathering, settling) == 56U);

#ifdef __METAL_VERSION__

struct Weathered {
    float bed;
    float loose;
    float water;
    float load;

    static auto from(const float4 stored) -> Weathered { return {stored.x, stored.y, stored.z, stored.w}; }

    auto stored() const -> float4 { return float4(bed, loose, water, load); }

    auto ground() const -> float { return bed + loose; }

    auto levels() const -> float3 { return float3(bed, ground(), ground() + water); }

    auto exchanged(const float amount, const float hardness) const -> Weathered {
        const float swept = metal::min(loose, amount);
        const float worn = metal::max(0.0F, amount - swept) * (1.0F - hardness);
        return {bed - worn, loose - swept, water, load + swept + worn};
    }

    auto crumbled(const float amount) const -> Weathered { return {bed - amount, loose + amount, water, load}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename State, typename Step>
static inline auto each_neighbor(const State initial, const Step step) -> State {
    constexpr uint side = 3U;
    return fold(Steps<side * side>(), initial, [&](const uint index, const State held) {
        const int2 offset(int(index % side) - 1, int(index / side) - 1);
        return metal::all(offset == 0) ? held : step(offset, held);
    });
}

static inline auto neighbor_width(const int2 offset) -> float { return neighbor_widths[offset.x * offset.y & 1]; }

static inline auto phase_mobility(const float mobility) -> float {
    constexpr float neighbors_per_width = 4.0F;
    return mobility / (1.0F + neighbors_per_width * (neighbor_widths.x + neighbor_widths.y));
}

static inline auto phase_excess(const Relief_weathering settings, const float3 from, const float3 to, const int2 offset) -> float3 {
    const float2 reach = float2(offset) * float2(settings.domain.texel_size);
    const float3 held = metal::length(reach) * float3(settings.strength, settings.repose, 0.0F);
    return neighbor_width(offset) * metal::max(from - to + metal::dot(reach, float2(settings.drift)) - held, 0.0F);
}

#endif
