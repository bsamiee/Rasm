#pragma once

#ifndef __METAL_VERSION__
#include <stddef.h>
#endif

#include "graphics/effects/volumes/froxels.h"
#include "graphics/imaging/camera/aperture.h"
#include "graphics/scheduling/plan.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { effect_sprite_tile = 8, effect_sprite_level_limit = 12, effect_sprite_tile_limit = 64, effect_sprite_tap_limit = 32, effect_sprite_round_limit = 1024 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) effect_sprite_shape : uint16_t {
    effect_sprite_shape_disc MEANING("Round, fading toward its rim over the softness"),
    effect_sprite_shape_sphere MEANING("Round and lit from one side, with a surface that bulges toward the eye"),
    effect_sprite_shape_sheet MEANING("The whole piece between its half axes, as paper or a grain of a picture"),
    effect_sprite_shape_gaussian MEANING("Bell whose half axes are three deviations long, drawn as far as the support"),
    effect_sprite_shape_picture MEANING("One of the caller's pictures over the piece, its colors premultiplied"),
    effect_sprite_shape_outline MEANING("One of the caller's pictures of distance to an outline, in half axes and negative inside. Crisp at any size")
} effect_sprite_shape;

typedef struct SUBJECT(light) effect_bokeh {
    metal_iris_parameters iris MEANING("Opening the light of what is out of focus spreads over. A circumradius of 0 leaves a plain disc");
    float fringe PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Difference in radius between red and blue") USUAL(-0.1F, 0.1F);
    float clipping PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the opening the barrel hides at the edge of the frame") USUAL(0.0F, 0.6F);
    float rim PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Light a bright rim adds") USUAL(0.0F, 1.0F);
    float rim_width PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the radius that rim takes") USUAL(0.1F, 0.4F);
#ifdef __METAL_VERSION__
    MEANING("Light of a disc of this radius at an offset from its middle, by channel, with what it covers. The place runs from -1 to 1 over the frame")
    [[gnu::always_inline]] auto operator()(const float2 offset, const float radius, const float ramp, const float2 place) const -> float4 {
        const float2 oblique = clipping * radius * place;
        const auto outlines = iris_outline(iris);
        const auto weights = iris_weights(iris, fringe);
        const auto opening = [&](const float size) {
            const float4 front = weights(outlines(offset), size, ramp);
            return clipping > 0.0F ? metal::min(front, weights(outlines(offset - oblique), size, ramp)) : front;
        };
        const float4 disc = opening(radius);
        const float4 bright = rim > 0.0F ? disc + rim * metal::max(disc - opening(radius * (1.0F - rim_width)), 0.0F) : disc;
        return float4(bright.rgb, disc.a);
    }
#endif
} effect_bokeh;

typedef struct SUBJECT(motion) effect_flash {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light of an exposure that a flash gives, 0 for none. What moves is then sharp within its streak");
    float moment PARAMETER(parameter_unit_one, 0.0F, 1.0F, "When it fires, from the opening of the shutter to its closing");
    float decay PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Share of the exposure in which it falls to a third, so a bright head trails off along the way. 0 for one that is over at once")
        USUAL(0.0F, 0.5F);
#ifdef __METAL_VERSION__
    MEANING("Mean of what an exposure sees, from what it sees between two moments before the shutter closes, as shares of it") template <typename Seen>
    [[gnu::always_inline]] auto operator()(const Seen seen) const -> decltype(seen(float2(0.0F, 1.0F))) {
        constexpr uint parts = 4U;
        const float left = 1.0F - moment;
        const float reach = decay > 0.0F ? -expm1(-left / decay) : 0.0F;
        const auto before = [&](const uint part) { return decay > 0.0F ? metal::max(left + decay * metal::log(1.0F - reach * float(part) / float(parts)), 0.0F) : left; };
        const auto lit = [&] {
            const auto even = share < 1.0F ? (1.0F - share) * seen(float2(0.0F, 1.0F)) : decltype(seen(float2(0.0F)))(0.0F);
            return fold(Steps<parts>(reach > 0.0F ? parts : 1U), even, [&](const uint part, const auto held) {
                return held + share / (reach > 0.0F ? float(parts) : 1.0F) * seen(float2(before(part + 1U), before(part)));
            });
        };
        return share > 0.0F ? lit() : seen(float2(0.0F, 1.0F));
    }
#endif
} effect_flash;

typedef enum __attribute__((enum_extensibility(closed))) effect_sprite_order : uint32_t {
    effect_sprite_order_middle MEANING("Near to far by the middle of each sprite"),
    effect_sprite_order_pixel MEANING("Near to far at each pixel by slope and bulge, for pieces that cross each other"),
    effect_sprite_order_none MEANING("As they come, for sprites that all have opacity 0 and only add light")
} effect_sprite_order;

typedef struct SUBJECT(form) effect_sprite {
    packed_float2 place MEANING("Middle as the shutter closes, in pixels to the right and down");
    float depth PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance of the middle along the view axis");
    uint32_t number MEANING("Identity, which the picture of identities holds");
    packed_float4 axes MEANING("Two half axes in pixels to the right and down. A disc seen at a slant has a short one");
    packed_float2 slope MEANING("Meters the piece lies farther for each pixel to the right and down");
    float blur PARAMETER(parameter_unit_pixel, 0.0F, INFINITY, "Radius of the disc a lens out of focus spreads each of its points over. The sprite grows by it and keeps its light");
    float softness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way in from its rim over which it fades");
    packed_float3 travel MEANING("Way it went while the shutter was open, in pixels to the right and down and in meters away");
    effect_sprite_shape shape;
    uint16_t picture MEANING("Place in the caller's pictures, for a picture or an outline");
    packed_float3 light MEANING("Light that reaches the eye from it where it covers a pixel in full");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light from behind that it holds back there. 0 adds light alone");
} effect_sprite;

typedef struct SUBJECT(form) effect_sprites {
    uint32_t capacity SUPPLIED("Most sprites the buffer holds");
    uint32_t tiles PARAMETER(parameter_unit_one,
        4,
        effect_sprite_tile_limit,
        "Most tiles of the picture a sprite is listed in. More suits long streaks, as fewer pixels meet a sprite that misses them, and takes 8 bytes of each sprite for each tile") USUAL(4, 16);
    uint32_t rounds PARAMETER(
        parameter_unit_one, 1, effect_sprite_round_limit, "Passes in which a crowded tile goes on, each with up to 2,048 sprites from near to far. The farthest are left out where these run out")
        USUAL(4, 64);
    uint32_t taps PARAMETER(parameter_unit_one, 1, effect_sprite_tap_limit, "Most places along its way at which a moving picture is drawn. Every other shape blurs exactly") USUAL(4, 16);
    effect_sprite_order order;
    float finished PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light from behind at which a pixel is done") USUAL(0.0F, 0.01F);
    float contact PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance before a surface over which a sprite fades into it. 0 for a sharp cut") USUAL(0.0F, 0.5F);
    float fill PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light on a sphere that comes from every side") USUAL(0.1F, 0.6F);
    float support PARAMETER(parameter_unit_one, 1.0F, 8.0F, "Deviations at which a bell ends. A longer one ends more softly and meets more pixels") USUAL(3.0F, 4.0F);
    packed_float3 sun SUPPLIED("Unit direction from a sphere to its light: right, up and toward the eye");
    shading_camera_view view SUPPLIED("Camera the sprites were placed by, and how the depth already drawn is stored");
    effect_froxels froxels SUPPLIED("How the slices of the volumes the sprites stand in are cut");
    effect_bokeh bokeh MEANING("What the lens makes of a sprite its blur is wider than");
    effect_flash flash;
} effect_sprites;

typedef enum __attribute__((enum_extensibility(closed))) effect_sprites_role : uint32_t {
    effect_sprites_role_count MEANING("How many sprites there are, where the GPU counted them. Without it the buffer is full"),
    effect_sprites_role_sprites,
    effect_sprites_role_scene MEANING("Picture behind the sprites, premultiplied"),
    effect_sprites_role_depth MEANING("Depth already drawn, stored as the view states"),
    effect_sprites_role_pictures MEANING("Array of pictures and outlines that sprites show"),
    effect_sprites_role_light MEANING("Light of the volumes the sprites stand in, effect_volume_role_light"),
    effect_sprites_role_transmission MEANING("What passes through them, effect_volume_role_transmission"),
    effect_sprites_role_froxel_light MEANING("Their light up to each slice, effect_volume_role_froxel_light. Without the slices they lie behind every sprite"),
    effect_sprites_role_froxel_transmission MEANING("What passes up to each slice, effect_volume_role_froxel_transmission"),
    effect_sprites_role_picture MEANING("The sprites over the scene, premultiplied"),
    effect_sprites_role_nearest MEANING("Meters along the view axis at which the picture turns half opaque, that of the scene where it does not"),
    effect_sprites_role_surface MEANING("Normal of the spheres seen, toward the right, up and the eye, and the meters of sphere the ray crosses"),
    effect_sprites_role_motion MEANING("Pixels to the right and down that what is seen at that depth moved while the shutter was open"),
    effect_sprites_role_identity MEANING("Number of the sprite seen there plus one, 0 for the scene")
} effect_sprites_role;

typedef enum __attribute__((enum_extensibility(closed))) effect_sprites_constant : uint32_t { effect_sprites_constant_order, effect_sprites_constant_resumes } effect_sprites_constant;

typedef struct effect_sprite_grid {
    uint32_t across MEANING("Pixels of the picture");
    uint32_t down;
    uint32_t tiles;
    uint32_t levels;
    uint32_t last MEANING("1 in the round that finishes every tile");
    uint32_t first MEANING("Place of the first tile of each level. Each level doubles the side of a tile")[effect_sprite_level_limit];
} effect_sprite_grid;

static_assert(sizeof(effect_sprite) == 80U && alignof(effect_sprite) == 4U && __builtin_offsetof(effect_sprite, light) == 64U);
static_assert(sizeof(effect_bokeh) == 52U && sizeof(effect_flash) == 12U && sizeof(effect_sprites) == 280U && alignof(effect_sprites) == 4U && __builtin_offsetof(effect_sprites, view) == 48U);
static_assert(sizeof(effect_sprite_grid) == 68U && alignof(effect_sprite_grid) == 4U);

MEANING("Pixels a sprite covers in full where it is sharp") static inline float effect_sprite_area(const effect_sprite sprite) {
    const float side = sprite.axes.x * sprite.axes.w - sprite.axes.y * sprite.axes.z;
    const float whole = side < 0.0F ? -side : side;
    switch (sprite.shape) {
    case effect_sprite_shape_disc:
        return 3.14159265F * whole * (1.0F - sprite.softness * (1.0F - sprite.softness / 3.0F));
    case effect_sprite_shape_sphere:
    case effect_sprite_shape_outline:
        return 3.14159265F * whole;
    case effect_sprite_shape_gaussian:
        return 6.28318531F / 9.0F * whole;
    case effect_sprite_shape_sheet:
    case effect_sprite_shape_picture:
        break;
    }
    return 4.0F * whole;
}

// --- [PRESETS]

PRESET effect_sprites effect_sprites_standard = {.tiles = 8U, .rounds = 16U, .taps = 8U, .finished = 0x1p-9F, .fill = 0.3F, .support = 3.0F, .sun = {0.0F, 0.0F, 1.0F}};

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

[[gnu::nothrow]] size_t effect_sprites_plan(const effect_sprites* sprites, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#endif
