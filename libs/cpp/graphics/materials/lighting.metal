#include <metal_curves>
#include <metal_raytracing>
#include <metal_stdlib>

#include "../shading/grid.h"
#include "../shading/lights.h"
#include "../shading/random/sequences.h"
#include "../shading/transport.h"
#include "lighting.h"
#include "lit_texel.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Shadow {
    float3 passed;
    float exterior_ior;
};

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

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint shaded_rows = __builtin_offsetof(material_texel, pores) / sizeof(float4);
constexpr constant uint glint_row = material_property_glint_density / 4U;
constexpr constant uint opacity_row = material_property_opacity / 4U;
constexpr constant uint opacity_lane = material_property_opacity % 4U;
constexpr constant uint certain_bounces = 3U;
constexpr constant float shortest_step = 0x1p-18F;

// --- [TYPES] ---------------------------------------------------------------------------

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

    auto strand() const -> bool { return patch.radius > 0.0F; }

    auto agrees(const float3 direction) const -> bool { return strand() || texel.agrees(direction); }

    auto lifted(const float3 direction) const -> float3 {
        const float3 across = direction - metal::dot(direction, patch.plane.across) * patch.plane.across;
        const float chord = metal::max(-2.0F * safe_div(metal::dot(across, texel.outward), metal::length_squared(across)), 0.0F) * float(strand());
        const float3 outward = texel.outward + chord * across;
        return ::shading::lifted(patch.point + chord * patch.radius * direction, metal::copysign(1.0F, metal::dot(direction, outward)) * outward, shortest_step * patch.extent);
    }
};

struct Leaving {
    Shading_point from;
    Sampled next;
    bool emerging;

    auto outside() const -> bool { return from.strand() || metal::dot(next.direction, from.texel.outward) > 0.0F; }

    auto straight() const -> bool { return from.texel.pane() && !outside(); }

    auto throughput() const -> float3 { return float(next.enters || from.agrees(next.direction)) * next.throughput; }

    auto direction(const float3 travelled) const -> float3 {
        const float risen = float(next.enters) * metal::max(metal::dot(next.direction, from.texel.outward), 0.0F);
        return metal::select(next.direction - 2.0F * risen * from.texel.outward, travelled, straight());
    }

    auto surrounded(const material_path path) const -> material_path {
        const metal_surface_properties surface = from.texel.surface;
        const Base base{surface, from.texel.frame};
        const bool passes = !outside() && surface.thin_wall < 0.5F;
        const bool open = !next.enters && (emerging || (passes && !from.texel.front));
        const auto within = [&](const Scattering_body body) {
            const Medium medium = extinguishing(body.extinction, body.albedo);
            return with<&material_path::absorption, &material_path::scattering, &material_path::asymmetry>(path, medium.absorption, medium.scattering, body.asymmetry);
        };
        const bool bounded = next.enters || (passes && !open);
        return open ? within({}) : bounded ? within(next.enters ? base.flesh() : base.glass()) : path;
    }
};

struct Flight {
    material_path path;
    metal::raytracing::intersection_result<metal::raytracing::triangle_data, metal::raytracing::curve_data, metal::raytracing::intersection_function_buffer, metal::raytracing::user_data> hit;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PARTS]

auto row_at(const device material_part& part, const float2 place, const uint row) -> float4 {
    constexpr metal::sampler tiled(metal::filter::linear, metal::address::repeat);
    const uint slice = material_row_slice(part.varying, row);
    return (part.varying >> row & 1U) != 0U ? part.rows.sample(tiled, place / float2(part.extent), slice, metal::level(0.0F)) : reinterpret_cast<const device float4*>(&part.uniform_texel)[row];
}

template <uint... Row>
auto texel_at(const device material_part& part, const float2 place, metal::integer_sequence<uint, Row...>) -> material_texel {
    const metal::array<float4, material_texel_rows> rows{{row_at(part, place, Row)...}};
    return reinterpret_cast<const thread material_texel&>(rows);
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

auto shaded_by(const device material_part& part, const Patch patch, const float3 toward) -> Shading_point {
    return {Lit_texel::facing(texel_at(part, patch.place, metal::make_integer_sequence<uint, shaded_rows>{}), patch.plane, toward), patch};
}

auto medium_around(const material_path path) -> Medium { return {float3(path.absorption), float3(path.scattering), float3(0.0F)}; }

auto holds(const material_path path, const material_path_state state) -> bool { return (path.state & state) != 0U; }

// --- [LAYERS]

template <typename Response>
struct Lit_surface {
    Response response;

    [[gnu::noinline]] auto scattered(const float3 light) const thread -> Scattered { return response.evaluate(light); }

    [[gnu::noinline]] auto sample(const float3 random) const thread -> Sampled {
        return response.sample(random, [&](const float3 light) { return scattered(light); });
    }
};

template <typename Response>
Lit_surface(Response) -> Lit_surface<Response>;

[[gnu::always_inline]] auto seen(const Lit_texel at, const Passage passage) { return Lit_surface{viewed(layered(at.surface, at.frame, at.coat_frame), passage)}; }

[[gnu::always_inline]] auto seen(const metal_fiber optics, const Shading_point at, const Passage passage) {
    const float4 color = at.texel.surface.base;
    return Lit_surface{viewed(Fiber{optics, Fiber::absorbing(color.rgb * color.a, optics.spread), at.patch.plane.across, at.texel.outward}, passage)};
}

auto matte() -> metal_surface_properties { return with<&metal_surface_properties::specular>(dielectric_surface(float3(1.0F), 1.0F), float4(0.0F)); }

auto forward_cosine(const float asymmetry, const float random) -> float {
    const float ratio = (1.0F - asymmetry * asymmetry) / (1.0F + asymmetry * (2.0F * random - 1.0F));
    return metal::abs(asymmetry) > 0x1p-10F ? (1.0F + asymmetry * asymmetry - ratio * ratio) / (2.0F * asymmetry) : 1.0F - 2.0F * random;
}

struct Camera_ray {
    float3 origin;
    float3 direction;

    static auto through(const material_camera camera, const float2 pixel, const metal_grid_origin size) -> Camera_ray {
        const float2 screen = clip_to_ndc(pixel, float2(uint2(size.x, size.y)));
        const float3 aside = screen.x * float3(camera.across) + screen.y * float3(camera.up);
        return {float3(camera.eye) + (1.0F - camera.perspective) * aside, safe_normalize(float3(camera.forward) + camera.perspective * aside)};
    }

    static auto footprint(const material_camera camera, const metal_grid_origin size, const float distance, const float cosine) -> float {
        return 2.0F * metal::length(float3(camera.across)) / float(size.x) * metal::mix(1.0F, distance, camera.perspective) * metal::rsqrt(metal::max(metal::abs(cosine), Mirror_lobe::narrowest));
    }
};

// --- [PATHS]

struct Scene {
    constant material_view* view;
    const device material_part* parts;
    constant metal_light* lights;
    metal::raytracing::primitive_acceleration_structure mesh;
    metal::raytracing::intersection_function_buffer_arguments openings;

    // --- [RAYS]

    static auto missed(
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
        Shadow shadow{float3(1.0F), view->shot.exterior_ior};
        const bool open = missed(intersected<material_ray_shadow>(origin, direction, reach, shadow));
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
        return shaded_by(part, strand ? fiber() : triangle_patch(part, hit.primitive_id, hit.triangle_barycentric_coord), toward);
    }

    // --- [LIGHTS]

    auto lamps() const -> Lamps<> { return {lights, metal::min(view->light_count, uint(metal_most_lamps))}; }

    auto gained(const material_path path, const float3 light) const -> material_path {
        const float3 carried = float3(path.throughput) * light;
        const float peak = metal::max3(carried.x, carried.y, carried.z);
        return with<&material_path::radiance>(path, float3(path.radiance) + (path.bounce > 0U && peak > view->shot.brightest ? carried * (view->shot.brightest / peak) : carried));
    }

    template <typename Response, typename... Light>
    auto illuminated(const thread Lit_surface<Response>& lit, const Shading_point at, const Light... sources) const -> float3 {
        const auto shone = [&](const Light_sample light) {
            const bool behind_pane = !at.strand() && at.texel.pane() && metal::dot(light.direction, at.texel.outward) < 0.0F;
            const auto seen = [&] {
                const Scattered scattered = lit.scattered(light.direction);
                const float3 value = scattered.value * light.radiance / (scattered.density + light.density);
                return metal::any(value > 0.0F) ? value * visible(at.lifted(light.direction), light.direction, light.distance * (1.0F - 0x1p-10F)) : float3(0.0F);
            };
            return light.density > 0.0F && at.agrees(light.direction) && !behind_pane ? seen() : float3(0.0F);
        };
        return (... + shone(sources));
    }

    auto arriving(const material_path path, const float distance) const -> float3 {
        const bool viewed = path.density == INFINITY;
        const float3 direction(path.direction);
        const float3 scattered_at = float3(path.origin) - path.crossed * direction;
        const float2 interval(path.crossed, path.crossed + distance);
        const float3 shone = viewed ? float3(0.0F) : lamps().balanced(scattered_at, direction, interval, path.density, path.strength);
        const auto open = [&] {
            const Light_sample sky = Environment{view->environment}.found(scattered_at, direction);
            return viewed ? sky.radiance : path.density / (path.density + sky.density) * sky.radiance;
        };
        return distance < INFINITY ? shone : shone + open();
    }

    // --- [BODIES]

    auto flown(const material_path path, const uint key) const -> Flight {
        const Medium medium = medium_around(path);
        const float3 extinction = medium.extinction();
        const bool scatters = metal::any(medium.scattering > 0.0F);
        const float4 random = unit_draws(pcg(uint4(key, 0U, 0U, 0U)));
        const float3 weight = float3(path.throughput) * medium.scattering / metal::max(extinction, FLT_MIN);
        const float3 share = safe_div(weight, float3(weight.x + weight.y + weight.z), float3(1.0F / 3.0F));
        const float chosen = random.x < share.x ? extinction.x : random.x < share.x + share.y ? extinction.y : extinction.z;
        const float free = scatters ? -metal::log(random.y) / metal::max(chosen, FLT_MIN) : INFINITY;
        const metal::raytracing::intersection_result<metal::raytracing::triangle_data, metal::raytracing::curve_data, metal::raytracing::intersection_function_buffer, metal::raytracing::user_data>
            hit = met(path.origin, path.direction, free, key);
        const bool scattered = missed(hit) && free < INFINITY;
        const float3 kept = metal::exp(-extinction * (missed(hit) ? metal::min(free, FLT_MAX) : hit.distance));
        const float density = scatters ? metal::max(metal::dot(share, scattered ? extinction * kept : kept), FLT_MIN) : 1.0F;
        const material_path reached = with<&material_path::throughput>(path, float3(path.throughput) * (scattered ? medium.scattering * kept : kept) / density);
        const auto turned = [&] {
            const float3 direction = cone_sample(basis(path.direction), forward_cosine(path.asymmetry, random.z), random.w);
            const float3 carried(reached.throughput);
            const float survival = metal::max(metal::min(metal::max3(carried.x, carried.y, carried.z), 1.0F), float(path.walked < certain_bounces));
            const bool survives = unit_draws(pcg(uint4(key, 1U, 0U, 0U))).x < survival;
            return with<&material_path::origin, &material_path::direction, &material_path::throughput, &material_path::walked, &material_path::state>(reached,
                float3(path.origin) + free * float3(path.direction),
                direction,
                carried / metal::max(survival, FLT_MIN),
                path.walked + 1U,
                survives ? material_path_state(path.state | material_path_state_scattered) : material_path_state_ended);
        };
        const auto landed = [&] {
            const auto crossed = scatters ? reached : gained(reached, arriving(reached, hit.distance));
            return missed(hit) ? with<&material_path::state>(crossed, material_path_state_ended) : crossed;
        };
        return {scattered ? turned() : landed(), hit};
    }

    auto diffused(const material_path path, const uint key) const -> Flight {
        const float3 entry(path.entry);
        const Medium medium = medium_around(path);
        const metal::raytracing::intersection_result<metal::raytracing::triangle_data, metal::raytracing::curve_data, metal::raytracing::intersection_function_buffer, metal::raytracing::user_data>
            near = met(path.origin, entry, INFINITY, key);
        const metal::raytracing::intersection_result<metal::raytracing::triangle_data, metal::raytracing::curve_data, metal::raytracing::intersection_function_buffer, metal::raytracing::user_data>
            far = met(path.origin, -entry, INFINITY, key);
        const auto depth =
            [&](const metal::raytracing::
                    intersection_result<metal::raytracing::triangle_data, metal::raytracing::curve_data, metal::raytracing::intersection_function_buffer, metal::raytracing::user_data> hit) {
                return medium.extinction() * (missed(hit) ? FLT_MAX : hit.distance);
            };
        const Slab slab = Slab::holding(Diffusion::through(medium, float3(path.asymmetry)), {depth(near), depth(far), 1.0F, 1.0F});
        const float3 front = missed(near) ? float3(0.0F) : float3(path.throughput) * slab.above;
        const float3 back = missed(far) ? float3(0.0F) : float3(path.throughput) * slab.below;
        const float2 weight(rec709_luma(front), rec709_luma(back));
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
    auto left(const thread Lit_surface<Response>& lit, const material_path path, const Shading_point at, const bool emerging, const float distance, const metal::float3x4 random) const
        -> material_path {
        const Lamps<>::Choice lamp = lamps().sample(at.patch.point, float3(random[1].zw, random[2].w));
        const float3 direct = illuminated(lit, at, Environment{view->environment}.sample(at.patch.point, random[1].xy), lamp.light);
        const float3 emitted = safe_div(lit.response.emitted(), float3(view->shot.white_luminance));
        const Leaving leaving{at, lit.sample(random[2].xyz), emerging};
        const float3 direction = leaving.direction(path.direction);
        const float3 kept = float3(path.throughput) * leaving.throughput();
        const float strongest = metal::max3(kept.x, kept.y, kept.z);
        const float survival = metal::max(metal::min(strongest, 1.0F), float(path.bounce < certain_bounces));
        const bool straight = leaving.straight();
        const bool alive = strongest > 0.0F && random[0].y < survival;
        const material_path body = leaving.surrounded(path);
        return {
            .origin = at.lifted(direction),
            .density = straight ? path.density : leaving.next.density,
            .direction = direction,
            .crossed = float(straight) * (path.crossed + distance),
            .throughput = kept / metal::max(survival, FLT_MIN),
            .strength = straight ? path.strength : lamp.strength,
            .radiance = gained(path, direct + emitted).radiance,
            .asymmetry = body.asymmetry,
            .entry = at.texel.outward,
            .bounce = path.bounce + 1U,
            .absorption = body.absorption,
            .walked = path.walked,
            .scattering = body.scattering,
            .state = material_path_state(uint(alive) * (material_path_state_alive | uint(leaving.next.enters) * material_path_state_buried)),
        };
    }

    template <typename Draws, typename Record>
    auto shaded(const material_path path,
        const metal::raytracing::intersection_result<metal::raytracing::triangle_data, metal::raytracing::curve_data, metal::raytracing::intersection_function_buffer, metal::raytracing::user_data>
            hit,
        const Draws draws,
        const Record record) const -> material_path {
        const bool emerging = holds(path, material_path_state_buried);
        const Shading_point met = surface(hit, path, float(!emerging) * -float3(path.direction));
        const auto flashing = [&] {
            const float4 facets = row_at(parts[hit.geometry_id], met.patch.place, glint_row);
            const float footprint = Camera_ray::footprint(view->shot.camera, view->size, hit.distance, metal::dot(met.texel.outward, float3(path.direction)));
            return with<&Shading_point::texel>(met, with<&Lit_texel::glints>(met.texel, Glints{met.patch.place, footprint, facets.x, facets.y}));
        };
        const Shading_point at = emerging ? with<&Shading_point::texel>(met, with<&Lit_texel::surface, &Lit_texel::variance>(met.texel, matte(), 0.0F)) : path.bounce == 0U ? flashing() : met;
        path.bounce == 0U ? record(at) : void();
        const uint first = 3U * path.bounce + 1U;
        const metal::float3x4 random(draws(first), draws(first + 1U), draws(first + 2U));
        const Passage passage = at.texel.passage(emerging ? at.texel.frame[2] : -float3(path.direction), view->shot.exterior_ior);
        const auto strand = [&] { return left(seen(parts[hit.geometry_id].fiber, at, passage), path, at, false, hit.distance, random); };
        const auto layers = [&] { return left(seen(at.texel, with<&Passage::spectrum>(passage, wavelength_bundle(random[0].x, 0.0F))), path, at, emerging, hit.distance, random); };
        return at.strand() ? strand() : layers();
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
            const bool spent = path.walked >= shot.scatterings && holds(path, material_path_state_scattered);
            const Flight flight = spent ? diffused(path, drawn) : flown(path, drawn);
            const bool lands = holds(flight.path, material_path_state_alive) && !missed(flight.hit);
            const bool strays = holds(flight.path, material_path_state_scattered) && missed(flight.hit);
            const auto stopped = [&] { return strays ? flight.path : with<&material_path::state>(flight.path, material_path_state_ended); };
            return lands && path.bounce <= shot.bounces ? shaded(flight.path, flight.hit, draws(pixel), record) : stopped();
        };
        return fold(Steps<material_path_steps>(), start, step, [](const material_path path) { return holds(path, material_path_state_alive); });
    }
};

auto projected(const material_camera camera, const float3 point) -> float3 {
    const float3 toward = point - float3(camera.eye);
    const float along = metal::dot(toward, float3(camera.forward));
    const float2 place(metal::dot(toward, float3(camera.across)) / metal::length_squared(float3(camera.across)), metal::dot(toward, float3(camera.up)) / metal::length_squared(float3(camera.up)));
    const float linear = (camera.farthest - along) / (camera.farthest - camera.nearest);
    return float3(place * metal::mix(1.0F, 1.0F / along, camera.perspective), metal::saturate(linear * metal::mix(1.0F, camera.nearest / along, camera.perspective)));
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [OPENINGS]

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
    ray_data Shadow& shadow [[payload]]) -> bool {
    const device material_part& part = parts[geometry];
    shadow.passed *= 1.0F - row_at(part, triangle_place(part, primitive, share), opacity_row)[opacity_lane];
    return !metal::any(shadow.passed > 0.0F);
}

OPENING auto material_shadow_pane(const uint geometry [[geometry_id]],
    const uint primitive [[primitive_id]],
    const float2 share [[barycentric_coord]],
    const float3 direction [[direction]],
    const device material_part* parts [[user_data_buffer]],
    ray_data Shadow& shadow [[payload]]) -> bool {
    const device material_part& part = parts[geometry];
    const Lit_texel at = shaded_by(part, triangle_patch(part, primitive, share), -direction).texel;
    const auto tint = [&] {
        const Substance glass = Base{at.surface, at.frame}.substance(at.passage(-direction, shadow.exterior_ior));
        return glass.wall(-metal::dot(direction, at.frame[2])).transmitted;
    };
    shadow.passed *= metal::mix(float3(1.0F), at.pane() ? tint() : float3(0.0F), at.surface.opacity);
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
    const metal::raytracing::primitive_acceleration_structure mesh [[buffer(0)]],
    const device material_part* parts [[buffer(1)]],
    constant material_view& view [[buffer(2)]],
    constant metal_light* lights [[buffer(3)]],
    constant metal::raytracing::intersection_function_buffer_arguments& openings [[buffer(4)]],
    device material_path* paths [[buffer(5)]]) {
    const uint2 pixel = grid_position();
    const uint2 target = pixel + uint2(view.corner.x, view.corner.y);
    const float2 size = float2(uint2(view.size.x, view.size.y));
    device material_path* const stored = paths + (pixel.y - view.row) * view.size.x + pixel.x;
    const bool lasts = view.round + 1U < view.rounds;
    const Scene scene{&view, parts, lights, mesh, openings};
    const auto record = [&](const Shading_point at) {
        const auto guided = [&] {
            const bool found = at.patch.extent > 0.0F;
            const float3 now = found ? projected(view.shot.camera, at.patch.point) : float3(0.0F);
            const float3 then = found ? projected(view.shot.previous, at.patch.point) : float3(0.0F);
            const metal::float2x3 colors = at.texel.reflectances();
            normals.write(float4(at.texel.frame[2], 0.0F), target);
            diffuse.write(float4(colors[0], 1.0F), target);
            specular.write(float4(colors[1], 1.0F), target);
            depths.write(float4(now.z), target);
            motions.write(float4((then.xy - now.xy) * float2(0.5F, -0.5F) * size, 0.0F, 0.0F), target);
            roughness.write(float4(at.texel.surface.roughness), target);
        };
        metal::is_null_texture(normals) ? void() : guided();
    };
    const auto gather = [&](const material_path path) {
        path.bounce == 0U ? record(Shading_point{}) : void();
        const float4 seen(float3(path.radiance), float(path.bounce > 0U));
        const float4 before = view.shot.frame > 0U ? gathered.read(target) : float4(0.0F);
        gathered.write(before + ((present(seen) ? seen : float4(0.0F)) - before) / (float(view.shot.frame) + 1.0F), target);
    };
    const auto advanced = [&](const material_path start) {
        const material_path path = scene.traced(pixel, start, record);
        const bool ended = !lasts || !holds(path, material_path_state_alive);
        lasts ? void(*stored = ended ? material_path{} : path) : void();
        ended ? gather(path) : void();
    };
    const material_path held = view.round == 0U ? scene.opened(pixel) : *stored;
    holds(held, material_path_state_alive) ? advanced(held) : void();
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
        const material_texel texel = texel_at(part, place, metal::make_integer_sequence<uint, material_texel_rows>{});
        const Tangent_plane level{.across = {1.0F, 0.0F, 0.0F}, .down = {0.0F, -1.0F, 0.0F}, .outward = {0.0F, 0.0F, 1.0F}};
        const uint before = view.round * material_look_lamps;
        const Surroundings<material_look_lamps> around{
            opens ? Environment{view.environment} : Environment{with<&metal_environment::gain>(view.environment, float3(0.0F))}, {lights + before, metal::subsat(view.light_count, before)}, point
        };
        const material_texel seen = opens ? texel : with<&material_texel::surface>(texel, with<&metal_surface_properties::emission>(texel.surface, float4(0.0F)));
        return texel.surface.opacity
               * float4(Lit_texel::facing(seen, level, -ray.direction, place, Camera_ray::footprint(view.shot.camera, view.size, reach, ray.direction.z))
                            .lit(around, -ray.direction, view.shot.exterior_ior, view.shot.white_luminance),
                   float(opens));
    };
    const float4 found = reach > 0.0F && metal::all(place >= 0.0F && place <= extent) ? lit() : float4(0.0F);
    picture.write(opens ? found : picture.read(pixel) + found, pixel);
}

[[kernel]] void material_rows_compared(const metal::texture2d_array<float, metal::access::read> rows [[texture(0)]], device material_survey& survey [[buffer(0)]], constant uint& first [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const Steps<material_texel_rows> steps(metal::min(rows.get_array_size(), metal::subsat(uint(material_texel_rows), first)));
    const auto differs = [&](const uint slice, const uint held) { return held | uint(metal::any(rows.read(pixel, slice) != rows.read(uint2(0U), slice))) << (first + slice); };
    const uint differing = metal::simd_or(fold(steps, 0U, differs));
    differing != 0U && metal::simd_is_first() ? void(metal::atomic_fetch_or_explicit(reinterpret_cast<device metal::atomic_uint*>(&survey.varying), differing, metal::memory_order_relaxed)) : void();
    each(Steps<material_texel_rows>(metal::all(pixel == 0U) ? steps.count : 0U), [&](const uint slice) { reinterpret_cast<device float4*>(&survey.texel)[first + slice] = rows.read(pixel, slice); });
}
