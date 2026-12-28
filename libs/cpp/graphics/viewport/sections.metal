#include <metal_stdlib>

#include "bodies.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "sections.h"
#include "view.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool notched [[function_constant(viewport_section_constant_notched)]];
constant bool colored [[function_constant(viewport_section_constant_colored)]];
constant bool writes_color = is_function_constant_defined(colored) && colored;

constexpr constant uint section_ways = viewport_section_curve_vertices / 3U;
constexpr constant float4 out_of_sight(2.0F, 2.0F, 2.0F, 1.0F);

// --- [TYPES] ---------------------------------------------------------------------------

struct Counted_vertex {
    float4 position [[position]];
    float3 world;
    uint body [[flat]];
};

struct Curve_vertex {
    float4 position [[position]];
    uint body [[flat]];
    uint plane [[flat]];
    uint way [[flat]];
};

struct Surface_vertex {
    float4 position [[position]];
    float planes [[clip_distance]][viewport_section_most_planes];
    float3 world [[user(world)]];
    float3 normal [[user(normal)]];
    float4 color [[user(color)]];
    uint body [[flat, user(body)]];
};

struct Surface_varying {
    float4 position [[position]];
    float3 world [[user(world)]];
    float3 normal [[user(normal)]];
    float4 color [[user(color)]];
    uint body [[flat, user(body)]];
};

struct Section_count {
    uint4 value [[color(3)]];
};

struct Surface_planes {
    float4 position [[color(0)]];
    float4 normal [[color(1)]];
    uint2 identity [[color(2)]];
    float4 color [[color(4), function_constant(writes_color)]];
};

struct Filled_planes {
    float4 position [[color(0)]];
    float4 normal [[color(1)]];
    uint2 identity [[color(2)]];
    float4 color [[color(4), function_constant(writes_color)]];
    float depth [[depth(any)]];
};

struct Section_curve {
    float3 start;
    float3 end;
    bool found;

    static auto of(const metal::float3x3 corners, const float3 heights) -> Section_curve {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
        const bool3 above = heights > 0.0F;
        const bool3 falling = above && !above.yzx;
        const bool3 rising = !above && above.yzx;
        const auto crossing = [&](const bool3 edges, const bool falls) {
            const uint side = edges.x ? 0U : edges.y ? 1U : 2U;
            const uint far = (side + 1U) % 3U;
            const uint high = falls ? side : far;
            const uint low = falls ? far : side;
            return corners[high] + (corners[low] - corners[high]) * (heights[high] / (heights[high] - heights[low]));
        };
        return {crossing(falling, true), crossing(rising, false), metal::any(falling)};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto opened_plane(constant viewport_section& section, const Ray ray) -> uint {
    struct Kept {
        float opened;
        float closed;
        uint plane;
        bool possible;
    };

    const float sense = notched ? -1.0F : 1.0F;
    const Kept kept = fold(Steps<viewport_section_most_planes>(section.count), Kept{-INFINITY, INFINITY, 0U, true}, [&](const uint index, const Kept held) {
        const viewport_plane plane = section.planes[index];
        const float along = metal::dot(plane.normal(), ray.direction);
        const float outside = viewport::beyond(plane, ray.origin);
        const float reach = sense * (-outside / along);
        const bool opens = along < 0.0F && reach > held.opened;
        return Kept{
            opens ? reach : held.opened, along > 0.0F ? metal::min(held.closed, reach) : held.closed, opens ? index : held.plane, held.possible && (along != 0.0F || (outside > 0.0F) == notched)
        };
    });
    const float distance = sense * kept.opened;
    return kept.possible && kept.opened < kept.closed && distance > 0.0F && metal::isfinite(distance) ? kept.plane + 1U : 0U;
}

static inline auto filling_body(const uint4 held, const device viewport_body* const bodies) -> uint {
    const auto shows = [&] {
        const bool4 wound = as_type<uchar4>(held.z) != uchar4(0);
        const device viewport_body& body = bodies[held.y - 1U];
        return wound.x && (body.fill != viewport_fill_enclosed || metal::all(wound)) && (held.x == 0U || body.precedence >= bodies[held.x - 1U].precedence);
    };
    return held.y > 0U && shows() ? held.y : held.x;
}

static inline auto counted(const uint4 held, const uint body, const uint way, const bool clockwise, const device viewport_body* const bodies) -> uint4 {
    const uint own = body + 1U;
    const bool same = held.y == own;
    const uchar4 turn = metal::select(uchar4(0), uchar4(clockwise ? 1U : UCHAR_MAX), uint4(way) == uint4(0U, 1U, 2U, 3U));
    return uint4(same ? held.x : filling_body(held, bodies), own, as_type<uint>(uchar4(as_type<uchar4>(same ? held.z : 0U) + turn)), held.w);
}

static inline auto shown_body(const device uint* const shown, const uint instance) -> uint { return shown != nullptr ? shown[instance] : instance; }

static inline auto unclipped(const viewport::View view, const float4 place) -> float4 {
    const float4 clip = view.projection * place;
    return float4(clip.xy, 0.5F * clip.w, clip.w);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [CUTS]

[[fragment]] Section_count viewport_section_open(const float4 pixel [[position]], constant viewport_section& section [[buffer(0)]]) {
    return {uint4(0U, 0U, 0U, opened_plane(section, viewport::View::from(section.camera).ray(pixel.xy)))};
}

[[vertex]] Counted_vertex viewport_section_count_vertex(const uint vertex_number [[vertex_id]],
    const uint instance [[instance_id]],
    constant viewport_section& section [[buffer(0)]],
    const device viewport_body* const bodies [[buffer(1)]],
    const device uint* const shown [[buffer(2)]]) {
    const uint number = shown_body(shown, instance);
    const device viewport_body& body = bodies[number];
    const auto placed = [&] {
        const float3 world = viewport::Placement::of(body).point(float3(body.positions[body.triangles[vertex_number]]));
        return Counted_vertex{unclipped(viewport::View::from(section.camera), float4(world, 1.0F)), world, number};
    };
    return body.fill == viewport_fill_solid && viewport::draws(body, vertex_number / 3U) ? placed() : Counted_vertex{out_of_sight, float3(0.0F), number};
}

[[fragment]] Section_count viewport_section_count(const Counted_vertex in [[stage_in]],
    const bool clockwise [[front_facing]],
    const uint4 held [[color(3)]],
    constant viewport_section& section [[buffer(0)]],
    const device viewport_body* const bodies [[buffer(1)]]) {
    const bool behind = held.w > 0U && viewport::beyond(section.planes[held.w - 1U], in.world) < -section.tolerance;
    return {behind ? counted(held, in.body, 0U, clockwise, bodies) : held};
}

[[vertex]] Curve_vertex viewport_section_curve_vertex(const uint vertex_number [[vertex_id]],
    const uint instance [[instance_id]],
    constant viewport_section& section [[buffer(0)]],
    const device viewport_body* const bodies [[buffer(1)]],
    const device uint* const shown [[buffer(2)]]) {
    const uint number = shown_body(shown, instance / section.count);
    const uint index = instance % section.count;
    const uint triangle = vertex_number / viewport_section_curve_vertices;
    const uint way = vertex_number / 3U % section_ways;
    const uint corner = vertex_number % 3U;
    const device viewport_body& body = bodies[number];
    const viewport_plane plane = section.planes[index];
    const auto placed = [&] {
        const viewport::Placement placement = viewport::Placement::of(body);
        const auto point = [&](const uint at) { return placement.point(float3(body.positions[body.triangles[3U * triangle + at]])); };
        const metal::float3x3 corners(point(0U), point(1U), point(2U));
        const auto height = [&](const uint at) { return viewport::beyond(plane, corners[at]) + section.tolerance; };
        const Section_curve curve = Section_curve::of(corners, float3(height(0U), height(1U), height(2U)));
        const float3 away = (way % 2U == 0U ? -1.0F : 1.0F) * (way < 2U ? float3(plane.up) : float3(plane.across));
        const float4 place = corner == 0U ? float4(away, 0.0F) : float4(corner == 1U ? curve.start : curve.end, 1.0F);
        return curve.found ? unclipped(viewport::View::from(section.camera), place) : out_of_sight;
    };
    const uint ways = body.fill == viewport_fill_enclosed ? section_ways : uint(body.fill == viewport_fill_below);
    return {way < ways && viewport::draws(body, triangle) ? placed() : out_of_sight, number, index, way};
}

[[fragment]] Section_count viewport_section_curve(
    const Curve_vertex in [[stage_in]], const bool clockwise [[front_facing]], const uint4 held [[color(3)]], const device viewport_body* const bodies [[buffer(1)]]) {
    return {held.w == in.plane + 1U ? counted(held, in.body, in.way, clockwise, bodies) : held};
}

[[fragment]] Filled_planes viewport_section_fill(
    const float4 pixel [[position]], const uint4 held [[color(3)]], constant viewport_section& section [[buffer(0)]], const device viewport_body* const bodies [[buffer(1)]]) {
    const uint filling = filling_body(held, bodies);
    const auto filled = [&]() -> Filled_planes {
        const viewport::View view = viewport::View::from(section.camera);
        const viewport_plane plane = section.planes[held.w - 1U];
        const Ray ray = view.ray(pixel.xy);
        const float3 point = ray.origin + plane.hit(ray) * ray.direction;
        const float4 clip = view.projection * float4(point, 1.0F);
        const device viewport_body& body = bodies[filling - 1U];
        return {float4(point, 1.0F), float4(plane.normal(), 0.0F), viewport_identity_packed({body.object, body.cut_material, held.w}), float4(1.0F), clip.z / clip.w};
    };
    return filling > 0U ? filled() : Filled_planes{float4(0.0F), float4(0.0F), uint2(0U), float4(0.0F), section.camera.depth.empty};
}

// --- [SURFACES]

[[vertex]] Surface_vertex viewport_surface_vertex(const uint vertex_number [[vertex_id]],
    const uint instance [[instance_id]],
    constant viewport_section& section [[buffer(0)]],
    const device viewport_body* const bodies [[buffer(1)]],
    const device uint* const shown [[buffer(2)]]) {
    const uint number = shown_body(shown, instance);
    const device viewport_body& body = bodies[number];
    const auto placed = [&]() -> Surface_vertex {
        const viewport::Placement placement = viewport::Placement::of(body);
        const float3 world = placement.point(float3(body.positions[body.triangles[vertex_number]]));
        const auto clearance = [&](const uint index) { return !notched && index < section.count ? -viewport::beyond(section.planes[index], world) - section.tolerance : 1.0F; };
        return {
            viewport::View::from(section.camera).projection * float4(world, 1.0F),
            {clearance(0U), clearance(1U), clearance(2U), clearance(3U), clearance(4U), clearance(5U), clearance(6U), clearance(7U)},
            world,
            safe_normalize(placement.facing * viewport::corner_normal(body, vertex_number)),
            viewport::corner_color(body, vertex_number),
            number
        };
    };
    return viewport::draws(body, vertex_number / 3U) ? placed() : Surface_vertex{out_of_sight, {}, float3(0.0F), float3(0.0F), float4(0.0F), number};
}

[[fragment]] Surface_planes viewport_surface_fragment(const Surface_varying in [[stage_in]],
    const uint triangle [[primitive_id]],
    const bool clockwise [[front_facing]],
    constant viewport_section& section [[buffer(0)]],
    const device viewport_body* const bodies [[buffer(1)]]) {
    const bool removed = notched && viewport::taken(section, in.world, notched);
    removed ? metal::discard_fragment() : void();
    return {float4(in.world, 1.0F), float4((clockwise ? -1.0F : 1.0F) * safe_normalize(in.normal), 0.0F), viewport_identity_packed(viewport::identity_of(bodies[in.body], triangle)), in.color};
}
