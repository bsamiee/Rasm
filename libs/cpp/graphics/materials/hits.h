#pragma once

#ifdef __METAL_VERSION__
#include <metal_curves>
#include <metal_raytracing>
#include <metal_stdlib>

#include "graphics/shading/camera.h"
#include "graphics/shading/geometry.h"
#include "graphics/shading/surfaces/lit_surface.h"
#include "paths.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Hit {
    float distance = INFINITY;
    uint instance = 0U;
    uint part = 0U;
    uint primitive = 0U;
    float2 share = float2(0.0F);
    bool strand = false;

    auto missed() const -> bool { return distance == INFINITY; }
};

struct Patch {
    shading::Tangent_plane plane;
    float3 point;
    float3 local;
    float2 place;
    float extent;
    float radius = 0.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CAMERA]

static inline auto pixel_footprint(const metal_camera_parameters camera, const float2 pixel, const Patch patch) -> metal::float2x2 {
    const float3 outward = patch.plane.outward;
    const auto axes = patch.plane.dual_basis(outward);
    const auto met = [&](const float2 step) {
        const Ray ray = world_ray(camera, pixel + step);
        const float cosine = metal::dot(ray.direction, outward);
        const float reach = metal::dot(patch.point - ray.origin, outward) / metal::copysign(metal::max(metal::abs(cosine), shading::Mirror_lobe::narrowest), cosine);
        return ray.origin + reach * ray.direction;
    };
    const float3 middle = met(float2(0.0F));
    return metal::float2x2((met(float2(1.0F, 0.0F)) - middle) * axes, (met(float2(0.0F, 1.0F)) - middle) * axes);
}

static inline auto stored_depth(const metal_depth_coding coding, const float meters) -> float {
    return safe_div((coding.reciprocal != 0U ? safe_div(1.0F, meters) : meters) - coding.offset, coding.scale, coding.empty);
}

// --- [TRIANGLES]

static inline auto triangle_corner(const device material_part& part, const uint primitive, const uint corner) -> const device material_vertex& {
    const uint at = 3U * primitive + corner;
    return part.vertices[part.indices != nullptr ? part.indices[at] : at];
}

static inline auto triangle_place(const device material_part& part, const uint primitive, const float2 share) -> float2 {
    const auto corner = [&](const uint at) { return float2(triangle_corner(part, primitive, at).place); };
    return corner(0U) + share.x * (corner(1U) - corner(0U)) + share.y * (corner(2U) - corner(0U));
}

static inline auto triangle_patch(const device material_shape_instance& shape, const device material_part& part, const uint primitive, const float2 share) -> Patch {
    const auto corners = [&](const auto of) { return metal::float3x3(of(triangle_corner(part, primitive, 0U)), of(triangle_corner(part, primitive, 1U)), of(triangle_corner(part, primitive, 2U))); };
    const metal::float3x3 points = corners([](const device material_vertex& at) { return float3(at.position); });
    const metal::float3x3 across = corners([](const device material_vertex& at) { return float3(at.across); });
    const metal::float3x3 down = corners([](const device material_vertex& at) { return float3(at.down); });
    const metal::float3x3 axes = transform(shape.frame.axes);
    const float3 weight(1.0F - share.x - share.y, share);
    const float charted = float(metal::length_squared(across[0]) * metal::length_squared(across[1]) * metal::length_squared(across[2]) > 0.0F);
    const float3 local = points * weight;
    const auto reach = [&](const float3 point) { return metal::length(axes * point + float3(shape.frame.origin)); };
    return {
        .plane =
            {axes * (across * (charted * weight)), axes * (down * (charted * weight)), shape.outward * safe_normalize(metal::cross(axes * (points[1] - points[0]), axes * (points[2] - points[0])))},
        .point = axes * local + float3(shape.frame.origin),
        .local = local,
        .place = triangle_place(part, primitive, share),
        .extent = metal::max3(reach(points[0]), reach(points[1]), reach(points[2])),
    };
}

// --- [STRANDS]

static inline auto strand_patch(const device material_shape_instance& shape, const device material_part& part, const uint segment, const float share, const float3 hit) -> Patch {
    const device material_strand_point* const control = part.points + part.indices[segment];
    const auto along = [&](const auto of) { return metal::catmull_rom(share, of(control[0]), of(control[1]), of(control[2]), of(control[3])); };
    const auto position = [](const device material_strand_point& at) { return float3(at.position); };
    const float3 leaning = metal::catmull_rom_derivative(share, position(control[0]), position(control[1]), position(control[2]), position(control[3]));
    const float3 axis = safe_normalize(shape.frame.turned(leaning));
    const float3 local = along(position);
    const float3 center = shape.frame.placed(local);
    const float radius = along([](const device material_strand_point& at) { return at.radius; });
    const float3 radial = hit - center;
    const float along_side = float(share > 0.0F && share < 1.0F);
    const metal::float3x3 frame = shading::basis(radial - along_side * metal::dot(radial, axis) * axis, axis);
    return {
        .plane = {frame[0], -frame[1], frame[2]},
        .point = center + radius * frame[2],
        .local = local,
        .place = along([](const device material_strand_point& at) { return float2(at.place); }),
        .extent = metal::length(center) + radius,
        .radius = radius,
    };
}

// --- [PLANES]

static inline auto plane_hit(const device material_shape_instance& shape, const Ray ray) -> Hit {
    const float3 outward = transform(shape.frame.axes)[2];
    const float reach = safe_div(metal::dot(float3(shape.frame.origin) - ray.origin, outward), metal::dot(ray.direction, outward), -1.0F);
    return {.distance = reach > 0.0F ? reach : INFINITY, .part = shape.first};
}

static inline auto plane_patch(const device material_shape_instance& shape, const material_relief relief, const float3 point) -> Patch {
    const metal::float3x3 axes = transform(shape.frame.axes);
    const float3 local = (point - float3(shape.frame.origin)) * axes;
    return {
        .plane = {axes[0], -axes[1], axes[2]},
        .point = point,
        .local = local,
        .place = float2(relief.origin) + float2(local.x, -local.y) + 0.5F * float2(relief.size),
        .extent = metal::length(point),
    };
}

#endif
