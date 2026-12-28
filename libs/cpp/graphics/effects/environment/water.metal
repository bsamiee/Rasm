#include "clouds.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/surfaces/layers.h"
#include "graphics/shading/surfaces/properties.h"
#include "sky.h"
#include "water.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler tiled(metal::coord::normalized, metal::address::repeat, metal::filter::linear);

// --- [TYPES] ---------------------------------------------------------------------------

struct Swell {
    metal::texture2d_array<float, metal::access::sample> waves;
    float3 sizes;
    float3 close;
    float2 origin;

    auto shifted(const float2 way) const -> Swell { return {waves, sizes, close, origin + way}; }

    auto gathered(const metal::texture2d_array<float, metal::access::read> spectrum) const -> metal::float2x4 {
        return fold(Steps<ocean_bands>(), metal::float2x4(0.0F), [&](const uint band, const metal::float2x4 held) {
            const Ocean_relief relief = Ocean_relief::of(band, [&](const uint map) { return waves.sample(tiled, origin / sizes[band], map); });
            const float unresolved = metal::fma(-close[band], close[band], 1.0F) * spectrum.read(uint2(0U), band).w;
            return held + metal::float2x4(close[band] * float4(relief.slope, relief.compression, relief.height), float4(unresolved));
        });
    }

    auto raised() const -> float3 {
        return fold(Steps<ocean_bands>(), float3(0.0F), [&](const uint band, const float3 held) {
            const auto lifted = [&] {
                const Ocean_relief relief = Ocean_relief::of(band, [&](const uint map) { return waves.sample(tiled, origin / sizes[band], map, metal::level(0.0F)); });
                return held + close[band] * float3(relief.slope, relief.height);
            };
            return close[band] > 0.0F ? lifted() : held;
        });
    }
};

struct Water {
    shader_ocean_surface sea;
    Swell swell;
    float3 sun;
    float3 sunlight;
    float3 skylight;

    struct Seen {
        float3 light;
        float3 kept;
    };

    auto entered(const float cosine) const -> float { return 1.0F - dielectric_fresnel(cosine, sea.refractive_index); }

    auto seen(const float from, const float3 heading, const float length) const -> Seen {
        constexpr Steps<8U> steps{};
        constexpr float opaque = 6.0F;
        constexpr float grazing = 0.1F;
        constexpr float growth = 2.0F;
        const float3 loss = sea.absorption;
        const float clearest = metal::min3(loss.x, loss.y, loss.z);
        const float3 bent = metal::refract(-sun, float3(0.0F, 1.0F, 0.0F), 1.0F / sea.refractive_index);
        const float3 toward = metal::any(bent != 0.0F) ? -bent : float3(0.0F, 1.0F, 0.0F);
        const float3 direct = sunlight * (metal::saturate(sun.y) * entered(sun.y)) * (4.0F * M_PI_F * shading::draine(metal::dot(heading, toward), metal_phase_lobe{sea.asymmetry, 0.0F}));
        const float3 even = skylight * entered(1.0F);
        const shading::Ray_path path{{0.0F, metal::any(loss > 0.0F) ? metal::min(length, safe_div(opaque, clearest, length)) : 0.0F}};
        return shading::marched(path, steps, growth, 0.5F, Seen{float3(0.0F), float3(1.0F)}, [&](const uint, const Seen held, const float, const float place, const float width) {
            const float3 point = heading * place;
            const float3 relief = swell.shifted(point.xz).raised();
            const float under = metal::max(relief.z - from - point.y, 0.0F);
            const float crossed = under / metal::max(toward.y - metal::dot(relief.xy, toward.xz), grazing);
            const float3 passed = metal::exp(-loss * width);
            const float3 arriving = direct * metal::exp(-loss * crossed) + even * metal::exp(-loss * under);
            return Seen{held.light + held.kept * -expm1(-loss * width, passed) * M_2_PI_F * sea.water * arriving, held.kept * passed};
        });
    }

    auto body(const float from, const float3 heading) const -> float3 {
        const float fall = (sea.depth + from) / metal::max(-heading.y, FLT_EPSILON);
        const Seen found = seen(from, heading, fall);
        const float3 floored = metal::exp(-sea.absorption * sea.depth) * (sunlight * (metal::saturate(sun.y) * entered(sun.y)) + skylight * entered(1.0F));
        return found.light + (heading.y < 0.0F ? found.kept * sea.bed * M_1_PI_F * floored : float3(0.0F));
    }
};

struct Foam {
    float share;
    float2 slope;

    [[gnu::always_inline]] static auto of(const shader_ocean_surface sea, const float fresh, const float2 place, const float footprint) -> Foam {
        constexpr float widest_wall = 0.75F;
        constexpr float softness = 0.2F;
        const auto bubbled = [&] {
            const auto border = Cells<>{{}, 1.0F, 0.0F}(placed(place / sea.foam_scale, metal::float2x2(footprint / sea.foam_scale))).border();
            const float wall = (widest_wall + softness) * fresh;
            const float covered = metal::smoothstep(0.0F, softness, wall - border.value);
            return Foam{covered, -covered * fresh * sea.foam_relief / sea.foam_scale * border.slope.xy};
        };
        return fresh > 0.0F ? bubbled() : Foam{0.0F, float2(0.0F)};
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <bool Sky>
[[kernel]] void shade_ocean(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::sample> wave [[texture(1)]],
    metal::texture2d<float, metal::access::sample> sky [[texture(2)]],
    metal::texture2d_array<float, metal::access::sample> foam_map [[texture(3)]],
    metal::texture2d<float> depth [[texture(4)]],
    const metal::texture2d_array<float, metal::access::read> spectrum [[texture(5)]],
    const metal::texture3d<float> clouds [[texture(6)]],
    constant shader_ocean_surface& sea [[buffer(0)]],
    constant shader_sky_air& air [[buffer(1)]],
    constant metal_cloud_layer& layer [[buffer(2)]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    constexpr float2 resolved(0.65F, 3.6F);
    constexpr float level = 1e-4F;
    constexpr float3 up(0.0F, 1.0F, 0.0F);
    const uint2 pixel = grid_position();
    const float3 sun = Sky ? air.sun : safe_normalize(sea.sun);
    const float horizon = Sky ? horizon_angle(air.medium.planet_radius + air.altitude, air.medium.planet_radius) : 0.0F;
    const auto direction = [&](const float2 offset) { return world_ray(sea.camera, shading::sample_position(pixel) + offset).direction; };
    const float3 ray = direction(float2(0.0F));
    const bool submerged = sea.observer.z < 0.0F;
    const float facing = submerged ? 1.0F : -1.0F;
    const auto environment = [&](const float3 heading, const float roughness) {
        return Sky ? sky.sample(smooth, sky_coordinate(heading, sun, horizon)).rgb : shading::studio_radiance(metal_studio_photographic, heading.xzy, roughness * roughness);
    };
    const auto sun_at_surface = [&] { return air.irradiance * solar_transport(float3(0.0F, air.medium.planet_radius, 0.0F), sun, air.medium, depth, air.solar_radius); };
    const auto crossing = [&](const float3 bearing) { return sea.observer.xy + bearing.xz * (metal::abs(sea.observer.z) / metal::max(facing * bearing.y, level)); };
    const float2 point = crossing(ray);
    const auto open = [&] {
        const float2 beside = point - sea.observer.xy;
        const auto shaded = [&] { return Cloud_shade{Cloud_shell::around(layer, air.medium.planet_radius, float(clouds.get_width())), clouds}.passed(float3(beside.x, 0.0F, beside.y), sun); };
        return metal::is_null_texture(clouds) ? 1.0F : shaded();
    };
    const float3 sunlight = Sky ? sun_at_surface() * open() : float3(sea.sunlight);
    const float footprint = metal::max(metal::distance(crossing(direction(float2(1.0F, 0.0F))), point), metal::distance(crossing(direction(float2(0.0F, 1.0F))), point));
    const float3 close = 1.0F - metal::smoothstep(resolved.x, resolved.y, footprint * float(wave.get_width()) / sea.sizes);
    const float2 origin =
        fold(Steps<ocean_bands>(), point, [&](const uint band, const float2 held) { return held - close[band] * wave.sample(tiled, point / sea.sizes[band], band, metal::level(0.0F)).yz; });
    const Water water{sea, {wave, sea.sizes, close, origin}, sun, sunlight, M_PI_F * environment(up, 1.0F)};
    const auto surfaced = [&] {
        const metal::float2x4 relief = water.swell.gathered(spectrum);
        const float height = relief[0].w;
        const float roughness = metal::saturate(metal::sqrt(metal::sqrt(metal::pow(sea.roughness, 4.0F) + relief[1].x)));
        const float3 normal = safe_normalize(float3(-relief[0].x, 1.0F, -relief[0].y));
        const auto above = [&] {
            const float fresnel = dielectric_fresnel(metal::saturate(-metal::dot(ray, normal)), sea.refractive_index);
            const auto wet = [&] {
                auto surface = dielectric_surface(float3(0.0F), roughness);
                surface.ior = sea.refractive_index;
                return surface;
            };
            const auto surface = shading::viewed(shading::Base{wet(), shading::basis(normal, safe_normalize(metal::cross(normal, float3(0.0F, 0.0F, 1.0F))))}, {-ray});
            const float3 reflected = Sky ? surface.gathered([&](const float3 heading, const float) { return environment(heading, roughness); }, sample_sequence(uint2(0U), 0U, 0U, 16U))
                                         : fresnel * environment(metal::reflect(ray, normal), roughness);
            const float3 glint = sunlight * surface.evaluate(sun, Sky ? metal::sin(air.solar_radius) : 0.0F).value;
            return (1.0F - fresnel) * water.body(height, metal::refract(ray, normal, 1.0F / sea.refractive_index)) + reflected + glint;
        };
        const auto below = [&] {
            const float3 leaving = metal::refract(ray, -normal, sea.refractive_index);
            const float passed = metal::any(leaving != 0.0F) ? water.entered(metal::dot(leaving, normal)) : 0.0F;
            const float3 window = passed > 0.0F ? environment(leaving, roughness) : float3(0.0F);
            return passed * window + (1.0F - passed) * water.body(height, metal::reflect(ray, -normal));
        };
        const float cap = metal::smoothstep(sea.breaking.x, sea.breaking.y, -relief[0].z);
        const auto crest = [&](const uint band) { return foam_map.sample(tiled, origin / sea.sizes[band], band, metal::level(0.0F)).r * close[band]; };
        const float fresh = sea.foam_coverage * (metal::is_null_texture(foam_map) ? cap : metal::max(cap, metal::max3(crest(0U), crest(1U), crest(2U))));
        const Foam foam = Foam::of(sea, fresh, origin, footprint);
        const float3 raised = safe_normalize(normal - float3(foam.slope.x, 0.0F, foam.slope.y));
        const float lit = metal::saturate((submerged ? -1.0F : 1.0F) * metal::dot(raised, sun));
        const float3 white = sea.foam * M_1_PI_F * (submerged ? water.skylight * (1.0F - fresh) : sunlight * lit + water.skylight * (0.5F + 0.5F * raised.y));
        return metal::mix(submerged ? below() : above(), white, foam.share);
    };
    const auto over = [&] {
        const float fade = metal::smoothstep(0.0F, metal::max(sea.horizon, 0.5F * sea.camera.lens.size.y / float(output.get_height())), -ray.y);
        return ray.y >= 0.0F ? environment(ray, sea.roughness) : fade >= 1.0F ? surfaced() : metal::mix(environment(ray, sea.roughness), surfaced(), fade);
    };
    const auto under = [&] {
        const Water around{sea, {wave, sea.sizes, close, sea.observer.xy}, sun, sunlight, water.skylight};
        const Water::Seen held = around.seen(sea.observer.z, ray, -sea.observer.z / metal::max(ray.y, level));
        return ray.y > 0.0F ? held.light + held.kept * surfaced() : around.body(sea.observer.z, ray);
    };
    output.write(float4(display_encoded(submerged ? under() : over(), sea.encoding), 1.0F), pixel);
}

INSTANTIATE_KERNEL("render_ocean", shade_ocean, false);
INSTANTIATE_KERNEL("render_ocean_with_sky", shade_ocean, true);
