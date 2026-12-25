#pragma once

#include "../shading/primitives.h"
#include "stage.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(join, 1.0F) material_mixture {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Area the second material takes");
    float contrast PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Sharpness of the border, from a gradual blend at 0 to a cut at 1");
    float relief PARAMETER(parameter_unit_per_meter, 0.0F, 100000.0F, "Share the higher surface gains per meter it stands above the other") USUAL(0.0F, 1000.0F);
    uint32_t reserved;
    JOIN
} material_mixture;

typedef struct ROLE(join, 1.0F) material_layer {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Area the second material covers");
    float thickness PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Height of the second material over what it lies on") USUAL(-0.02F, 0.02F);
    float leveling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the second material fills the relief below, from following it at 0 to a level surface at 1");
    float blend PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height over which one surface gives way to the other") USUAL(0.0F, 0.005F);
    JOIN
} material_layer;

static_assert(sizeof(material_mixture) == 16U && sizeof(material_layer) == 16U);

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_mixture material_mixture_even = {.share = 0.5F};
PRESET material_mixture material_mixture_patches = {.share = 0.5F, .contrast = 0.9F, .relief = 200.0F};

PRESET material_layer material_layer_film = {.share = 1.0F, .thickness = 0.0001F};
PRESET material_layer material_layer_fill = {.share = 1.0F, .thickness = -0.003F, .leveling = 1.0F, .blend = 0.0005F};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

static inline auto blended(const Surface_state first, const Surface_state second, const Dual<2> share) -> Surface_state {
    const auto mean = [t = share.value](const float a, const float b) { return metal::mix(a, b, t); };
    const auto level = [&](const Dual<2> a, const Dual<2> b) { return a * (1.0F - share) + b * share; };
    const Surface_state seen = share.value > 0.5F ? second : first;
    return first.with<&Surface_state::surface,
        &Surface_state::stock,
        &Surface_state::height,
        &Surface_state::coat,
        &Surface_state::edge,
        &Surface_state::bed,
        &Surface_state::gap,
        &Surface_state::pores,
        &Surface_state::moisture,
        &Surface_state::oxide,
        &Surface_state::deposit,
        &Surface_state::wear,
        &Surface_state::element,
        &Surface_state::part,
        &Surface_state::constituent>(phase_mixed(first.surface, second.surface, share.value),
        seen.stock,
        level(first.height, second.height),
        level(first.coat, second.coat),
        seen.edge,
        seen.bed,
        seen.gap,
        mean(first.pores, second.pores),
        mean(first.moisture, second.moisture),
        mean(first.oxide, second.oxide),
        mean(first.deposit, second.deposit),
        mean(first.wear, second.wear),
        seen.element,
        seen.part,
        seen.constituent);
}

inline auto material_mixture::operator()(const Surface_state held, const Surface_state second, const Dual<2> area) const -> Surface_state {
    const Dual<2> centered = area - 0.5F + (second.coat - held.coat) * (area * (1.0F - area) * (4.0F * relief));
    const float width = metal::max(metal::length(float2(1.0F - contrast, metal::length(centered.slope))), FLT_MIN);
    const Dual<2> taken = saturate(centered * (1.0F / width) + 0.5F);
    return blended(held, second, taken);
}

inline auto material_layer::operator()(const Surface_state held, const Surface_state second, const Dual<2> area) const -> Surface_state {
    const Surface_state laid = second.raised(held.coat * (1.0F - leveling) + thickness);
    const auto closed = with<&metal_surface_properties::opacity>(laid.surface, 1.0F);
    return blended(held, laid.with<&Surface_state::surface>(closed), area * coverage(held.coat - laid.coat, blend) * laid.surface.opacity);
}

#endif
