#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/imaging/film/damage.h"
#include "graphics/imaging/film/frame.h"
#include "graphics/imaging/film/grain.h"
#include "graphics/imaging/film/light_leaks.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/effects/effect.h"
#include "graphics/shading/numerics/iteration.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(age) effect_film_strip {
    imaging_film_damage wear MEANING("Age and dirt of the strip. The number of its marks is the amount of its marking, and its own frame can stand while the others run");
    imaging_film_crystals crystals MEANING("Crystals of the stage the strip is, which imaging_film_crystals_of gives. A slide or a print shows its film as it is, a negative the other way round");
    packed_float3 grain PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Grain of its fast, medium and slow crystals against the published one. The fast ones carry the shadows of a negative")
        USUAL(0.0F, 3.0F);
    float chroma PARAMETER(parameter_unit_one, 0.0F, 1.0F, "0 gives the three layers one grain, 1 each its own");
    float marked PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Strength of its marks at each place. A field over it keeps a face clean of them");
    uint32_t rows MEANING("Bytes from the leaks that follow the record to the marks, events and points of this strip");
} effect_film_strip;

typedef struct SUBJECT(age) effect_worn_film {
    effect_film_strip camera MEANING("Film in the camera. Light that leaked in lies under its grain, and its dust prints white where it is a negative");
    effect_film_strip print MEANING("Film in the projector, whose dust is dark");
    float fogged PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Strength of the light that leaked in, at each place of the scene");
    imaging_film_gate gate MEANING("Its frame is stated for film that lies still too, as it says where the picture lies. The pixel of every frame here is the um of film in a point of the layer");
    packed_float2 corner PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Points from the corner of the frame to that of the layer, which can be one part of a larger picture");
    uint32_t gate_rows MEANING("Bytes from the leaks to the marks, events and points of the gate");
    float gate_marked PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Strength of the marks in the gate at each place of the picture");
    uint32_t gated PARAMETER(parameter_unit_one, 0U, 1U, "1 where the film runs through the gate, 0 for film that lies still under no opening and no lamp");
    uint32_t leaks PARAMETER(parameter_unit_one, 0U, imaging_light_leak_limit_leaks, "imaging_light_leak records that follow this one, each with a color of the palette over its own");
} effect_worn_film;

static_assert(sizeof(effect_film_strip) == 328U && alignof(effect_film_strip) == 4U && __builtin_offsetof(effect_film_strip, grain) == 304U);
static_assert(sizeof(effect_worn_film) == 868U && alignof(effect_worn_film) == 4U);
static_assert(__builtin_offsetof(effect_worn_film, print) == 328U && __builtin_offsetof(effect_worn_film, gate) == 660U && __builtin_offsetof(effect_worn_film, corner) == 844U);

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Farthest a pixel reads the layer from its own place, in points across and down. Infinite once the frame leaves for the next") static inline packed_float2 effect_worn_film_reach(
    const effect_worn_film film) {
    const packed_float2 moved = imaging_film_gate_reach(film.gate);
    const packed_float2 reach = {moved.x / film.gate.marking.frame.pixel, moved.y / film.gate.marking.frame.pixel};
    const packed_float2 none = {0.0F, 0.0F};
    return film.gated != 0U ? reach : none;
}

#endif

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Film_run {
    const thread effect_worn_film& film;
    Site at;

    [[gnu::always_inline]] static auto marks(const device uchar* const rows, const imaging_film_marking marking, const imaging_film_place place, const float strength, const float roll = 0.0F) {
        return [strength, marked = Film_marked{marking, place, Film_rows::after(rows, marking), Film_drawings{}, roll}](const float2 point, const auto asked)
                   __attribute__((always_inline)) { return strength * marked.worn(point, asked); };
    }

    auto scaled(const imaging_film_frame frame) const -> imaging_film_frame { return with<&imaging_film_frame::pixel>(frame, frame.pixel * at.pixel()); }

    auto fogged(const float4 light, const float2 place) const -> float4 {
        const auto lit = [&](const uint index, const float4 held) {
            imaging_light_leak leak = at.items<imaging_light_leak>()[index];
            leak.frame = scaled(leak.frame);
            const float4 tint = at.ink(index);
            return held + float4(tint.a * tint.rgb, tint.a) * leak(leak.frame.point(place));
        };
        return film.leaks > 0U && film.fogged > 0.0F ? leaked(light, film.fogged * fold(Steps<imaging_light_leak_limit_leaks>(film.leaks), float4(0.0F), lit)) : light;
    }

    auto worn(const float4 light, const float2 place, const float blur, const thread effect_film_strip& strip) const -> float4 {
        imaging_film_damage wear = strip.wear;
        const imaging_film_frame placed = scaled(wear.marking.frame);
        const imaging_film_frame frame = with<&imaging_film_frame::stage>(placed, strip.crystals.unexposed != 0U ? imaging_film_stage_kind_print : placed.stage);
        wear.marking.frame = frame;
        const auto grained = [&]() {
            const float kept = metal::rsqrt(1.0F + M_PI_F * blur * blur / (frame.pixel * frame.pixel));
            return apply_picture_grain(light, place - 0.5F, {frame, packed_float3(kept * float3(strip.grain)), strip.crystals}, strip.chroma);
        };
        const float4 developed = metal::any(float3(strip.grain) > 0.0F) ? grained() : light;
        const auto damaged_here = [&]() {
            imaging_film_marking softened = wear.marking;
            softened.frame.pixel = metal::length(float2(frame.pixel, 2.0F * blur));
            return damaged_picture(developed, place, wear, marks(at.payload + strip.rows, softened, imaging_film_place_strip, strip.marked, wound(wear.contact)));
        };
        const bool marked = strip.marked > 0.0F && wear.marking.marks > 0U;
        const bool aged = metal::any(float3(wear.fading) > 0.0F) || metal::any(float3(wear.contact.fading) > 0.0F) || wear.stain > 0.0F || wear.unevenness > 0.0F;
        return marked || aged ? damaged_here() : developed;
    }

    auto shift(const thread effect_film_strip& strip, const float2 place) const -> float2 {
        const imaging_film_marking marking = strip.wear.marking;
        return marking.marks > 0U && strip.marked > 0.0F ? strip.marked * Film_rows::after(at.payload + strip.rows, marking).shift(scaled(marking.frame), marking.marks, place) : float2(0.0F);
    }

    template <typename Light>
    auto shown(const thread Light& light, const float2 place, const float blur) const -> float4 {
        const float2 print = shift(film.print, place);
        const float2 camera = print + shift(film.camera, place - print);
        const float4 source = light(camera);
        return source.a > 0.0F ? worn(worn(fogged(source, place - camera), place - print, blur, film.camera), place, blur, film.print) : source;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Layer, typename Read, typename Element>
[[gnu::always_inline]] static inline auto drawn(const thread effect_worn_film& record, const Layer_site<Layer> at, const Effect_mask<Read> mask, const Element elements) -> float4 {
    const Site site = at;
    const imaging_film_frame frame = Film_run{record, site}.scaled(record.gate.marking.frame);
    const float2 corner = float2(record.corner) / site.pitch;
    const auto position = [&](const float2 texel) { return site.bounds.xy + site.pitch * (texel - corner); };
    const auto strip = [&](const auto& light, const float2 place, const float blur) {
        const float2 scene = position(frame.picture(rotation(frame.gauge.travel) * frame.point(place)).texel);
        const float share = mask(scene);
        const auto worn = [&]() __attribute__((always_inline)) {
            const effect_worn_film film = elements(scene);
            return Film_run{film, site}.shown(light, place, blur);
        };
        const auto partial = [&] {
            const float4 original = light(float2(0.0F));
            return share > 0.0F ? metal::mix(original, worn(), share) : original;
        };
        return share >= 1.0F ? worn() : partial();
    };
    const float2 place = site.texel() + corner;
    const auto run = [&]() __attribute__((always_inline)) {
        imaging_film_gate gate = record.gate;
        gate.marking.frame = frame;
        const auto content = [&](const float2 texel, const bool) { return site.linear(at.clamped(position(texel))); };
        return projected(content, place, gate, Film_run::marks(site.payload + record.gate_rows, gate.marking, imaging_film_place_gate, record.gate_marked), mask(site.position), strip);
    };
    const auto still = [&](const float2 shift) { return site.linear(metal::any(shift != 0.0F) ? at.clamped(position(place - shift)) : site.color); };
    return site.shown(record.gated != 0U ? run() : strip(still, place, 0.0F));
}

#endif
