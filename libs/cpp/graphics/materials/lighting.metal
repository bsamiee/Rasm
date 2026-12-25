#include <metal_curves>
#include <metal_raytracing>
#include <metal_stdlib>

#include "../shading/grid.h"
#include "../shading/lights.h"
#include "../shading/random/sequences.h"
#include "../shading/surface_layers.h"
#include "../shading/transport.h"
#include "lighting.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Shadow {
    float3 passed;
    float exterior_ior;
};

namespace {

using namespace shading;

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint texel_rows = sizeof(material_texel) / sizeof(float4);
constexpr constant uint shaded_rows = __builtin_offsetof(material_texel, pores) / sizeof(float4);
constexpr constant uint opacity_row = material_property_opacity / 4U;
constexpr constant uint opacity_lane = material_property_opacity % 4U;
constexpr constant uint certain_bounces = 3U;
constexpr constant float shortest_step = 0x1p-18F;
constexpr constant float grazing_cosine = 0x1p-7F;
constexpr constant float clearest_variance = 0x1p-13F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Body {
    Medium medium;
    float asymmetry;
    bool diffusing;

    static auto of(const Scattering_body body, const bool diffusing) -> Body { return {extinguishing(body.extinction, body.albedo), body.asymmetry, diffusing}; }

    auto scatters() const -> bool { return metal::any(medium.scattering > 0.0F); }
};

struct Path {
    float3 origin;
    float3 direction;
    float3 throughput;
    float3 radiance;
    float3 entry;
    float density;
    float crossed;
    Body body;
    uint bounce;
    bool alive;
};

struct Patch {
    float3 point;
    float3 across;
    float3 down;
    float3 outward;
    float2 place;
    float extent;

    auto tilted(const float2 slope) const -> float3 {
        const float3 upright = safe_normalize(metal::cross(down, across));
        const float3 normal = safe_normalize(metal::cross(down + slope.y * upright, across + slope.x * upright));
        return metal::any(normal != 0.0F) ? normal : outward;
    }
};

struct Shading_point {
    float3 point;
    float3 outward;
    float extent;
    bool front;
    metal::float3x3 frame;
    metal::float3x3 coat_frame;
    metal_surface_properties surface;
    float slope_variance;

    auto lifted(const float3 direction) const -> float3 { return ::shading::lifted(point, metal::copysign(1.0F, metal::dot(direction, outward)) * outward, shortest_step * extent); }

    auto agrees(const float3 direction) const -> bool { return metal::dot(direction, frame[2]) * metal::dot(direction, outward) > 0.0F; }

    auto passage(const float3 toward, const float exterior_ior) const -> Passage {
        return {.view = toward, .ior = exterior_ior, .variance = slope_variance, .within = !front && surface.thin_wall < 0.5F, .walked = front};
    }

    auto pane() const -> bool {
        const bool bare = metal::max3(surface.coat.a, surface.fuzz.a, surface.film_weight) <= 0.0F && metal::max(surface.haze, surface.conductor.a) <= 0.0F;
        const float squared = surface.roughness * surface.roughness;
        return bare && metal::min(surface.thin_wall, surface.transmission.a) >= 1.0F && squared * squared + slope_variance <= clearest_variance;
    }
};

struct Guide {
    float3 normal;
    float roughness;
    float3 diffuse;
    float3 specular;
    float3 point;
    bool seen;
};

using Ray_hit = metal::raytracing::intersection_result<metal::raytracing::triangle_data, metal::raytracing::curve_data, metal::raytracing::intersection_function_buffer, metal::raytracing::user_data>;

struct Flight {
    Path path;
    Ray_hit hit;
    bool scattered;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <auto... Member, typename Record, typename... Values>
auto with(Record next, const Values... values) -> Record {
    ((next.*Member = values), ...);
    return next;
}

// --- [PARTS]

auto row_at(const device material_part& part, const float2 place, const uint row) -> float4 {
    constexpr metal::sampler tiled(metal::filter::linear, metal::address::repeat);
    const uint slice = metal::popcount(part.varying & ((1U << row) - 1U));
    return (part.varying >> row & 1U) != 0U ? part.rows.sample(tiled, place / float2(part.extent), slice, metal::level(0.0F)) : reinterpret_cast<const device float4*>(&part.uniform_texel)[row];
}

template <uint... Row>
auto texel_at(const device material_part& part, const float2 place, metal::integer_sequence<uint, Row...>) -> material_texel {
    const metal::array<float4, texel_rows> rows{{row_at(part, place, Row)...}};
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
    const bool charted = metal::all(float3(metal::length_squared(across[0]), metal::length_squared(across[1]), metal::length_squared(across[2])) > 0.0F);
    const float3 farthest = metal::max3(metal::abs(points[0]), metal::abs(points[1]), metal::abs(points[2]));
    return {
        .point = points * weight,
        .across = charted ? across * weight : float3(0.0F),
        .down = charted ? down * weight : float3(0.0F),
        .outward = safe_normalize(metal::cross(points[1] - points[0], points[2] - points[0])),
        .place = triangle_place(part, primitive, share),
        .extent = metal::max3(farthest.x, farthest.y, farthest.z),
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
    const bool capped = share <= 0.0F || share >= 1.0F;
    const metal::float3x3 frame = basis(capped ? radial : radial - metal::dot(radial, axis) * axis, axis);
    return {
        .point = center + radius * frame[2],
        .across = frame[0],
        .down = -frame[1],
        .outward = frame[2],
        .place = along([](const device material_strand_point& at) { return float2(at.place); }),
        .extent = metal::max3(metal::abs(center.x), metal::abs(center.y), metal::abs(center.z)) + radius,
    };
}

auto shaded_by(const device material_part& part, const Patch patch, const float3 toward) -> Shading_point {
    const material_texel texel = texel_at(part, patch.place, metal::make_integer_sequence<uint, shaded_rows>{});
    const metal_surface_properties surface = texel.surface;
    const float side = metal::dot(patch.outward, toward) < 0.0F ? -1.0F : 1.0F;
    const auto framed = [&](const float2 slope) {
        const float3 normal = side * patch.tilted(slope);
        const float cosine = metal::dot(normal, toward);
        return basis(cosine > grazing_cosine ? normal : safe_normalize(normal + (grazing_cosine - cosine) * toward), patch.across);
    };
    const float film = texel.coat_height - texel.height;
    const float3 tint = surface.coat_thickness > 0.0F && film > 0.0F ? metal::powr(surface.coat.rgb, float3(film / surface.coat_thickness)) : surface.coat.rgb;
    const float2 upward(1.0F, -side);
    return {
        .point = patch.point,
        .outward = side * patch.outward,
        .extent = patch.extent,
        .front = side > 0.0F,
        .frame = framed(float2(texel.slope)),
        .coat_frame = framed(float2(texel.coat_slope)),
        .surface = with<&metal_surface_properties::coat, &metal_surface_properties::anisotropy, &metal_surface_properties::coat_anisotropy>(
            surface, float4(tint, surface.coat.a), surface.anisotropy * upward, surface.coat_anisotropy * upward),
        .slope_variance = texel.slope_variance,
    };
}

// --- [LAYERS]

struct Lit_surface {
    decltype(viewed(layered(metal_surface_properties{}, metal::float3x3(1.0F)), Passage{})) response;

    [[gnu::noinline]] static auto seen(const Shading_point at, const Passage passage) -> Lit_surface { return {viewed(layered(at.surface, at.frame, at.coat_frame), passage)}; }

    [[gnu::noinline]] auto scattered(const float3 light) const thread -> Scattered { return response.evaluate(light); }

    [[gnu::noinline]] auto drawn(const float3 random) const thread -> Drawn { return response.drawn(random); }
};

auto matte() -> metal_surface_properties { return with<&metal_surface_properties::specular>(dielectric_surface(float3(1.0F), 1.0F), float4(0.0F)); }

auto forward_cosine(const float asymmetry, const float random) -> float {
    const float ratio = (1.0F - asymmetry * asymmetry) / (1.0F + asymmetry * (2.0F * random - 1.0F));
    return metal::abs(asymmetry) > 0x1p-10F ? (1.0F + asymmetry * asymmetry - ratio * ratio) / (2.0F * asymmetry) : 1.0F - 2.0F * random;
}

// --- [PATHS]

struct Scene {
    constant material_view* view;
    const device material_part* parts;
    constant metal_light* lights;
    metal::raytracing::primitive_acceleration_structure mesh;
    metal::raytracing::intersection_function_buffer_arguments openings;

    // --- [RAYS]

    static auto missed(const Ray_hit hit) -> bool { return hit.type == metal::raytracing::intersection_type::none; }

    template <material_ray Kind, typename Payload>
    auto intersected(const float3 origin, const float3 direction, const float reach, thread Payload& payload) const -> Ray_hit {
        metal::raytracing::intersector<metal::raytracing::triangle_data, metal::raytracing::curve_data, metal::raytracing::intersection_function_buffer, metal::raytracing::user_data> tracer;
        tracer.assume_geometry_type(metal::raytracing::geometry_type::triangle | metal::raytracing::geometry_type::curve);
        tracer.assume_curve_basis(metal::raytracing::curve_basis::catmull_rom);
        tracer.assume_curve_type(metal::raytracing::curve_type::round);
        tracer.accept_any_intersection(Kind == material_ray_shadow);
        tracer.set_geometry_multiplier(material_ray_kinds);
        tracer.set_base_id(Kind);
        return tracer.intersect({origin, direction, 0.0F, reach}, mesh, openings, parts, payload);
    }

    auto met(const float3 origin, const float3 direction, const float reach, const uint key) const -> Ray_hit {
        uint draw = key;
        return intersected<material_ray_path>(origin, direction, reach, draw);
    }

    auto visible(const float3 origin, const float3 direction, const float reach) const -> float3 {
        Shadow shadow{float3(1.0F), view->shot.exterior_ior};
        const bool open = missed(intersected<material_ray_shadow>(origin, direction, reach, shadow));
        return open ? shadow.passed : float3(0.0F);
    }

    auto surface(const Ray_hit hit, const Path path, const float3 toward) const -> Shading_point {
        const device material_part& part = parts[hit.geometry_id];
        const bool strand = hit.type == metal::raytracing::intersection_type::curve;
        const auto fiber = [&] { return strand_patch(part, hit.primitive_id, hit.curve_parameter, path.origin + hit.distance * path.direction); };
        return shaded_by(part, strand ? fiber() : triangle_patch(part, hit.primitive_id, hit.triangle_barycentric_coord), toward);
    }

    // --- [LIGHTS]

    auto lamps() const -> uint { return metal::min(view->light_count, uint(material_most_lights)); }

    auto limited(const Path path, const float3 light) const -> Path {
        const float3 carried = path.throughput * light;
        const float peak = metal::max3(carried.x, carried.y, carried.z);
        return with<&Path::radiance>(path, path.radiance + (path.bounce > 0U && peak > view->shot.brightest ? carried * (view->shot.brightest / peak) : carried));
    }

    auto illuminated(const thread Lit_surface& lit, const Shading_point at, const float4 placed, const float pick) const -> float3 {
        const uint lamp = metal::min(uint(pick * float(lamps())), metal::subsat(lamps(), 1U));
        const Steps<2U> steps(lamps() > 0U ? 2U : 1U);
        return fold(steps, float3(0.0F), [&](const uint source, const float3 sum) {
            const bool sky = source == 0U;
            const Light_sample light = sky ? Environment{view->environment}.sample(at.point, placed.xy) : Light{lights[lamp]}.sample(at.point, placed.zw);
            const bool counted = light.density > 0.0F && at.agrees(light.direction) && !(at.pane() && metal::dot(light.direction, at.outward) < 0.0F);
            const auto shone = [&] {
                const Scattered seen = lit.scattered(light.direction);
                const float3 value = seen.value * light.radiance / (seen.density + (sky ? light.density : light.density / float(lamps())));
                return metal::any(value > 0.0F) ? value * visible(at.lifted(light.direction), light.direction, light.distance * (1.0F - 0x1p-10F)) : float3(0.0F);
            };
            return counted ? sum + shone() : sum;
        });
    }

    auto arriving(const Path path, const float distance) const -> float3 {
        const bool viewed = path.density == INFINITY;
        const float3 scattered_at = path.origin - path.crossed * path.direction;
        const auto balanced = [&](const Light_sample light, const float density) { return path.density / (path.density + density) * light.radiance; };
        const Steps<material_most_lights> steps(viewed ? 0U : lamps());
        const float3 shone = fold(steps, float3(0.0F), [&](const uint lamp, const float3 sum) {
            const Light_sample light = Light{lights[lamp]}.found(scattered_at, path.direction);
            return light.distance > path.crossed && light.distance <= path.crossed + distance ? sum + balanced(light, light.density / float(lamps())) : sum;
        });
        const auto open = [&] {
            const Light_sample sky = Environment{view->environment}.found(scattered_at, path.direction);
            return viewed ? sky.radiance : balanced(sky, sky.density);
        };
        return distance < INFINITY ? shone : shone + open();
    }

    // --- [BODIES]

    auto flown(const Path path, const uint key) const -> Flight {
        const Medium medium = path.body.medium;
        const float3 extinction = medium.extinction();
        const float4 random = unit_draws(pcg(uint4(key, 0U, 0U, 0U)));
        const float3 weight = path.throughput * medium.scattering / metal::max(extinction, FLT_MIN);
        const float3 share = safe_div(weight, float3(weight.x + weight.y + weight.z), float3(1.0F / 3.0F));
        const float chosen = random.x < share.x ? extinction.x : random.x < share.x + share.y ? extinction.y : extinction.z;
        const float free = path.body.scatters() ? -metal::log(random.y) / metal::max(chosen, FLT_MIN) : INFINITY;
        const Ray_hit hit = met(path.origin, path.direction, free, key);
        const bool scattered = missed(hit) && free < INFINITY;
        const float3 kept = metal::exp(-extinction * (missed(hit) ? metal::min(free, FLT_MAX) : hit.distance));
        const float3 passed = scattered ? medium.scattering * kept : kept;
        const float density = path.body.scatters() ? metal::max(metal::dot(share, scattered ? extinction * kept : kept), FLT_MIN) : 1.0F;
        const Path reached = with<&Path::throughput>(path, path.throughput * passed / density);
        const auto turned = [&] {
            const float3 direction = cone_sample(basis(path.direction), forward_cosine(path.body.asymmetry, random.z), random.w);
            return with<&Path::origin, &Path::direction>(reached, path.origin + free * path.direction, direction);
        };
        return {scattered ? turned() : reached, hit, scattered};
    }

    auto diffused(const Path path, const uint key) const -> Flight {
        const Ray_hit near = met(path.origin, path.entry, INFINITY, key);
        const Ray_hit far = met(path.origin, -path.entry, INFINITY, key);
        const auto depth = [&](const Ray_hit hit) { return path.body.medium.extinction() * (missed(hit) ? FLT_MAX : hit.distance); };
        const Slab slab = Slab::holding(Diffusion::through(path.body.medium, path.body.asymmetry), {depth(near), depth(far), 1.0F, 1.0F});
        const float3 front = missed(near) ? float3(0.0F) : path.throughput * slab.above;
        const float3 back = missed(far) ? float3(0.0F) : path.throughput * slab.below;
        const float2 weight(rec709_luma(front), rec709_luma(back));
        const float portion = safe_div(weight.x, weight.x + weight.y, 1.0F);
        const bool returned = unit_draws(pcg(uint4(key, 0U, 0U, 0U))).x < portion;
        const float3 throughput = returned ? front / metal::max(portion, FLT_MIN) : back / (1.0F - portion);
        return {with<&Path::direction, &Path::throughput, &Path::alive>(path, returned ? path.entry : -path.entry, throughput, weight.x + weight.y > 0.0F), returned ? near : far, false};
    }

    // --- [SURFACES]

    template <typename Draws, typename Record>
    auto shaded(const Path path, const Ray_hit hit, const Draws draws, const Record record) const -> Path {
        const bool emerging = path.body.diffusing;
        const Shading_point found = surface(hit, path, emerging ? float3(0.0F) : -path.direction);
        const Shading_point at = emerging ? with<&Shading_point::surface, &Shading_point::slope_variance>(found, matte(), 0.0F) : found;
        path.bounce == 0U ? record(guide_of(at)) : void();

        const uint first = 3U * path.bounce + 1U;
        const float4 choice = draws(first);
        const float4 placed = draws(first + 1U);
        const float4 leaving = draws(first + 2U);
        const Passage passage = with<&Passage::spectrum>(at.passage(emerging ? at.frame[2] : -path.direction, view->shot.exterior_ior), wavelength_bundle(choice.x, 0.0F));
        const Lit_surface lit = Lit_surface::seen(at, passage);
        const float3 emitted = safe_div(lit.response.emitted(), float3(view->shot.white_luminance));
        const Path shone = limited(path, illuminated(lit, at, placed, leaving.w) + emitted);

        const Drawn drawn = lit.drawn(leaving.xyz);
        const Sampled next = lit.response.weighed(drawn, drawn.enters ? Scattered{float3(0.0F), 0.0F} : lit.scattered(drawn.direction));
        const bool outside = metal::dot(next.direction, at.outward) > 0.0F;
        const bool straight = at.pane() && !outside;
        const bool passes = !outside && at.surface.thin_wall < 0.5F;
        const float3 direction = straight ? path.direction : next.enters && outside ? metal::reflect(next.direction, at.outward) : next.direction;
        const float3 kept = next.enters || at.agrees(next.direction) ? path.throughput * next.throughput : float3(0.0F);
        const float strongest = metal::max3(kept.x, kept.y, kept.z);
        const float survival = path.bounce < certain_bounces ? 1.0F : metal::min(strongest, 1.0F);
        const Base base{at.surface, at.frame};
        return {
            .origin = at.lifted(direction),
            .direction = direction,
            .throughput = kept / metal::max(survival, FLT_MIN),
            .radiance = shone.radiance,
            .entry = at.outward,
            .density = straight ? path.density : next.density,
            .crossed = straight ? path.crossed + hit.distance : 0.0F,
            .body = next.enters ? Body::of(base.flesh(), true) : passes && at.front && !emerging ? Body::of(base.glass(), false) : passes || emerging ? Body{} : path.body,
            .bounce = path.bounce + 1U,
            .alive = strongest > 0.0F && choice.y < survival,
        };
    }

    static auto guide_of(const Shading_point at) -> Guide {
        const metal_surface_properties surface = at.surface;
        const float3 mirror = metal::mix(normal_reflectance(surface.ior) * surface.specular.a * surface.specular.rgb, surface.conductor_weight * surface.conductor.rgb, surface.conductor.a);
        const float3 opaque = metal::mix(surface.base.rgb * surface.base.a, surface.subsurface.rgb, surface.subsurface.a);
        return {
            .normal = at.frame[2],
            .roughness = surface.roughness,
            .diffuse = metal::mix(opaque, float3(1.0F), surface.transmission.a) * (1.0F - surface.conductor.a),
            .specular = mirror + surface.coat.a * normal_reflectance(surface.coat_ior),
            .point = at.point,
            .seen = true,
        };
    }

    // --- [TRACING]

    template <typename Record>
    auto traced(const uint2 pixel, const Record record) const -> Path {
        const material_shot shot = view->shot;
        const material_camera camera = shot.camera;
        const Sample_sequence sequence = sample_sequence(pixel, shot.frame, shot.seed);
        const uint key = pcg(uint4(pixel, shot.frame, shot.seed)).x;
        const auto draws = [&](const uint dimension) { return float4(sequence(0U, 2U * dimension).square, sequence(0U, 2U * dimension + 1U).square); };
        const float2 shift = metal::any(metal::isnan(float2(shot.jitter))) ? draws(0U).xy - 0.5F : float2(shot.jitter);
        const float2 screen = clip_to_ndc(sample_position(pixel) + shift, float2(uint2(view->size.x, view->size.y)));
        const float3 aside = screen.x * float3(camera.across) + screen.y * float3(camera.up);
        const Path first{
            .origin = float3(camera.eye) + (1.0F - camera.perspective) * aside,
            .direction = safe_normalize(float3(camera.forward) + camera.perspective * aside),
            .throughput = 1.0F,
            .radiance = 0.0F,
            .entry = 0.0F,
            .density = INFINITY,
            .crossed = 0.0F,
            .body = {},
            .bounce = 0U,
            .alive = true,
        };
        const uint bounces = metal::min(shot.bounces, uint(material_most_bounces));
        const uint scatterings = metal::min(shot.scatterings, uint(material_most_scatterings));
        const auto advance = [&](const uint step, const Path path) {
            const uint segment = pcg(uint3(key, step, 1U)).x;
            const bool scatters = path.body.scatters();
            const Flight flight = scatters && step - path.bounce >= scatterings ? diffused(path, segment) : flown(path, segment);
            const bool landed = !missed(flight.hit);
            const auto arrived = [&] { return scatters ? flight.path : limited(flight.path, arriving(flight.path, landed ? flight.hit.distance : INFINITY)); };
            const auto ended = [&] { return landed && flight.path.alive && path.bounce <= bounces ? shaded(arrived(), flight.hit, draws, record) : with<&Path::alive>(arrived(), false); };
            return flight.scattered ? flight.path : ended();
        };
        const Steps<uint(material_most_bounces) + uint(material_most_scatterings) + 2U> steps(bounces + scatterings + 2U);
        return fold(steps, first, advance, [](const Path path) { return path.alive; });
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
    const Shading_point at = shaded_by(part, triangle_patch(part, primitive, share), -direction);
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
    constant metal::raytracing::intersection_function_buffer_arguments& openings [[buffer(4)]]) {
    const uint2 pixel = grid_position();
    const uint2 target = pixel + uint2(view.corner.x, view.corner.y);
    const auto guided = [&](const Guide guide) {
        const float3 now = guide.seen ? projected(view.shot.camera, guide.point) : float3(0.0F);
        const float3 then = guide.seen ? projected(view.shot.previous, guide.point) : float3(0.0F);
        normals.write(float4(guide.normal, 0.0F), target);
        diffuse.write(float4(guide.diffuse, 1.0F), target);
        specular.write(float4(guide.specular, 1.0F), target);
        depths.write(float4(now.z), target);
        motions.write(float4((then.xy - now.xy) * float2(0.5F, -0.5F) * float2(uint2(view.size.x, view.size.y)), 0.0F, 0.0F), target);
        roughness.write(float4(guide.roughness), target);
    };
    const auto record = [&](const Guide guide) { metal::is_null_texture(normals) ? void() : guided(guide); };
    const Path path = Scene{&view, parts, lights, mesh, openings}.traced(pixel, record);
    path.bounce == 0U ? record(Guide{}) : void();
    const float4 seen(path.radiance, float(path.bounce > 0U));
    const float4 before = view.shot.frame > 0U ? gathered.read(target) : float4(0.0F);
    gathered.write(before + ((present(seen) ? seen : float4(0.0F)) - before) / (float(view.shot.frame) + 1.0F), target);
}

[[kernel]] void material_rows_compared(const metal::texture2d_array<float, metal::access::read> rows [[texture(0)]],
    device material_survey& survey [[buffer(0)]],
    constant uint& first [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const Steps<texel_rows> steps(metal::min(rows.get_array_size(), metal::subsat(texel_rows, first)));
    const auto differs = [&](const uint slice, const uint held) { return held | uint(metal::any(rows.read(pixel, slice) != rows.read(uint2(0U), slice))) << (first + slice); };
    const uint differing = metal::simd_or(fold(steps, 0U, differs));
    differing != 0U && metal::simd_is_first() ? void(metal::atomic_fetch_or_explicit(reinterpret_cast<device metal::atomic_uint*>(&survey.varying), differing, metal::memory_order_relaxed)) : void();
    const Steps<texel_rows> kept(metal::all(pixel == 0U) ? steps.count : 0U);
    each(kept, [&](const uint slice) { reinterpret_cast<device float4*>(&survey.texel)[first + slice] = rows.read(pixel, slice); });
}
