#pragma once

#include "../shading/parameter.h"
#include "../shading/surface_properties.h"

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __METAL_VERSION__
struct Surface_state;
#define STAGE auto operator()(const Surface_state held) const -> Surface_state;
#else
#define STAGE
#endif

#ifdef __METAL_VERSION__

#include "../effects/surface.h"
#include "../shading/dual.h"

struct Surface_surroundings {
    float4 sky;
    float2 convexity;
    float loose;
    float water;
};

struct Surface_state {
    metal_surface_properties surface;
    Surface_surroundings surroundings;
    Surface_location site;
    Surface_location stock;
    Dual<2> height;
    Dual<2> coat;
    Dual<2> edge;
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

    auto raised(const Dual<2> rise) const -> Surface_state { return with<&Surface_state::height>(height + rise); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Stage>
static inline auto operator>>(const Surface_state held, const Stage stage) -> Surface_state {
    return stage(held);
}

static inline auto along(const Dual<3> field, const Surface_location at) -> Dual<2> { return along(field, at.dx, at.dy); }

static inline auto dielectric_surface() -> metal_surface_properties {
    return {
        .base = float4(1.0F),
        .conductor = float4(1.0F, 1.0F, 1.0F, 0.0F),
        .edge = float3(1.0F),
        .specular = float4(1.0F),
        .roughness = 0.3F,
        .ior = 1.5F,
        .opacity = 1.0F,
        .transmission = float4(1.0F, 1.0F, 1.0F, 0.0F),
        .subsurface = float4(1.0F, 1.0F, 1.0F, 0.0F),
        .coat = float4(1.0F, 1.0F, 1.0F, 0.0F),
        .coat_ior = 1.6F,
        .coat_darkening = 1.0F,
        .fuzz_roughness = 0.5F,
        .fuzz = float4(1.0F, 1.0F, 1.0F, 0.0F),
        .film_ior = 1.4F,
        .conductor_weight = 1.0F,
        .emission = float4(1.0F, 1.0F, 1.0F, 0.0F),
    };
}

static inline auto unformed(const Surface_location at, const Surface_surroundings surroundings = {float4(0.0F, 0.0F, 1.0F, 1.0F), float2(0.0F), 0.0F, 0.0F}) -> Surface_state {
    return {.surface = dielectric_surface(), .surroundings = surroundings, .site = at, .stock = at, .edge = -INFINITY};
}

#endif
