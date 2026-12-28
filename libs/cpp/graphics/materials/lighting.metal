#include <metal_curves>
#include <metal_raytracing>
#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#include "lighting.h"
#include "lit_texel.h"

namespace {

using shading::Base;
using shading::basis;
using shading::clip_to_ndc;
using shading::cone_sample;
using shading::Diffusion;
using shading::Environment;
using shading::extinguishing;
using shading::Fiber;
using shading::Glints;
using shading::Lamps;
using shading::layered;
using shading::Light_sample;
using shading::Lit_texel;
using shading::Medium;
using shading::Mirror_lobe;
using shading::Passage;
using shading::sample_position;
using shading::Sampled;
using shading::Scattered;
using shading::Scattering_body;
using shading::Slab;
using shading::Substance;
using shading::Surroundings;
using shading::Tangent_plane;
using shading::wavelength_bundle;
using shading::wavelength_lanes;

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint shaded_rows = __builtin_offsetof(material_texel, pores) / sizeof(float4);
constexpr constant uint glint_row = material_property_glint_density / 4U;
constexpr constant uint covariance_row = material_property_slope_covariance / 4U;
constexpr constant metal::sampler tiled(metal::filter::linear, metal::address::repeat);
constexpr constant uint opacity_row = material_property_opacity / 4U;
constexpr constant uint opacity_lane = material_property_opacity % 4U;
constexpr constant uint certain_bounces = 3U;
constexpr constant float shortest_step = 0x1p-18F;

auto has_state(const material_path& path, const material_path_state state) -> bool { return (path.state & state) != 0U; }

}

// --- [TYPES] ---------------------------------------------------------------------------

struct Shadow_payload {
    float3 passed;
    float exterior_ior;
};

namespace {

struct Patch {
    Tangent_plane plane;
    float3 point;
    float2 place;
    float extent;
    float radius = 0.0F;
};

struct Shading_point {
    Lit_texel texel;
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
            const Scattering_body body = open ? Scattering_body{} : crossed();
            const Medium medium = extinguishing(body.extinction, body.albedo);
            return with<&material_path::absorption, &material_path::scattering, &material_path::asymmetry>(path, medium.absorption, medium.scattering, body.asymmetry);
        };
        return open || enters || passes ? within() : path;
    }
};

struct Path_segment {
    material_path path;
    metal::raytracing::intersection_result<metal::raytracing::triangle_data, metal::raytracing::curve_data, metal::raytracing::intersection_function_buffer, metal::raytracing::user_data> hit;
};

struct Camera_ray {
    float3 origin;
    float3 direction;

    static auto through(const material_camera camera, const float2 pixel, const metal_grid_origin size) -> Camera_ray {
        const float2 screen = clip_to_ndc(pixel, float2(uint2(size.x, size.y)));
        const float3 aside = screen.x * float3(camera.across) + screen.y * float3(camera.up);
        return {float3(camera.eye) + (1.0F - camera.perspective) * aside, safe_normalize(float3(camera.forward) + camera.perspective * aside)};
    }

    static auto footprint(const material_camera camera, const metal_grid_origin size, const float distance, const float3 ray, const Tangent_plane plane) -> float2 {
        const float cosine = metal::dot(plane.outward, ray);
        const float inverse = metal::copysign(1.0F / metal::max(metal::abs(cosine), Mirror_lobe::narrowest), cosine);
        const auto axes = plane.dual_basis(plane.outward);
        const float scale = 2.0F * metal::mix(1.0F, distance * metal::abs(metal::dot(safe_normalize(float3(camera.forward)), ray)), camera.perspective);
        const auto moved = [&](const float3 axis, const uint count) {
            const float3 projected = axis - ray * (inverse * metal::dot(axis, plane.outward));
            return (projected * axes) * (scale / float(count));
        };
        const float2 dx = moved(float3(camera.across), size.x);
        const float2 dy = moved(float3(camera.up), size.y);
        const float2 extent = metal::sqrt(dx * dx + dy * dy);
        const float area = metal::abs(metal::fma(dx.x, dy.y, -dx.y * dy.x));
        return extent * metal::sqrt(safe_div(area, extent.x * extent.y));
    }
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

// --- [SURFACE_SAMPLING]

auto row_at(const device material_part& part, const float2 place, const uint row) -> float4 {
    const uint slice = material_row_slice(part.varying, row);
    return (part.varying >> row & 1U) != 0U ? part.rows.sample(tiled, place / float2(part.extent), slice, metal::level(0.0F)) : reinterpret_cast<const device float4*>(&part.uniform_texel)[row];
}

auto filter_slope_covariance(const device material_part& part, const float2 place, const uint row, const float2 mean) -> float3 {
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
    return (part.varying >> row & 1U) != 0U ? gathered() : float3(0.0F);
}

template <uint... Row>
auto texel_at(const device material_part& part, const float2 place, metal::integer_sequence<uint, Row...>) -> material_texel {
    const metal::array<float4, material_texel_rows> rows{{row_at(part, place, Row)...}};
    const auto& texel = reinterpret_cast<const thread material_texel&>(rows);
    const float3 base = filter_slope_covariance(part, place, material_property_slope / 4U, texel.slope);
    const float3 coat = filter_slope_covariance(part, place, material_property_coat_slope / 4U, texel.coat_slope);
    const float4 covariance = row_at(part, place, covariance_row);
    return with<&material_texel::slope_variance, &material_texel::coat_slope_variance, &material_texel::slope_covariance, &material_texel::coat_slope_covariance>(
        texel, texel.slope_variance + base.x, texel.coat_slope_variance + coat.x, covariance.xy + base.yz, covariance.zw + coat.yz);
}

auto triangle_place(const device material_part& part, const uint primitive, const float2 share) -> float2 {
    const auto corner = [&](const uint at) { return float2(part.vertices[part.indices[3U * primitive + at]].place); };
    return corner(0U) + share.x * (corner(1U) - corner(0U)) + share.y * (corner(2U) - corner(0U));
}

auto triangle_patch(const device material_part& part, const uint primitive, const float2 share) -> Patch {
    const auto corners = [&](const auto of) {
        const auto corner = [&](const uint at) { return of(part.vertices[part.indices[3U * primitive + at]]); };
        return metal::float3x3(corner(0U), corner(1U), corner(2U));
    };
    const metal::float3x3 points = corners([](const device material_vertex& at) { return float3(at.position); });
    const metal::float3x3 across = corners([](const device material_vertex& at) { return float3(at.across); });
    const metal::float3x3 down = corners([](const device material_vertex& at) { return float3(at.down); });
    const float3 weight(1.0F - share.x - share.y, share);
    const float charted = float(metal::length_squared(across[0]) * metal::length_squared(across[1]) * metal::length_squared(across[2]) > 0.0F);
    return {
        .plane = {across * (charted * weight), down * (charted * weight), safe_normalize(metal::cross(points[1] - points[0], points[2] - points[0]))},
        .point = points * weight,
        .place = triangle_place(part, primitive, share),
        .extent = metal::max3(metal::length(points[0]), metal::length(points[1]), metal::length(points[2])),
    };
}

auto strand_patch(const device material_part& part, const uint segment, const float share, const float3 hit) -> Patch {
    const device material_strand_point* const control = part.points + part.indices[segment];
    const auto along = [&](const auto of) { return metal::catmull_rom(share, of(control[0]), of(control[1]), of(control[2]), of(control[3])); };
    const auto position = [](const device material_strand_point& at) { return float3(at.position); };
    const float3 axis = safe_normalize(metal::catmull_rom_derivative(share, position(control[0]), position(control[1]), position(control[2]), position(control[3])));
    const float3 center = along(position);
    const float radius = along([](const device material_strand_point& at) { return at.radius; });
    const float3 radial = hit - center;
    const float along_side = float(share > 0.0F && share < 1.0F);
    const metal::float3x3 frame = basis(radial - along_side * metal::dot(radial, axis) * axis, axis);
    return {
        .plane = {frame[0], -frame[1], frame[2]},
        .point = center + radius * frame[2],
        .place = along([](const device material_strand_point& at) { return float2(at.place); }),
        .extent = metal::length(center) + radius,
        .radius = radius,
    };
}

auto make_shading_point(const device material_part& part, const Patch patch, const float3 toward) -> Shading_point {
    const auto base = texel_at(part, patch.place, metal::make_integer_sequence<uint, shaded_rows>{});
    return {Lit_texel::facing(base, patch.plane, toward), patch};
}

// --- [SCATTERING]

[[gnu::always_inline]] auto scattering_response(const thread Lit_texel& at, const Passage passage) {
    return Scattering_response{viewed(layered(at.surface, at.frame, at.coat_frame, at.base_slope_covariance, at.coat_slope_covariance), passage)};
}

[[gnu::always_inline]] auto scattering_response(const metal_fiber optics, const thread Shading_point& at, const Passage passage) {
    const float4 color = at.texel.surface.base;
    const auto spread = shading::Microfacets{at.texel.base_slope_covariance}.tensor(at.texel.frame);
    const Fiber fiber{optics, Fiber::absorbing(color.rgb * color.a, optics.spread), at.patch.plane.across, at.texel.outward};
    return Scattering_response{viewed(fiber, with<&Passage::variance>(passage, passage.variance + spread))};
}

auto diffuse_exit_surface() -> metal_surface_properties { return with<&metal_surface_properties::specular>(dielectric_surface(float3(1.0F), 1.0F), float4(0.0F)); }

auto forward_cosine(const float asymmetry, const float random) -> float {
    const float ratio = (1.0F - asymmetry) / metal::fma(asymmetry, 2.0F * random - 1.0F, 1.0F);
    const float away = 2.0F * (1.0F - random) * metal::fma(asymmetry, random, 1.0F);
    return metal::clamp(metal::fma(-away, ratio * ratio, 1.0F), -1.0F, 1.0F);
}

// --- [PATH_TRACING]

auto path_medium(const material_path path) -> Medium { return {float3(path.absorption), float3(path.scattering), float3(0.0F)}; }

auto peak(const float3 light) -> float {
    const float3 magnitude = metal::abs(light);
    return metal::max3(magnitude.x, magnitude.y, magnitude.z);
}

auto survival(const float3 throughput, const uint steps) -> float {
    const float share = metal::min(peak(throughput), 1.0F);
    return metal::select(share, 1.0F, share > 0.0F && steps < certain_bounces);
}

struct Scene {
    constant material_view* view;
    const device material_part* parts;
    constant metal_light* lights;
    metal::raytracing::primitive_acceleration_structure mesh;
    metal::raytracing::intersection_function_buffer_arguments openings;

    // --- [RAYS]

    static auto is_miss(
        const metal::raytracing::intersection_result<metal::raytracing::triangle_data, metal::raytracing::curve_data, metal::raytracing::intersection_function_buffer, metal::raytracing::user_data>
            hit) -> bool {
        return hit.type == metal::raytracing::intersection_type::none;
    }

    template <material_ray Kind, typename Payload>
    auto intersected(const float3 origin, const float3 direction, const float reach, thread Payload& payload) const
        -> metal::raytracing::intersection_result<metal::raytracing::triangle_data, metal::raytracing::curve_data, metal::raytracing::intersection_function_buffer, metal::raytracing::user_data> {
        metal::raytracing::intersector<metal::raytracing::triangle_data, metal::raytracing::curve_data, metal::raytracing::intersection_function_buffer, metal::raytracing::user_data> tracer;
        tracer.assume_geometry_type(metal::raytracing::geometry_type::triangle | metal::raytracing::geometry_type::curve);
        tracer.assume_curve_basis(metal::raytracing::curve_basis::catmull_rom);
        tracer.assume_curve_type(metal::raytracing::curve_type::round);
        tracer.accept_any_intersection(Kind == material_ray_shadow);
        tracer.set_geometry_multiplier(material_ray_kinds);
        tracer.set_base_id(Kind);
        return tracer.intersect({origin, direction, 0.0F, reach}, mesh, openings, parts, payload);
    }

    auto met(const float3 origin, const float3 direction, const float reach, const uint key) const
        -> metal::raytracing::intersection_result<metal::raytracing::triangle_data, metal::raytracing::curve_data, metal::raytracing::intersection_function_buffer, metal::raytracing::user_data> {
        uint draw = key;
        return intersected<material_ray_path>(origin, direction, reach, draw);
    }

    auto visible(const float3 origin, const float3 direction, const float reach) const -> float3 {
        Shadow_payload shadow{float3(1.0F), view->shot.exterior_ior};
        const bool open = is_miss(intersected<material_ray_shadow>(origin, direction, reach, shadow));
        return open ? shadow.passed : float3(0.0F);
    }

    auto surface(
        const metal::raytracing::intersection_result<metal::raytracing::triangle_data, metal::raytracing::curve_data, metal::raytracing::intersection_function_buffer, metal::raytracing::user_data>
            hit,
        const material_path path,
        const float3 toward) const -> Shading_point {
        const device material_part& part = parts[hit.geometry_id];
        const bool strand = hit.type == metal::raytracing::intersection_type::curve;
        const auto fiber = [&] { return strand_patch(part, hit.primitive_id, hit.curve_parameter, float3(path.origin) + hit.distance * float3(path.direction)); };
        return make_shading_point(part, strand ? fiber() : triangle_patch(part, hit.primitive_id, hit.triangle_barycentric_coord), toward);
    }

    // --- [LIGHTS]

    auto lamps() const -> Lamps<> { return {lights, metal::min(view->light_count, uint(metal_most_lamps))}; }

    auto gained(const material_path path, const float3 light) const -> material_path {
        const float3 carried = float3(path.throughput) * light;
        const float high = peak(carried);
        return with<&material_path::radiance>(path, float3(path.radiance) + (path.bounce > 0U && high > view->shot.brightest ? carried * (view->shot.brightest / high) : carried));
    }

    template <typename Response, typename... Light>
    auto illuminated(const thread Scattering_response<Response>& lit, const thread Shading_point& at, const material_path path, const Light... sources) const -> float3 {
        const auto shone = [&](const Light_sample light) {
            const auto seen = [&] {
                const Scattered scattered = lit.scattered(light.direction);
                const float3 passed = path_medium(at.surrounded(path, light.direction)).transmission(light.distance);
                const float3 value = passed * scattered.value * light.radiance / (scattered.density + light.density);
                return metal::any(value > 0.0F) ? value * visible(at.lifted(light.direction), light.direction, light.distance * (1.0F - 0x1p-10F)) : float3(0.0F);
            };
            return light.density > 0.0F && at.agrees(light.direction) && !at.is_straight_transmission(light.direction) ? seen() : float3(0.0F);
        };
        return (... + shone(sources));
    }

    template <typename Transmission>
    auto arriving(const material_path path, const float distance, const Transmission through) const -> float3 {
        const bool viewed = path.density == INFINITY;
        const float3 direction(path.direction);
        const float3 scattered_at = float3(path.origin) - path.crossed * direction;
        const float2 interval(path.crossed, path.crossed + distance);
        const float3 shone = viewed ? float3(0.0F) : lamps().balanced(scattered_at, direction, interval, path.density, path.strength, through);
        const auto open = [&] {
            const Light_sample sky = Environment{view->environment}.found(scattered_at, direction);
            const float weight = viewed || has_state(path, material_path_state_scattered) ? 1.0F : safe_div(path.density, path.density + sky.density);
            return weight * sky.radiance * through(distance);
        };
        return distance < INFINITY ? shone : shone + open();
    }

    // --- [BODIES]

    auto trace_segment(const material_path path, const uint key) const -> Path_segment {
        const Medium medium = path_medium(path);
        const float3 extinction = medium.extinction();
        const bool scatters = metal::any(medium.scattering > 0.0F);
        const float4 random = unit_draws(pcg(uint4(key, 0U, 0U, 0U)));
        const float3 weight = metal::abs(float3(path.throughput));
        const float3 share = safe_div(weight, float3(weight.x + weight.y + weight.z), float3(1.0F / 3.0F));
        const float chosen = extinction[uint(random.x >= share.x) + uint(random.x >= share.x + share.y)];
        const float free = scatters && chosen > 0.0F ? -metal::log(random.y) / chosen : INFINITY;
        const metal::raytracing::intersection_result<metal::raytracing::triangle_data, metal::raytracing::curve_data, metal::raytracing::intersection_function_buffer, metal::raytracing::user_data>
            hit = met(path.origin, path.direction, free, key);
        const bool scattered = is_miss(hit) && free < INFINITY;
        const float distance = is_miss(hit) ? free : hit.distance;
        const auto through = [&](const float reach) {
            const float3 kept = medium.transmission(reach);
            return scatters ? safe_div(kept, float3(metal::dot(share, kept))) : kept;
        };
        const auto collision = [&] {
            const float3 kept = medium.transmission(distance);
            return safe_div(medium.scattering * kept, float3(metal::dot(share, extinction * kept)));
        };
        const material_path lit = has_state(path, material_path_state_buried) ? path : gained(path, arriving(path, distance, through));
        const material_path reached = with<&material_path::throughput>(lit, float3(path.throughput) * (scattered ? collision() : through(distance)));
        const auto turned = [&] {
            const float cosine = forward_cosine(path.asymmetry, random.z);
            const float3 direction = cone_sample(basis(path.direction), cosine, random.w);
            const float3 carried(reached.throughput);
            const float chance = survival(carried, path.walked);
            const bool survives = unit_draws(pcg(uint4(key, 1U, 0U, 0U))).x < chance;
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
                shading::draine(cosine, path.asymmetry, 0.0F),
                0.0F,
                0.0F,
                carried / metal::max(chance, FLT_MIN),
                path.walked + 1U,
                survives ? material_path_state(path.state | material_path_state_scattered) : material_path_state_ended);
        };
        const auto landed = [&] { return is_miss(hit) ? with<&material_path::state>(reached, material_path_state_ended) : reached; };
        return {scattered ? turned() : landed(), hit};
    }

    auto diffuse_segment(const material_path path, const uint key) const -> Path_segment {
        const float3 entry(path.entry);
        const Medium medium = path_medium(path);
        const metal::raytracing::intersection_result<metal::raytracing::triangle_data, metal::raytracing::curve_data, metal::raytracing::intersection_function_buffer, metal::raytracing::user_data>
            near = met(path.origin, entry, INFINITY, key);
        const metal::raytracing::intersection_result<metal::raytracing::triangle_data, metal::raytracing::curve_data, metal::raytracing::intersection_function_buffer, metal::raytracing::user_data>
            far = met(path.origin, -entry, INFINITY, key);
        const auto depth =
            [&](const metal::raytracing::
                    intersection_result<metal::raytracing::triangle_data, metal::raytracing::curve_data, metal::raytracing::intersection_function_buffer, metal::raytracing::user_data> hit) {
                return medium.extinction() * (is_miss(hit) ? FLT_MAX : hit.distance);
            };
        const Slab slab = Slab::holding(Diffusion::through(medium, float3(path.asymmetry)), {depth(near), depth(far), 1.0F, 1.0F});
        const float3 front = is_miss(near) ? float3(0.0F) : float3(path.throughput) * slab.above;
        const float3 back = is_miss(far) ? float3(0.0F) : float3(path.throughput) * slab.below;
        const float2 weight(rec709_luma(metal::abs(front)), rec709_luma(metal::abs(back)));
        const float portion = safe_div(weight.x, weight.x + weight.y, 1.0F);
        const bool returned = unit_draws(pcg(uint4(key, 0U, 0U, 0U))).x < portion;
        const auto state = weight.x + weight.y > 0.0F ? material_path_state(path.state & ~material_path_state_scattered) : material_path_state_ended;
        return {
            with<&material_path::direction, &material_path::throughput, &material_path::state>(
                path, returned ? entry : -entry, returned ? front / metal::max(portion, FLT_MIN) : back / (1.0F - portion), state),
            returned ? near : far
        };
    }

    // --- [SURFACES]

    template <typename Response>
    auto left(const thread Scattering_response<Response>& lit, const material_path path, const thread Shading_point& at, const float distance, const metal::float3x4 random) const -> material_path {
        const Lamps<>::Choice lamp = lamps().sample(at.patch.point, float3(random[1].zw, random[2].w));
        const float3 direct = illuminated(lit, at, path, Environment{view->environment}.sample(at.patch.point, random[1].xy), lamp.light);
        const float3 emitted = safe_div(lit.response.emitted(), float3(view->shot.white_luminance));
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
            .radiance = gained(path, direct + emitted).radiance,
            .asymmetry = body.asymmetry,
            .entry = at.texel.outward,
            .bounce = path.bounce + 1U,
            .absorption = body.absorption,
            .walked = path.walked,
            .scattering = body.scattering,
            .state = material_path_state(uint(alive) * (material_path_state_alive | uint(next.enters) * material_path_state_buried | (path.state & material_path_state_dispersed))),
        };
    }

    template <typename Draws, typename Record>
    auto shaded(const material_path path,
        const metal::raytracing::intersection_result<metal::raytracing::triangle_data, metal::raytracing::curve_data, metal::raytracing::intersection_function_buffer, metal::raytracing::user_data>
            hit,
        const Draws draws,
        const Record record) const -> material_path {
        const bool emerging = has_state(path, material_path_state_buried);
        const Shading_point met = surface(hit, path, float(!emerging) * -float3(path.direction));
        const auto flashing = [&] {
            const float4 facets = row_at(parts[hit.geometry_id], met.patch.place, glint_row);
            const Tangent_plane plane = met.patch.plane;
            const float2 footprint = Camera_ray::footprint(view->shot.camera, view->size, hit.distance, float3(path.direction), plane);
            const float area = metal::length(metal::cross(plane.across, plane.down));
            return with<&Shading_point::texel>(met, with<&Lit_texel::glints>(met.texel, Glints{met.patch.place, footprint, facets.x * area, facets.y}));
        };
        const auto continued = [&] {
            return emerging ? with<&Shading_point::texel>(
                                  met, with<&Lit_texel::surface, &Lit_texel::base_slope_covariance, &Lit_texel::coat_slope_covariance>(met.texel, diffuse_exit_surface(), float3(0.0F), float3(0.0F)))
                            : met;
        };
        const Shading_point at = path.bounce == 0U ? flashing() : continued();
        path.bounce == 0U ? record(at, float3(path.direction)) : void();
        const uint first = 3U * path.bounce + 1U;
        const metal::float3x4 random(draws(first), draws(first + 1U), draws(first + 2U));
        const Passage passage = at.texel.passage(emerging ? at.texel.frame[2] : -float3(path.direction), view->shot.exterior_ior);
        const auto strand = [&] { return left(scattering_response(parts[hit.geometry_id].fiber, at, passage), path, at, hit.distance, random); };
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
                return with<&Lit_texel::surface>(at.texel, with<&metal_surface_properties::ior, &metal_surface_properties::dispersion>(material, index, 0.0F));
            };
            const auto lit = scattering_response(splits ? glass() : at.texel, with<&Passage::spectrum, &Passage::lane>(passage, spectrum, spectral ? lane : wavelength_lanes));
            return left(lit, splits && !dispersed ? entered() : path, at, hit.distance, random);
        };
        return at.is_strand() ? strand() : layers();
    }

    // --- [TRACING]

    auto draws(const uint2 pixel) const {
        const Sample_sequence sequence = sample_sequence(pixel, view->shot.frame, view->shot.seed);
        return [=](const uint dimension) { return float4(sequence(0U, 2U * dimension).square, sequence(0U, 2U * dimension + 1U).square); };
    }

    auto opened(const uint2 pixel) const -> material_path {
        const material_shot shot = view->shot;
        const float2 shift = metal::any(metal::isnan(float2(shot.jitter))) ? draws(pixel)(0U).xy - 0.5F : float2(shot.jitter);
        const Camera_ray ray = Camera_ray::through(shot.camera, sample_position(pixel) + shift, view->size);
        return {
            .origin = ray.origin,
            .density = INFINITY,
            .direction = ray.direction,
            .throughput = float3(1.0F),
            .state = material_path_state_alive,
        };
    }

    template <typename Record>
    auto traced(const uint2 pixel, const material_path start, const Record record) const -> material_path {
        const material_shot shot = view->shot;
        const uint key = pcg(uint4(pixel, shot.frame, shot.seed)).x;
        const auto step = [&](const uint, const material_path path) {
            const uint drawn = pcg(uint4(key, path.bounce, path.walked, 1U)).x;
            const bool spent = path.walked >= shot.scatterings && has_state(path, material_path_state_scattered);
            const Path_segment flight = spent ? diffuse_segment(path, drawn) : trace_segment(path, drawn);
            const bool lands = has_state(flight.path, material_path_state_alive) && !is_miss(flight.hit);
            const bool strays = has_state(flight.path, material_path_state_scattered) && is_miss(flight.hit);
            const auto stopped = [&] { return strays ? flight.path : with<&material_path::state>(flight.path, material_path_state_ended); };
            return lands && path.bounce <= shot.bounces ? shaded(flight.path, flight.hit, draws(pixel), record) : stopped();
        };
        return fold(Steps<material_path_steps>(), start, step, [](const material_path path) { return has_state(path, material_path_state_alive); });
    }
};

auto projected(const material_camera camera, const float3 point) -> float3 {
    const float3 toward = point - float3(camera.eye);
    const float along = metal::dot(toward, float3(camera.forward));
    const float2 place(
        safe_div(metal::dot(toward, float3(camera.across)), metal::length_squared(float3(camera.across))), safe_div(metal::dot(toward, float3(camera.up)), metal::length_squared(float3(camera.up))));
    const float linear = (camera.farthest - along) / (camera.farthest - camera.nearest);
    const float inverse = safe_div(1.0F, metal::mix(1.0F, along, camera.perspective));
    return float3(place * inverse, metal::saturate(linear * metal::mix(1.0F, camera.nearest, camera.perspective) * inverse));
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [INTERSECTIONS]

#define OPENING [[intersection(triangle, metal::raytracing::triangle_data, metal::raytracing::curve_data, metal::raytracing::intersection_function_buffer, metal::raytracing::user_data)]]

OPENING auto material_path_opening(const uint geometry [[geometry_id]],
    const uint primitive [[primitive_id]],
    const float2 share [[barycentric_coord]],
    const device material_part* parts [[user_data_buffer]],
    ray_data uint& draw [[payload]]) -> bool {
    const device material_part& part = parts[geometry];
    return unit_draws(pcg(uint3(draw, geometry, primitive))).x < row_at(part, triangle_place(part, primitive, share), opacity_row)[opacity_lane];
}

OPENING auto material_shadow_cutout(const uint geometry [[geometry_id]],
    const uint primitive [[primitive_id]],
    const float2 share [[barycentric_coord]],
    const device material_part* parts [[user_data_buffer]],
    ray_data Shadow_payload& shadow [[payload]]) -> bool {
    const device material_part& part = parts[geometry];
    shadow.passed *= 1.0F - row_at(part, triangle_place(part, primitive, share), opacity_row)[opacity_lane];
    return !metal::any(shadow.passed > 0.0F);
}

OPENING auto material_shadow_pane(const uint geometry [[geometry_id]],
    const uint primitive [[primitive_id]],
    const float2 share [[barycentric_coord]],
    const float3 direction [[direction]],
    const device material_part* parts [[user_data_buffer]],
    ray_data Shadow_payload& shadow [[payload]]) -> bool {
    const device material_part& part = parts[geometry];
    const Lit_texel at = make_shading_point(part, triangle_patch(part, primitive, share), -direction).texel;
    const auto tint = [&] {
        const Substance glass = Base{at.surface, at.frame, at.base_slope_covariance}.substance(at.passage(-direction, shadow.exterior_ior));
        return glass.wall(-metal::dot(direction, at.frame[2])).transmitted;
    };
    shadow.passed *= metal::mix(float3(1.0F), at.is_clear_pane() ? tint() : float3(0.0F), at.surface.opacity);
    return !metal::any(shadow.passed > 0.0F);
}

// --- [KERNELS]

[[kernel]] void material_light(metal::texture2d<float, metal::access::read_write> gathered [[texture(0)]],
    metal::texture2d<float, metal::access::write> normals [[texture(1)]],
    metal::texture2d<float, metal::access::write> diffuse [[texture(2)]],
    metal::texture2d<float, metal::access::write> specular [[texture(3)]],
    metal::texture2d<float, metal::access::write> depths [[texture(4)]],
    metal::texture2d<float, metal::access::write> motions [[texture(5)]],
    metal::texture2d<float, metal::access::write> roughness [[texture(6)]],
    metal::texture2d<float, metal::access::write> reflections [[texture(7)]],
    const metal::raytracing::primitive_acceleration_structure mesh [[buffer(0)]],
    const device material_part* parts [[buffer(1)]],
    constant material_view& view [[buffer(2)]],
    constant metal_light* lights [[buffer(3)]],
    constant metal::raytracing::intersection_function_buffer_arguments& openings [[buffer(4)]],
    device material_path* paths [[buffer(5)]]) {
    const uint2 pixel = grid_position();
    const uint2 target = pixel + uint2(view.corner.x, view.corner.y);
    const float2 size = float2(uint2(view.size.x, view.size.y));
    const uint slot = view.rounds > 1U ? (pixel.y - view.row) * view.size.x + pixel.x : 0U;
    const bool lasts = view.round + 1U < view.rounds;
    const Scene scene{&view, parts, lights, mesh, openings};
    const auto record = [&](const Shading_point at, const float3 toward) {
        const auto guided = [&] {
            const bool found = at.patch.extent > 0.0F;
            const float3 now = found ? projected(view.shot.camera, at.patch.point) : float3(0.0F);
            const float3 then = found ? projected(view.shot.previous, at.patch.point) : float3(0.0F);
            const auto mirrored = [&] {
                const float3 direction = metal::reflect(toward, at.texel.frame[2]);
                const auto met = scene.met(at.lifted(direction), direction, INFINITY, pcg(uint4(pixel, view.shot.frame, view.shot.seed)).x);
                return metal::min(Scene::is_miss(met) ? view.shot.camera.farthest : met.distance, float(HALF_MAX));
            };
            const metal::float2x3 colors = found ? at.texel.reflectances() : metal::float2x3(float3(0.0F), float3(0.0F));
            normals.write(float4(at.texel.frame[2], 0.0F), target);
            diffuse.write(float4(colors[0], 1.0F), target);
            specular.write(float4(colors[1], 1.0F), target);
            depths.write(float4(now.z), target);
            motions.write(float4((then.xy - now.xy) * float2(0.5F, -0.5F) * size, 0.0F, 0.0F), target);
            roughness.write(float4(metal::sqrt(metal::sqrt(at.texel.variance()))), target);
            reflections.write(float4(found ? mirrored() : 0.0F), target);
        };
        metal::is_null_texture(normals) ? void() : guided();
    };
    const auto gather = [&](const material_path path) {
        path.bounce == 0U ? record(Shading_point{}, float3(0.0F)) : void();
        const float4 seen(float3(path.radiance), float(path.bounce > 0U));
        const float4 before = view.shot.frame > 0U ? gathered.read(target) : float4(0.0F);
        gathered.write(before + ((present(seen) ? seen : float4(0.0F)) - before) / (float(view.shot.frame) + 1.0F), target);
    };
    const auto advanced = [&](const material_path start) {
        const material_path path = scene.traced(pixel, start, record);
        const bool ended = !lasts || !has_state(path, material_path_state_alive);
        lasts ? void(paths[slot] = ended ? material_path{} : path) : void();
        ended ? gather(path) : void();
    };
    const material_path held = view.round == 0U ? scene.opened(pixel) : paths[slot];
    has_state(held, material_path_state_alive) ? advanced(held) : void();
}

[[kernel]] void material_look(metal::texture2d<float, metal::access::read_write> picture [[texture(0)]],
    const device material_part& part [[buffer(1)]],
    constant material_view& view [[buffer(2)]],
    constant metal_light* lights [[buffer(3)]]) {
    const uint2 pixel = grid_position();
    const float2 shift(view.shot.jitter);
    const Camera_ray ray = Camera_ray::through(view.shot.camera, sample_position(pixel) + metal::select(shift, float2(0.0F), metal::isnan(shift)), view.size);
    const bool opens = view.round == 0U;
    const float2 extent(part.extent);
    const float reach = safe_div(-ray.origin.z, ray.direction.z, -1.0F);
    const float3 point = ray.origin + reach * ray.direction;
    const float2 place = float2(point.x, -point.y) + 0.5F * extent;
    const auto lit = [&] {
        const material_texel texel = texel_at(part, place, metal::make_integer_sequence<uint, covariance_row>{});
        const Tangent_plane level{.across = {1.0F, 0.0F, 0.0F}, .down = {0.0F, -1.0F, 0.0F}, .outward = {0.0F, 0.0F, 1.0F}};
        const uint before = view.round * material_look_lamps;
        const Surroundings<material_look_lamps> around{
            opens ? Environment{view.environment} : Environment{with<&metal_environment::gain>(view.environment, float3(0.0F))}, {lights + before, metal::subsat(view.light_count, before)}, point
        };
        const material_texel seen = opens ? texel : with<&material_texel::surface>(texel, with<&metal_surface_properties::emission>(texel.surface, float4(0.0F)));
        return texel.surface.opacity
               * float4(Lit_texel::facing(seen, level, -ray.direction, place, Camera_ray::footprint(view.shot.camera, view.size, reach, ray.direction, level))
                            .lit(around, -ray.direction, view.shot.exterior_ior, view.shot.white_luminance),
                   float(opens));
    };
    const float4 found = reach > 0.0F && metal::all(place >= 0.0F && place <= extent) ? lit() : float4(0.0F);
    picture.write(opens ? found : picture.read(pixel) + found, pixel);
}
