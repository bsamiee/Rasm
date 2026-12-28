#include <metal_stdlib>

#include "graphics/shading/camera.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "model.h"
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
    uint body [[flat, user(body)]];
};

struct Surface_varying {
    float4 position [[position]];
    uint body [[flat, user(body)]];
};

struct Shown_point {
    float3 world;
    float3 normal;
    float4 color;
    viewport_identity identity;
    bool mirrored;

    [[gnu::always_inline]] static auto of(const device viewport_body& body, const uint triangle, const float3 weights) -> Shown_point {
        const viewport::Placement placement = viewport::Placement::of(body);
        const uint first = 3U * triangle;
        const auto mixed = [&](const auto value) { return weights.x * value(first) + weights.y * value(first + 1U) + weights.z * value(first + 2U); };
        return {
            placement.point(mixed([&](const uint corner) { return body.corner(corner); })),
            safe_normalize(mixed([&](const uint corner) { return safe_normalize(placement.facing * body.normal(corner)); })),
            mixed([&](const uint corner) { return body.color(corner); }),
            body.identity(triangle),
            placement.mirrored
        };
    }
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

struct Scene_depth {
    float value [[depth(any)]];
};

// --- [LAYERS]

struct Layer {
    half4 color;
    float reach;

    auto depth() const -> float { return metal::abs(reach); }

    auto found() const -> bool { return reach != 0.0F; }
};

struct Held_layers {
    uint4 nearer [[color(1)]];
    uint4 farther [[color(2)]];
    float4 reaches [[color(3)]];
    float4 mixed [[color(4)]];
    float density [[color(5)]];

    auto at(const uint place) const -> Layer {
        const uint4 pair = place < 2U ? nearer : farther;
        return {as_type<half4>(place % 2U == 0U ? pair.xy : pair.zw), reaches[place]};
    }

    auto with_layer(const Layer layer, constant viewport_layers& layers) const -> Held_layers {
        constexpr float densest = 16.0F;
        const uint ordered = metal::min(layers.ordered, uint(viewport_most_layers));
        const uint4 places(0U, 1U, 2U, 3U);
        const uint rank = uint(metal::dot(float4(reaches != 0.0F && metal::abs(reaches) <= layer.depth() && places < ordered), float4(1.0F)));
        const auto placed = [&](const uint place) { return place >= ordered || place < rank ? at(place) : place == rank ? layer : at(place - 1U); };
        const Layer first = placed(0U);
        const Layer second = placed(1U);
        const Layer third = placed(2U);
        const Layer fourth = placed(3U);
        const Layer spare = rank < ordered ? at(ordered - 1U) : layer;
        const float taken = spare.found() ? metal::min(-log1p(-float(spare.color.a)), densest) : 0.0F;
        const float weight = taken / (1.0F + layers.falloff * spare.depth());
        return {
            uint4(as_type<uint2>(first.color), as_type<uint2>(second.color)),
            uint4(as_type<uint2>(third.color), as_type<uint2>(fourth.color)),
            float4(first.reach, second.reach, third.reach, fourth.reach),
            mixed + weight * float4(float3(spare.color.rgb), 1.0F),
            density + taken
        };
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto opened_plane(constant viewport_cut& cut, const Ray ray) -> uint {
    const viewport::Span span = viewport::Span::within(cut, ray.origin, ray.direction, {0.0F, INFINITY});
    return span.first >= span.last ? 0U : cut.notched != 0U ? span.closing : span.opening;
}

static inline auto removed(constant viewport_section& section, const float3 point) -> bool { return notched && !viewport::kept(section.cut, point, section.tolerance); }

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

// --- [WHOLE_PICTURE]

[[vertex]] float4 viewport_fullscreen_vertex(const uint vertex_number [[vertex_id]]) {
    const float2 corner = float2(float((vertex_number << 1U) & 2U), float(vertex_number & 2U));
    return float4(corner * 2.0F - 1.0F, 0.0F, 1.0F);
}

[[fragment]] Scene_depth viewport_scene_depth(
    const float4 pixel [[position]], const constant shading_camera_view& camera [[buffer(0)]], const metal::texture2d<float, metal::access::read> positions [[texture(0)]]) {
    const float4 stored = positions.read(uint2(pixel.xy));
    const shading_camera_view view = camera;
    const float meters = camera_pixel(view, float4(stored.xyz, 1.0F)).depth;
    const bool ahead = meters > 0.0F || view.camera.lens.kind == shading_camera_projection_orthographic;
    return {stored.w > 0.0F && ahead && metal::isfinite(meters) ? metal::saturate(view.depth.stored(meters)) : view.depth.empty};
}

// --- [CUTS]

[[fragment]] Section_count viewport_section_open(const float4 pixel [[position]], constant viewport_section& section [[buffer(0)]]) {
    return {uint4(0U, 0U, 0U, opened_plane(section.cut, viewport::View::from(section.camera).ray(pixel.xy)))};
}

[[vertex]] Counted_vertex viewport_section_count_vertex(const uint vertex_number [[vertex_id]],
    const uint instance [[instance_id]],
    constant viewport_section& section [[buffer(0)]],
    const device viewport_body* const bodies [[buffer(1)]],
    const device uint* const shown [[buffer(2)]]) {
    const uint number = shown_body(shown, instance);
    const device viewport_body& body = bodies[number];
    const auto placed = [&] {
        const float3 world = viewport::Placement::of(body).point(body.corner(vertex_number));
        return Counted_vertex{unclipped(viewport::View::from(section.camera), float4(world, 1.0F)), world, number};
    };
    return body.fill == viewport_fill_solid && body.draws(vertex_number / 3U) ? placed() : Counted_vertex{out_of_sight, float3(0.0F), number};
}

[[fragment]] Section_count viewport_section_count(const Counted_vertex in [[stage_in]],
    const bool clockwise [[front_facing]],
    const uint4 held [[color(3)]],
    constant viewport_section& section [[buffer(0)]],
    const device viewport_body* const bodies [[buffer(1)]]) {
    const bool behind = held.w > 0U && viewport_plane(section.cut.planes[held.w - 1U]).beyond(in.world) < -section.tolerance;
    return {behind ? counted(held, in.body, 0U, clockwise, bodies) : held};
}

[[vertex]] Curve_vertex viewport_section_curve_vertex(const uint vertex_number [[vertex_id]],
    const uint instance [[instance_id]],
    constant viewport_section& section [[buffer(0)]],
    const device viewport_body* const bodies [[buffer(1)]],
    const device uint* const shown [[buffer(2)]]) {
    const uint number = shown_body(shown, instance / section.cut.count);
    const uint index = instance % section.cut.count;
    const uint triangle = vertex_number / viewport_section_curve_vertices;
    const uint way = vertex_number / 3U % section_ways;
    const uint corner = vertex_number % 3U;
    const device viewport_body& body = bodies[number];
    const viewport_plane plane = section.cut.planes[index];
    const auto placed = [&] {
        const viewport::Placement placement = viewport::Placement::of(body);
        const auto point = [&](const uint at) { return placement.point(body.corner(3U * triangle + at)); };
        const metal::float3x3 corners(point(0U), point(1U), point(2U));
        const float3 heights = float3(plane.beyond(corners[0]), plane.beyond(corners[1]), plane.beyond(corners[2])) + section.tolerance;
        const bool3 above = heights > 0.0F;
        const viewport::Crossing curve = viewport::Crossing::of(corners, heights, above);
        const float3 away = (way % 2U == 0U ? -1.0F : 1.0F) * (way < 2U ? float3(plane.up) : float3(plane.across));
        const float4 place = corner == 0U ? float4(away, 0.0F) : float4(corner == 1U ? curve.start : curve.end, 1.0F);
        return metal::any(above) && !metal::all(above) ? unclipped(viewport::View::from(section.camera), place) : out_of_sight;
    };
    const uint ways = body.fill == viewport_fill_enclosed ? section_ways : uint(body.fill == viewport_fill_below);
    return {way < ways && body.draws(triangle) ? placed() : out_of_sight, number, index, way};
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
        const viewport_plane plane = section.cut.planes[held.w - 1U];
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
        const float3 world = viewport::Placement::of(body).point(body.corner(vertex_number));
        const auto clearance = [&](const uint index) { return !notched && index < section.cut.count ? -viewport_plane(section.cut.planes[index]).beyond(world) - section.tolerance : 1.0F; };
        return {
            viewport::View::from(section.camera).projection * float4(world, 1.0F),
            {clearance(0U), clearance(1U), clearance(2U), clearance(3U), clearance(4U), clearance(5U), clearance(6U), clearance(7U)},
            number
        };
    };
    return body.draws(vertex_number / 3U) ? placed() : Surface_vertex{out_of_sight, {}, number};
}

[[fragment]] Surface_planes viewport_surface_fragment(const Surface_varying in [[stage_in]],
    const uint triangle [[primitive_id]],
    const float3 weights [[barycentric_coord]],
    const bool clockwise [[front_facing]],
    constant viewport_section& section [[buffer(0)]],
    const device viewport_body* const bodies [[buffer(1)]]) {
    const Shown_point point = Shown_point::of(bodies[in.body], triangle, weights);
    removed(section, point.world) ? metal::discard_fragment() : void();
    return {float4(point.world, 1.0F), float4(clockwise ? -point.normal : point.normal, 0.0F), viewport_identity_packed(point.identity), point.color};
}

// --- [LAYERS]

[[fragment]] Held_layers viewport_layers_gather(const Surface_varying in [[stage_in]],
    const uint triangle [[primitive_id]],
    const float3 weights [[barycentric_coord]],
    const bool clockwise [[front_facing]],
    const Held_layers held,
    constant viewport_section& section [[buffer(0)]],
    const device viewport_body* const bodies [[buffer(1)]],
    constant viewport_layers& layers [[buffer(2)]],
    const device packed_float4* const colors [[buffer(3)]],
    const metal::texture2d<float, metal::access::read> scene [[texture(0)]],
    const metal::texture2d<float, metal::access::read> nearest [[texture(1)]]) {
    const viewport::View view = viewport::View::from(section.camera);
    const Ray ray = view.ray(in.position.xy);
    const Shown_point point = Shown_point::of(bodies[in.body], triangle, weights);
    const float4 color = float4(layers.tint) * point.color * (point.identity.material < layers.colors ? float4(colors[point.identity.material]) : float4(1.0F));
    const float edge = metal::powr(1.0F - metal::saturate(metal::abs(metal::dot(point.normal, ray.direction))), metal::max(layers.rim, FLT_MIN));
    const uint2 pixel = uint2(in.position.xy);
    const float shown = !metal::is_null_texture(nearest) ? nearest.read(pixel).r : metal::is_null_texture(scene) ? INFINITY : view.depth(scene.read(pixel).r);
    const float behind = view.distance(point.world) * (1.0F - layers.bias) - shown;
    const float unseen = layers.hidden * (metal::isfinite(layers.fade) ? metal::saturate(1.0F - behind / layers.fade) : 1.0F);
    const float kept = (point.identity.object - layers.focus < layers.focused ? 1.0F : layers.others) * (behind > 0.0F ? unseen : 1.0F);
    const float opacity = metal::saturate(color.a * metal::mix(layers.facing, 1.0F, edge) * kept);
    const bool outside = clockwise == point.mirrored;
    const float reach = metal::max(metal::dot(point.world - ray.origin, ray.direction), FLT_MIN);
    const Layer layer{half4(float4(color.rgb, opacity)), outside ? reach : -reach};
    return opacity > 0.0F && !removed(section, point.world) ? held.with_layer(layer, layers) : held;
}

[[fragment]] float4 viewport_layers_resolve(const float4 behind [[color(0)]], const Held_layers held, constant viewport_layers& layers [[buffer(2)]]) {
    const float3 mixed = held.mixed.w > 0.0F ? held.mixed.rgb / held.mixed.w : float3(0.0F);
    const float4 rest = premultiply(float4(mixed, -expm1(-held.density) * layers.rest));
    return fold(Steps<viewport_most_layers>(), source_over(behind, rest), [&](const uint index, const float4 through) {
        const uint place = viewport_most_layers - 1U - index;
        const Layer layer = held.at(place);
        const float next = place + 1U < viewport_most_layers ? held.at(place + 1U).depth() : 0.0F;
        const float thickness = layer.reach > 0.0F ? metal::max(next - layer.depth(), 0.0F) : 0.0F;
        const auto stained = [&] { return through.rgb * metal::exp(metal::log(metal::clamp(float3(layer.color.rgb), 0x1p-16F, 1.0F)) * metal::min(thickness / layers.stain, FLT_MAX)); };
        return layer.found() ? source_over(float4(thickness > 0.0F ? stained() : through.rgb, through.a), premultiply(float4(layer.color))) : through;
    });
}

// --- [LENSES]

[[fragment]] float4 viewport_face_seen(
    const float4 pixel [[position]], constant shading_camera_view& lens [[buffer(0)]], constant shading_camera_view& face [[buffer(1)]], const metal::texture2d<float> picture [[texture(0)]]) {
    constexpr float reach = 1.0001F;
    constexpr float same_size = 1.01F;
    const metal::float4x4 from = transform(lens.camera.view_to_world);
    const metal::float4x4 onto = transform(face.camera.view_to_world);
    const float3 sight = direction(lens.camera.lens, pixel.xy);
    const float3 ahead = (from * float4(sight, 0.0F)).xyz * metal::float3x3(onto[0].xyz, onto[1].xyz, onto[2].xyz);
    const float2 at = image_point(face.camera.lens, ahead);
    const metal::float2x2 steps(metal::dfdx(at), metal::dfdy(at));
    const bool owned = present(sight) && ahead.z < 0.0F && metal::all(metal::abs(ahead.xy) <= -reach * ahead.z);
    const auto shown = [&] { return footprint_axes(steps).x > same_size ? anisotropic(picture, at, steps, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp) : bilinear(picture, at); };
    owned ? void() : metal::discard_fragment();
    return owned ? shown() : float4(0.0F);
}
