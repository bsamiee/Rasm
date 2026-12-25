#pragma once

#include "../shading/parameter.h"
#include "../shading/surface_properties.h"
#include "texel.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_role : uint32_t {
    material_role_part MEANING("Part of a stage, never run by itself"),
    material_role_substance MEANING("Forms what a surface is made of"),
    material_role_finish MEANING("Shapes, treats or coats a surface as its maker does"),
    material_role_wear MEANING("Changes a surface as use and weather do"),
    material_role_join MEANING("Makes one surface of two")
} material_role;

#define ROLE(role, width) [[clang::annotate("role", material_role_##role, width)]]

#ifdef __METAL_VERSION__
struct Surface_state;
#define STAGE auto operator()(const Surface_state held) const -> Surface_state;
#define JOIN auto operator()(const Surface_state held, const Surface_state second, const Dual<2> area) const -> Surface_state;
#else
#define STAGE
#define JOIN
#endif

#ifdef __METAL_VERSION__

#include "../shading/dual.h"
#include "../shading/surface_location.h"

struct Surface_surroundings {
    float4 sky;
    float2 convexity;
    float2 runoff;
    Dual<2> loose;
    Dual<2> water;
    Dual<2> worn;
    uint region;
};

struct Surface_state {
    metal_surface_properties surface;
    Surface_surroundings surroundings;
    Surface_location site;
    Surface_location stock;
    float2 period;
    Dual<2> height;
    Dual<2> coat;
    Dual<2> edge;
    Dual<2> bed;
    float gap;
    float pores;
    float moisture;
    float oxide;
    float deposit;
    float wear;
    uint element;
    uint constituent;

    template <auto... Member, typename... Values>
    auto with(const Values... values) const -> Surface_state {
        Surface_state next = *this;
        ((next.*Member = values), ...);
        return next;
    }

    auto replaced(const metal_surface_properties other, const Dual<2> share, const uint kind) const -> Surface_state {
        const float held = share.value * other.opacity;
        return with<&Surface_state::surface, &Surface_state::constituent>(phase_mixed(surface, other, held), held > 0.5F ? kind : constituent);
    }

    auto raised(const Dual<2> rise) const -> Surface_state { return with<&Surface_state::height, &Surface_state::coat>(height + rise, coat + rise); }
};

template <typename Recipe, auto... Stage>
struct Formed {
    Recipe recipe;

    auto operator()(const Surface_state held) const -> Surface_state { return (held >> ... >> (recipe.*Stage)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Stage>
static inline auto operator>>(const Surface_state held, const Stage stage) -> Surface_state {
    return stage(held);
}

static inline auto unformed(const Surface_location at, const Surface_surroundings surroundings = {.sky = float4(float3(material_texel_unformed().sky), material_texel_unformed().visibility)}, const float2 period = float2(0.0F)) -> Surface_state {
    return {.surface = dielectric_surface(), .surroundings = surroundings, .site = at, .stock = at, .period = period, .edge = material_texel_unformed().edge_distance, .bed = -INFINITY};
}

#endif
