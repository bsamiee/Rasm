#pragma once

#include "graphics/materials/slots.h"   // IWYU pragma: export
#include "graphics/shading/parameter.h" // IWYU pragma: export
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/imaging/relief/domain.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "texel.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_shape_scales = 4, material_shape_octaves = 2 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_role : uint32_t {
    material_role_part MEANING("Part of a stage, never run by itself"),
    material_role_substance MEANING("Forms what a surface is made of"),
    material_role_finish MEANING("Shapes, treats or coats a surface as its maker does"),
    material_role_wear MEANING("Changes a surface as use and weather do"),
    material_role_join MEANING("Makes one surface of two")
} material_role;

#define ROLE(role, width) ANNOTATED("role", material_role_##role, width)

#ifdef __METAL_VERSION__
struct Surface_state;
#define STAGE auto operator()(const Surface_state held) const->Surface_state;
#define JOIN auto operator()(const Surface_state held, const Surface_state second, const Dual<2> area) const->Surface_state;
#else
#define STAGE
#define JOIN
#endif

#ifdef __METAL_VERSION__

// --- [STATE]

struct Surface_shape {
    float2 slope;
    float2 convexity;
};

struct Differential {
    float value;
    metal::packed_float2 slope;

    Differential(const Dual<2> sample = {})
        : value(sample.value), slope(sample.slope) {}

    auto field() const -> Dual<2> { return {value, float2(slope)}; }
};

struct Surface_corner {
    struct Offset {
        Differential distance;
        metal::packed_float3 bend;

        Offset(const Dual<2> sample = {})
            : distance(sample), bend(sample.curvature[0][0], sample.curvature[0][1], sample.curvature[1][1]) {}

        auto field() const -> Dual<2> { return {distance.value, float2(distance.slope), metal::float2x2(float2(bend.x, bend.y), float2(bend.y, bend.z))}; }
    };

    Offset across;
    Offset along;
    Offset tangent;
    float draw;
    float limit;
    float radius;
    float visibility;

    auto rounded(const float mean) const -> Surface_corner;
    auto distance() const -> Dual<2>;
};

struct Surface_surroundings {
    float3 sky;
    Differential visibility;
    metal::array<Surface_shape, material_shape_scales> shapes;
    float finest;
    metal::array<Differential, 2> runoff;
    Dual<2> loose;
    Dual<2> water;
    Dual<2> worn;
    float washed;
    uint region;

    auto shape(const float reach) const -> Surface_shape {
        const float scale = metal::clamp(metal::log2(safe_div(reach, finest)) / float(material_shape_octaves), 0.0F, float(material_shape_scales - 1));
        const uint below = metal::min(uint(scale), uint(material_shape_scales - 2));
        const auto between = [&](const auto part) { return metal::mix(shapes[below].*part, shapes[below + 1U].*part, scale - float(below)); };
        return {between(&Surface_shape::slope), between(&Surface_shape::convexity)};
    }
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
    Dual<2> gap;
    float gap_depth;
    Dual<2> pores;
    Differential moisture;
    float oxide;
    float deposit;
    float wear;
    float local_visibility = 1.0F;
    float glint_density;
    float glint_roughness;
    uint element;
    uint part;
    uint constituent;
    Differential strain{};
    Surface_corner corner{};

    template <auto... Member, typename... Values>
    [[gnu::always_inline]] auto with(const Values... values) const -> Surface_state {
        return ::with<Member...>(*this, values...);
    }

    auto shape(float reach) const -> Surface_shape;

    [[gnu::always_inline]] auto dominated_by(const metal_surface_properties other, const float share) const -> bool { return other.opacity * share > surface.opacity * (1.0F - share); }

    [[gnu::always_inline]] auto replaced(const metal_surface_properties other, const Dual<2> share, const uint kind) const -> Surface_state {
        return with<&Surface_state::surface, &Surface_state::constituent>(phase_mixed(surface, other, share.value), dominated_by(other, share.value) ? kind : constituent);
    }

    [[gnu::always_inline]] auto raised(const Dual<2> rise) const -> Surface_state { return with<&Surface_state::height, &Surface_state::coat>(height + rise, coat + rise); }
};

template <typename Recipe, auto... Stage>
struct Formed {
    Recipe recipe;

    [[gnu::always_inline]] auto operator()(const Surface_state held) const -> Surface_state { return (held >> ... >> (recipe.*Stage)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto metric_relief(const Surface_location at, const Dual<2> relief) -> Dual<2> {
    const metal::float3x3 axes = surface_axes(at);
    const float across = safe_div(1.0F, metal::length(at.dx));
    const float down = safe_div(1.0F, metal::dot(at.dy, axes[1]));
    return relief.pulled_back(metal::float2x2(float2(across, 0.0F), float2(-across * down * metal::dot(at.dy, axes[0]), down)));
}

static inline auto metric_slope(const Surface_location at, const Dual<2> relief) -> float3 {
    const auto metric = metric_relief(at, relief);
    return float3(metric.slope, metric.slope_variance());
}

inline auto Surface_state::shape(const float reach) const -> Surface_shape {
    return surroundings.finest > 0.0F ? surroundings.shape(reach) : Surface_shape{metric_relief(site, height).slope, surroundings.shapes[0].convexity};
}

template <typename Stage>
[[gnu::always_inline]] static inline auto operator>>(const Surface_state held, const Stage stage) -> Surface_state {
    return stage(held);
}

[[gnu::always_inline]] static inline auto unformed(const Surface_location at,
    const Surface_surroundings surroundings = {.sky = float3(material_texel_unformed().sky), .visibility = Dual<2>(material_texel_unformed().visibility)},
    const float2 period = float2(0.0F)) -> Surface_state {
    return {.surface = dielectric_surface(), .surroundings = surroundings, .site = at, .stock = at, .period = period, .edge = material_texel_unformed().edge_distance, .bed = -INFINITY};
}

#endif
