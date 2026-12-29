#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "domain.h"
#include "graphics/imaging/color/measures.h"
#include "graphics/imaging/potentials/gradients.h"
#include "graphics/shading/primitives.h"
#include "sky_view.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#else
#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_relief_constant_sites };

enum { imaging_relief_border_words = 4, imaging_relief_chart_words = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [MEASURES]

typedef struct imaging_relief_curvature {
    float radius PARAMETER(parameter_unit_meter, 0.0F, 1.0e6F, "Radius of the disc the surface is averaged over before it is measured") USUAL(0.0005F, 0.02F);
} imaging_relief_curvature;

// --- [TRANSPORT]

typedef enum __attribute__((enum_extensibility(closed))) imaging_transport : uint32_t { imaging_transport_average, imaging_transport_highest, imaging_transport_lowest } imaging_transport;

typedef struct imaging_relief_downslope {
    packed_float2 drift MEANING("Slope of the mean plane downhill, 0 on a floor and (0, 1) on a wall, y down");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 1.0e6F, "Radius of the disc slopes are averaged over") USUAL(0.0005F, 0.02F);
    float steepness PARAMETER(parameter_unit_one, 0.0F, 1.0e6F, "Slope at which half the distance is covered, 0 moving everything alike") USUAL(0.0F, 0.5F);
} imaging_relief_downslope;

typedef struct imaging_relief_transport {
    float angle PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn from the flow, a quarter turn following contours") USUAL(-3.1415927F, 3.1415927F);
    float distance PARAMETER(parameter_unit_meter, -1.0e6F, 1.0e6F, "Path followed where the flow has length 1, negative to carry against it") USUAL(0.001F, 0.5F);
    float decay PARAMETER(parameter_unit_meter, 0.0F, 1.0e6F, "Distance over which a load falls to 1/e") USUAL(0.001F, 1.0F);
    uint32_t steps PARAMETER(parameter_unit_one, 1, imaging_relief_steps, "Samples along the path") USUAL(8, 32);
    uint32_t channel PARAMETER(parameter_unit_one, 0, 3, "Channel of the first plane that ranks texels");
    imaging_transport carried MEANING("Mean along the path, or its highest or lowest value");
} imaging_relief_transport;

// --- [RELIEF]

typedef enum __attribute__((enum_extensibility(open))) imaging_relief_role : uint32_t {
    imaging_relief_role_heights MEANING("Heights in meters, NaN where the picture has none. A caller without them holds normals or levels") = 0U,
    imaging_relief_role_normals MEANING("Unit normals, y up, and 1 in alpha where there is a height. Without heights the plan finds them from these, taking the closest slope past each chart "
                                        "and matching the levels of charts joined by continuations") = 1U,
    imaging_relief_role_levels MEANING("Those heights in red at every mip level, each texel the mean of the heights under it. Holes count for nothing and are filled from the level above, so what is "
                                       "measured beside one sees no edge. A caller who wants them and holds neither heights nor normals has the heights in their first level already, and the plan "
                                       "makes the others below it") = 2U,
    imaging_relief_role_normal_levels MEANING("Those normals at every mip level, each the mean slope of the texels under it, and in alpha the share of them that has a height") = 3U,
    imaging_relief_role_spread_levels MEANING("Variance of the slope each texel of those levels hides, y up: across in red, between the axes in green and down in blue. The roughness of a far view, "
                                              "or of a texture coarser than its relief, takes it in") = 4U,
    imaging_relief_role_sky MEANING("Mean direction of the open sky, y up, and the share of its light a point receives in alpha. What a request that names no role gets") = 5U,
    imaging_relief_role_curvature MEANING("Largest and smallest convexity in 1/m in red and green, and the axis of the largest to the right and down") = 6U,
    imaging_relief_role_flow MEANING("Way downhill to the right and down, its length from 0 on level ground toward 1 on steep ground. A caller can hold any other flow") = 7U,
    imaging_relief_role_controls MEANING("Turn of each path in radians in red, and a factor on its length in green") = 8U,
    imaging_relief_role_mesh_positions
    MEANING("Point of a mesh in meters under each texel, and its coverage in alpha. Sky, curvature and the way downhill then count in meters of the mesh, however dense its charts are, and normals "
            "stand in its frame, which needs the three roles after it") = 9U,
    imaging_relief_role_mesh_charts MEANING("Number of the chart each texel lies in. Texels of two charts are no neighbors, in heights found from normals too") = 10U,
    imaging_relief_role_mesh_normals MEANING("Unit normal of the mesh") = 11U,
    imaging_relief_role_mesh_tangents MEANING("Unit tangent of the mesh, and in alpha the sign of its bitangent, 0 where it has none") = 12U,
    imaging_relief_role_planes MEANING("First of 8 planes to carry along the flow, the others in the roles after it. The first is needed for any of them, and ranks texels where the highest or lowest "
                                       "value is kept") = 13U,
    imaging_relief_role_carried MEANING("First of the 8 carried planes, in the order of their sources") = imaging_relief_role_planes + imaging_relief_planes,
    imaging_relief_role_continuations MEANING("Rows of imaging_continuation that join charts of this raster when finding heights from normals") = imaging_relief_role_carried + imaging_relief_planes,
    imaging_relief_role_count = imaging_relief_role_continuations + 1U
} imaging_relief_role;

typedef struct SUBJECT(relief) imaging_relief {
    imaging_relief_domain domain;
    uint32_t cycles PARAMETER(parameter_unit_one,
        0,
        imaging_poisson_cycles,
        "Cycles that settle heights found from normals. 0 takes what the slopes add up to, which is exact where the normals are of one surface. 2 settle a picture with noise, and charts to a "
        "thousandth of their relief") USUAL(0.0F, 4.0F);
    imaging_relief_sky_view sky_view;
    imaging_relief_curvature curvature;
    imaging_relief_downslope downslope;
    imaging_relief_transport transport;
    uint32_t channel PARAMETER(parameter_unit_one, 0, 3, "Channel of the picture that holds the heights");
    shading_sample_region region
        MEANING("Texels to measure, all 0 for every one, as where a brush has changed the heights. The heights around them still count, and the texels outside keep what they held. Mip levels are "
                "made whole");
    uint32_t complete MEANING("1 where every texel holds a height, or a normal it is found from, which spares the passes that fill holes, 0 where some may be missing");
    uint32_t continuations MEANING("Rows joining mesh charts, 0 for none. Each joined chart moves by one height to minimize the mean steps between pairs of charts. Unjoined charts stay put");
} imaging_relief;

static_assert(sizeof(imaging_relief_curvature) == 4U && sizeof(imaging_relief_downslope) == 16U && sizeof(imaging_relief_transport) == 24U);
static_assert(__builtin_offsetof(imaging_relief_downslope, radius) == 8U && __builtin_offsetof(imaging_relief_transport, steps) == 12U);
static_assert(sizeof(imaging_relief) == 104U && alignof(imaging_relief) == 4U && __builtin_offsetof(imaging_relief, continuations) == 100U);
static_assert(__builtin_offsetof(imaging_relief, curvature) == 32U && __builtin_offsetof(imaging_relief, transport) == 52U && __builtin_offsetof(imaging_relief, region) == 80U);

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Passes that find heights from normals, and from heights their normals and mip levels, the open sky, curvature and the way downhill, and that carry planes along that way. "
                         "It states the work of the wanted roles alone") size_t
imaging_relief_plan(const imaging_relief* _Nonnull relief, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#else

// --- [TYPES] ---------------------------------------------------------------------------

struct Principal_curvature {
    float2 convexity;
    float2 axis;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto principal_curvature(const Dual<2> surface, const float2 texel_size) -> Principal_curvature {
    const float2 p = safe_div(surface.slope, texel_size);
    const float3 metric(1.0F + p.x * p.x, p.x * p.y, 1.0F + p.y * p.y);
    const float determinant = 1.0F + metal::length_squared(p);
    const float3 bend = safe_div(float3(surface.curvature[0], surface.curvature[1].y), float3(texel_size.x * texel_size, texel_size.y * texel_size.y));
    const float3 form = -bend * metal::rsqrt(determinant);
    const float mean = 0.5F * metal::dot(form, float3(metric.z, -2.0F * metric.y, metric.x)) / determinant;
    const float gauss = (form.x * form.z - form.y * form.y) / determinant;
    const float spread = metal::sqrt(metal::max(0.0F, mean * mean - gauss));
    const float3 residual = form - (mean + spread) * metric;
    const float2 first(-residual.y, residual.x);
    const float2 second(-residual.z, residual.y);
    const float2 axis = safe_normalize(metal::length_squared(first) > metal::length_squared(second) ? first : second);
    return present(mean) ? Principal_curvature{mean + float2(spread, -spread), axis} : Principal_curvature{};
}

#endif
