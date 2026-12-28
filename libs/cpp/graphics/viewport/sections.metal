#include <metal_stdlib>

#include "graphics/shading/camera.h"
#include "graphics/shading/geometry.h"
#include "graphics/shading/primitives.h"
#include "graphics/viewport/sections.h"
#include "graphics/viewport/view.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool notched [[function_constant(viewport_section_constant_notched)]];

// --- [TYPES] ---------------------------------------------------------------------------

struct Body_corner {
    float3 world;
    float3 normal;
    bool mirrored;

    static auto of(const device viewport_body& body, const uint vertex_number) -> Body_corner {
        const float3 x(body.x);
        const float3 y(body.y);
        const float3 z(body.z);
        const metal::float3x3 facing(metal::cross(y, z), metal::cross(z, x), metal::cross(x, y));
        const bool mirrored = metal::dot(x, facing[0]) < 0.0F;
        const float3 local(body.positions[body.triangles[vertex_number]]);
        const float3 outward = body.normals != nullptr ? facing * float3(body.normals[vertex_number]) : float3(0.0F);
        return {metal::float3x3(x, y, z) * local + float3(body.origin), mirrored ? -outward : outward, mirrored};
    }
};

struct Counted_vertex {
    float4 position [[position]];
    float3 world;
    uint body [[flat]];
    bool mirrored [[flat]];
};

struct Surface_vertex {
    float4 position [[position]];
    float planes [[clip_distance]][viewport_section_most_planes];
    float3 world [[user(world)]];
    float3 normal [[user(normal)]];
    uint body [[flat, user(body)]];
    bool mirrored [[flat, user(mirrored)]];
};

struct Surface_varying {
    float4 position [[position]];
    float3 world [[user(world)]];
    float3 normal [[user(normal)]];
    uint body [[flat, user(body)]];
    bool mirrored [[flat, user(mirrored)]];
};

struct Counted_faces {
    uint4 value [[color(3)]];
};

struct Surface_planes {
    float4 position [[color(0)]];
    float4 normal [[color(1)]];
    uint2 identity [[color(2)]];
};

struct Filled_planes {
    float4 position [[color(0)]];
    float4 normal [[color(1)]];
    uint2 identity [[color(2)]];
    float depth [[depth(any)]];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto cut_body(const uint4 held, const device viewport_body* const bodies) -> uint {
    const bool filled = held.y > 0U && held.z != 0U;
    return filled && (held.x == 0U || bodies[held.y - 1U].precedence >= bodies[held.x - 1U].precedence) ? held.y : held.x;
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[vertex]] Counted_vertex viewport_section_count_vertex(
    const uint vertex_number [[vertex_id]], const uint body [[instance_id]], constant viewport_section& section [[buffer(0)]], const device viewport_body* const bodies [[buffer(1)]]) {
    const Body_corner corner = Body_corner::of(bodies[body], vertex_number);
    const float4 clip = viewport::View::from(section.camera).projection * float4(corner.world, 1.0F);
    return {float4(clip.xy, 0.5F * clip.w, clip.w), corner.world, body, corner.mirrored};
}

[[fragment]] Counted_faces viewport_section_count(const Counted_vertex in [[stage_in]],
    const bool clockwise [[front_facing]],
    const uint4 held [[color(3)]],
    constant viewport_section& section [[buffer(0)]],
    const device viewport_body* const bodies [[buffer(1)]]) {
    const viewport::Opening opening = viewport::opening(section, viewport::View::from(section.camera).ray(in.position.xy), notched);
    const bool behind = opening.found() && viewport::beyond(section.planes[opening.plane], in.world) < -section.tolerance;
    const uint own = in.body + 1U;
    const uint change = clockwise != in.mirrored ? 1U : ~0U;
    const bool counted = behind && (bodies[in.body].closed != 0U || section.open != 0U);
    return {!counted ? held : held.y == own ? uint4(held.x, own, held.z + change, 0U) : uint4(cut_body(held, bodies), own, change, 0U)};
}

[[fragment]] Filled_planes viewport_section_fill(
    const float4 pixel [[position]], const uint4 held [[color(3)]], constant viewport_section& section [[buffer(0)]], const device viewport_body* const bodies [[buffer(1)]]) {
    const viewport::View view = viewport::View::from(section.camera);
    const uint opened = cut_body(held, bodies);
    const auto filled = [&]() -> Filled_planes {
        const shading::Ray_segment ray = view.ray(pixel.xy);
        const viewport::Opening opening = viewport::opening(section, ray, notched);
        const float3 point = ray.origin + opening.distance * ray.direction;
        const float4 clip = view.projection * float4(point, 1.0F);
        const device viewport_body& body = bodies[opened - 1U];
        const viewport_plane plane = section.planes[opening.plane];
        return {float4(point, 1.0F), float4(plane.normal(), 0.0F), viewport_identity_packed({body.object, body.cut_material, opening.plane + 1U}), clip.z / clip.w};
    };
    return opened > 0U ? filled() : Filled_planes{float4(0.0F), float4(0.0F), uint2(0U), section.camera.depth.empty};
}

[[vertex]] Surface_vertex viewport_surface_vertex(
    const uint vertex_number [[vertex_id]], const uint body [[instance_id]], constant viewport_section& section [[buffer(0)]], const device viewport_body* const bodies [[buffer(1)]]) {
    const Body_corner corner = Body_corner::of(bodies[body], vertex_number);
    const auto clearance = [&](const uint index) { return !notched && index < section.count ? -viewport::beyond(section.planes[index], corner.world) - section.tolerance : 1.0F; };
    return {
        viewport::View::from(section.camera).projection * float4(corner.world, 1.0F),
        {clearance(0U), clearance(1U), clearance(2U), clearance(3U), clearance(4U), clearance(5U), clearance(6U), clearance(7U)},
        corner.world,
        corner.normal,
        body,
        corner.mirrored
    };
}

[[fragment]] Surface_planes viewport_surface_fragment(const Surface_varying in [[stage_in]],
    const uint triangle [[primitive_id]],
    const bool clockwise [[front_facing]],
    constant viewport_section& section [[buffer(0)]],
    const device viewport_body* const bodies [[buffer(1)]]) {
    const auto removed = [&] {
        return fold(Steps<viewport_section_most_planes>(section.count), section.count > 0U, [&](const uint index, const bool held) {
            return held && viewport::beyond(section.planes[index], in.world) > -section.tolerance;
        });
    };
    const device viewport_body& body = bodies[in.body];
    const float3 eye = -viewport::View::from(section.camera).ray(in.position.xy).direction;
    const float3 facet = safe_normalize(metal::cross(metal::dfdx(in.world), metal::dfdy(in.world)));
    const float3 toward = metal::faceforward(-facet, eye, facet);
    const float3 smooth = safe_normalize(in.normal);
    const float3 normal = metal::any(smooth != 0.0F) ? smooth : clockwise != in.mirrored ? -toward : toward;
    const uint slot = body.slots != nullptr ? body.slots[triangle] : 0U;
    const uint material = body.materials != nullptr ? body.materials[slot] : body.material + slot;
    notched&& removed() ? metal::discard_fragment() : void();
    return {float4(in.world, 1.0F), float4(normal, 0.0F), viewport_identity_packed({body.object + (body.parts != nullptr ? body.parts[triangle] : 0U), material, 0U})};
}
