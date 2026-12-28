#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/ornament.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/effects/effect.h"
#include "graphics/imaging/color/step_arguments.h"
#include "graphics/imaging/patterns/density.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/surfaces/layers.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum {
    effect_background_most_points = 8192,
    effect_background_most_curtains = 12,
    effect_background_most_strands = 64,
    effect_background_most_ridges = 16,
    effect_background_most_waves = 64,
    effect_background_most_colors = 16
};

// --- [TYPES] ---------------------------------------------------------------------------

// --- [COLORS]

typedef enum __attribute__((enum_extensibility(closed))) effect_background_mixing : uint32_t {
    effect_background_mixing_oklch MEANING("Around the hues at even lightness, the most vivid way"),
    effect_background_mixing_oklab MEANING("Straight through at even lightness"),
    effect_background_mixing_linear MEANING("As lights add"),
    effect_background_mixing_encoded MEANING("As drawing programs mix stored values, with grayed colors between opposite hues")
} effect_background_mixing;

typedef struct SUBJECT(variation) effect_background_grain {
    float strength PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the grain in stored values. 0.002 hides banding, 0.05 shows as a rough sheet does") USUAL(0.0F, 0.1F);
    float size PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points across a grain, a pixel at least") USUAL(0.0F, 4.0F);
    float color PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which red, green and blue vary apart");
    float scatter PARAMETER(
        parameter_unit_drawing, 0.0F, INFINITY, "Points a grain strays before it takes its color, as a standard deviation. Two colors then meet in dots, and an even one stays clean")
        USUAL(0.0F, 40.0F);
    uint32_t seed;
} effect_background_grain;

typedef struct effect_background_point {
    packed_float2 position MEANING("Share of the bounds the color of the same index sits at");
} effect_background_point;

typedef struct SUBJECT(pattern) effect_background_points {
    effect_background_grain grain;
    effect_background_mixing mixing;
    float falloff PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Rate at which a color fades from its point, per square of the shorter side") USUAL(1.0F, 16.0F);
    uint32_t points PARAMETER(parameter_unit_one, 0, effect_background_most_points, "effect_background_point rows after the record, one color each");
} effect_background_points;

// --- [ORNAMENT]

typedef struct SUBJECT(pattern) effect_background_wave {
    packed_float2 origin MEANING("Points right and down from the corner of the layer to where it starts");
    float elapsed MEANING("Seconds since it started");
    float strength PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light of the wave") USUAL(0.0F, 2.0F);
} effect_background_wave;

typedef struct SUBJECT(pattern) effect_background_ornament {
    shading_ornament_strap strap MEANING("Look of the straps, or of the joints between cells");
    metal_packed_float3x2 frame MEANING("Points right and down from the corner of the layer to sides of a tile, up along the second axis");
    int32_t repeats MEANING("Repeats of the pattern taken out of that frame along and up, so that a place far from its origin stays exact")[2];
    float behind PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the layer that stays beneath the pattern, 0 to take its place");
    float kinds PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light of a piece it takes for its kind, as in a checker") SUBJECT(color);
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Most of it a piece takes by a draw of its own") SUBJECT(variation);
    float edge PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Least width of an edge in points, 0 for that of a pixel") USUAL(0.0F, 4.0F) SUBJECT(form);
    float lip PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a strap its bright edge takes");
    float lip_light PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light on that edge") USUAL(0.0F, 1.0F);
    float resting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light of a piece at rest");
    float attack PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time in which a piece lights up") USUAL(0.0F, 1.0F);
    float decay PARAMETER(parameter_unit_second, 0.0001F, INFINITY, "Time in which a lit piece falls to a third") USUAL(0.05F, 3.0F);
    float speed PARAMETER(parameter_unit_drawing, 0.0001F, INFINITY, "Points a wave crosses a second") USUAL(50.0F, 2000.0F);
    uint32_t facets PARAMETER(parameter_unit_one, 0, 64, "Sides of the ring a wave spreads in, 0 for a round one");
    uint32_t waves PARAMETER(parameter_unit_one, 0, effect_background_most_waves, "effect_background_wave rows after the record, before the rows shading_ornament_build makes");
} effect_background_ornament;

// --- [SCENES]

typedef struct SUBJECT(light) effect_background_studio {
    effect_background_grain grain;
    effect_background_mixing mixing;
    packed_float2 pool PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Share of the bounds the light on the floor sits at") LANES("across", "down") USUAL(0.0F, 1.0F);
    float horizon PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Share of the height at which wall and floor meet") USUAL(0.0F, 1.0F);
    float curve PARAMETER(parameter_unit_one, 0.0001F, INFINITY, "Share of the height over which the sweep turns") USUAL(0.02F, 0.5F);
    float radius PARAMETER(parameter_unit_one, 0.0001F, INFINITY, "Radius of that light as a share of the height") USUAL(0.1F, 1.5F);
    float contact PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth of the shadow under the subject");
    float flattening PARAMETER(parameter_unit_one, 0.0001F, INFINITY, "Width of that shadow by its height") USUAL(1.0F, 8.0F);
    float spread PARAMETER(parameter_unit_one, 0.0001F, INFINITY, "Area of that shadow as a share of the light") USUAL(0.01F, 0.5F);
    float blend PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light in the color of the floor");
} effect_background_studio;

typedef struct SUBJECT(pattern) effect_background_curtains {
    float altitude PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Share of the height at which the first curtain ends") USUAL(0.0F, 1.0F);
    float height PARAMETER(parameter_unit_one, 0.0001F, INFINITY, "Share of the height over which a curtain fades upward") USUAL(0.02F, 0.6F);
    float folds PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Folds across the width") USUAL(0.5F, 12.0F);
    float intensity PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light of the curtains") USUAL(0.0F, 2.0F);
    float phase PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a loop of the motion");
    uint32_t seed;
    packed_float2 hem PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Where the lower edge starts and where it is whole, as shares of the height") LANES("start", "whole") USUAL(0.0F, 1.0F);
    float spacing PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Share of the height between curtains") USUAL(0.0F, 0.3F);
    float noise PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Depth of the folds as a share of the height") USUAL(0.0F, 0.5F);
    float ripple PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Depth of the wave along the lower edge") USUAL(0.0F, 0.1F);
    float ripple_rate PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Those waves across the width") USUAL(0.0F, 6.0F);
    float drift PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "How much faster each curtain folds than the one before it") USUAL(0.0F, 1.0F);
    float flow PARAMETER(parameter_unit_one, 0.0F, INFINITY, "How far the folds change over a loop") USUAL(0.0F, 3.0F);
    float attenuation PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light each curtain loses to those before it") USUAL(0.0F, 2.0F);
    float rays PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Rays in a fold") USUAL(0.0F, 20.0F);
    float ray_depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light the gaps between rays lose");
    uint32_t curtains PARAMETER(parameter_unit_one, 1, effect_background_most_curtains, "Curtains behind each other");
    effect_background_mixing mixing;
    metal_octaves_parameters octaves;
} effect_background_curtains;

typedef struct SUBJECT(pattern) effect_background_bend {
    float depth PARAMETER(parameter_unit_one, 0.0F, INFINITY, "How far the bends shift a fold: shares of the height for the wide ones, radians for the narrow") USUAL(0.0F, 4.0F);
    float rate PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Bends across the height") USUAL(0.5F, 12.0F);
    float drift PARAMETER(parameter_unit_one, 0.0F, INFINITY, "How far they wander over a loop") USUAL(0.0F, 2.0F);
} effect_background_bend;

typedef struct SUBJECT(pattern) effect_background_silk {
    effect_background_grain grain;
    effect_background_mixing mixing;
    uint32_t colors PARAMETER(parameter_unit_one, 1, effect_background_most_colors, "Colors from the trough of a fold to its crest, evenly spaced and as sharp as they are stated");
    packed_float4 lamp PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Direction toward the lamp, and half the angle it covers in radians") LANES("across", "down", "toward", "half angle");
    float scale PARAMETER(parameter_unit_one, 0.0001F, INFINITY, "Radians of folds across the height") USUAL(1.0F, 40.0F);
    float angle PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction the threads run");
    float folds PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Depth of the folds the lamp sees") USUAL(0.0F, 1.0F);
    float sheen PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Upright fibers on the cloth");
    float highlight PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light of the lamp, 0 for a sheet of color alone") USUAL(0.0F, 2.0F);
    float phase PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a loop of the motion");
    uint32_t seed;
    effect_background_bend wide;
    effect_background_bend narrow;
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Perceptual roughness of the cloth");
    float anisotropy PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Stretch of the highlight along the threads, or across them below 0");
    float ambient PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light from all around") USUAL(0.0F, 1.0F);
    float limit PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Most light the highlight adds") USUAL(0.0F, 4.0F);
    float contrast PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the colors the folds run through");
} effect_background_silk;

typedef struct SUBJECT(pattern) effect_background_strands {
    float spread PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Share of the height the strands cover") USUAL(0.0F, 1.0F);
    float amplitude PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Share of the height a strand swings") USUAL(0.0F, 0.5F);
    float width PARAMETER(parameter_unit_one, 0.0001F, INFINITY, "Share of the height of a strand") USUAL(0.0005F, 0.02F);
    float center PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Share of the height the middle strand sits at") USUAL(0.0F, 1.0F);
    float intensity PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light of the strands") USUAL(0.0F, 2.0F);
    float phase PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a loop of the motion");
    uint32_t strands PARAMETER(parameter_unit_one, 1, effect_background_most_strands, "Strands beside each other");
    uint32_t seed;
    float sway PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Swing of the wave that runs along the strands, as a share of the amplitude") USUAL(0.0F, 1.0F);
    float ripple PARAMETER(parameter_unit_radian, 0.0F, INFINITY, "Turn of that wave across the width") USUAL(0.0F, 20.0F);
    float stagger PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn of it between neighboring strands") USUAL(0.0F, 3.2F);
    float core PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light inside a strand") USUAL(0.0F, 2.0F);
    float halo PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light around a strand") USUAL(0.0F, 1.0F);
    float halo_width PARAMETER(parameter_unit_one, 0.0001F, INFINITY, "Reach of that light in widths of a strand") USUAL(1.0F, 20.0F);
    packed_float2 first PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Bends of the first strand across the width, and how far they change over a loop") LANES("bends", "change")
        USUAL(0.0F, 6.0F);
    packed_float2 last PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "The same for the last strand") LANES("bends", "change") USUAL(0.0F, 6.0F);
} effect_background_strands;

typedef struct SUBJECT(pattern) effect_background_ridges {
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of each octave the next one keeps");
    float haze PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Optical depth of the air to the farthest ridge") USUAL(0.0F, 4.0F);
    float frequency PARAMETER(parameter_unit_one, 0.0001F, INFINITY, "Peaks across the width") USUAL(0.5F, 8.0F);
    float sun PARAMETER(parameter_unit_one, 0.0F, INFINITY, "How fast a slope darkens downward, per height") USUAL(0.0F, 2.0F);
    float travel PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Widths the view has moved. It never repeats, so the host does not wrap it");
    uint32_t layers PARAMETER(parameter_unit_one, 1, effect_background_most_ridges, "Ridges behind each other");
    uint32_t seed;
    float horizon PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Share of the height the nearest ridge stands at") USUAL(0.0F, 1.0F);
    float rise PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Share of the height the farthest ridge stands above it") USUAL(0.0F, 0.6F);
    float relief PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Share of the height of a peak") USUAL(0.0F, 0.6F);
    float parallax PARAMETER(parameter_unit_one, 0.0F, INFINITY, "How much slower and finer the farthest ridge is") USUAL(0.0F, 8.0F);
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Darkness at the foot of a slope");
    float crest_width PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Share of the height of the light along a crest") USUAL(0.0F, 0.05F);
    float crest_gain PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light of the sky along a crest") USUAL(0.0F, 1.0F);
    effect_background_mixing mixing;
} effect_background_ridges;

static_assert(sizeof(effect_background_grain) == 20U && sizeof(effect_background_points) == 32U && sizeof(effect_background_wave) == 16U);
static_assert(sizeof(effect_background_ornament) == 164U && sizeof(effect_background_studio) == 60U && sizeof(effect_background_curtains) == 100U);
static_assert(sizeof(effect_background_silk) == 116U && sizeof(effect_background_strands) == 72U && sizeof(effect_background_ridges) == 60U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COLORS]

struct Background_mixing {
    effect_background_mixing space;

    auto entered(const float3 color) const -> float3 {
        switch (space) {
        case effect_background_mixing_oklch:
        case effect_background_mixing_oklab:
            return rgb_to_oklab(color);
        case effect_background_mixing_linear:
            return color;
        case effect_background_mixing_encoded:
            return srgb_encoded(color);
        }
    }

    auto left(const float3 mixed) const -> float3 {
        switch (space) {
        case effect_background_mixing_oklch:
        case effect_background_mixing_oklab:
            return oklab_to_rgb(mixed);
        case effect_background_mixing_linear:
            return mixed;
        case effect_background_mixing_encoded:
            return srgb_decoded(mixed);
        }
    }

    auto operator()(const float4 from, const float4 to, const float amount) const -> float4 {
        const auto straight = [&] {
            const float opacity = metal::mix(from.a, to.a, amount);
            const float3 mixed = metal::mix(from.a * entered(from.rgb), to.a * entered(to.rgb), amount) / metal::max(opacity, FLT_MIN);
            return float4(left(mixed), opacity);
        };
        return space == effect_background_mixing_oklch ? oklch_mix(from, to, amount) : straight();
    }
};

static inline auto grain_draws(const thread effect_background_grain& grain, const Site at, const int use) -> float4 {
    return normal_draws(int4(int2(metal::floor((at.position - at.bounds.xy) / metal::max(grain.size, at.pixel))), use, 0), grain.seed);
}

static inline auto strayed(const thread effect_background_grain& grain, const Site at) -> Site {
    return grain.scatter > 0.0F ? with<&Site::position>(at, at.position + grain.scatter * grain_draws(grain, at, 1).xy) : at;
}

static inline auto grained(const thread effect_background_grain& grain, const Site at, const float4 color) -> float4 {
    const auto drawn = [&] {
        const float4 spread = grain_draws(grain, at, 0);
        const float3 noise = metal::sqrt(1.0F - grain.color) * spread.w + metal::sqrt(grain.color) * spread.xyz;
        return float4(srgb_decoded(metal::max(srgb_encoded(color.rgb) + grain.strength * noise, 0.0F)), color.a);
    };
    return grain.strength > 0.0F ? drawn() : color;
}

static inline auto laid(const Site at, const float4 color) -> Lit_layer { return {at.color.a * premultiply(color), float3(0.0F)}; }

[[gnu::always_inline]] static inline auto drawn(const thread effect_background_points& record, const Site site) -> Lit_layer {
    const Site at = strayed(record.grain, site);

    struct Sum {
        float4 moments;
        float weight;
        float nearest;
    };

    const Background_mixing mixing{record.mixing};
    const device effect_background_point* const points = at.items<effect_background_point>();
    const float2 aspect = at.extent() / at.side();
    const Sum sum = fold(Steps<effect_background_most_points>(record.points), Sum{float4(0.0F), 0.0F, MAXFLOAT}, [&](const uint index, const Sum held) {
        const float distance = metal::length_squared((at.uv() - float2(points[index].position)) * aspect);
        const float nearest = metal::min(held.nearest, distance);
        const float2 kept = metal::exp(-record.falloff * (float2(held.nearest, distance) - nearest));
        const float4 ink = at.ink(index);
        return Sum{held.moments * kept.x + premultiply(float4(mixing.entered(ink.rgb), ink.a), kept.y), held.weight * kept.x + kept.y, nearest};
    });
    const float opacity = sum.moments.w;
    const float4 mixed = opacity > 0.0F ? float4(mixing.left(sum.moments.xyz / opacity), opacity / sum.weight) : float4(0.0F);
    return laid(site, grained(record.grain, site, mixed));
}

// --- [ORNAMENT]

[[gnu::always_inline]] static inline auto drawn(const thread effect_background_ornament& record, const Site at) -> Lit_layer {
    const device effect_background_wave* const waves = at.items<effect_background_wave>();
    const metal::float3x2 frame = transform(record.frame);
    const float2 local = frame * float3(at.position - at.bounds.xy, 1.0F);
    const auto place = Dual_vector<2, 2>::made([&](const int axis) { return Dual<2>(local[axis], metal::max(at.pixel, record.edge) * float2(frame[0][axis], frame[1][axis])); });
    const Ornament_sample found = Ornament::in(waves + record.waves)(record.strap, {.at = place, .part = int2(record.repeats[0], record.repeats[1])});
    const float2 middle = inverted(metal::float2x2(frame[0], frame[1])) * (found.middle - frame[2]);
    const auto lit = [&](const uint index, const float sum) {
        const effect_background_wave wave = waves[index];
        const float2 away = middle - float2(wave.origin);
        const float reach = metal::length(away);
        const auto faceted = [&] {
            const float side = math_tau / float(record.facets);
            const float turned = metal::precise::atan2(away.y, away.x);
            return reach * metal::cos(turned - side * metal::rint(turned / side)) / metal::cos(0.5F * side);
        };
        const float elapsed = wave.elapsed - (record.facets > 2U ? faceted() : reach) / record.speed;
        const auto pulse = [&] {
            const float ramp = record.attack > 0.0F ? metal::smoothstep(0.0F, record.attack, elapsed) : 1.0F;
            return wave.strength * ramp * metal::exp(-metal::max(elapsed - record.attack, 0.0F) / record.decay);
        };
        return elapsed >= 0.0F ? sum + pulse() : sum;
    };
    const float told = record.kinds * found.kind.value + record.spread * found.draw.value;
    const float glow = metal::saturate(record.resting + told + fold(Steps<effect_background_most_waves>(record.waves), 0.0F, lit));
    const float4 ground = metal::mix(at.linear(at.colors[0]), at.linear(at.colors[1]), glow);
    const float4 strap = at.linear(at.colors[2U + (found.strand & 1U)]);
    const float edge = record.lip > 0.0F ? record.lip_light * metal::smoothstep(1.0F - record.lip, 1.0F, metal::abs(found.across)) : 0.0F;
    const float shade = metal::mix(1.0F, metal::saturate(found.height.value), record.strap.contrast) + edge;
    const float4 whole = metal::mix(ground, float4(shade * strap.rgb, strap.a), metal::saturate(found.band.value));
    return {source_over(record.behind * at.linear(at.color), metal::mix(at.color.a, 1.0F, record.behind) * whole), float3(0.0F)};
}

// --- [SCENES]

[[gnu::always_inline]] static inline auto drawn(const thread imaging_density_picture& record, const Site at) -> float4 {
    return at.shown(density_layer(at.linear(at.color), at.texel(), record, Table_texels::of(at.payload, 0), Table_texels::of(at.payload, 1)));
}

static inline auto drawn(const thread effect_background_studio& record, const Site site) -> Lit_layer {
    const Site at = strayed(record.grain, site);
    const float2 uv = at.uv();
    const float2 plane = (uv - float2(record.pool)) * float2(at.extent().x / at.extent().y, 1.0F);
    const float y = uv.y - record.horizon;
    const float sweep = metal::saturate(0.5F + 0.5F * y * metal::rsqrt(y * y + record.curve * record.curve));
    const float pool = metal::exp(-metal::dot(plane, plane) / (record.radius * record.radius));
    const float2 contact(plane.x, record.flattening * plane.y);
    const float shadow = record.contact * metal::exp(-metal::dot(contact, contact) / (record.radius * record.radius * record.spread));
    const float4 fill = Background_mixing{record.mixing}(at.ink(0U), at.ink(1U), metal::mix(sweep, pool, record.blend));
    return laid(site, grained(record.grain, site, float4(fill.rgb * (1.0F - shadow), fill.a)));
}

static inline auto drawn(const thread effect_background_curtains& record, const Site at) -> Lit_layer {
    const float2 uv = at.uv();
    const auto curtain = [&](const uint place, const float4 sum) {
        const float index = float(place);
        const float2 loop = record.flow * (1.0F + index * record.drift) * bearing(math_tau * record.phase);
        const float crest = record.altitude - record.spacing * index + record.ripple * metal::sinpi(2.0F * (record.ripple_rate * uv.x + record.phase)) - uv.y;
        const auto hung = [&] {
            const uint field = branch(record.seed, place);
            const auto sheet = perlin_noise(field, record.octaves)(float3(uv.x * record.folds, loop));
            const float height = crest + record.noise * sheet.value;
            const float edgewise = metal::length(float2(1.0F, record.noise * record.folds * sheet.slope.x));
            const float shade = 1.0F - record.ray_depth * metal::saturate(0.5F + 0.5F * perlin_noise(float3(uv.x * record.folds * record.rays, loop), branch(field, 1U)));
            const float light = edgewise * shade * metal::smoothstep(record.hem.x, record.hem.y, height) * metal::exp(-metal::max(height, 0.0F) / record.height) / (1.0F + record.attenuation * index);
            return height > record.hem.x ? premultiply(Background_mixing{record.mixing}(at.ink(1U), at.ink(2U), metal::saturate(height / record.height)), light) : float4(0.0F);
        };
        return crest > record.hem.x - 4.0F * record.noise ? sum + hung() : sum;
    };
    const float4 light = at.linear(at.colors[0]) + record.intensity * fold(Steps<effect_background_most_curtains>(record.curtains), float4(0.0F), curtain);
    return {at.color.a * float4(light.rgb, metal::saturate(light.a)), float3(0.0F)};
}

[[gnu::always_inline]] static inline auto drawn(const thread effect_background_silk& record, const Site site) -> Lit_layer {
    const Site at = strayed(record.grain, site);
    const auto frame = rotation(record.angle);
    const float2 plane = frame * ((at.uv() - 0.5F) * float2(at.extent().x / at.extent().y, 1.0F));
    const float2 loop = bearing(math_tau * record.phase);
    const auto bent = [&](const effect_background_bend bend, const uint seed) {
        const float4 noise = perlin_noise<float4>(float3(plane * bend.rate, 0.0F) + bend.drift * float3(loop, 0.0F), seed);
        return bend.depth * float3(bend.rate * noise.xy, noise.w);
    };
    const float3 wide = bent(record.wide, record.seed);
    const float3 narrow = bent(record.narrow, branch(record.seed, 1U));
    const float turn = (plane.y + wide.z) * record.scale + narrow.z + math_tau * record.phase;
    const uint last = record.colors - 1U;
    const float place = float(last) * (0.5F + 0.5F * record.contrast * metal::sin(turn));
    const uint low = uint(place);
    const float4 color = Background_mixing{record.mixing}(at.ink(low), at.ink(metal::min(low + 1U, last)), place - float(low));
    const auto glinting = [&] {
        const float2 derivative = (float2(0.0F, 1.0F) + wide.xy) * record.scale + narrow.xy;
        const float2 gradient = (derivative * (record.folds * metal::cos(turn))) * frame;
        const float2 fiber = float2(1.0F, 0.0F) * frame;
        const float3 normal = slope_normal(gradient);
        const auto threads = shading::basis(normal, safe_normalize(float3(fiber, metal::dot(gradient, fiber))));
        const auto woven =
            with<&metal_surface_properties::anisotropy>(dielectric_surface(color.rgb, record.roughness), slope_moment(metal::abs(record.anisotropy), record.anisotropy < 0.0F ? M_PI_2_F : 0.0F));
        const auto silk = shading::Over{shading::fuzz_layer(record.sheen, metal::sqrt(color.rgb), record.roughness, threads), shading::Base{woven, threads}};
        return shading::viewed(silk, {float3(0.0F, 0.0F, 1.0F)}).evaluate(float4(record.lamp).xyz, record.lamp.w).value;
    };
    const float3 glint = record.highlight > 0.0F ? metal::min(record.highlight * glinting(), record.limit) : float3(0.0F);
    return laid(site, grained(record.grain, site, float4(color.rgb * record.ambient + glint, color.a)));
}

static inline auto drawn(const thread effect_background_strands& record, const Site at) -> Lit_layer {
    const float2 uv = at.uv();
    const auto wave = [&](const float2 bends, const uint seed) {
        const float4 noise = perlin_noise<float4>(float3(uv.x * bends.x, bends.y * bearing(math_tau * record.phase)), seed);
        return float2(noise.w, bends.x * noise.x);
    };
    const float2 first = wave(record.first, record.seed);
    const float2 last = wave(record.last, branch(record.seed, 1U));
    const float4 lower = at.linear(at.colors[1]);
    const float4 upper = at.linear(at.colors[2]);
    const float pixel = at.pixel / at.extent().y;
    const float4 strands = fold(Steps<effect_background_most_strands>(record.strands), float4(0.0F), [&](const uint index, const float4 glow) {
        const float order = (float(index) + 0.5F) / float(record.strands);
        const float turn = record.ripple * uv.x - math_tau * record.phase + float(index) * record.stagger;
        const float2 path = metal::mix(first, last, order) + record.sway * float2(metal::sin(turn), record.ripple * metal::cos(turn));
        const float rise = uv.y - (record.center + (order - 0.5F) * record.spread + record.amplitude * path.x);
        const float distance = metal::abs(rise) / metal::length(float2(1.0F, record.amplitude * path.y * at.extent().y / at.extent().x));
        const float light = record.core * outline_coverage(distance, record.width, pixel) + record.halo * metal::exp(-distance / (record.halo_width * record.width));
        return glow + light * metal::mix(lower, upper, order);
    });
    const float4 light = at.linear(at.colors[0]) + strands * record.intensity;
    return {at.color.a * float4(light.rgb, metal::saturate(light.a)), float3(0.0F)};
}

[[gnu::always_inline]] static inline auto drawn(const thread effect_background_ridges& record, const Site at) -> Lit_layer {
    const float2 uv = at.uv();
    const float4 sky = at.ink(0U);
    const float4 ground = at.ink(1U);
    const float band = at.pixel / at.extent().y;
    const auto range = [&](const uint behind, const float4 gathered) {
        const uint index = record.layers - behind - 1U;
        const float depth = float(behind) / float(record.layers);
        const float rate = 1.0F + record.parallax * depth;
        const float2 place((uv.x * rate + record.travel / rate) * record.frequency, float(index));
        const float height =
            perlin_noise(branch(record.seed, index))
                .octaves(Octaves<metal_fractal_code_ridged_multifractal>{.spectrum = {.detail = 2.0F, .roughness = record.roughness, .lacunarity = 2.0F}, .offset = 1.0F, .gain = 1.0F})(place)
                .value;
        const float ridge = record.horizon - depth * record.rise - record.relief * height;
        const float coverage = shape_coverage(ridge - uv.y, band);
        const auto rock = [&] {
            const float below = metal::max(uv.y - ridge, 0.0F);
            const float crest = record.crest_gain / rate * metal::exp(-below / metal::max(record.crest_width / rate, 2.0F * band));
            const float4 lit_rock = ground * float4(float3(1.0F - record.shade * metal::saturate(below * record.sun)), 1.0F) + float4(sky.rgb * crest, 0.0F);
            return Background_mixing{record.mixing}(lit_rock, sky, -expm1(-depth * record.haze));
        };
        return source_over(coverage > 0.0F ? premultiply(rock(), coverage) : float4(0.0F), gathered);
    };
    const float4 terrain = fold(Steps<effect_background_most_ridges>(record.layers), float4(0.0F), range, [](const float4 gathered) { return gathered.a < 1.0F; });
    return {at.color.a * source_over(premultiply(sky), terrain), float3(0.0F)};
}

#endif
