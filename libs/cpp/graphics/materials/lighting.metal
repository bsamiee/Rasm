#include <metal_curves>
#include <metal_raytracing>
#include <metal_stdlib>

#include "../shading/grid.h"
#include "../shading/lights.h"
#include "../shading/random/sequences.h"
#include "../shading/surface_layers.h"
#include "../shading/transport.h"
#include "lighting.h"

namespace {

using namespace shading;

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint texel_rows = sizeof(material_texel) / sizeof(float4);
constexpr constant uint opacity_row = material_property_opacity / 4U;
constexpr constant uint opacity_lane = material_property_opacity % 4U;
constexpr constant uint certain_bounces = 3U;
constexpr constant float shortest_step = 0x1p-18F;
constexpr constant float grazing_cosine = 0x1p-7F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Body {
    Medium medium;
    float asymmetry;
    bool diffusing;
};

struct Path {
    float3 origin;
    float3 direction;
    float3 throughput;
    float3 radiance;
    float density;
    float3 entry;
    Body body;
    bool inside;
    bool alive;

    auto receiving(const float3 light) const -> Path { return with<&Path::radiance>(*this, radiance + throughput * light); }

    template <auto... Member, typename... Values>
    static auto with(Path next, const Values... values) -> Path {
        ((next.*Member = values), ...);
        return next;
    }
};

struct Patch {
    float3 across;
    float3 down;
    float3 outward;
    float2 place;

    auto tilted(const float2 slope) const -> float3 {
        const float3 right = metal::cross(down, outward);
        const float3 below = metal::cross(outward, across);
        const float3 rise = slope.x / metal::dot(across, right) * right + slope.y / metal::dot(down, below) * below;
        return metal::any(across != 0.0F) ? safe_normalize(outward - rise) : outward;
    }
};

struct Struck {
    float3 point;
    float3 outward;
    metal::float3x3 frame;
    metal::float3x3 coat_frame;
    metal_surface_properties surface;
    float slope_variance;
};

struct Guide {
    float3 normal;
    float roughness;
    float3 diffuse;
    float3 specular;
    float3 point;
    bool seen;
};

struct Traced {
    Path path;
    Guide guide;
};

using Ray_hit = metal::raytracing::intersection_result<metal::raytracing::triangle_data, metal::raytracing::curve_data, metal::raytracing::intersection_function_buffer, metal::raytracing::user_data>;

struct Wander {
    Path path;
    Ray_hit hit;
    bool ended;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PARTS]

auto stored_row(const uint varying, const uint row) -> uint { return metal::popcount(varying & ((1U << row) - 1U)); }

auto sampled_row(const device material_part& part, const float2 place, const uint slice) -> float4 {
    constexpr metal::sampler tiled(metal::filter::linear, metal::address::repeat);
    return part.rows.sample(tiled, place / float2(part.extent), slice, metal::level(0.0F));
}

auto opacity_at(const device material_part& part, const float2 place) -> float {
    return (part.varying >> opacity_row & 1U) != 0U ? sampled_row(part, place, stored_row(part.varying, opacity_row))[opacity_lane] : part.uniform_texel.surface.opacity;
}

auto texel_at(const device material_part& part, const float2 place) -> material_texel {
    return fold(0U, texel_rows, 1U, part.uniform_texel, [&](const uint row, material_texel held) {
        const auto read = [&] { return reinterpret_cast<thread float4*>(&held)[row] = sampled_row(part, place, stored_row(part.varying, row)); };
        return ((part.varying >> row & 1U) != 0U ? void(read()) : void(), held);
    });
}

auto triangle_place(const device material_part& part, const uint primitive, const float2 share) -> float2 {
    const auto corner = [&](const uint at) { return float2(part.vertices[part.indices[3U * primitive + at]].place); };
    return corner(0U) + share.x * (corner(1U) - corner(0U)) + share.y * (corner(2U) - corner(0U));
}

auto triangle_patch(const device material_part& part, const uint primitive, const float2 share) -> Patch {
    const auto corner = [&](const uint at) { return part.vertices[part.indices[3U * primitive + at]]; };
    const metal::array<material_vertex, 3> corners{{corner(0U), corner(1U), corner(2U)}};
    const auto mixed = [&](const auto of) { return of(corners[0]) + share.x * (of(corners[1]) - of(corners[0])) + share.y * (of(corners[2]) - of(corners[0])); };
    const float3 first(corners[0].position);
    return {mixed([](const material_vertex at) { return float3(at.across); }),
        mixed([](const material_vertex at) { return float3(at.down); }),
        safe_normalize(metal::cross(float3(corners[1].position) - first, float3(corners[2].position) - first)),
        triangle_place(part, primitive, share)};
}

auto strand_patch(const device material_part& part, const uint segment, const float share, const float3 point) -> Patch {
    const device material_strand_point* const control = part.points + part.indices[segment];
    const auto along = [&](const auto of) { return metal::catmull_rom(share, of(control[0]), of(control[1]), of(control[2]), of(control[3])); };
    const auto position = [](const material_strand_point at) { return float3(at.position); };
    const float3 across = safe_normalize(metal::catmull_rom_derivative(share, position(control[0]), position(control[1]), position(control[2]), position(control[3])));
    const float3 radial = point - along(position);
    const float3 outward = safe_normalize(radial - metal::dot(radial, across) * across);
    return {across, metal::cross(across, outward), outward, along([](const material_strand_point at) { return float2(at.place); })};
}

auto struck(const device material_part& part, const Patch patch, const float3 point, const float3 toward) -> Struck {
    const material_texel texel = texel_at(part, patch.place);
    const float side = metal::dot(patch.outward, toward) < 0.0F ? -1.0F : 1.0F;
    const auto framed = [&](const float2 slope) {
        const float3 normal = side * patch.tilted(slope);
        const float cosine = metal::dot(normal, toward);
        return basis(cosine > grazing_cosine ? normal : safe_normalize(normal + (grazing_cosine - cosine) * toward), patch.across);
    };
    const float film = texel.coat_height - texel.height;
    const auto finished = [&](metal_surface_properties surface) {
        surface.coat.rgb = surface.coat_thickness > 0.0F && film > 0.0F ? metal::powr(surface.coat.rgb, film / surface.coat_thickness) : surface.coat.rgb;
        surface.anisotropy.y *= -1.0F;
        surface.coat_anisotropy.y *= -1.0F;
        return surface;
    };
    return {point, patch.outward, framed(float2(texel.slope)), framed(float2(texel.coat_slope)), finished(texel.surface), texel.slope_variance};
}

// --- [LAYERS]

auto body_entry(const Base_lobes lobes) -> float3 { return (1.0F - lobes.conducting) * lobes.entered; }

template <typename Top, typename Below>
auto body_entry(const Over_lobes<Top, Below> lobes) -> float3 {
    return lobes.coverage > 0.0F ? lobes.through * body_entry(lobes.covered) : body_entry(lobes.exposed);
}

auto hollowed(Base_lobes lobes) -> Base_lobes {
    lobes.body.interior = {float3(0.0F), float3(0.0F)};
    lobes.body.wrap = 0.0F;
    return lobes;
}

template <typename Top, typename Below>
auto hollowed(Over_lobes<Top, Below> lobes) -> Over_lobes<Top, Below> {
    lobes.covered = hollowed(lobes.covered);
    lobes.exposed = hollowed(lobes.exposed);
    return lobes;
}

struct Lit_surface {
    decltype(viewed(layered(metal_surface_properties{}, metal::float3x3(1.0F)), float3(1.0F), float3(1.0F))) response;
    float3 entry;

    [[gnu::noinline]] static auto facing(const Struck at, const float3 toward, const float exterior_ior, const float2 covering) -> Lit_surface {
        const bool front = metal::dot(toward, at.outward) > 0.0F;
        const auto chosen = [&](metal_surface_properties surface) {
            surface.coat.a = float(covering.x < surface.coat.a);
            surface.fuzz.a = float(covering.y < surface.fuzz.a);
            surface.thickness *= float(surface.thin_wall > 0.0F);
            return surface;
        };
        const float fleshy = front ? (1.0F - at.surface.transmission.a) * at.surface.subsurface.a * (1.0F - at.surface.thin_wall) : 0.0F;
        const auto lobes = layered(chosen(at.surface), at.frame, at.coat_frame)(Passage{.view = toward, .ior = exterior_ior, .variance = at.slope_variance});
        return {responding(fleshy > 0.0F ? hollowed(lobes) : lobes, front ? at.outward : -at.outward), fleshy > 0.0F ? fleshy * body_entry(lobes) : float3(0.0F)};
    }

    [[gnu::noinline]] auto scattered(const float3 light) const -> Scattered { return response.evaluate(light); }

    [[gnu::noinline]] auto direction(const float3 random) const -> float3 { return response.drawn(random); }
};

auto matte() -> metal_surface_properties {
    metal_surface_properties surface = dielectric_surface(float3(1.0F), 1.0F);
    surface.specular.a = 0.0F;
    return surface;
}

// --- [BODIES]

auto flesh_of(const metal_surface_properties surface) -> Body {
    const float forward = surface.subsurface_radius.a;
    return {extinguishing(1.0F / metal::max(surface.subsurface_radius.rgb, FLT_EPSILON), scattering_albedo(surface.subsurface.rgb, forward)), forward, true};
}

auto glass_of(const metal_surface_properties surface) -> Body {
    const float3 extinction = surface.transmission_depth > 0.0F ? -metal::log(metal::max(surface.transmission.rgb, FLT_MIN)) / surface.transmission_depth : float3(0.0F);
    return {extinguishing(extinction, surface.scattering.rgb), surface.scattering.a, false};
}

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
    metal::raytracing::intersection_function_buffer_arguments cutouts;

    static auto lost(const Ray_hit hit) -> bool { return hit.type == metal::raytracing::intersection_type::none; }

    auto met(const float3 origin, const float3 direction, const float reach, const uint key, const bool any = false) const -> Ray_hit {
        metal::raytracing::intersector<metal::raytracing::triangle_data, metal::raytracing::curve_data, metal::raytracing::intersection_function_buffer, metal::raytracing::user_data> tracer;
        tracer.assume_geometry_type(metal::raytracing::geometry_type::triangle | metal::raytracing::geometry_type::curve);
        tracer.assume_curve_basis(metal::raytracing::curve_basis::catmull_rom);
        tracer.assume_curve_type(metal::raytracing::curve_type::round);
        tracer.accept_any_intersection(any);
        uint draw = key;
        return tracer.intersect({origin, direction, 0.0F, reach}, mesh, cutouts, parts, draw);
    }

    auto surface(const Ray_hit hit, const float3 point, const float3 toward) const -> Struck {
        const device material_part& part = parts[hit.geometry_id];
        const bool strand = hit.type == metal::raytracing::intersection_type::curve;
        return struck(part, strand ? strand_patch(part, hit.primitive_id, hit.curve_parameter, point) : triangle_patch(part, hit.primitive_id, hit.triangle_barycentric_coord), point, toward);
    }

    static auto left(const Struck at, const float3 direction) -> float3 {
        const float reach = metal::max3(metal::abs(at.point.x), metal::abs(at.point.y), metal::abs(at.point.z));
        return at.point + metal::copysign(shortest_step * reach, metal::dot(direction, at.outward)) * at.outward;
    }

    auto lamps() const -> uint { return metal::min(view->light_count, uint(material_most_lights)); }

    auto received(const thread Lit_surface& lit, const Struck at, const Emission light, const uint key) const -> float3 {
        const auto shone = [&] {
            const Scattered seen = lit.scattered(light.direction);
            const float3 value = seen.value * light.radiance / (light.density + seen.density);
            return metal::any(value > 0.0F) && lost(met(left(at, light.direction), light.direction, light.distance * (1.0F - 0x1p-10F), key, true)) ? value : float3(0.0F);
        };
        return light.density > 0.0F ? shone() : float3(0.0F);
    }

    auto illuminated(const thread Lit_surface& lit, const Struck at, const float2 sky, const float3 lamp, const uint key) const -> float3 {
        const uint chosen = metal::min(uint(lamp.z * float(lamps())), lamps() - 1U);
        const float3 surroundings = received(lit, at, Environment{view->environment}.sample(sky), key);
        return lamps() > 0U ? surroundings + float(lamps()) * received(lit, at, Light{lights[chosen]}.sample(at.point, lamp.xy), key + 1U) : surroundings;
    }

    auto arriving(const Path path, const float distance) const -> float3 {
        const bool viewed = path.density == INFINITY;
        const auto balanced = [&](const Emission light) { return light.density > 0.0F && light.distance <= distance ? path.density / (path.density + light.density) * light.radiance : float3(0.0F); };
        const float3 shone = fold(0U, viewed ? 0U : lamps(), 1U, float3(0.0F), [&](const uint at, const float3 sum) { return sum + balanced(Light{lights[at]}.found(path.origin, path.direction)); });
        const Emission sky = Environment{view->environment}.found(path.direction);
        return shone + (distance < INFINITY ? float3(0.0F) : viewed ? sky.radiance : balanced(sky));
    }

    auto limited(const float3 throughput, const float3 light, const uint bounce) const -> float3 {
        const float3 carried = throughput * light;
        const float peak = metal::max3(carried.x, carried.y, carried.z);
        return bounce > 0U && peak > view->shot.brightest ? light * (view->shot.brightest / peak) : light;
    }

    auto wandered(const Path start, const uint key) const -> Wander {
        const Medium medium = start.body.medium;
        const float3 extinction = medium.extinction();
        const uint most = metal::min(view->shot.scatterings, uint(material_most_scatterings));
        const auto advance = [&](const uint step, const Wander held) {
            const float4 random = unit_draws(pcg(uint4(key, step, 0U, 0U)));
            const float3 weight = held.path.throughput * medium.scattering / metal::max(extinction, FLT_MIN);
            const float3 share = safe_div(weight, float3(weight.x + weight.y + weight.z), float3(1.0F / 3.0F));
            const float chosen = random.x < share.x ? extinction.x : random.x < share.x + share.y ? extinction.y : extinction.z;
            const float free = -metal::log(random.y) / metal::max(chosen, FLT_MIN);
            const Ray_hit hit = met(held.path.origin, held.path.direction, free, key + step);
            const float3 kept = metal::exp(-extinction * (lost(hit) ? free : hit.distance));
            const float3 turned = cone_sample(basis(held.path.direction), forward_cosine(start.body.asymmetry, random.z), random.w);
            const auto scattered = [&] {
                const float3 passed = held.path.throughput * medium.scattering * kept / metal::dot(share, extinction * kept);
                return Path::with<&Path::origin, &Path::direction, &Path::throughput>(held.path, held.path.origin + free * held.path.direction, turned, passed);
            };
            const auto reached = [&] { return Path::with<&Path::throughput>(held.path, held.path.throughput * kept / metal::dot(share, kept)); };
            return Wander{lost(hit) ? scattered() : reached(), hit, !lost(hit)};
        };
        const auto straight = [&] {
            const Ray_hit hit = met(start.origin, start.direction, INFINITY, key);
            const float3 kept = start.inside && !lost(hit) ? metal::exp(-extinction * hit.distance) : float3(1.0F);
            return Wander{Path::with<&Path::throughput>(start, start.throughput * kept), hit, true};
        };
        const auto lost_within = [&] {
            const Wander held = fold(0U, most, 1U, Wander{start, {}, false}, advance, [](const Wander at) { return !at.ended; });
            return held.ended ? held : diffused(held.path, unit_draws(pcg(uint4(key, most, 0U, 1U))).x, key + most);
        };
        return start.inside && metal::any(medium.scattering > 0.0F) ? lost_within() : straight();
    }

    auto diffused(const Path path, const float random, const uint key) const -> Wander {
        const Ray_hit near = met(path.origin, path.entry, INFINITY, key);
        const Ray_hit far = met(path.origin, -path.entry, INFINITY, key);
        const float3 extinction = path.body.medium.extinction();
        const auto depth = [&](const Ray_hit hit) { return extinction * (lost(hit) ? INFINITY : hit.distance); };
        const Slab slab = Slab::holding(Diffusion::through(path.body.medium, path.body.asymmetry), {depth(near), depth(far), 1.0F, 1.0F});
        const float3 front = path.throughput * (lost(near) ? float3(0.0F) : slab.above);
        const float3 back = path.throughput * (lost(far) ? float3(0.0F) : slab.below);
        const float2 weight(rec709_luma(front), rec709_luma(back));
        const float portion = safe_div(weight.x, weight.x + weight.y, 1.0F);
        const bool forwarded = random < portion;
        const float3 throughput = forwarded ? front / metal::max(portion, FLT_MIN) : back / (1.0F - portion);
        return {Path::with<&Path::direction, &Path::throughput, &Path::alive>(path, forwarded ? path.entry : -path.entry, throughput, weight.x + weight.y > 0.0F), forwarded ? near : far, true};
    }

    template <typename Draws>
    auto scattered(const Path path, const Struck at, const float3 toward, const bool emerging, const uint bounce, const uint key, const Draws draws) const -> Path {
        const metal_surface_properties surface = at.surface;
        const bool front = metal::dot(toward, at.outward) > 0.0F;
        const float4 choice = draws(0U);
        const float4 placed = draws(1U);
        const float4 leaving = draws(2U);
        const Lit_surface lit = Lit_surface::facing(at, toward, view->shot.exterior_ior, choice.xy);
        const float3 shone = limited(path.throughput, illuminated(lit, at, placed.xy, float3(placed.zw, leaving.w), key), bounce);
        const float3 emitted = lit.response.passed() * surface.emission.rgb * (surface.emission.a / view->shot.white_luminance);

        const float buried = rec709_luma(lit.entry);
        const float portion = safe_div(buried, buried + lit.response.total);
        const bool enters = choice.z < portion;
        const float3 next = enters ? cone_sample(basis(-at.frame[2]), metal::sqrt(1.0F - leaving.x), leaving.y) : lit.direction(leaving.xyz);
        const Scattered along = !enters && metal::any(next != 0.0F) ? lit.scattered(next) : Scattered{float3(0.0F), 0.0F};
        const bool crosses = (metal::dot(next, at.outward) > 0.0F) != front;
        const bool passes = crosses && surface.thin_wall < 0.5F;
        const float3 kept = path.throughput * (enters ? lit.entry / portion : along.density > FLT_MIN ? along.value / (along.density * (1.0F - portion)) : float3(0.0F));
        const float strongest = metal::max3(kept.x, kept.y, kept.z);
        const float survival = bounce < certain_bounces ? 1.0F : metal::min(strongest, 1.0F);
        return {
            .origin = left(at, next),
            .direction = next,
            .throughput = kept / metal::max(survival, FLT_MIN),
            .radiance = path.receiving(shone + emitted).radiance,
            .density = along.density,
            .entry = at.outward,
            .body = enters ? flesh_of(surface) : passes && front ? glass_of(surface) : path.body,
            .inside = !emerging && (enters || (passes ? front : path.inside)),
            .alive = strongest > 0.0F && choice.w < survival && (enters ? crosses : !(emerging && crosses)),
        };
    }

    template <typename Draws>
    auto stepped(const Traced held, const uint bounce, const uint key, const Draws draws) const -> Traced {
        const Wander wander = wandered(held.path, key);
        const Path path = wander.path;
        const bool gone = !path.alive || lost(wander.hit);
        const float distance = gone ? INFINITY : wander.hit.distance;
        const Path arrived = path.inside ? path : path.receiving(limited(path.throughput, arriving(path, distance), bounce));
        const auto shaded = [&] {
            const bool emerging = path.inside && path.body.diffusing;
            const float3 toward = emerging ? float3(0.0F) : -path.direction;
            const Struck found = surface(wander.hit, path.origin + distance * path.direction, toward);
            const Struck at = emerging ? Struck{found.point, found.outward, found.frame, found.frame, matte(), 0.0F} : found;
            return Traced{scattered(arrived, at, emerging ? at.frame[2] : toward, emerging, bounce, key, draws), held.guide.seen ? held.guide : guide_of(at)};
        };
        return gone ? Traced{Path::with<&Path::alive>(arrived, false), held.guide} : shaded();
    }

    static auto guide_of(const Struck at) -> Guide {
        const metal_surface_properties surface = at.surface;
        const float3 mirror = metal::mix(normal_reflectance(surface.ior) * surface.specular.a * surface.specular.rgb, surface.conductor_weight * surface.conductor.rgb, surface.conductor.a);
        const float3 opaque = metal::mix(surface.base.rgb * surface.base.a, surface.subsurface.rgb, surface.subsurface.a);
        return {at.frame[2], surface.roughness, metal::mix(opaque, float3(1.0F), surface.transmission.a) * (1.0F - surface.conductor.a), mirror + surface.coat.a * normal_reflectance(surface.coat_ior), at.point, true};
    }

    auto traced(const uint2 pixel, const uint sample) const -> Traced {
        const material_shot shot = view->shot;
        const material_camera camera = shot.camera;
        const uint frame = shot.frame + sample;
        const Sample_sequence sequence = sample_sequence(pixel, frame, shot.seed);
        const uint key = pcg(uint4(pixel, frame, shot.seed)).x;
        const auto draws = [&](const uint dimension) { return float4(sequence(0U, 2U * dimension).square, sequence(0U, 2U * dimension + 1U).square); };
        const float2 shift = metal::any(metal::isnan(float2(shot.jitter))) ? draws(0U).xy - 0.5F : float2(shot.jitter);
        const float2 screen = clip_to_ndc(sample_position(pixel) + shift, float2(uint2(view->size.x, view->size.y)));
        const float3 aside = screen.x * float3(camera.across) + screen.y * float3(camera.up);
        const Path first{
            .origin = float3(camera.eye) + (1.0F - camera.perspective) * aside,
            .direction = safe_normalize(float3(camera.forward) + camera.perspective * aside),
            .throughput = 1.0F,
            .radiance = 0.0F,
            .density = INFINITY,
            .entry = 0.0F,
            .body = {},
            .inside = false,
            .alive = true,
        };
        const auto step = [&](const uint bounce, const Traced held) { return stepped(held, bounce, pcg(uint3(key, bounce, 1U)).x, [&](const uint purpose) { return draws(3U * bounce + purpose + 1U); }); };
        return fold(0U, metal::min(shot.bounces, uint(material_most_bounces)) + 1U, 1U, Traced{first, {}}, step, [](const Traced held) { return held.path.alive; });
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

[[intersection(triangle, metal::raytracing::triangle_data, metal::raytracing::curve_data, metal::raytracing::intersection_function_buffer, metal::raytracing::user_data)]] auto material_cutout(
    const uint geometry [[geometry_id]],
    const uint primitive [[primitive_id]],
    const float2 share [[barycentric_coord]],
    const device material_part* parts [[user_data_buffer]],
    ray_data uint& draw [[payload]]) -> bool {
    const device material_part& part = parts[geometry];
    return unit_draws(pcg(uint3(draw, geometry, primitive))).x < opacity_at(part, triangle_place(part, primitive, share));
}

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
    constant metal::raytracing::intersection_function_buffer_arguments& cutouts [[buffer(4)]]) {
    struct Sum {
        float4 radiance;
        Guide guide;
    };
    const uint2 pixel = grid_position();
    const uint2 target = pixel + uint2(view.corner.x, view.corner.y);
    const Scene scene{&view, parts, lights, mesh, cutouts};
    const Sum sum = fold(0U, view.shot.samples, 1U, Sum{}, [&](const uint sample, const Sum held) {
        const Traced traced = scene.traced(pixel, sample);
        const float4 seen(traced.path.radiance, float(traced.guide.seen));
        return Sum{held.radiance + metal::select(float4(0.0F), seen, metal::isfinite(seen)), traced.guide};
    });
    const float added = float(view.shot.samples);
    const float4 before = view.shot.frame > 0U ? gathered.read(target) : float4(0.0F);
    gathered.write(before + (sum.radiance - added * before) / (float(view.shot.frame) + added), target);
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
    metal::is_null_texture(normals) ? void() : guided(sum.guide);
}

[[kernel]] void material_rows_compared(const metal::texture2d_array<float, metal::access::read> rows [[texture(0)]],
    device material_survey& survey [[buffer(0)]],
    constant uint& first [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const uint count = metal::min(rows.get_array_size(), texel_rows - first);
    const auto differs = [&](const uint slice, const uint held) { return held | uint(metal::any(rows.read(pixel, slice) != rows.read(uint2(0U), slice))) << (first + slice); };
    const uint differing = metal::simd_or(fold(0U, count, 1U, 0U, differs));
    differing != 0U && metal::simd_is_first() ? void(metal::atomic_fetch_or_explicit(reinterpret_cast<device metal::atomic_uint*>(&survey.varying), differing, metal::memory_order_relaxed)) : void();
    const auto keep = [&](const uint slice) { reinterpret_cast<device float4*>(&survey.texel)[first + slice] = rows.read(pixel, slice); };
    each(0U, metal::all(pixel == 0U) ? count : 0U, 1U, keep);
}
