#include <metal_raytracing>
#include <metal_stdlib>

#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/geometry.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/surfaces/diffuse.h"
#include "graphics/shading/surfaces/fiber.h"
#include "graphics/shading/surfaces/layers.h"
#include "graphics/shading/surfaces/lit_surface.h"
#include "graphics/shading/surfaces/lobes.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/textures.h"
#include "graphics/viewport/view.h"
#include "hits.h"
#include "lit_texel.h"
#include "paths.h"

namespace {

using shading::Base;
using shading::basis;
using shading::cone_sample;
using shading::diffusion_of;
using shading::Environment;
using shading::extinguishing;
using shading::Fiber;
using shading::Glints;
using shading::Lamps;
using shading::layered;
using shading::Light_sample;
using shading::Lit_surface;
using shading::Medium;
using shading::Mirror_lobe;
using shading::Passage;
using shading::sample_position;
using shading::Sampled;
using shading::Scattered;
using shading::Scattering_body;
using shading::slab_of;
using shading::Substance;
using shading::Surroundings;
using shading::Tangent_plane;
using shading::wavelength_bundle;
using shading::wavelength_lanes;

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint shaded_rows = __builtin_offsetof(material_texel, pores) / sizeof(float4);
constexpr constant uint glint_row = material_property_glint_density / 4U;
constexpr constant uint covariance_row = material_property_slope_covariance / 4U;
constexpr constant uint opacity_row = material_property_geometry_opacity / 4U;
constexpr constant uint opacity_lane = material_property_geometry_opacity % 4U;
constexpr constant uint certain_bounces = 3U;
constexpr constant uint clear_panes = 8U;
constexpr constant float shortest_step = 0x1p-18F;

auto has_state(const material_path& path, const material_path_state state) -> bool { return (path.state & state) != 0U; }

}

// --- [TYPES] ---------------------------------------------------------------------------

struct Shadow_payload {
    float3 passed;
    float exterior_ior;
};

namespace {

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
            const Scattering_body body = open ? Scattering_body{} : crossed();
            const Medium medium = extinguishing(body.extinction, body.albedo);
            return with<&material_path::absorption, &material_path::scattering, &material_path::asymmetry>(path, medium.absorption, medium.scattering, body.asymmetry);
        };
        return open || enters || passes ? within() : path;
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

// --- [SURFACE_SAMPLING]

template <uint Rows = shaded_rows>
auto make_shading_point(const device material_part& part, const Patch patch, const float3 toward) -> Shading_point {
    const Seen_texel seen = texel_seen(part, patch.plane, toward, patch.place, metal::make_integer_sequence<uint, Rows>{});
    return {lit_surface(seen.texel, patch.plane, toward), with<&Patch::place>(patch, seen.place)};
}

auto pane_tint(const thread Lit_surface& at, const float3 direction, const float exterior_ior) -> float3 {
    const Substance glass = Base{at.surface, at.frame, at.base_slope_covariance}.substance(at.passage(-direction, exterior_ior));
    return glass.wall(-metal::dot(direction, at.frame[2])).transmitted;
}

auto flashing(const device material_part& part, const metal_camera_parameters camera, const float2 pixel, const thread Shading_point& met) -> Shading_point {
    const float4 facets = row_at(part, met.patch.place, glint_row);
    const float area = metal::length(metal::cross(met.patch.plane.across, met.patch.plane.down));
    const Glints glints{met.patch.place, pixel_footprint(camera, pixel, met.patch), facets.x * area, facets.y};
    return with<&Shading_point::texel>(met, with<&Lit_surface::glints>(met.texel, glints));
}

// --- [SCATTERING]

[[gnu::always_inline]] auto scattering_response(const thread Lit_surface& at, const Passage passage) {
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

auto path_medium(const material_path path) -> Medium<> { return {float3(path.absorption), float3(path.scattering), float3(0.0F)}; }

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
    return world_ray(view.view.camera, sample_position(pixel) + spread - float2(view.view.jitter));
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

    template <uint Rows = shaded_rows>
    auto surface(const Hit hit, const float3 origin, const float3 direction, const float3 toward) const -> Shading_point {
        const device material_shape_instance& shape = tables->instances[hit.instance];
        const device material_part& part = tables->parts[hit.part];
        return make_shading_point<Rows>(
            part, hit.strand ? strand_patch(shape, part, hit.primitive, hit.share.x, origin + hit.distance * direction) : triangle_patch(shape, part, hit.primitive, hit.share), toward);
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

    auto gained(const material_path path, const float3 light) const -> material_path {
        const float3 carried = float3(path.throughput) * light;
        const float high = peak(carried);
        return with<&material_path::radiance>(path, float3(path.radiance) + (path.bounce > 0U && high > view->brightest ? carried * (view->brightest / high) : carried));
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
        const material_path lit = has_state(path, material_path_state_buried) ? path : gained(path, arriving(path, distance, through));
        const material_path reached = with<&material_path::throughput>(lit, float3(path.throughput) * (scattered ? collision() : through(distance)));
        const auto turned = [&] {
            const float cosine = forward_cosine(path.asymmetry, random.z);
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
                shading::draine(cosine, path.asymmetry, 0.0F),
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
    auto left(const thread Scattering_response<Response>& lit, const material_path path, const thread Shading_point& at, const float distance, const metal::float3x4 random) const -> material_path {
        const Lamps<>::Choice lamp = lamps().sample(at.patch.point, float3(random[1].zw, random[2].w));
        const float3 direct = illuminated(lit, at, path, Environment{view->environment}.sample(at.patch.point, random[1].xy), lamp.light);
        const float3 emitted = safe_div(lit.response.emitted(), float3(view->white_luminance));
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
        const Shading_point at = path.bounce == 0U ? flashing(part, view->view.camera, sample_position(pixel), met) : continued();
        const uint first = 3U * path.bounce + 1U;
        const metal::float3x4 random(draws(first), draws(first + 1U), draws(first + 2U));
        const Passage passage = at.texel.passage(emerging ? at.texel.frame[2] : -float3(path.direction), view->exterior_ior);
        const auto strand = [&] { return left(scattering_response(part.fiber, at, passage), path, at, hit.distance, random); };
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
            return left(lit, splits && !dispersed ? entered() : path, at, hit.distance, random);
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
        const metal_camera_parameters camera = view.view.camera;
        const bool found = !hit.missed();
        const auto put = [&](const auto plane, const auto value) { metal::is_null_texture(plane) ? void() : plane.write(value(), target); };
        const auto seen = [&](const metal_camera_parameters from, const float3 point) { return found ? camera_pixel(from, float4(point, 1.0F)) : distant(from, toward); };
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

auto first_light(constant material_path_view& view, constant metal_light* lights, const Ray ray, const thread Shading_point& at, const float opacity) -> float4 {
    const bool opens = view.round == 0U;
    const auto lit = [&] {
        const uint before = view.round * material_shaded_lamps;
        const Environment room{opens ? view.environment : with<&metal_environment::gain>(view.environment, float3(0.0F))};
        const Surroundings around{room, Lamps<material_shaded_lamps>{lights + before, metal::subsat(view.light_count, before)}, at.patch.point};
        const Lit_surface seen = opens ? at.texel : with<&Lit_surface::surface>(at.texel, with<&metal_surface_properties::emission>(at.texel.surface, float4(0.0F)));
        return opacity * float4(seen.lit(around, -ray.direction, view.exterior_ior, view.white_luminance), float(opens));
    };
    const float3 behind = opens && opacity < 1.0F ? Environment{view.environment}.radiance(ray.direction) : float3(0.0F);
    return float4((1.0F - opacity) * behind, 0.0F) + (opacity > 0.0F ? lit() : float4(0.0F));
}

auto gather(const metal::texture2d<float, metal::access::read_write> picture, const uint frame, const bool opens, const uint2 target, const float4 light) -> void {
    const float share = 1.0F / (float(frame) + 1.0F);
    const float4 before = opens && frame == 0U ? float4(0.0F) : picture.read(target);
    picture.write((opens ? 1.0F - share : 1.0F) * before + share * (present(light) ? light : float4(0.0F)), target);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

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

// --- [KERNELS]

[[kernel]] void material_traced(metal::texture2d<float, metal::access::read_write> picture [[texture(0)]],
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
        ended ? gather(picture, view.frame, true, target, float4(float3(path.radiance), float(path.bounce > 0U))) : void();
    };
    const material_path held = view.round == 0U ? scene.opened(pixel) : paths[slot];
    has_state(held, material_path_state_alive) ? advanced(held) : void();
}

[[kernel]] void material_shaded(metal::texture2d<float, metal::access::read_write> picture [[texture(0)]],
    metal::texture2d<float, metal::access::write> normals [[texture(1)]],
    metal::texture2d<float, metal::access::write> diffuse [[texture(2)]],
    metal::texture2d<float, metal::access::write> specular [[texture(3)]],
    metal::texture2d<float, metal::access::write> depths [[texture(4)]],
    metal::texture2d<float, metal::access::write> motions [[texture(5)]],
    metal::texture2d<float, metal::access::write> roughness [[texture(6)]],
    metal::texture2d<float, metal::access::write> reflections [[texture(7)]],
    metal::texture2d<float, metal::access::write> changes [[texture(8)]],
    metal::texture2d<uint, metal::access::write> identities [[texture(9)]],
    const metal::raytracing::instance_acceleration_structure shapes [[buffer(0)]],
    const device material_tables& tables [[buffer(1)]],
    constant material_path_view& view [[buffer(2)]],
    constant metal_light* lights [[buffer(3)]],
    constant metal::raytracing::intersection_function_buffer_arguments& openings [[buffer(4)]]) {
    const uint2 pixel = grid_position();
    const uint2 target = pixel + uint2(view.corner.x, view.corner.y);
    const Scene scene{&view, &tables, lights, shapes, openings};
    const Ray ray = camera_ray(view, pixel);
    const uint key = pixel_key(view, pixel);
    const auto recorded = [&] {
        const Guides guides{normals, diffuse, specular, depths, motions, roughness, reflections, changes, identities};
        const Shown_surface shown = scene.shown(ray, key);
        const auto mirrored = [&] {
            const Hit touched = shown.touched;
            return touched.distance + scene.mirrored(scene.surface(touched, ray.origin, ray.direction, -ray.direction), ray.direction, key) - shown.hit.distance;
        };
        guides.record(view, tables, target, shown, ray.direction, mirrored);
    };
    const auto lit = [&] {
        const Hit hit = scene.met(ray.origin, ray.direction, INFINITY, key);
        const auto found = [&] { return flashing(tables.parts[hit.part], view.view.camera, sample_position(pixel), scene.surface<covariance_row>(hit, ray.origin, ray.direction, -ray.direction)); };
        const Shading_point at = hit.missed() ? Shading_point{} : found();
        gather(picture, view.frame, view.round == 0U, target, first_light(view, lights, ray, at, float(!hit.missed())));
    };
    metal::is_null_texture(picture) ? recorded() : lit();
}

[[kernel]] void material_shaded_plane(metal::texture2d<float, metal::access::read_write> picture [[texture(0)]],
    metal::texture2d<float, metal::access::write> normals [[texture(1)]],
    metal::texture2d<float, metal::access::write> diffuse [[texture(2)]],
    metal::texture2d<float, metal::access::write> specular [[texture(3)]],
    metal::texture2d<float, metal::access::write> depths [[texture(4)]],
    metal::texture2d<float, metal::access::write> motions [[texture(5)]],
    metal::texture2d<float, metal::access::write> roughness [[texture(6)]],
    metal::texture2d<float, metal::access::write> reflections [[texture(7)]],
    metal::texture2d<float, metal::access::write> changes [[texture(8)]],
    metal::texture2d<uint, metal::access::write> identities [[texture(9)]],
    const device material_tables& tables [[buffer(1)]],
    constant material_path_view& view [[buffer(2)]],
    constant metal_light* lights [[buffer(3)]],
    constant material_relief& relief [[buffer(4)]]) {
    const uint2 pixel = grid_position();
    const uint2 target = pixel + uint2(view.corner.x, view.corner.y);
    const device material_shape_instance& shape = tables.instances[0];
    const device material_part& part = tables.parts[0];
    const Ray ray = camera_ray(view, pixel);
    const Hit reached = plane_hit(shape, ray);
    const Patch patch = plane_patch(shape, relief, ray.origin + reached.distance * ray.direction);
    const float2 shown = patch.place - float2(relief.origin);
    const Hit hit = !reached.missed() && metal::all(shown >= 0.0F && shown <= float2(relief.size)) ? reached : Hit{};
    const auto found = [&] { return flashing(part, view.view.camera, sample_position(pixel), make_shading_point<covariance_row>(part, patch, -ray.direction)); };
    const Shading_point at = hit.missed() ? Shading_point{} : found();
    const auto recorded = [&] {
        const Guides guides{normals, diffuse, specular, depths, motions, roughness, reflections, changes, identities};
        guides.record(view, tables, target, Shown_surface{at, hit, hit, float3(1.0F)}, ray.direction, [] { return INFINITY; });
    };
    metal::is_null_texture(picture) ? recorded() : gather(picture, view.frame, view.round == 0U, target, first_light(view, lights, ray, at, hit.missed() ? 0.0F : at.texel.surface.opacity));
}
