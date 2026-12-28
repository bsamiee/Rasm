#include <metal_curves>
#include <metal_raytracing>
#include <metal_stdlib>

#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/surfaces/fiber.h"
#include "graphics/shading/surfaces/flakes.h"
#include "graphics/shading/surfaces/layers.h"
#include "graphics/shading/surfaces/lit_surface.h"
#include "graphics/shading/surfaces/lobes.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/textures.h"
#include "graphics/viewport/view.h"
#include "lit_texel.h"
#include "scene_records.h"
#include "texel.h"

namespace {

using shading::Base;
using shading::basis;
using shading::cap_direction;
using shading::cone_sample;
using shading::diffusion_of;
using shading::Environment;
using shading::Fiber;
using shading::Flakes;
using shading::Glints;
using shading::Lamps;
using shading::layered;
using shading::Light_sample;
using shading::Lit_surface;
using shading::Masked_room;
using shading::Masks;
using shading::Medium;
using shading::Microfacets;
using shading::Mirror_lobe;
using shading::octahedral_direction;
using shading::octahedral_wrapped;
using shading::Passage;
using shading::Received;
using shading::sample_position;
using shading::Sampled;
using shading::Scattered;
using shading::Seen_lamp;
using shading::Seen_light;
using shading::slab_of;
using shading::studio_radiance;
using shading::Substance;
using shading::surface_delta;
using shading::Surroundings;
using shading::Tangent_plane;
using shading::wavelength_bundle;
using shading::wavelength_lanes;

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint shaded_rows = __builtin_offsetof(material_texel, pores) / sizeof(float4);
constexpr constant uint covariance_row = material_property_slope_covariance / 4U;
constexpr constant uint opacity_row = material_property_geometry_opacity / 4U;
constexpr constant uint opacity_lane = material_property_geometry_opacity % 4U;
constexpr constant uint certain_bounces = 3U;
constexpr constant uint clear_panes = 8U;
constexpr constant float shortest_step = 0x1p-18F;
constexpr constant uint map_taps = 4U;
constexpr constant float map_reach = 2.0F;

auto has_state(const material_path& path, const material_path_state state) -> bool { return (path.state & state) != 0U; }

}

// --- [TYPES] ---------------------------------------------------------------------------

struct Shadow_payload {
    float3 passed;
    float exterior_ior;
};

namespace {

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
    Tangent_plane plane;
    float3 point;
    float3 local;
    float2 place;
    float extent;
    float radius = 0.0F;
};

struct Seen_texel {
    material_texel texel;
    float2 place;
};

struct Formed_rows {
    metal::texture2d_array<float, metal::access::read> rows;
    metal::texture2d<uint, metal::access::read> parts;
    ulong held;

    auto shows(const uint2 pixel, const uint part) const -> bool { return held != 0UL && parts.read(pixel).x == part; }

    auto texel(const device material_part& part, const uint2 pixel) const -> material_texel {
        return [&]<uint... Row>(metal::integer_sequence<uint, Row...>) {
            const auto row = [&](const uint at) {
                return (held >> at & 1UL) != 0UL ? rows.read(pixel, material_row_slice(held, at)) : reinterpret_cast<const device float4*>(&part.uniform_texel)[at];
            };
            const metal::array<float4, material_texel_rows> found{{row(Row)...}};
            return reinterpret_cast<const thread material_texel&>(found);
        }(metal::make_integer_sequence<uint, material_texel_rows>{});
    }
};

struct Shading_point {
    Lit_surface texel;
    Patch patch;

    auto is_strand() const -> bool { return patch.radius > 0.0F; }

    auto agrees(const float3 direction) const -> bool { return is_strand() || texel.agrees(direction); }

    auto is_back_side(const float3 direction) const -> bool { return !is_strand() && metal::dot(direction, texel.outward) < 0.0F; }

    auto is_straight_transmission(const float3 direction) const -> bool { return texel.is_clear_pane() && is_back_side(direction); }

    auto lifted(const float3 direction) const -> float3 {
        const float3 across = direction - metal::dot(direction, patch.plane.across) * patch.plane.across;
        const float chord = metal::max(-2.0F * safe_div(metal::dot(across, texel.outward), metal::length_squared(across)), 0.0F) * float(is_strand());
        const float3 outward = texel.outward + chord * across;
        return shading::lifted(patch.point + chord * patch.radius * direction, metal::copysign(1.0F, metal::dot(direction, outward)) * outward, shortest_step * patch.extent);
    }

    auto surrounded(const material_path path, const float3 direction, const bool enters = false) const -> material_path {
        const bool passes = is_back_side(direction) && texel.surface.thin_wall < 0.5F;
        const bool open = !enters && (has_state(path, material_path_state_buried) || (passes && !texel.front));
        const auto crossed = [&] {
            const Base base{texel.surface, texel.frame};
            return enters ? base.flesh() : base.glass();
        };
        const auto within = [&] {
            const Medium medium = open ? Medium<>{} : crossed();
            const float asymmetry = open ? 0.0F : enters ? texel.surface.subsurface_radius.a : texel.surface.scattering.a;
            return with<&material_path::absorption, &material_path::scattering, &material_path::asymmetry>(path, medium.absorption, medium.scattering, asymmetry);
        };
        return open || enters || passes ? within() : path;
    }
};

struct Lit_sample {
    Light_sample light;
    Seen_lamp lamp;
};

struct Exciting_light {
    float3 direction;
    float3 passed;
    Seen_lamp lamp;

    template <typename Response>
    auto received(const Mirror_lobe lobe, const Response, const fluorescence body = {}) const -> Received {
        const float facing = lobe.diffuse ? M_1_PI_F * metal::max(metal::dot(lobe.axis, direction), 0.0F) : 0.0F;
        return {float3(0.0F), facing > 0.0F ? lamp.fluoresced(body, facing * passed) : float3(0.0F)};
    }
};

struct Shown_surface {
    Shading_point at;
    Hit hit;
    Hit touched;
    float3 passed;
};

struct Path_segment {
    material_path path;
    Hit hit;
};

template <typename Response>
struct Scattering_response {
    Response response;

    [[gnu::noinline]] auto scattered(const float3 light) const thread -> Scattered { return response.evaluate(light); }

    [[gnu::noinline]] auto sample(const float3 random) const thread -> Sampled {
        return response.sample(random, [&](const float3 light) { return scattered(light); });
    }
};

template <typename Response>
Scattering_response(Response) -> Scattering_response<Response>;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CAMERA]

auto pixel_footprint(const shading_camera_pose camera, const float2 pixel, const Patch patch) -> metal::float2x2 {
    const float3 outward = patch.plane.outward;
    const auto axes = patch.plane.dual_basis(outward);
    const auto met = [&](const float2 step) {
        const Ray ray = world_ray(camera, pixel + step);
        const float cosine = metal::dot(ray.direction, outward);
        const float reach = metal::dot(patch.point - ray.origin, outward) / metal::copysign(metal::max(metal::abs(cosine), Mirror_lobe::narrowest), cosine);
        return ray.origin + reach * ray.direction;
    };
    const float3 middle = met(float2(0.0F));
    return metal::float2x2((met(float2(1.0F, 0.0F)) - middle) * axes, (met(float2(0.0F, 1.0F)) - middle) * axes);
}

auto stored_depth(const shading_camera_depth coding, const float meters) -> float {
    return safe_div((coding.reciprocal != 0U ? safe_div(1.0F, meters) : meters) - coding.offset, coding.scale, coding.empty);
}

// --- [TRIANGLES]

auto triangle_corner(const device material_part& part, const uint primitive, const uint corner) -> const device material_vertex& {
    const uint at = 3U * primitive + corner;
    return part.vertices[part.indices != nullptr ? part.indices[at] : at];
}

auto triangle_place(const device material_part& part, const uint primitive, const float2 share) -> float2 {
    const auto corner = [&](const uint at) { return float2(triangle_corner(part, primitive, at).place); };
    return corner(0U) + share.x * (corner(1U) - corner(0U)) + share.y * (corner(2U) - corner(0U));
}

auto triangle_patch(const device material_shape_instance& shape, const device material_part& part, const uint primitive, const float2 share) -> Patch {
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

auto strand_patch(const device material_shape_instance& shape, const device material_part& part, const uint segment, const float share, const float3 hit) -> Patch {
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
    const metal::float3x3 frame = basis(radial - along_side * metal::dot(radial, axis) * axis, axis);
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

auto plane_hit(const device material_shape_instance& shape, const Ray ray) -> Hit {
    const float3 outward = transform(shape.frame.axes)[2];
    const float reach = safe_div(metal::dot(float3(shape.frame.origin) - ray.origin, outward), metal::dot(ray.direction, outward), -1.0F);
    return {.distance = reach > 0.0F ? reach : INFINITY, .part = shape.first};
}

auto plane_patch(const device material_shape_instance& shape, const material_relief relief, const float3 point) -> Patch {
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

// --- [ROWS]

auto row_at(const device material_part& part, const float2 place, const uint row) -> float4 {
    constexpr metal::sampler tiled(metal::filter::linear, metal::address::repeat);
    const uint slice = material_row_slice(part.varying, row);
    return (part.varying >> row & 1UL) != 0UL ? part.rows.sample(tiled, place / float2(part.extent), slice, metal::level(0.0F)) : reinterpret_cast<const device float4*>(&part.uniform_texel)[row];
}

auto filter_slope_covariance(const device material_part& part, const float2 place, const uint row, const float2 mean) -> float3 {
    constexpr metal::sampler tiled(metal::filter::linear, metal::address::repeat);
    const auto gathered = [&] {
        const uint slice = material_row_slice(part.varying, row);
        const float2 uv = place / float2(part.extent);
        const float2 t = metal::fract(uv * float2(texture_extent(part.rows)) - 0.5F);
        const float4 weight = float4(1.0F - t.x, t.xx, 1.0F - t.x) * float4(t.yy, 1.0F - t.yy);
        const float4 x = part.rows.gather(tiled, uv, slice, int2(0), metal::component::y) - mean.x;
        const float4 y = part.rows.gather(tiled, uv, slice, int2(0), metal::component::z) - mean.y;
        const float xx = metal::dot(weight, x * x);
        const float yy = metal::dot(weight, y * y);
        return float3(xx + yy, xx - yy, 2.0F * metal::dot(weight, x * y));
    };
    return (part.varying >> row & 1UL) != 0UL ? gathered() : float3(0.0F);
}

auto flakes_at(const device material_part& part, const float2 place) -> Flakes {
    const float4 fine = row_at(part, place, material_property_glint_density / 4U);
    const float4 coarse = row_at(part, place, material_property_coarse_glint_density / 4U);
    return {float2(fine.x, coarse.x), float2(fine.y, coarse.y), coarse.z};
}

template <uint... Property>
constexpr auto rows_of(const metal::integer_sequence<uint, Property...>) -> ulong {
    return (... | (1UL << (Property / 4U)));
}

constexpr constant ulong top_rows = rows_of(metal::integer_sequence<uint,
    material_property_coat,
    material_property_coat_roughness,
    material_property_coat_darkening,
    material_property_fuzz,
    material_property_fuzz_lean,
    material_property_coat_height>{});

template <uint... Row>
auto texel_at(const device material_part& part, const float2 body, const float2 top, metal::integer_sequence<uint, Row...>) -> material_texel {
    const metal::array<float4, material_texel_rows> rows{{row_at(part, (top_rows >> Row & 1UL) != 0UL ? top : body, Row)...}};
    const auto& texel = reinterpret_cast<const thread material_texel&>(rows);
    const float3 base = filter_slope_covariance(part, body, material_property_slope / 4U, texel.slope);
    const float3 coat = filter_slope_covariance(part, top, material_property_coat_slope / 4U, texel.coat_slope);
    const auto covariance = [&](const float2 place) { return row_at(part, place, material_property_slope_covariance / 4U); };
    return with<&material_texel::slope_variance, &material_texel::coat_slope_variance, &material_texel::slope_covariance, &material_texel::coat_slope_covariance>(
        texel, texel.slope_variance + base.x, texel.coat_slope_variance + coat.x, covariance(body).xy + base.yz, covariance(top).zw + coat.yz);
}

[[gnu::always_inline]] auto body_place(const device material_part& part, const Tangent_plane plane, const float3 toward, const float2 place) -> float2 {
    const auto row = [&](const float2 at, const uint property) { return row_at(part, at, property / 4U); };
    const auto value = [&](const float2 at, const uint property) { return row(at, property)[property % 4U]; };
    const float covered = part.varying != 0UL && metal::any(toward != 0.0F) ? row(place, material_property_coat).a : 0.0F;
    const auto refracted = [&] {
        const float4 top = row(place, material_property_coat_height);
        const float2 shift = covered * plane.turned(toward).shift(top.yz, toward, value(place, material_property_coat_ior));
        const auto beneath = [&](const float2 at) { return metal::fdim(top.x, value(at, material_property_height)); };
        return place + shift * beneath(place + shift * beneath(place));
    };
    const auto shown = [&] {
        return !plane.is_behind(toward)
               || shading::is_opaque(row(place, material_property_transmission).a, row(place, material_property_conductor).a, value(place, material_property_geometry_thin_walled));
    };
    return covered > 0.0F && shown() ? refracted() : place;
}

template <uint... Row>
[[gnu::always_inline]] auto texel_seen(const device material_part& part, const Tangent_plane plane, const float3 toward, const float2 place, const metal::integer_sequence<uint, Row...> rows)
    -> Seen_texel {
    const float2 body = body_place(part, plane, toward, place);
    const material_texel seen = texel_at(part, body, place, rows);
    const auto parted = [&] {
        const float4 reach = row_at(part, place, material_property_wall_depth / 4U);
        return with<&material_texel::wall, &material_texel::wall_depth, &material_texel::wall_share>(
            seen, packed_float4(row_at(part, place, material_property_wall / 4U)), reach[material_property_wall_depth % 4U], reach[material_property_wall_share % 4U]);
    };
    return {seen.surface.transmission.a * seen.surface.thickness > 0.0F ? parted() : seen, body};
}

// --- [SURFACES]

template <uint Rows = shaded_rows>
auto make_shading_point(const device material_part& part, const Patch patch, const float3 toward) -> Shading_point {
    const Seen_texel seen = texel_seen(part, patch.plane, toward, patch.place, metal::make_integer_sequence<uint, Rows>{});
    return {lit_surface(seen.texel, patch.plane, toward), with<&Patch::place>(patch, seen.place)};
}

auto pane_tint(const thread Lit_surface& at, const float3 direction, const float exterior_ior) -> float3 {
    const Substance glass = Base{at.surface, at.frame, at.base_slope_covariance}.substance(at.passage(-direction, exterior_ior));
    return glass.wall(-metal::dot(direction, at.frame[2])).transmitted;
}

auto flashing(const Flakes flakes, const shading_camera_pose camera, const float2 pixel, const thread Shading_point& met) -> Shading_point {
    const float area = metal::length(metal::cross(met.patch.plane.across, met.patch.plane.down));
    const Glints glints{met.patch.place, pixel_footprint(camera, pixel, met.patch), flakes.thinned(area)};
    return with<&Shading_point::texel>(met, with<&Lit_surface::glints>(met.texel, glints));
}

auto shown_point(const Formed_rows formed, const device material_tables& tables, const uint index, const shading_camera_pose camera, const uint2 pixel, const Patch patch, const float3 toward)
    -> Shading_point {
    const device material_part& part = tables.parts[index];
    const auto here = [&] {
        const material_texel texel = formed.texel(part, pixel);
        return flashing(flakes_of(texel), camera, sample_position(pixel), {lit_surface(texel, patch.plane, toward), patch});
    };
    const auto mapped = [&] {
        const Shading_point met = make_shading_point<covariance_row>(part, patch, toward);
        return flashing(flakes_at(part, met.patch.place), camera, sample_position(pixel), met);
    };
    return formed.shows(pixel, index) ? here() : mapped();
}

// --- [SCATTERING]

[[gnu::always_inline]] auto scattering_response(const thread Lit_surface& at, const Passage passage) {
    return Scattering_response{viewed(layered(at.surface, at.frame, at.coat_frame, at.base_slope_covariance, at.coat_slope_covariance), passage)};
}

[[gnu::always_inline]] auto scattering_response(const metal_fiber optics, const thread Shading_point& at, const Passage passage) {
    const float4 color = at.texel.surface.base;
    const auto spread = Microfacets{at.texel.base_slope_covariance}.tensor(at.texel.frame);
    const Fiber fiber{optics, Fiber::absorbing(color.rgb * color.a, optics.spread), at.patch.plane.across, at.texel.outward};
    return Scattering_response{viewed(fiber, with<&Passage::variance>(passage, passage.variance + spread))};
}

auto diffuse_exit_surface() -> metal_surface_properties { return with<&metal_surface_properties::specular>(dielectric_surface(float3(1.0F), 1.0F), float4(0.0F)); }

[[gnu::noinline]] auto glowing(const thread Lit_surface& at, const float3 toward, const float exterior_ior, const thread Exciting_light& light) -> float3 {
    return at.viewed_from(toward, exterior_ior).lit(light).radiance;
}

// --- [PATH_TRACING]

auto path_medium(const material_path path) -> Medium<> { return {float3(path.absorption), float3(path.scattering)}; }

auto peak(const float3 light) -> float {
    const float3 magnitude = metal::abs(light);
    return metal::max3(magnitude.x, magnitude.y, magnitude.z);
}

auto survival(const float3 throughput, const uint steps) -> float {
    const float share = metal::min(peak(throughput), 1.0F);
    return metal::select(share, 1.0F, share > 0.0F && steps < certain_bounces);
}

auto pixel_key(constant material_path_view& view, const uint2 pixel) -> uint { return pcg(uint4(pixel, view.frame, view.seed)).x; }

auto draws(constant material_path_view& view, const uint2 pixel) {
    const Sample_sequence sequence = sample_sequence(pixel, view.frame, view.seed);
    return [=](const uint dimension) { return float4(sequence(0U, 2U * dimension).square, sequence(0U, 2U * dimension + 1U).square); };
}

auto camera_ray(constant material_path_view& view, const uint2 pixel) -> Ray {
    const float2 spread = view.centered != 0U ? float2(0.0F) : draws(view, pixel)(0U).xy - 0.5F;
    return world_ray(view.view, sample_position(pixel) + spread);
}

struct Scene {
    constant material_path_view* view;
    const device material_tables* tables;
    constant metal_light* lights;
    metal::raytracing::instance_acceleration_structure shapes;
    metal::raytracing::intersection_function_buffer_arguments openings;

    // --- [RAYS]

    template <material_ray Kind, typename Payload>
    auto intersected(const float3 origin, const float3 direction, const float reach, thread Payload& payload) const -> Hit {
        metal::raytracing::
            intersector<metal::raytracing::triangle_data, metal::raytracing::curve_data, metal::raytracing::intersection_function_buffer, metal::raytracing::user_data, metal::raytracing::instancing>
                tracer;
        tracer.assume_geometry_type(metal::raytracing::geometry_type::triangle | metal::raytracing::geometry_type::curve);
        tracer.assume_curve_basis(metal::raytracing::curve_basis::catmull_rom);
        tracer.assume_curve_type(metal::raytracing::curve_type::round);
        tracer.accept_any_intersection(Kind == material_ray_shadow);
        tracer.set_geometry_multiplier(material_ray_kinds);
        tracer.set_base_id(Kind);
        const auto met = tracer.intersect({origin, direction, 0.0F, reach}, shapes, openings, tables, payload);
        const bool strand = met.type == metal::raytracing::intersection_type::curve;
        const auto found = [&] {
            return Hit{
                met.distance,
                met.instance_id,
                tables->instances[met.instance_id].first + met.geometry_id,
                met.primitive_id,
                strand ? float2(met.curve_parameter, 0.0F) : met.triangle_barycentric_coord,
                strand,
            };
        };
        return met.type == metal::raytracing::intersection_type::none ? Hit{} : found();
    }

    auto met(const float3 origin, const float3 direction, const float reach, const uint key) const -> Hit {
        uint draw = key;
        return intersected<material_ray_path>(origin, direction, reach, draw);
    }

    auto visible(const float3 origin, const float3 direction, const float reach) const -> float3 {
        Shadow_payload shadow{float3(1.0F), view->exterior_ior};
        const bool open = intersected<material_ray_shadow>(origin, direction, reach, shadow).missed();
        return open ? shadow.passed : float3(0.0F);
    }

    auto mirrored(const thread Shading_point& at, const float3 toward, const uint key) const -> float {
        const float3 direction = metal::reflect(toward, at.texel.frame[2]);
        return met(at.lifted(direction), direction, INFINITY, key).distance;
    }

    auto patch(const Hit hit, const float3 origin, const float3 direction) const -> Patch {
        const device material_shape_instance& shape = tables->instances[hit.instance];
        const device material_part& part = tables->parts[hit.part];
        return hit.strand ? strand_patch(shape, part, hit.primitive, hit.share.x, origin + hit.distance * direction) : triangle_patch(shape, part, hit.primitive, hit.share);
    }

    template <uint Rows = shaded_rows>
    auto surface(const Hit hit, const float3 origin, const float3 direction, const float3 toward) const -> Shading_point {
        return make_shading_point<Rows>(tables->parts[hit.part], patch(hit, origin, direction), toward);
    }

    auto shown(const Ray ray, const uint key) const -> Shown_surface {
        const auto met_from = [&](const float3 origin) { return met(origin, ray.direction, INFINITY, key); };
        const auto seen = [&](const Hit hit, const float3 origin) { return hit.missed() ? Shading_point{} : surface<covariance_row>(hit, origin, ray.direction, -ray.direction); };
        const Hit first = met_from(ray.origin);
        const auto beyond = [&](const uint, const thread Shown_surface& pane) {
            const float3 origin = pane.at.lifted(ray.direction);
            const Hit next = met_from(origin);
            const float reached = pane.hit.distance + next.distance;
            return Shown_surface{seen(next, origin), with<&Hit::distance>(next, reached), pane.touched, pane.passed * pane_tint(pane.at.texel, ray.direction, view->exterior_ior)};
        };
        return fold(Steps<clear_panes>(), Shown_surface{seen(first, ray.origin), first, first, float3(1.0F)}, beyond, [](const thread Shown_surface& held) {
            return !held.hit.missed() && held.at.texel.is_clear_pane();
        });
    }

    // --- [LIGHTS]

    auto lamps() const -> Lamps<> { return {lights, metal::min(view->light_count, uint(metal_most_lamps))}; }

    auto open(const float3 point, const Light_sample sky) const -> Light_sample {
        return with<&Light_sample::passed>(sky, Masks{view->masks, view->mask_count}.passed(point, float3(0.0F), sky.direction));
    }

    auto gained(const material_path path, const Seen_light light) const -> material_path {
        const float high = peak(light.radiance);
        const Seen_light kept = path.bounce > 0U && high > view->brightest ? light * float3(view->brightest / high) : light;
        return with<&material_path::radiance, &material_path::reflected>(path, float3(path.radiance) + kept.radiance, float3(path.reflected) + kept.mirrored);
    }

    template <typename Response, typename... Source>
    auto illuminated(const thread Scattering_response<Response>& lit, const thread Shading_point& at, const material_path path, const float3 toward, const thread Source&... sources) const
        -> Seen_light {
        const auto shone = [&](const thread Lit_sample& source) -> Seen_light {
            const Light_sample light = source.light;
            const thread metal_surface_properties& surface = at.texel.surface;
            const auto seen = [&]() -> Seen_light {
                const Scattered scattered = lit.scattered(light.direction);
                const float3 passed = float3(path.throughput) * path_medium(at.surrounded(path, light.direction)).transmission(light.distance) * light.passed;
                const float3 share = passed / (scattered.density + light.density);
                const auto glow = [&] {
                    const Exciting_light exciting{light.direction, passed / light.density, source.lamp};
                    return glowing(at.texel, toward, view->exterior_ior, exciting);
                };
                const float3 scattering = source.lamp.lit(share * (scattered.value - scattered.mirrored), surface.metamerism);
                const float3 mirroring = source.lamp.lit(share * scattered.mirrored, float4(0.0F));
                const Seen_light found{scattering + mirroring + (surface.fluorescence.a > 0.0F ? glow() : float3(0.0F)), mirroring};
                const auto reaching = [&] { return found * visible(at.lifted(light.direction), light.direction, light.distance * (1.0F - 0x1p-10F)); };
                return metal::any(found.radiance != 0.0F) ? reaching() : Seen_light{float3(0.0F), float3(0.0F)};
            };
            return light.density > 0.0F && at.agrees(light.direction) && !at.is_straight_transmission(light.direction) ? seen() : Seen_light{float3(0.0F), float3(0.0F)};
        };
        return (... + shone(sources));
    }

    template <typename Carried>
    auto arriving(const material_path path, const float distance, const Carried carried) const -> float3 {
        const bool viewed = path.density == INFINITY;
        const float3 direction(path.direction);
        const float3 scattered_at = float3(path.origin) - path.crossed * direction;
        const float2 interval(path.crossed, path.crossed + distance);
        const float3 shone = lamps().balanced(scattered_at, direction, interval, path.density, path.strength, viewed, carried);
        const auto surrounded = [&] {
            const Light_sample found = Environment{view->environment}.found(scattered_at, direction);
            const Light_sample sky = viewed ? found : open(scattered_at, found);
            const float weight = viewed || has_state(path, material_path_state_scattered) ? 1.0F : safe_div(path.density, path.density + sky.density);
            return weight * sky.radiance * sky.passed * carried(distance);
        };
        return distance < INFINITY ? shone : shone + surrounded();
    }

    // --- [BODIES]

    auto trace_segment(const material_path path, const uint key) const -> Path_segment {
        const Medium medium = path_medium(path);
        const float3 extinction = medium.extinction();
        const bool scatters = metal::any(medium.scattering > 0.0F);
        const float4 random = unit_draws(key);
        const float3 weight = metal::abs(float3(path.throughput));
        const float3 share = safe_div(weight, float3(weight.x + weight.y + weight.z), float3(1.0F / 3.0F));
        const float chosen = extinction[uint(random.x >= share.x) + uint(random.x >= share.x + share.y)];
        const float free = scatters && chosen > 0.0F ? -metal::log(random.y) / chosen : INFINITY;
        const Hit hit = met(path.origin, path.direction, free, key);
        const bool scattered = hit.missed() && free < INFINITY;
        const float distance = hit.missed() ? free : hit.distance;
        const auto through = [&](const float reach) {
            const float3 kept = medium.transmission(reach);
            return scatters ? safe_div(kept, float3(metal::dot(share, kept))) : kept;
        };
        const auto collision = [&] {
            const float3 kept = medium.transmission(distance);
            return safe_div(medium.scattering * kept, float3(metal::dot(share, extinction * kept)));
        };
        const auto lighted = [&] {
            const float3 arrived = arriving(path, distance, [&](const float reach) { return float3(path.throughput) * through(reach); });
            return gained(path, {arrived, float3(path.mirrored) * arrived});
        };
        const material_path lit = has_state(path, material_path_state_buried) ? path : lighted();
        const material_path reached = with<&material_path::throughput>(lit, float3(path.throughput) * (scattered ? collision() : through(distance)));
        const auto turned = [&] {
            const metal_phase_lobe phase{path.asymmetry, 0.0F};
            const float cosine = shading::drawn_cosine(phase, random.z);
            const float3 direction = cone_sample(basis(path.direction), cosine, random.w);
            const float3 carried(reached.throughput);
            const float chance = survival(carried, path.walked);
            const bool survives = unit_draws(key, 1U).x < chance;
            return with<&material_path::origin,
                &material_path::direction,
                &material_path::density,
                &material_path::strength,
                &material_path::crossed,
                &material_path::throughput,
                &material_path::walked,
                &material_path::state>(reached,
                float3(path.origin) + free * float3(path.direction),
                direction,
                shading::draine(cosine, phase),
                0.0F,
                0.0F,
                carried / metal::max(chance, FLT_MIN),
                path.walked + 1U,
                survives ? material_path_state(path.state | material_path_state_scattered) : material_path_state_ended);
        };
        const auto landed = [&] { return hit.missed() ? with<&material_path::state>(reached, material_path_state_ended) : reached; };
        return {scattered ? turned() : landed(), hit};
    }

    auto diffuse_segment(const material_path path, const uint key) const -> Path_segment {
        const float3 entry(path.entry);
        const Medium medium = path_medium(path);
        const Hit near = met(path.origin, entry, INFINITY, key);
        const Hit far = met(path.origin, -entry, INFINITY, key);
        const auto depth = [&](const Hit hit) { return medium.extinction() * (hit.missed() ? FLT_MAX : hit.distance); };
        const auto slab = slab_of(diffusion_of(medium, path.asymmetry), {depth(near), depth(far), 1.0F, 1.0F});
        const float3 front = near.missed() ? float3(0.0F) : float3(path.throughput) * slab.above;
        const float3 back = far.missed() ? float3(0.0F) : float3(path.throughput) * slab.below;
        const float2 weight(luminance(metal::abs(front)), luminance(metal::abs(back)));
        const float portion = safe_div(weight.x, weight.x + weight.y, 1.0F);
        const bool returned = unit_draws(key).x < portion;
        const auto state = weight.x + weight.y > 0.0F ? material_path_state(path.state & ~material_path_state_scattered) : material_path_state_ended;
        return {
            with<&material_path::direction, &material_path::throughput, &material_path::state>(
                path, returned ? entry : -entry, returned ? front / metal::max(portion, FLT_MIN) : back / (1.0F - portion), state),
            returned ? near : far
        };
    }

    // --- [SURFACES]

    template <typename Response>
    auto left(const thread Scattering_response<Response>& lit, const material_path path, const thread Shading_point& at, const float3 toward, const float distance, const metal::float3x4 random) const
        -> material_path {
        const Lamps<>::Choice lamp = lamps().sample(at.patch.point, float3(random[1].zw, random[2].w));
        const Light_sample sky = open(at.patch.point, Environment{view->environment}.sample(at.patch.point, random[1].xy));
        const Lit_sample above{sky, {sky.radiance, {}}};
        const Lit_sample shining{lamp.light, lamps().lamp_seen(lamp.lamp)};
        const Seen_light direct = illuminated(lit, at, path, toward, above, shining);
        const float3 found = direct.radiance + float3(path.throughput) * safe_div(lit.response.emitted(), float3(view->white_luminance));
        const bool shown = path.density == INFINITY;
        const material_path lighted = gained(path, {found, shown ? direct.mirrored : float3(path.mirrored) * found});
        const Sampled next = lit.sample(random[2].xyz);
        const bool straight = at.is_straight_transmission(next.direction);
        const float risen = float(next.enters) * metal::max(metal::dot(next.direction, at.texel.outward), 0.0F);
        const float3 direction = metal::select(next.direction - 2.0F * risen * at.texel.outward, float3(path.direction), bool3(straight));
        const float3 kept = float3(path.throughput) * next.throughput * float(next.enters || at.agrees(next.direction));
        const float chance = survival(kept, path.bounce);
        const bool alive = random[0].y < chance;
        const material_path body = at.surrounded(path, next.direction, next.enters);
        return {
            .origin = at.lifted(direction),
            .density = straight ? path.density : next.density,
            .direction = direction,
            .crossed = float(straight) * (path.crossed + distance),
            .throughput = kept / metal::max(chance, FLT_MIN),
            .strength = straight ? path.strength : lamp.strength,
            .radiance = lighted.radiance,
            .asymmetry = body.asymmetry,
            .entry = at.texel.outward,
            .bounce = path.bounce + 1U,
            .absorption = body.absorption,
            .walked = path.walked,
            .scattering = body.scattering,
            .reflected = lighted.reflected,
            .mirrored = shown ? safe_div(next.mirrored, next.throughput) : float3(path.mirrored),
            .state = material_path_state(uint(alive) * (material_path_state_alive | uint(next.enters) * material_path_state_buried | (path.state & material_path_state_dispersed))),
        };
    }

    template <typename Draws>
    auto shaded(const uint2 pixel, const material_path path, const Hit hit, const Draws draws) const -> material_path {
        const bool emerging = has_state(path, material_path_state_buried);
        const device material_part& part = tables->parts[hit.part];
        const Shading_point met = surface(hit, float3(path.origin), float3(path.direction), float(!emerging) * -float3(path.direction));
        const auto continued = [&] {
            return emerging ? with<&Shading_point::texel>(met,
                                  with<&Lit_surface::surface, &Lit_surface::base_slope_covariance, &Lit_surface::coat_slope_covariance>(met.texel, diffuse_exit_surface(), float3(0.0F), float3(0.0F)))
                            : met;
        };
        const Shading_point at = path.bounce == 0U ? flashing(flakes_at(part, met.patch.place), view->view.camera, sample_position(pixel), met) : continued();
        const uint first = 3U * path.bounce + 1U;
        const metal::float3x4 random(draws(first), draws(first + 1U), draws(first + 2U));
        const float3 toward = emerging ? at.texel.frame[2] : -float3(path.direction);
        const Passage passage = at.texel.passage(toward, view->exterior_ior);
        const auto strand = [&] { return left(scattering_response(part.fiber, at, passage), path, at, toward, hit.distance, random); };
        const auto layers = [&] {
            const auto& material = at.texel.surface;
            const bool splits = material.dispersion * material.transmission.a * (1.0F - material.thin_wall) > 0.0F;
            const bool dispersed = has_state(path, material_path_state_dispersed);
            const bool spectral = splits || (dispersed && material.film_weight * material.film_thickness > 0.0F);
            const float2 sample = spectral ? draws(0U).zw : random[0].xz;
            const auto spectrum = wavelength_bundle(sample.x, 0.0F);
            const uint lane = uint(sample.y * float(wavelength_lanes));
            const auto entered = [&] {
                const float3 color = float(wavelength_lanes) * seen_bundle(spectrum(0U)).colors[int(lane)];
                return with<&material_path::throughput, &material_path::state>(path, float3(path.throughput) * color, material_path_state(path.state | material_path_state_dispersed));
            };
            const auto glass = [&] {
                const float index = refractive_index(material.ior, material.dispersion)(spectrum(0U).at)[lane];
                return with<&Lit_surface::surface>(at.texel, with<&metal_surface_properties::ior, &metal_surface_properties::dispersion>(material, index, 0.0F));
            };
            const auto lit = scattering_response(splits ? glass() : at.texel, with<&Passage::spectrum, &Passage::lane>(passage, spectrum, spectral ? lane : wavelength_lanes));
            return left(lit, splits && !dispersed ? entered() : path, at, toward, hit.distance, random);
        };
        return at.is_strand() ? strand() : layers();
    }

    // --- [TRACING]

    auto opened(const uint2 pixel) const -> material_path {
        const Ray ray = camera_ray(*view, pixel);
        return {
            .origin = ray.origin,
            .density = INFINITY,
            .direction = ray.direction,
            .throughput = float3(1.0F),
            .state = material_path_state_alive,
        };
    }

    auto traced(const uint2 pixel, const material_path start) const -> material_path {
        const uint key = pixel_key(*view, pixel);
        const auto step = [&](const uint, const material_path path) {
            const uint drawn = pcg(uint4(key, path.bounce, path.walked, 1U)).x;
            const bool spent = path.walked >= view->scatterings && has_state(path, material_path_state_scattered);
            const Path_segment flight = spent ? diffuse_segment(path, drawn) : trace_segment(path, drawn);
            const bool lands = has_state(flight.path, material_path_state_alive) && !flight.hit.missed();
            const bool strays = has_state(flight.path, material_path_state_scattered) && flight.hit.missed();
            const auto stopped = [&] { return strays ? flight.path : with<&material_path::state>(flight.path, material_path_state_ended); };
            return lands && path.bounce <= view->bounces ? shaded(pixel, flight.path, flight.hit, draws(*view, pixel)) : stopped();
        };
        return fold(Steps<material_path_steps>(), start, step, [](const material_path path) { return has_state(path, material_path_state_alive); });
    }
};

// --- [PICTURES]

struct Guides {
    metal::texture2d<float, metal::access::write> normals;
    metal::texture2d<float, metal::access::write> diffuse;
    metal::texture2d<float, metal::access::write> specular;
    metal::texture2d<float, metal::access::write> depths;
    metal::texture2d<float, metal::access::write> motions;
    metal::texture2d<float, metal::access::write> roughness;
    metal::texture2d<float, metal::access::write> reflections;
    metal::texture2d<float, metal::access::write> changes;
    metal::texture2d<uint, metal::access::write> identities;

    template <typename Mirrored>
    auto record(constant material_path_view& view, const device material_tables& tables, const uint2 target, const thread Shown_surface& shown, const float3 toward, const Mirrored mirrored) const
        -> void {
        const thread Shading_point& at = shown.at;
        const Hit hit = shown.hit;
        const device material_shape_instance& shape = tables.instances[hit.instance];
        const shading_camera_pose camera = view.view.camera;
        const bool found = !hit.missed();
        const auto put = [&](const auto plane, const auto value) { metal::is_null_texture(plane) ? void() : plane.write(value(), target); };
        const auto seen = [&](const shading_camera_pose from, const float3 point) { return found ? camera_pixel(from, float4(point, 1.0F)) : camera_pixel(from, float4(toward, 0.0F)); };
        const bool changed = found && shape.changed > view.seen;
        const auto moved = [&] {
            const float3 offset = at.patch.point - shape.frame.placed(at.patch.local);
            const float3 stood = shape.moved > view.seen ? shape.previous.placed(at.patch.local) + offset : at.patch.point;
            const Projected before = seen(view.previous, stood);
            const Projected now = seen(camera, at.patch.point);
            const float4 motion(before.point - now.point, float(!changed), before.depth - now.depth);
            return metal::select(float4(0.0F, 0.0F, float(!changed), 0.0F), motion, metal::isfinite(motion));
        };
        const auto identity = [&] {
            const device material_shape_instance& touched = tables.instances[shown.touched.instance];
            const device material_part& part = tables.parts[shown.touched.part];
            const viewport_identity named{touched.object + (part.objects != nullptr ? part.objects[shown.touched.primitive] : 0U), part.material, touched.cut};
            return shown.touched.missed() ? uint4(0U) : uint4(viewport_identity_packed(named), 0U, 0U);
        };
        const auto reflectance = [&](const int part) { return float4(found ? shown.passed * at.texel.reflectances()[part] : float3(0.0F), 1.0F); };
        put(normals, [&] { return float4(at.texel.frame[2], 0.0F); });
        put(diffuse, [&] { return reflectance(0); });
        put(specular, [&] { return reflectance(1); });
        put(depths, [&] { return float4(found ? stored_depth(view.view.depth, camera_pixel(camera, float4(at.patch.point, 1.0F)).depth) : view.view.depth.empty); });
        put(motions, moved);
        put(roughness, [&] { return float4(metal::sqrt(metal::sqrt(at.texel.variance()))); });
        put(reflections, [&] { return float4(found ? metal::min(mirrored(), float(HALF_MAX)) : 0.0F); });
        put(changes, [&] { return float4(float(changed)); });
        put(identities, identity);
    }
};

auto first_light(constant material_path_view& view, constant metal_light* lights, const Ray ray, const thread Shading_point& at, const float opacity) -> Seen_light {
    const bool opens = view.round == 0U;
    const auto lit = [&] {
        const uint before = view.round * material_shaded_lamps;
        const Environment sky{opens ? view.environment : with<&metal_environment::gain>(view.environment, float3(0.0F))};
        const Masked_room room{sky, Masks{view.masks, opens ? view.mask_count : 0U}, at.patch.point};
        const Surroundings around{room, Lamps<material_shaded_lamps>{lights + before, metal::subsat(view.light_count, before)}, at.patch.point};
        const Lit_surface seen = opens ? at.texel : with<&Lit_surface::surface>(at.texel, with<&metal_surface_properties::emission>(at.texel.surface, float4(0.0F)));
        return seen.lit(around, -ray.direction, view.exterior_ior, view.white_luminance) * float3(opacity);
    };
    const auto beyond = [&] {
        const float3 shone = Lamps<>{lights, view.light_count}.balanced(ray.origin, ray.direction, float2(0.0F, INFINITY), INFINITY, 0.0F, true, [](const float) { return float3(1.0F); });
        return Environment{view.environment}.radiance(ray.direction) + shone;
    };
    const float3 behind = opens && opacity < 1.0F ? beyond() : float3(0.0F);
    const Seen_light open{(1.0F - opacity) * behind, float3(0.0F)};
    return opacity > 0.0F ? open + lit() : open;
}

struct Seen_points {
    metal::texture2d<float, metal::access::write> places;
    metal::texture2d<float, metal::access::write> steps;
    metal::texture2d<uint, metal::access::write> parts;
    const device packed_float3* corners;

    auto record(const shading_camera_pose camera, const uint2 pixel, const Hit hit, const Patch patch) const -> void {
        const float3 corner = hit.missed() ? float3(0.0F) : float3(corners[hit.part]);
        const metal::float2x2 footprint = pixel_footprint(camera, sample_position(pixel), patch);
        const float4 step(footprint[0], footprint[1]);
        const bool seen = corner.z > 0.0F && !hit.strand && present(step) && metal::determinant(footprint) != 0.0F;
        places.write(float4(corner.xy + patch.place, 0.0F, float(seen)), pixel);
        steps.write(step, pixel);
        parts.write(seen ? hit.part : ~0U, pixel);
    }
};

struct Gathered_light {
    metal::texture2d<float, metal::access::read_write> picture;
    metal::texture2d<float, metal::access::read_write> reflected;

    auto gather(const uint frame, const bool opens, const uint2 target, const Seen_light light, const float covered) const -> void {
        const float share = 1.0F / (float(frame) + 1.0F);
        const bool holds = present(light.radiance) && present(light.mirrored);
        const auto joined = [&](const metal::texture2d<float, metal::access::read_write> plane, const float3 color) {
            const float4 before = opens && frame == 0U ? float4(0.0F) : plane.read(target);
            plane.write((opens ? 1.0F - share : 1.0F) * before + share * (holds ? float4(color, covered) : float4(0.0F)), target);
        };
        joined(picture, light.radiance);
        metal::is_null_texture(reflected) ? void() : joined(reflected, light.mirrored);
    }
};

// --- [CHARTS]

struct Chart {
    float3 position;
    float3 across;
    float3 down;
    float2 place;
    float relief;
    bool full;

    static auto mapped(const material_relief relief, const float2 place, const float share, const bool full, const Dual<2> x, const Dual<2> y, const Dual<2> z) -> Chart {
        return {float3(x.value, y.value, z.value), float3(x.slope.x, y.slope.x, z.slope.x), float3(x.slope.y, y.slope.y, z.slope.y), float2(relief.origin) + place, share, full};
    }
};

auto plane(const material_relief relief, const float2 place, const Dual<2> x, const Dual<2> y) -> Chart { return Chart::mapped(relief, place, 1.0F, false, x, y, 0.0F); }

auto sphere(const material_relief relief, const float2 place, const Dual<2> x, const Dual<2> y) -> Chart {
    const float radius = metal::min(relief.size.x, relief.size.y) / math_tau;
    const Dual<2> squared = min((x * x + y * y) * (1.0F / (radius * radius)), M_PI_F * M_PI_F);
    const float angle = metal::sqrt(squared.value);
    const float ratio = safe_div(metal::sin(angle), angle, 1.0F);
    const float cosine = metal::cos(angle);
    const Dual<2> narrowing = squared.mapped(ratio, safe_div(cosine - ratio, 2.0F * squared.value, -1.0F / 6.0F));
    return Chart::mapped(relief, place, float(angle < M_PI_F), true, x * narrowing, y * narrowing, squared.mapped(radius * cosine, -0.5F * radius * ratio));
}

auto cube(const material_relief relief, const uint2 face, const float2 local, const float width) -> Chart {
    const uint side = face.y * 3U + face.x;
    const float half_width = 0.5F * width;
    const float radius = relief.rounding * half_width;
    const auto bent = [&](const Dual<2> flat) { return flat - min(max(flat, radius - half_width), half_width - radius); };
    const Dual<2> x = Dual<2>::variable(local.x - half_width, 0);
    const Dual<2> y = -Dual<2>::variable(local.y - half_width, 1);
    const Dual<2> z = radius;
    const Dual<2> scale = Dual<2>(radius) / sqrt(bent(x) * bent(x) + bent(y) * bent(y) + z * z);
    const auto rounded = [&](const Dual<2> flat) { return flat - bent(flat) + bent(flat) * scale; };
    const Dual<2> outer = z * scale + (half_width - radius);
    const float sense = 1.0F - 2.0F * float(side & 1U);
    const float edge = half_width - metal::max(metal::abs(x.value), metal::abs(y.value));
    const float2 place = float2(face) * width + local;
    const float share = metal::smoothstep(0.0F, radius, edge);
    const auto turned = [&](const Dual<2> east, const Dual<2> north, const Dual<2> up) { return Chart::mapped(relief, place, share, true, east, north, up); };
    return side < 2U   ? turned(rounded(x) * sense, rounded(y), outer * sense)
           : side < 4U ? turned(outer * sense, rounded(x) * sense, rounded(y))
                       : turned(rounded(x) * -sense, outer * sense, rounded(y));
}

auto position_chart(const material_relief relief, const metal::texture2d<float, metal::access::read> positions, const float2 place) -> Chart {
    const float2 texel = float2(relief.size) / float2(texture_extent(positions));
    const uint2 at = metal::min(uint2(place / texel), texture_extent(positions) - 1U);
    const float4 point = positions.read(at);
    return {
        present(point.xyz, point.w > 0.0F),
        surface_delta(positions, at, point.xyz, int2(1, 0)) / texel.x,
        surface_delta(positions, at, point.xyz, int2(0, 1)) / texel.y,
        float2(relief.origin) + place,
        1.0F,
        true
    };
}

auto sample_chart(const material_relief relief, const metal::texture2d<float, metal::access::read> positions, const uint2 node, const uint2 grid, const uint2 face, const uint2 cells) -> Chart {
    const float width = metal::min(relief.size.x / 3.0F, 0.5F * relief.size.y);
    const float2 place = float2(node) / float2(grid - 1U) * float2(relief.size);
    const float2 centered = place - 0.5F * float2(relief.size);
    const Dual<2> x = Dual<2>::variable(centered.x, 0);
    const Dual<2> y = -Dual<2>::variable(centered.y, 1);
    switch (relief.form) {
    case material_form_plane:
    case material_form_mesh:
    case material_form_strands:
        return plane(relief, place, x, y);
    case material_form_sphere:
        return sphere(relief, place, x, y);
    case material_form_cube:
        return cube(relief, face, float2(metal::min(node - face * cells, cells - 1U)) / float2(cells - 1U) * width, width);
    case material_form_positions:
        return position_chart(relief, positions, place);
    }
}

// --- [ENVIRONMENT]

auto panorama_direction(const float2 at) -> float3 {
    const float height = (0.5F - at.y) * M_PI_F;
    return float3(metal::cos(height) * bearing((0.5F - at.x) * math_tau), metal::sin(height));
}

auto panorama_radiance(const metal::texture2d<float, metal::access::sample> panorama, const float3 direction, const float breadth) -> float3 {
    constexpr metal::sampler around(metal::filter::linear, metal::mip_filter::linear, metal::s_address::repeat, metal::t_address::clamp_to_edge);
    const float2 at(0.5F - metal::precise::atan2(direction.y, direction.x) / math_tau, 0.5F - metal::asin(metal::clamp(direction.z, -1.0F, 1.0F)) * M_1_PI_F);
    return panorama.sample(around, at, metal::level(metal::max(metal::log2(breadth * float(panorama.get_height()) * M_1_PI_F), 0.0F))).rgb;
}

template <typename Radiance>
auto integrate_environment_texel(const uint2 texel, const float2 size, const Radiance radiance) -> float4 {
    constexpr float center_weight = map_taps * map_taps / (map_reach * map_reach);
    return fold(Steps<4U * map_taps * map_taps>(), float4(0.0F), [&](const uint tap, const float4 sum) {
        const float2 offset = map_reach * ((float2(tap % (2U * map_taps), tap / (2U * map_taps)) + 0.5F) / float(map_taps) - 1.0F);
        const float2 beside = 1.0F - metal::abs(offset) / map_reach;
        const float3 light = metal::max(radiance(octahedral_direction(octahedral_wrapped((sample_position(texel) + offset) / size))), 0.0F);
        return sum + float4(float(metal::all(metal::abs(offset) < 0.5F)) * light, beside.x * beside.y * luminance(light) / (map_reach * map_reach));
    }) / center_weight;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [FORMS]

[[kernel]] void material_relief_mesh(const metal_layered_texture rows [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    device material_vertex* vertices [[buffer(0)]],
    device uint* indices [[buffer(1)]],
    constant material_relief& relief [[buffer(2)]]) {
    constexpr metal::sampler tiled(metal::filter::linear, metal::address::repeat);
    constexpr uint2 faces(3U, 2U);
    const uint2 node = grid_position();
    const uint2 whole(relief.columns, relief.rows);
    const uint2 grid = whole - 2U;
    const uint2 cells = relief.form == material_form_cube ? grid / faces : grid;
    const auto face_of = [&](const uint2 at) { return metal::min(at / cells, faces - 1U); };
    const uint2 inner = uint2(metal::clamp(int2(node) - 1, 0, int2(grid) - 1));
    const Chart chart = sample_chart(relief, positions, inner, grid, face_of(inner), cells);
    const bool wall = metal::any(inner + 1U != node);
    const bool has_height_map = !metal::is_null_texture(rows) && relief.height_slice < rows.get_array_size();
    const float height = has_height_map ? rows.sample(tiled, chart.place / float2(relief.extent), relief.height_slice, metal::level(0.0F)).x : relief.height;
    const float3 outward = safe_normalize(metal::cross(chart.down, chart.across));
    const float raised = wall && !chart.full ? -relief.thickness : height * chart.relief;
    const uint at = node.y * whole.x + node.x;
    const float open = float(!wall);
    vertices[at] = {chart.position + raised * outward, open * chart.across, open * chart.down, chart.place};

    const uint last = whole.x * whole.y - 1U;
    const bool cell = metal::all(node + 1U < whole);
    const bool torn = cell && relief.form == material_form_cube && metal::any(face_of(inner) != face_of(inner + 1U));
    const bool closing = !chart.full && relief.thickness > 0.0F;
    const bool absent = torn || ((wall || metal::any(node + 1U >= whole - 1U)) && !closing);
    const metal::array<uint, 6> quad{{at, at + whole.x, at + 1U, at + 1U, at + whole.x, at + whole.x + 1U}};
    const metal::array<uint, 6> back{{0U, whole.x - 1U, last + 1U - whole.x, last + 1U - whole.x, whole.x - 1U, last}};
    const uint first = 6U * (cell ? node.y * (whole.x - 1U) + node.x : (whole.x - 1U) * (whole.y - 1U));
    each(Steps<6U>(cell || at == last ? 6U : 0U), [&](const uint corner) { indices[first + corner] = absent ? at : cell ? quad[corner] : back[corner]; });
}

[[kernel]] void material_body_mesh(device material_vertex* vertices [[buffer(0)]], constant material_triangles& body [[buffer(1)]]) {
    const uint at = grid_position().x;
    const uint first = 3U * (body.order != nullptr ? body.order[at] : at);
    const auto cornered = [&](const auto of) { return metal::float3x3(of(first), of(first + 1U), of(first + 2U)); };
    const metal::float3x3 points = cornered([&](const uint corner) { return float3(body.positions[body.corners[corner]]); });
    const float3 across = points[1] - points[0];
    const float3 along = points[2] - points[0];
    const float3 facing = safe_normalize(metal::cross(across, along));
    const float3 scale(body.scale);
    const float3 size = metal::abs(metal::cross(across * scale, along * scale));
    const uint axis = size.z >= metal::max(size.x, size.y) ? 2U : uint(size.y > size.x);
    const float sense = metal::copysign(1.0F, facing[axis]);
    const auto laid = [&](const float3 point) { return axis == 2U ? float2(point.x, -sense * point.y) : float2(axis == 0U ? sense * point.y : -sense * point.x, -point.z); };
    const auto place = [&](const uint corner) {
        const auto stated = [&] {
            const float2 coordinate(body.coordinates[first + corner]);
            return float2(coordinate.x, 1.0F - coordinate.y) * float2(body.extent);
        };
        return body.coordinates != nullptr ? stated() : laid(points[corner] * scale);
    };
    const metal::float3x2 places(place(0U), place(1U), place(2U));
    const float2 right = places[1] - places[0];
    const float2 down = places[2] - places[0];
    const float inverse = safe_div(1.0F, wedge(right, down));
    const metal::float2x3 chart((across * down.y - along * right.y) * inverse, (along * right.x - across * down.x) * inverse);
    each(Steps<3U>(), [&](const uint corner) {
        const float3 normal = body.normals != nullptr ? safe_normalize(float3(body.normals[first + corner])) : facing;
        const auto leveled = [&](const float3 tangent) { return tangent - metal::dot(tangent, normal) * normal; };
        vertices[3U * at + corner] = {points[corner], leveled(chart[0]), leveled(chart[1]), places[corner]};
    });
}

// --- [MAPS]

[[kernel]] void material_sky_search(const metal::texture2d<float, metal::access::sample> panorama [[texture(0)]], device material_sky_cell* cells [[buffer(0)]], constant uint& level [[buffer(1)]]) {
    struct Reading {
        float brightest;
        uint column;
        float sum;
    };

    constexpr uint widest = 16384U;
    const uint2 cell = grid_position();
    const uint2 size(panorama.get_width(level), panorama.get_height(level));
    const uint first = cell.x * size.x / material_sky_sectors;
    const uint count = (cell.x + 1U) * size.x / material_sky_sectors - first;
    const auto toward = [&](const uint column) { return panorama_direction((float2(column, cell.y) + 0.5F) / float2(size)); };
    const Reading read = fold(Steps<widest>(count), Reading{0.0F, first, 0.0F}, [&](const uint step, const Reading held) {
        const float light = luminance(panorama.read(uint2(first + step, cell.y), level).rgb);
        return Reading{metal::max(light, held.brightest), light > held.brightest ? first + step : held.column, held.sum + light};
    });
    const float3 brightest = toward(read.column);
    const float share = metal::max(brightest.z, 0.0F) * metal::length(brightest.xy) * 2.0F * M_PI_F / float(size.x * size.y);
    cells[cell.y * material_sky_sectors + cell.x] = {brightest, read.brightest, M_PI_F * share * read.sum, share * float(count)};
}

[[kernel]] void material_sun_measure(const metal::texture2d<float, metal::access::sample> panorama [[texture(0)]],
    const device material_sky_cell* cells [[buffer(0)]],
    constant uint& count [[buffer(1)]],
    constant float& breadth [[buffer(2)]],
    device material_sun_ring* rings [[buffer(3)]]) {
    struct Ring {
        float3 radiance;
        float3 lean;
    };

    constexpr uint spokes = 64U;
    constexpr uint most_cells = 1U << 16U;
    const uint ring = grid_position().x;
    const uint brightest = fold(Steps<most_cells>(count), 0U, [&](const uint at, const uint held) { return cells[at].toward.z > 0.0F && cells[at].brightest > cells[held].brightest ? at : held; });
    const float3 toward(cells[brightest].toward);
    const metal::float3x3 frame = basis(toward);
    const float angle = (float(ring) + 0.5F) * breadth;
    const Ring sum = fold(Steps<spokes>(), Ring{float3(0.0F), float3(0.0F)}, [&](const uint spoke, const Ring held) {
        const float3 aside = frame * float3(bearing(math_tau * (float(spoke) + 0.5F * float(ring % 2U)) / float(spokes)), 0.0F);
        const float3 light = panorama_radiance(panorama, metal::sin(angle) * aside + metal::cos(angle) * toward, breadth);
        return Ring{held.radiance + light, held.lean + luminance(light) * aside};
    });
    const float3 mean = sum.radiance / float(spokes);
    rings[ring] = {packed_float3(mean), luminance(mean), packed_float3(sum.lean / float(spokes)), packed_float3(toward)};
}

[[kernel]] void material_environment_map(metal::texture2d<float, metal::access::write> map [[texture(0)]],
    const metal::texture2d<float, metal::access::sample> panorama [[texture(1)]],
    constant metal_studio& studio [[buffer(0)]],
    constant material_sky_patch& patch [[buffer(1)]]) {
    const float tap = metal::sqrt(4.0F * M_PI_F) * map_reach / float(map_taps * map.get_width());
    const float rim = metal::cos(metal::min(patch.radius + 2.0F * tap, M_PI_F));
    const auto seen = [&, studio = studio, patch = patch](const float3 direction) {
        const bool patched = patch.radius > 0.0F && metal::dot(direction, float3(patch.toward)) > rim;
        return metal::is_null_texture(panorama) ? studio_radiance(studio, direction) : patched ? float3(patch.radiance) : panorama_radiance(panorama, direction, tap);
    };
    const uint2 texel = grid_position();
    map.write(integrate_environment_texel(texel, float2(texture_extent(map)), seen), texel);
}

[[kernel]] void material_environment_filter(
    metal::texture2d<float, metal::access::write> filtered [[texture(0)]], constant metal_environment& source [[buffer(0)]], constant uint2& level [[buffer(1)]]) {
    constexpr uint taps = 256U;
    constexpr float3 view(0.0F, 0.0F, 1.0F);
    const Environment environment{source};
    const metal::float3x3 frame = basis(octahedral_direction(float2(grid_position()) / float2(texture_extent(filtered) - 1U)));
    const bool diffuse = level.x + 1U == level.y;
    const Microfacets facets = Microfacets::rough(float(level.x) / float(level.y - 2U));
    const float4 sum = fold(Steps<taps>(), float4(0.0F), [&](const uint tap, const float4 held) {
        const float2 random((float(tap) + 0.5F) / float(taps), float(metal::reverse_bits(tap)) * 0x1p-32F);
        const auto gathered = [&](const float3 local, const float weight, const float density) {
            return weight > 0.0F ? held + weight * float4(environment.radiance(environment.outward(frame * local), 1.0F / (float(taps) * density)), 1.0F) : held;
        };
        const auto spread = [&] {
            const float3 local = cap_direction(bearing(math_tau * random.y), 1.0F - metal::sqrt(1.0F - random.x));
            return gathered(local, 1.0F, local.z * M_1_PI_F);
        };
        const auto mirrored = [&] {
            const float3 half_vector = facets.visible_normal(view, random.yx);
            const float3 local = metal::reflect(-view, half_vector);
            return gathered(local, local.z, 0.25F * facets.distribution(half_vector) * facets.masking(view));
        };
        return diffuse ? spread() : mirrored();
    });
    filtered.write(float4(sum.rgb / sum.w, 1.0F), grid_position());
}

// --- [INTERSECTIONS]

#define OPENING \
    [[intersection( \
        triangle, metal::raytracing::triangle_data, metal::raytracing::curve_data, metal::raytracing::intersection_function_buffer, metal::raytracing::user_data, metal::raytracing::instancing)]]

OPENING auto material_path_opening(const uint instance [[instance_id]],
    const uint geometry [[geometry_id]],
    const uint primitive [[primitive_id]],
    const float2 share [[barycentric_coord]],
    const device material_tables* tables [[user_data_buffer]],
    ray_data uint& draw [[payload]]) -> bool {
    const device material_part& part = tables->parts[tables->instances[instance].first + geometry];
    return unit_draws(draw, instance, geometry, primitive).x < row_at(part, triangle_place(part, primitive, share), opacity_row)[opacity_lane];
}

OPENING auto material_shadow_cutout(const uint instance [[instance_id]],
    const uint geometry [[geometry_id]],
    const uint primitive [[primitive_id]],
    const float2 share [[barycentric_coord]],
    const device material_tables* tables [[user_data_buffer]],
    ray_data Shadow_payload& shadow [[payload]]) -> bool {
    const device material_part& part = tables->parts[tables->instances[instance].first + geometry];
    shadow.passed *= 1.0F - row_at(part, triangle_place(part, primitive, share), opacity_row)[opacity_lane];
    return !metal::any(shadow.passed > 0.0F);
}

OPENING auto material_shadow_pane(const uint instance [[instance_id]],
    const uint geometry [[geometry_id]],
    const uint primitive [[primitive_id]],
    const float2 share [[barycentric_coord]],
    const float3 direction [[direction]],
    const device material_tables* tables [[user_data_buffer]],
    ray_data Shadow_payload& shadow [[payload]]) -> bool {
    const device material_shape_instance& shape = tables->instances[instance];
    const device material_part& part = tables->parts[shape.first + geometry];
    const float3 heading = safe_normalize(shape.frame.turned(direction));
    const Lit_surface at = make_shading_point(part, triangle_patch(shape, part, primitive, share), -heading).texel;
    shadow.passed *= metal::mix(float3(1.0F), at.is_clear_pane() ? pane_tint(at, heading, shadow.exterior_ior) : float3(0.0F), at.surface.opacity);
    return !metal::any(shadow.passed > 0.0F);
}

// --- [PICTURES]

[[kernel]] void material_traced(metal::texture2d<float, metal::access::read_write> picture [[texture(0)]],
    metal::texture2d<float, metal::access::read_write> reflected [[texture(1)]],
    const metal::raytracing::instance_acceleration_structure shapes [[buffer(0)]],
    const device material_tables& tables [[buffer(1)]],
    constant material_path_view& view [[buffer(2)]],
    constant metal_light* lights [[buffer(3)]],
    constant metal::raytracing::intersection_function_buffer_arguments& openings [[buffer(4)]],
    device material_path* paths [[buffer(5)]]) {
    const uint2 pixel = grid_position();
    const uint2 target = pixel + uint2(view.corner.x, view.corner.y);
    const uint slot = view.rounds > 1U ? (pixel.y - view.row) * view.view.camera.lens.width + pixel.x : 0U;
    const bool lasts = view.round + 1U < view.rounds;
    const Scene scene{&view, &tables, lights, shapes, openings};
    const auto advanced = [&](const material_path start) {
        const material_path path = scene.traced(pixel, start);
        const bool ended = !lasts || !has_state(path, material_path_state_alive);
        lasts ? void(paths[slot] = ended ? material_path{} : path) : void();
        ended ? Gathered_light{picture, reflected}.gather(view.frame, true, target, {float3(path.radiance), float3(path.reflected)}, float(path.bounce > 0U)) : void();
    };
    const material_path held = view.round == 0U ? scene.opened(pixel) : paths[slot];
    has_state(held, material_path_state_alive) ? advanced(held) : void();
}

[[kernel]] void material_shaded(metal::texture2d<float, metal::access::read_write> picture [[texture(0)]],
    metal::texture2d<float, metal::access::read_write> reflected [[texture(1)]],
    metal::texture2d<float, metal::access::write> normals [[texture(2)]],
    metal::texture2d<float, metal::access::write> diffuse [[texture(3)]],
    metal::texture2d<float, metal::access::write> specular [[texture(4)]],
    metal::texture2d<float, metal::access::write> depths [[texture(5)]],
    metal::texture2d<float, metal::access::write> motions [[texture(6)]],
    metal::texture2d<float, metal::access::write> roughness [[texture(7)]],
    metal::texture2d<float, metal::access::write> reflections [[texture(8)]],
    metal::texture2d<float, metal::access::write> changes [[texture(9)]],
    metal::texture2d<uint, metal::access::write> identities [[texture(10)]],
    metal::texture2d<float, metal::access::write> places [[texture(11)]],
    metal::texture2d<float, metal::access::write> steps [[texture(12)]],
    metal::texture2d<uint, metal::access::write> parts [[texture(13)]],
    metal::texture2d_array<float, metal::access::read> formed_rows [[texture(14)]],
    metal::texture2d<uint, metal::access::read> formed_parts [[texture(15)]],
    const metal::raytracing::instance_acceleration_structure shapes [[buffer(0)]],
    const device material_tables& tables [[buffer(1)]],
    constant material_path_view& view [[buffer(2)]],
    constant metal_light* lights [[buffer(3)]],
    constant metal::raytracing::intersection_function_buffer_arguments& openings [[buffer(4)]],
    const device packed_float3* corners [[buffer(5)]]) {
    const uint2 pixel = grid_position();
    const uint2 target = pixel + uint2(view.corner.x, view.corner.y);
    const Scene scene{&view, &tables, lights, shapes, openings};
    const Ray ray = camera_ray(view, pixel);
    const uint key = pixel_key(view, pixel);
    const Formed_rows formed{formed_rows, formed_parts, view.formed};
    const auto shown_at = [&](const Hit hit) { return shown_point(formed, tables, hit.part, view.view.camera, pixel, scene.patch(hit, ray.origin, ray.direction), -ray.direction); };
    const auto pointed = [&] {
        const Hit hit = scene.met(ray.origin, ray.direction, INFINITY, key);
        const Seen_points seen{places, steps, parts, corners};
        seen.record(view.view.camera, pixel, hit, hit.missed() ? Patch{} : scene.patch(hit, ray.origin, ray.direction));
    };
    const auto recorded = [&] {
        const Guides guides{normals, diffuse, specular, depths, motions, roughness, reflections, changes, identities};
        const Shown_surface mapped = scene.shown(ray, key);
        const bool direct = mapped.hit.distance == mapped.touched.distance && formed.shows(pixel, mapped.hit.part);
        const Shown_surface shown = direct ? with<&Shown_surface::at>(mapped, shown_at(mapped.hit)) : mapped;
        const auto mirrored = [&] {
            const Hit touched = shown.touched;
            return touched.distance + scene.mirrored(scene.surface(touched, ray.origin, ray.direction, -ray.direction), ray.direction, key) - shown.hit.distance;
        };
        guides.record(view, tables, target, shown, ray.direction, mirrored);
    };
    const auto lit = [&] {
        const Hit hit = scene.met(ray.origin, ray.direction, INFINITY, key);
        const Shading_point at = hit.missed() ? Shading_point{} : shown_at(hit);
        const float covered = float(!hit.missed());
        Gathered_light{picture, reflected}.gather(view.frame, view.round == 0U, target, first_light(view, lights, ray, at, covered), covered * float(view.round == 0U));
    };
    !metal::is_null_texture(places) ? pointed() : metal::is_null_texture(picture) ? recorded() : lit();
}

[[kernel]] void material_shaded_plane(metal::texture2d<float, metal::access::read_write> picture [[texture(0)]],
    metal::texture2d<float, metal::access::read_write> reflected [[texture(1)]],
    metal::texture2d<float, metal::access::write> normals [[texture(2)]],
    metal::texture2d<float, metal::access::write> diffuse [[texture(3)]],
    metal::texture2d<float, metal::access::write> specular [[texture(4)]],
    metal::texture2d<float, metal::access::write> depths [[texture(5)]],
    metal::texture2d<float, metal::access::write> motions [[texture(6)]],
    metal::texture2d<float, metal::access::write> roughness [[texture(7)]],
    metal::texture2d<float, metal::access::write> reflections [[texture(8)]],
    metal::texture2d<float, metal::access::write> changes [[texture(9)]],
    metal::texture2d<uint, metal::access::write> identities [[texture(10)]],
    metal::texture2d<float, metal::access::write> places [[texture(11)]],
    metal::texture2d<float, metal::access::write> steps [[texture(12)]],
    metal::texture2d<uint, metal::access::write> parts [[texture(13)]],
    metal::texture2d_array<float, metal::access::read> formed_rows [[texture(14)]],
    metal::texture2d<uint, metal::access::read> formed_parts [[texture(15)]],
    const device material_tables& tables [[buffer(1)]],
    constant material_path_view& view [[buffer(2)]],
    constant metal_light* lights [[buffer(3)]],
    constant material_relief& relief [[buffer(4)]],
    const device packed_float3* corners [[buffer(5)]]) {
    const uint2 pixel = grid_position();
    const uint2 target = pixel + uint2(view.corner.x, view.corner.y);
    const device material_shape_instance& shape = tables.instances[0];
    const Ray ray = camera_ray(view, pixel);
    const Hit reached = plane_hit(shape, ray);
    const Patch patch = plane_patch(shape, relief, ray.origin + reached.distance * ray.direction);
    const float2 shown = patch.place - float2(relief.origin);
    const Hit hit = !reached.missed() && metal::all(shown >= 0.0F && shown <= float2(relief.size)) ? reached : Hit{};
    const auto found = [&] { return shown_point({formed_rows, formed_parts, view.formed}, tables, hit.part, view.view.camera, pixel, patch, -ray.direction); };
    const auto pointed = [&] {
        const Seen_points seen{places, steps, parts, corners};
        seen.record(view.view.camera, pixel, hit, patch);
    };
    const auto recorded = [&] {
        const Shading_point at = hit.missed() ? Shading_point{} : found();
        const Guides guides{normals, diffuse, specular, depths, motions, roughness, reflections, changes, identities};
        guides.record(view, tables, target, Shown_surface{at, hit, hit, float3(1.0F)}, ray.direction, [] { return INFINITY; });
    };
    const auto lit = [&] {
        const Shading_point at = hit.missed() ? Shading_point{} : found();
        const float covered = hit.missed() ? 0.0F : at.texel.surface.opacity;
        Gathered_light{picture, reflected}.gather(view.frame, view.round == 0U, target, first_light(view, lights, ray, at, covered), covered * float(view.round == 0U));
    };
    !metal::is_null_texture(places) ? pointed() : metal::is_null_texture(picture) ? recorded() : lit();
}
