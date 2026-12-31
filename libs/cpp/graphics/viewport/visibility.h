#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/visibility.h"

#include "view.h"

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct viewport_occlusion {
    shading_camera_view camera;
    shading_visibility_occlusion occlusion;
    shading_visibility_filter filter;
} viewport_occlusion;

typedef enum __attribute__((enum_extensibility(closed))) viewport_occlusion_role : uint32_t {
    viewport_occlusion_role_light MEANING("Light the surfaces send, which others receive") = viewport_surface_roles,
    viewport_occlusion_role_scene MEANING("Picture that occlusion darkens"),
    viewport_occlusion_role_shares MEANING("Share of light hidden, before smoothing, and the normal it was read against"),
    viewport_occlusion_role_open MEANING("Mean direction light still arrives from, with coverage"),
    viewport_occlusion_role_bounced MEANING("Light that arrives from other surfaces, with coverage"),
    viewport_occlusion_role_picture MEANING("The scene darkened. Without a scene, the share hidden and its coverage")
} viewport_occlusion_role;

enum : uint32_t { viewport_shadow_most_samples = 48U };

typedef struct SUBJECT(light) viewport_shadow {
    shading_camera_view camera;
    shading_visibility_contact contact;
    packed_float3 sun MEANING("Unit direction toward the middle of the light");
    float sun_cosine PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Cosine of the angle from the middle of the light to its rim. 1 casts a hard edge");
    packed_float3 up MEANING("Unit direction away from the ground, below which the light is down. Zero for a light that is always up");
    float reach PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Farthest surface that casts a shadow") USUAL(0.1F, 20.0F);
    float lift PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Height above its surface a ray starts at") USUAL(0.0F, 0.05F);
    float strength PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light a full shadow takes away");
    float grazing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Cosine to the surface under which a shadow fades out") USUAL(0.0F, 0.3F);
    uint32_t samples PARAMETER(parameter_unit_one, 0U, viewport_shadow_most_samples, "Points across the light") USUAL(1U, 16U);
    uint32_t seed;
    uint32_t frame;
} viewport_shadow;

typedef enum __attribute__((enum_extensibility(closed))) viewport_shadow_role : uint32_t {
    viewport_shadow_role_scene MEANING("Picture that the shadow darkens") = viewport_surface_roles,
    viewport_shadow_role_picture MEANING("The scene in shadow. Without a scene, the share of light taken away and its coverage")
} viewport_shadow_role;

typedef struct SUBJECT(light) viewport_reflection {
    shading_camera_view camera;
    viewport_plane plane MEANING("Plane that mirrors. An infinite tolerance and an alignment of 0 let every surface mirror");
    packed_float4 environment MEANING("Color where a mirrored ray meets nothing in the picture");
    float reach PARAMETER(parameter_unit_meter, 0.00001F, INFINITY, "Farthest thing mirrored") USUAL(0.1F, 100.0F);
    float thickness PARAMETER(parameter_unit_meter, 0.000001F, INFINITY, "Depth given to a surface seen from one side") USUAL(0.01F, 1.0F);
    float steps PARAMETER(parameter_unit_one, 8.0F, 128.0F, "Cells a ray crosses");
    float reflectance PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light mirrored straight on") USUAL(0.02F, 0.1F);
    float tolerance PARAMETER(parameter_unit_meter, 0.00001F, INFINITY, "Distance from the plane at which a surface still belongs to it");
    float lift PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Height above its surface a ray starts at") USUAL(0.0F, 0.05F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Polish of the mirror, 0 for a clear one");
    float edge_fade PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Share of the picture over which reflections fade at its edges");
    float alignment PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Cosine of the angle to the plane up to which a surface belongs to it");
    float distance_fade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the reach from which reflections fade, 1 for never");
} viewport_reflection;

typedef enum __attribute__((enum_extensibility(closed))) viewport_reflection_role : uint32_t {
    viewport_reflection_role_scene MEANING("Picture that is mirrored, in linear light") = viewport_surface_roles,
    viewport_reflection_role_picture MEANING("Light the mirror adds to the scene")
} viewport_reflection_role;

typedef enum __attribute__((enum_extensibility(closed))) viewport_exposure_reading : uint32_t {
    viewport_exposure_reading_received MEANING("Light that arrived, in the hours or the energy the suns state"),
    viewport_exposure_reading_share MEANING("Light that arrived over the light sent, from 0 to 1"),
    viewport_exposure_reading_shade MEANING("Share of the light sent that something took away")
} viewport_exposure_reading;

typedef struct viewport_sun {
    packed_float3 direction MEANING("Unit direction toward the sun");
    float light MEANING("Hours it stands there or the energy it sends in them, divided by the passes that repeat it");
} viewport_sun;

enum : uint32_t { viewport_exposure_most_total MEANING("Rays or suns a plan takes, over as many passes as they need") = 4096U };

typedef struct SUBJECT(light) viewport_exposure {
    shading_camera_view camera;
    packed_float3 up MEANING("Unit direction away from the ground, below which neither sun nor sky sends light");
    viewport_exposure_reading reading MEANING("Number written after each pass");
    uint32_t suns PARAMETER(parameter_unit_one, 0U, viewport_exposure_most_total, "Suns bound, a ray to each. 0 reads the sky");
    float rim PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Cosine of the angle from the middle of a sun to its rim. 1 casts a hard edge, 0.99998917 is the sun");
    float falloff PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which light weakens as the surface turns from the sun. 0 counts hours, 1 the energy that lands");
    uint32_t rays PARAMETER(parameter_unit_one, 1U, viewport_exposure_most_total, "Rays toward the sky") USUAL(8U, 256U);
    float contrast PARAMETER(parameter_unit_one, 0.0F, 0.995F, "Brightening of the sky from the horizon to the zenith, over their mean");
    float lift PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Height above its surface a ray starts at") USUAL(0.0F, 0.05F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance after which nothing hides light");
    uint32_t mask MEANING("Bits of the instances that hide light in the low 8. Any above them where curves are among those");
    uint32_t sequence MEANING("Rays spent before this pass, so passes add up");
    float whole PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light the suns of all passes send, so what arrived so far stands for all of it while passes still add up. 0 for the sum alone");
} viewport_exposure;

static_assert(sizeof(viewport_occlusion) == 204U && alignof(viewport_occlusion) == 4U && __builtin_offsetof(viewport_occlusion, filter) == 188U);
static_assert(sizeof(viewport_shadow) == 248U && alignof(viewport_shadow) == 4U);
static_assert(__builtin_offsetof(viewport_shadow, sun) == 192U && __builtin_offsetof(viewport_shadow, reach) == 220U);
static_assert(sizeof(viewport_reflection) == 252U && alignof(viewport_reflection) == 4U);
static_assert(__builtin_offsetof(viewport_reflection, environment) == 196U && __builtin_offsetof(viewport_reflection, reach) == 212U);
static_assert(sizeof(viewport_sun) == 16U && alignof(viewport_sun) == 4U);
static_assert(sizeof(viewport_exposure) == 216U && alignof(viewport_exposure) == 4U);
static_assert(__builtin_offsetof(viewport_exposure, reading) == 172U && __builtin_offsetof(viewport_exposure, lift) == 196U);

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { viewport_exposure_most_rays MEANING("Rays or suns of one pass") = 8U };

PRESET(viewport_occlusion, standard) = {
    .occlusion = {.radius = 0.6F, .thickness = 0.15F, .power = 1.2F, .slices = 2U, .steps = 6U}, .filter = {.smoothing = 0.4F, .normal_power = 8.0F, .stride = 1.0F, .pixel = 1.0F}
};

PRESET(viewport_shadow, contact) = {
    .contact = {.thickness = 0.12F, .growth = 1.0F, .soft = {0.15F, 0.4F}, .fade = 0.3F, .steps = 12U},
    .sun = {0.0F, 0.0F, 1.0F},
    .sun_cosine = 1.0F,
    .reach = 0.8F,
    .lift = 0.01F,
    .strength = 1.0F,
    .samples = 1U
};

PRESET(viewport_reflection, ground) = {
    .environment = {0.15F, 0.2F, 0.28F, 1.0F},
    .reach = 12.0F,
    .thickness = 0.25F,
    .steps = 32.0F,
    .reflectance = 0.04F,
    .tolerance = 0.01F,
    .lift = 0.02F,
    .roughness = 0.15F,
    .edge_fade = 0.12F,
    .alignment = 0.75F,
    .distance_fade = 0.75F
};

PRESET(viewport_exposure, standard) = {.up = {0.0F, 0.0F, 1.0F}, .reading = viewport_exposure_reading_received, .rim = 1.0F, .rays = 1U, .lift = 0.01F, .reach = 1000.0F, .mask = 255U};

#ifdef __METAL_VERSION__

namespace graphics::viewport {

// --- [TYPES] ---------------------------------------------------------------------------

struct Mip_grid {
    uint2 base;
    uint level;

    auto extent() const -> uint2 { return metal::max(uint2(1U), base >> level); }

    auto cell(const uint2 at) const -> uint2 { return metal::min(at >> level, extent() - 1U); }

    auto walls(const uint2 at, const bool2 far) const -> float2 { return float2(metal::select(at << level, metal::select((at + 1U) << level, base, at + 1U == extent()), far)); }
};

struct Exposure_textures {
    metal::texture2d<float, metal::access::write> output [[texture(0)]];
    metal::texture2d<float, metal::access::write> total [[texture(1)]];
    metal::texture2d<float, metal::access::read> positions [[texture(2)]];
    metal::texture2d<float, metal::access::read> normals [[texture(3)]];
    metal::texture2d<uint, metal::access::read> identities [[texture(4)]];
    metal::texture2d<float, metal::access::read> depths [[texture(5)]];
    metal::texture2d<float, metal::access::read> before [[texture(6)]];

    template <typename Visible>
    auto expose(constant viewport_exposure& settings, constant viewport_sun* const suns, const Visible visible) const -> void {
        const uint2 pixel = grid_position();
        const Surface surface = Surfaces<shading_camera_view>{settings.camera, positions, normals, identities, depths}.at(pixel);
        const float3 origin = graphics::shading::lifted(surface.position, surface.normal, settings.lift);
        const float3 up(settings.up);
        const metal::float3x3 frame = graphics::shading::basis(surface.normal);
        const auto arrived = [&](const float3 direction, const float light) { return light > 0.0F && metal::dot(direction, up) > 0.0F && visible(Ray{origin, direction}) ? light : 0.0F; };
        const auto skyward = [&](const uint index) {
            const float3 direction = frame * sample_sequence(pixel, settings.sequence + index, 0U)(0U).hemisphere();
            const float sent = 1.0F + metal::clamp(settings.contrast, 0.0F, 0.995F) * (2.0F * metal::max(metal::dot(up, direction), 0.0F) - 1.0F);
            return float2(arrived(direction, sent), sent);
        };
        const auto sunward = [&](const uint index) {
            const viewport_sun sun = suns[index];
            const float3 direction = graphics::shading::basis(float3(sun.direction)) * sample_sequence(pixel, settings.sequence, index)(0U).cap(1.0F - settings.rim);
            const float cosine = metal::dot(direction, surface.normal);
            return float2(arrived(direction, cosine > 0.0F ? sun.light * metal::mix(1.0F, metal::saturate(cosine), settings.falloff) : 0.0F), sun.light);
        };
        const bool built = surface.coverage > 0.0F && surface.identity.cut == 0U;
        const uint count = settings.suns == 0U ? settings.rays : settings.suns;
        const float2 sum = fold(Steps<viewport_exposure_most_rays>(built ? count : 0U), read_or(before, pixel, float4(0.0F)).rg, [&](const uint index, const float2 held) {
            return held + (settings.suns == 0U ? skyward(index) : sunward(index));
        });
        const float share = safe_div(sum.x, sum.y);
        const auto number = [&] {
            switch (settings.reading) {
            case viewport_exposure_reading_received:
                return settings.whole > 0.0F ? share * settings.whole : sum.x;
            case viewport_exposure_reading_share:
                return share;
            case viewport_exposure_reading_shade:
                return 1.0F - share;
            }
        };
        total.write(float4(sum, 0.0F, 1.0F), pixel);
        write_bound(output, surface.coverage > 0.0F ? float4(present(number(), built), surface.coverage, 0.0F, 1.0F) : float4(0.0F), pixel);
    }
};

}

#endif
