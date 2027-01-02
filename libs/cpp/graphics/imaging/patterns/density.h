#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/imaging/color/step_arguments.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"

#include "noise.h"
#else
#include <stddef.h>

#include "graphics/imaging/masks/selection.h"
#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(form) imaging_density_transfer {
    shading_texture_table colors MEANING("Color and opacity, straight, from the lowest tone to the highest");
    shading_texture_table glow MEANING("Light by opacity in place of the color, none to keep the color");
    packed_float3 extinction PARAMETER(parameter_unit_one, -1.0F, INFINITY, "Optical depth of full density in red, green and blue. Below 0 takes density as opacity") USUAL(0.5F, 8.0F);
    float absorbed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light behind it the matter takes, 0 for matter that only shines");
    packed_float3 toward PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Step toward the light over which shade is read, in the lengths of the matter, up along y");
    float shadow PARAMETER(parameter_unit_stop, -16.0F, 16.0F, "Light a place loses where the step toward the light runs into full density") USUAL(0.0F, 4.0F);
    float lit PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the tone that follows the side turned to the light. The rest follows density");
    float risen PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the tone that follows height from base to top");
    float level PARAMETER(parameter_unit_stop, -32.0F, 32.0F, "Light of the ramps over their stated colors") USUAL(-4.0F, 16.0F);
    float forward PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Light added around the sun, over the light an even spread sends to the eye") USUAL(0.0F, 4.0F);
    float lean PARAMETER(parameter_unit_one, -0.99F, 0.99F, "How closely that light gathers around the sun") USUAL(0.5F, 0.9F);
#ifdef __METAL_VERSION__
    template <typename Table>
    auto operator()(const struct Density_tone tone, const Table ramp, const Table shine, const float covered = 1.0F) const -> struct Density_light;
#endif
} imaging_density_transfer;

typedef struct SUBJECT(form) imaging_noise_density {
    field_noise noise MEANING("Density at each place and time");
    field_noise bend MEANING("Noise that moves the places the first is read at");
    packed_float2 lean PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Places the matter is carried along x and z for each it stands higher, as wind shears smoke") USUAL(-2.0F, 2.0F);
    float bend_reach PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Farthest a place moves, 0 for none");
    float vortex_radius PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Radius of a vortex the matter winds into, 0 for none");
    float vortex_twist PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Turns between its rim and its middle");
    float vortex_tunnel PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Depth of its funnel over its radius");
    float vortex_turns PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Turns it has made");
    uint32_t vortex_arms PARAMETER(parameter_unit_one, 1, 64, "Arms of the spiral") USUAL(1, 8);
    packed_float3 envelope PARAMETER(parameter_unit_one, 0.0F, INFINITY, "One over the half width, height and depth at which the matter ends, 0 for none");
    float contrast PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Swing of the noise around its mean");
    float threshold_offset PARAMETER(parameter_unit_one, -0.5F, 0.5F, "Level of the noise that takes half density, over its mean");
    float bank PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Height at which the matter has thinned to nothing, 0 to leave it whole");
    float time PARAMETER(parameter_unit_second, -INFINITY, INFINITY, "Time of the matter, its bend and the shadow it casts");
#ifdef __METAL_VERSION__
    template <typename Point>
    auto operator()(const Point point, const metal::float2x2 pixel = metal::float2x2(0.0F)) const -> struct Density_sample;
    auto shaded(const struct Density_sample& here, const float3 toward) const -> float;
#endif
} imaging_noise_density;

typedef struct imaging_density_picture {
    imaging_density_transfer paint;
    float cover PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the matter over the picture");
    imaging_noise_density matter;
    packed_float3x2 frame MEANING("Pixels to places of the matter, up along the second axis");
    packed_float3 sun MEANING("Place of a sun behind the matter, then how far the eye stands before it in the same places, 0 for no sun. The light added around it falls off from there");
} imaging_density_picture;

static_assert(sizeof(imaging_density_transfer) == 72U && alignof(imaging_density_transfer) == 8U && __builtin_offsetof(imaging_density_transfer, toward) == 32U);
static_assert(
    sizeof(imaging_noise_density) == 2U * sizeof(field_noise) + 60U && alignof(imaging_noise_density) == 4U && __builtin_offsetof(imaging_noise_density, envelope) == 2U * sizeof(field_noise) + 32U);
static_assert(alignof(imaging_density_picture) == 8U && __builtin_offsetof(imaging_density_picture, matter) == 76U
              && __builtin_offsetof(imaging_density_picture, frame) == 76U + sizeof(imaging_noise_density) && __builtin_offsetof(imaging_density_picture, sun) == 100U + sizeof(imaging_noise_density));

#ifndef __METAL_VERSION__

typedef enum __attribute__((enum_extensibility(open))) imaging_density_role : uint32_t {
    imaging_density_role_colors MEANING("Color and opacity along a row, straight, from the lowest tone to the highest"),
    imaging_density_role_glow MEANING("Light by opacity in place of the color"),
    imaging_density_role_shown MEANING("The finished picture, premultiplied"),
    imaging_density_role_followed MEANING("First picture its fields read. The others take the roles after it, by their number in the chain")
} imaging_density_role;

typedef struct imaging_density {
    imaging_density_picture picture MEANING("Its two textures stay empty, as their roles bind them");
    imaging_canvas canvas MEANING("Lengths and time the fields are read in");
    const void* _Nullable fields MEANING("Chain field_graph_lower wrote for controls of the picture, null where nothing follows");
} imaging_density;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Pass that paints matter a noise forms") size_t imaging_density_plan(const imaging_density* _Nonnull density, SCHEDULING_OUTPUT);

#ifdef __cplusplus
}
#endif

#else

// --- [TYPES] ---------------------------------------------------------------------------

struct Density_sample {
    float density;
    float kept MEANING("Share the bank leaves, which thins opacity and leaves the tone");
    float height MEANING("0 at the base of the matter, 1 at its top");
    float level MEANING("Noise the density stands on");
    Surface_location place MEANING("Where that noise is read, past lean, vortex and bend");
};

struct Density_tone {
    float density;
    float shaded MEANING("Rise of density toward the light, from -1 on the lit side to 1") = 0.0F;
    float height = 0.5F;
    float cosine MEANING("Between the way to the eye and the way from the sun") = 0.0F;
};

struct Density_light {
    float3 light;
    float held;
    float3 extinction;

    auto depth() const -> float3 { return metal::select(metal::max(extinction, 0.0F) * held, float3(-metal::log(metal::max(1.0F - held, FLT_MIN))), extinction < 0.0F); }

    auto opacity() const -> float3 { return metal::select(-expm1(-metal::max(extinction, 0.0F) * held), float3(held), extinction < 0.0F); }

    auto medium(const float across, const float absorbed) const -> graphics::shading::Medium<> {
        const float3 rate = depth() / across;
        return {absorbed * rate, float3(0.0F), light * rate};
    }

    auto over(const float4 color, const float absorbed) const -> float4 {
        const auto laid = [&] {
            const float3 taken = opacity();
            const float3 passed = 1.0F - absorbed * taken;
            return float4(color.rgb * passed + light * taken, 1.0F - (1.0F - color.a) * metal::dot(passed, float3(1.0F / 3.0F)));
        };
        return held > 0.0F ? laid() : color;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto density_share(const float middle, const float width) -> float {
    const float2 ends = middle + width * float2(-0.5F, 0.5F);
    const float2 risen = metal::saturate(ends);
    const float2 filled = 0.5F * risen * risen + metal::max(ends - 1.0F, 0.0F);
    return width > 0x1p-10F ? (filled.y - filled.x) / width : metal::saturate(middle);
}

template <typename Table>
[[gnu::always_inline]] inline auto imaging_density_transfer::operator()(const Density_tone tone, const Table ramp, const Table shine, const float covered) const -> Density_light {
    const float place = metal::mix(metal::mix(tone.density, 0.5F - 0.5F * metal::clamp(tone.shaded, -1.0F, 1.0F), lit), tone.height, risen);
    const float4 ink = ramp_sample(ramp, 0U, ramp.get_width(), 0.0F, place);
    const float held = covered * ink.a;
    const auto shone = [&] {
        const float3 light = table_missing(shine) ? ink.rgb : ramp_sample(shine, 0U, shine.get_width(), 0.0F, ink.a).rgb;
        const float around = forward > 0.0F ? metal::fma(forward, shading_medium_phase_lobe{lean, 0.0F}(tone.cosine) / graphics::shading::isotropic_phase, 1.0F) : 1.0F;
        return light * (around * metal::exp2(level - shadow * tone.shaded));
    };
    return {held > 0.0F ? shone() : float3(0.0F), held, float3(extinction)};
}

template <typename Point>
[[gnu::always_inline]] inline auto imaging_noise_density::operator()(const Point point, const metal::float2x2 pixel) const -> Density_sample {
    constexpr bool volume = metal::is_same_v<Point, float3>;
    const float3 place = [&] {
        if constexpr (volume) {
            return point;
        } else {
            return float3(point, 0.0F);
        }
    }();
    const float height = bank > 0.0F ? metal::saturate(place.y / bank) : metal::saturate(0.5F + 0.5F * place.y * envelope.y);
    const float kept = bank > 0.0F ? 1.0F - metal::smoothstep(0.0F, bank, place.y) : 1.0F;
    const auto formed = [&]() __attribute__((always_inline)) {
        const auto wound = [&](const float3 at) {
            const auto vortex = [&] {
                const float radius = metal::length(at.xy);
                const float held = metal::min(radius, vortex_radius);
                const float angle = radius > 0.0F ? period_product(metal::precise::atan2(at.y, at.x), float(vortex_arms) / math_tau) : 0.0F;
                const float turn = 2.0F * (angle + period_product(vortex_twist, 1.0F - radius / vortex_radius) + vortex_turns);
                return float3(held * bearing_pi(turn), at.z + held * vortex_tunnel);
            };
            return vortex_radius > 0.0F ? vortex() : at;
        };
        const auto carried = [&](const float2 step) {
            const float3 at = place + float3(step, 0.0F);
            return wound(at - float3(lean[0], 0.0F, lean[1]) * at.y);
        };
        const float3 center = carried(float2(0.0F));
        const auto stepped = [&](const float2 step) { return metal::any(step != 0.0F) ? carried(step) - center : float3(0.0F); };
        const Surface_location still{center, stepped(pixel[0]), stepped(pixel[1])};
        const auto bent = [&]() {
            const auto pulled = [&](const uint axis) { return noise_at(with<&field_noise::seed>(bend, branch(bend.seed, 1U + axis)), still, time); };
            const Dual<2> across = pulled(0U);
            const Dual<2> up = pulled(1U);
            const Dual<2> depth = volume ? pulled(2U) : Dual<2>(0.5F);
            return Surface_location{
                still.point + bend_reach * (2.0F * float3(across.value, up.value, depth.value) - 1.0F),
                still.dx + 2.0F * bend_reach * float3(across.slope.x, up.slope.x, depth.slope.x),
                still.dy + 2.0F * bend_reach * float3(across.slope.y, up.slope.y, depth.slope.y)
            };
        };
        const Surface_location here = bend_reach != 0.0F ? bent() : still;
        const Dual<2> level = noise_at(noise, here, time);
        const float inside = metal::saturate(1.0F - metal::length(place * float3(envelope)));
        const float middle = metal::fma(level.value - 0.5F - threshold_offset, contrast, 0.5F) - (1.0F - inside * inside);
        const float density = density_share(middle, contrast * metal::sqrt(12.0F * level.variance + metal::length_squared(level.slope)));
        return Density_sample{density, kept, height, level.value, here};
    };
    return kept > 0.0F ? formed() : Density_sample{0.0F, 0.0F, height, 0.0F, Surface_location{place, float3(pixel[0], 0.0F), float3(pixel[1], 0.0F)}};
}

inline auto imaging_noise_density::shaded(const Density_sample& here, const float3 toward) const -> float {
    const auto rise = [&] { return contrast * (noise_at(noise, with<&Surface_location::point>(here.place, here.place.point + toward), time).value - here.level); };
    return here.kept > 0.0F && metal::any(toward != 0.0F) ? rise() : 0.0F;
}

template <typename Table>
[[gnu::always_inline]] inline auto density_layer(const float4 color, const float2 pixel, const imaging_density_picture& picture, const Table colors, const Table glow) -> float4 {
    const metal::float3x2 frame = transform(picture.frame);
    const float2 local = frame * float3(pixel, 1.0F);
    const float covered = metal::saturate(picture.cover);
    const auto laid = [&]() __attribute__((always_inline)) {
        const Density_sample here = picture.matter(local, metal::float2x2(frame[0], frame[1]));
        const float3 sun(picture.sun);
        const float cosine = sun.z > 0.0F ? sun.z * metal::rsqrt(sun.z * sun.z + metal::distance_squared(local, sun.xy)) : 0.0F;
        const bool turned = picture.paint.shadow != 0.0F || picture.paint.lit > 0.0F;
        const Density_tone tone{.density = here.density, .shaded = turned ? picture.matter.shaded(here, float3(picture.paint.toward)) : 0.0F, .height = here.height, .cosine = cosine};
        return picture.paint(tone, colors, glow, covered * here.kept).over(color, picture.paint.absorbed);
    };
    return covered > 0.0F ? laid() : color;
}

[[gnu::always_inline]] inline auto density_applied(const float4 color, const float2 pixel, const imaging_density_picture& picture) -> float4 {
    return density_layer(color, pixel, picture, picture.paint.colors, picture.paint.glow);
}

#endif
