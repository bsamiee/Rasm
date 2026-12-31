#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/effects/transitions/scene.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/primitives.h"

#include "regions.h"

#ifdef __METAL_VERSION__
#include "graphics/effects/effect.h"
#include "graphics/effects/transitions/wipe.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [LEGIBILITY]

typedef enum __attribute__((enum_extensibility(closed))) effect_scrim_measure : uint32_t {
    effect_scrim_measure_content MEANING("The layer itself, softened by the spread"),
    effect_scrim_measure_picture MEANING("The picture beside the layer, its luminance now in red and earlier in green"),
    effect_scrim_measure_level MEANING("One luminance for the whole layer")
} effect_scrim_measure;

typedef struct SUBJECT(form) effect_scrim {
    packed_float3 tint COLOR("Color of the scrim in linear Rec.709");
    float bound MEANING("Luminance the scrim holds the content under where its color is darker than that, and over where it is lighter");
    packed_float2 opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Least and greatest opacity of the scrim");
    float knee PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way from the bound to the color of the scrim over which it comes in") USUAL(0.0F, 0.5F);
    float detail PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How much of the light and shade within the content stays under the scrim, for a little more of it");
    float softening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the content under the scrim that gives way to its softened form");
    float spread PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Standard deviation of the content that counts as what lies behind a letter") USUAL(2.0F, 24.0F);
    float level PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Luminance measured elsewhere") USUAL(0.0F, 1.0F);
    float history PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the earlier luminance in the picture that keeps a scrim up after its cause has gone");
    effect_scrim_measure measure;
    float feather PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points past its outline over which the scrim fades") USUAL(0.0F, 64.0F);
    effect_layer_shape shape;
} effect_scrim;

// --- [MAGNIFICATION]

enum { effect_loupe_most_lenses = 16 };

typedef struct SUBJECT(form) effect_loupe {
    simd_float4 grid MEANING("Color of the lines between pixels, its opacity in the last lane");
    simd_float4 mark MEANING("Color of the frame around the marked pixel");
    simd_float4 backing MEANING("Color behind what a loupe shows, seen past the edge of the layer and through its clear parts");
    packed_float2 onset MEANING("Zoom at which a smooth picture starts to turn into squares with lines between them, and at which it has");
    float line PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Width of those lines") USUAL(0.5F, 2.0F);
    uint32_t lenses PARAMETER(parameter_unit_one, 0U, effect_loupe_most_lenses, "effect_loupe_lens rows after the record, each over the ones before it. The regions of all follow them");
    uint32_t pictured PARAMETER(parameter_unit_one, 0U, 1U, "1 to read the picture beside the layer, a finer one of the same content, in place of the layer");
    uint32_t reserved[3];
} effect_loupe;

typedef struct SUBJECT(form) effect_loupe_lens {
    packed_float2 center MEANING("Point of the layer the loupe looks at");
    packed_float2 anchor MEANING("Point of the layer it shows there");
    packed_float2 marked MEANING("Pixels from the one looked at to the marked one");
    float zoom PARAMETER(parameter_unit_one, 1.0F, INFINITY, "Times the content grows") USUAL(1.0F, 32.0F);
    float bezel PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points within its outline over which the content comes back to its own place and size, as through a ground lens") USUAL(0.0F, 32.0F);
    effect_layer_shape shape;
    uint32_t first_region MEANING("First of the effect_layer_region rows that draw it");
} effect_loupe_lens;

// --- [LEVELS]

typedef struct effect_level_surface {
    packed_float2 down MEANING("Unit direction the liquid falls, right and down");
    float height MEANING("Points along it from the corner of the layer to the surface at rest");
    float top MEANING("Points along it to the highest place that holds liquid");
    float foot MEANING("Points along it to the lowest place that holds liquid");
    packed_float2 ends MEANING("Points to its left, looking down, at which the surface meets the walls");
} effect_level_surface;

typedef struct SUBJECT(form) effect_level {
    simd_float4 rim MEANING("Color of the line along the surface");
    effect_level_surface surface;
    packed_float2 lengths PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points from crest to crest of the two waves");
    packed_float2 phase PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Turns by which each has moved on");
    packed_float2 back_phase PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Turns by which each has moved on behind");
    packed_float2 back PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height and opacity of the surface behind, as shares of the one in front");
    float amplitude PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Height of the waves, held under half the depth and half the room above") USUAL(0.0F, 12.0F);
    float meniscus PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points the liquid climbs a wall") USUAL(0.0F, 8.0F);
    float noise PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Turns by which noise shifts the waves");
    float crest PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the rim's light that enters the liquid under a crest");
    float width PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Width of the rim") USUAL(0.5F, 4.0F);
    uint32_t colors MEANING("Colors from the surface to the foot, evenly spaced");
    effect_layer_shape shape;
    uint32_t seed;
    uint32_t reserved[3];
} effect_level;

// --- [PROGRESS]

typedef struct SUBJECT(form) effect_front {
    effect_transition_wipe wipe MEANING("When the front passes each place, as in a transition between pictures, with lengths in shares of the short side");
    simd_float4 fill MEANING("Color of what the front has passed");
    simd_float4 crest MEANING("Color of the front and of the grid");
    simd_float4 tint MEANING("Color a region of the picture takes in the wake, each by a share of its own");
    float progress PARAMETER(parameter_unit_one, -1.0F, 2.0F, "Place of the front on that wipe, a little beyond 0 and 1 where a wide crest comes in and leaves. 2 has passed every place")
        USUAL(0.0F, 1.0F);
    float width PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points from the middle of the crest to its rim") USUAL(0.5F, 48.0F);
    float feather PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that width over which the crest fades");
    float base PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light of the crest where the picture has no edge");
    packed_float2 glow PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Points the light of the crest reaches into the fill, and its share") LANES("reach", "share");
    float wake PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points over which the grid and the tints fade to 1/e behind the front, 0 for none") USUAL(20.0F, 200.0F);
    float grid PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points between the lines of the grid, 0 for none") USUAL(8.0F, 48.0F);
    float guides PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Opacity of the grid");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the whole mark that shows");
    uint32_t pictured PARAMETER(parameter_unit_one, 0U, 1U, "1 where a picture holds the edges of the content in red and the number of its regions in green");
    uint32_t seed SEED("Draw of every random choice of the wipe");
    effect_layer_shape shape;
    uint32_t reserved;
} effect_front;

// --- [ATTENTION]

typedef struct SUBJECT(light) effect_spotlight {
    simd_float4 dim MEANING("Color laid over what lies outside");
    simd_float4 rim MEANING("Color of the light just past the outline");
    float feather PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points past the outline over which the outside comes in") USUAL(0.0F, 48.0F);
    float falloff PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Power by which light falls over the feather and the rim, 1 for a smooth step") USUAL(0.5F, 3.0F);
    float width PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Width of the rim") USUAL(0.0F, 32.0F);
    float muting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its color the outside loses");
    float softening PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Standard deviation by which the outside is softened") USUAL(0.0F, 16.0F);
    effect_layer_shape shape;
} effect_spotlight;

// --- [ACTIVITY]

typedef struct SUBJECT(light) effect_orb {
    simd_float4 color;
    simd_float4 ribbon MEANING("Color of the light where two sheets cross");
    packed_float3 bands MEANING("Loudness of low, middle and high tones, which light the core, the middle and the shell");
    float level MEANING("Loudness of all of it");
    packed_float2 opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Opacity of clear and of dense fluid");
    float agitation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which it turns and folds faster");
    float phase PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a loop of the motion");
    float rim PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points the layer leaves around the orb, in which its light fades") USUAL(4.0F, 32.0F);
    float frequency PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Folds of the fluid across a radius") USUAL(1.0F, 4.0F);
    float turbulence PARAMETER(parameter_unit_one, 0.0F, 16.0F, "How far the sheets fold") USUAL(0.5F, 2.0F);
    float emission PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Factor on the light of the fluid") USUAL(0.5F, 4.0F);
    float ribbon_gain PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Factor on the light of the ribbons") USUAL(0.0F, 4.0F);
    float halo_gain PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Factor on the light around the orb") USUAL(0.0F, 4.0F);
    float resting PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light without sound") USUAL(0.1F, 1.0F);
    float haze PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light between the sheets") USUAL(0.0F, 0.5F);
    float sheet PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Thickness of a luminous sheet in the units of the noise") USUAL(0.05F, 0.5F);
    float swirl PARAMETER(parameter_unit_radian, -64.0F, 64.0F, "Turn of the core ahead of the skin") USUAL(-3.0F, 3.0F);
    float depth PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Optical depth of one radius of fluid") USUAL(0.5F, 4.0F);
    uint32_t seed;
} effect_orb;

static_assert(sizeof(effect_scrim) == 68U && alignof(effect_scrim) == 4U);
static_assert(sizeof(effect_loupe) == 80U && alignof(effect_loupe) == 16U);
static_assert(sizeof(effect_loupe_lens) == 48U && alignof(effect_loupe_lens) == 4U);
static_assert(sizeof(effect_level_surface) == 28U && alignof(effect_level_surface) == 4U);
static_assert(sizeof(effect_level) == 128U && alignof(effect_level) == 16U);
static_assert(sizeof(effect_front) == 240U && alignof(effect_front) == 16U && __builtin_offsetof(effect_front, progress) == 176U);
static_assert(sizeof(effect_orb) == 112U && alignof(effect_orb) == 16U && __builtin_offsetof(effect_orb, rim) == 64U);
static_assert(sizeof(effect_spotlight) == 64U && alignof(effect_spotlight) == 16U);
static_assert(__builtin_offsetof(effect_scrim, softening) == 32U && __builtin_offsetof(effect_scrim, shape) == 56U);
static_assert(__builtin_offsetof(effect_loupe, onset) == 48U && __builtin_offsetof(effect_loupe_lens, zoom) == 24U);
static_assert(__builtin_offsetof(effect_level, lengths) == 44U && __builtin_offsetof(effect_level, colors) == 96U);

// --- [VALUES] --------------------------------------------------------------------------

enum { effect_orb_steps = 12 };

PRESET(effect_orb, voice) = {
    .opacity = {0.68F, 0.96F},
    .frequency = 2.0F,
    .turbulence = 1.0F,
    .emission = 1.0F,
    .ribbon_gain = 1.0F,
    .halo_gain = 1.0F,
    .resting = 0.35F,
    .haze = 0.2F,
    .sheet = 0.18F,
    .swirl = 1.4F,
    .depth = 1.6F,
    .seed = 71U
};

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Luminance to hold the content under for light text that is partly clear, from the last such luminance found") static inline float effect_scrim_under(
    const float ink, const float opacity, const float ratio, const float behind) {
    const float flare = 0.05F;
    const float blended = shading_srgb_decoded(opacity * shading_srgb_encoded(ink) + (1.0F - opacity) * shading_srgb_encoded(behind));
    return __builtin_fmaxf((blended + flare) / ratio - flare, 0.001F);
}

MEANING("Black or white, whichever stands farther from text of this color") static inline packed_float3 effect_scrim_pole(const simd_float4 text) {
    const float flare = 0.05F;
    const packed_float3 color = {text.x, text.y, text.z};
    const float lit = shading_luminance(color) + flare;
    const float pole = lit * lit >= flare * (1.0F + flare) ? 0.0F : 1.0F;
    const packed_float3 found = {pole, pole, pole};
    return found;
}

MEANING("The scrim with the luminance it has to hold for text of this color to keep a WCAG 2 contrast ratio over it. A clear part of the text counts with what lies behind it, blended as a display "
        "does. "
        "Its own color is deepened or paled, hue kept, as far as that ratio asks") static inline effect_scrim
effect_scrim_legible(const effect_scrim style, const simd_float4 text, const float ratio) {
    const float flare = 0.05F;
    const float palest_bound = 0.999F;
    const float wanted = __builtin_fmaxf(ratio, 1.0F);
    const packed_float3 color = {text.x, text.y, text.z};
    const float ink = __builtin_fmaxf(shading_luminance(color), 0.0F);
    const float drawn = shading_luminance(style.tint);
    const float first = effect_scrim_under(ink, text.w, wanted, effect_scrim_under(ink, text.w, wanted, 0.0F));
    const float under = effect_scrim_under(ink, text.w, wanted, effect_scrim_under(ink, text.w, wanted, first));
    const float seen = 1.0F - wanted * (1.0F - text.w);
    const float over = seen > 0.0F ? __builtin_fminf((wanted * (text.w * ink + flare) - flare) / seen, palest_bound) : palest_bound;
    const float deepest = 0.5F * under;
    const float palest = 0.5F * (1.0F + over);
    const float kept = drawn <= ink ? (drawn > deepest ? deepest / drawn : 1.0F) : (drawn < palest ? (1.0F - palest) / (1.0F - drawn) : 1.0F);
    const float added = drawn <= ink ? 0.0F : 1.0F - kept;
    effect_scrim scrim = style;
    scrim.bound = drawn <= ink ? under : over;
    scrim.tint.x = kept * style.tint.x + added;
    scrim.tint.y = kept * style.tint.y + added;
    scrim.tint.z = kept * style.tint.z + added;
    return scrim;
}

#endif

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto overlaid(const Site at, const float4 overlay) -> float4 { return at.shown(source_over(at.linear(at.color), overlay)); }

// --- [LEGIBILITY]

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const thread effect_scrim& record, const Layer_site<Layer> at) -> float4 {
    const Site site = at.site;
    const Layer_mark mark = Layer_mark::of(site, record.shape);
    const bool feathered = record.feather > 0.0F && record.shape.source != effect_layer_outline_source_alpha;
    const float cover = feathered ? 1.0F - metal::smoothstep(0.0F, record.feather, mark.contour.distance) : mark.cover;
    const auto veiled = [&] {
        const float4 content = site.linear(site.color);
        const float4 soft = record.spread > 0.0F && (record.measure == effect_scrim_measure_content || record.softening > 0.0F) ? at.soft(site.position, metal::float2x2(record.spread)) : content;
        const float4 base = metal::mix(content, soft, record.softening * cover);
        const float pole = luminance(float3(record.tint));
        const float side = pole < record.bound ? 1.0F : -1.0F;
        const auto measured_around = [&] {
            const auto pictured = [&] {
                const float2 stored = site.image.sample(site.uv()).rg;
                return side * metal::max(side * stored.x, side * metal::mix(stored.x, stored.y, record.history));
            };
            switch (record.measure) {
            case effect_scrim_measure_content:
                return luminance(soft);
            case effect_scrim_measure_picture:
                return pictured();
            case effect_scrim_measure_level:
                return record.level;
            }
        };
        const float around = metal::max(measured_around(), 0.0F);
        const float own = metal::mix(around, metal::max(luminance(base), 0.0F), metal::saturate(base.a));
        const float measured = smooth_maximum(side * own, side * around, record.detail * around);
        const float held = smooth_minimum(measured, side * record.bound, record.knee * metal::abs(record.bound - pole));
        const float opacity = cover * metal::clamp(safe_div(measured - held, measured - side * pole), record.opacity[0], record.opacity[1]);
        return opacity > 0.0F || record.softening > 0.0F ? site.shown(source_over(base, premultiply(float4(float3(record.tint), 1.0F), opacity))) : site.color;
    };
    return cover > 0.0F ? veiled() : site.color;
}

// --- [MAGNIFICATION]

template <typename Tap>
[[gnu::always_inline]] static inline auto sharp_cubic(const Tap tap, const float2 grid) -> float4 {
    const float2 whole = metal::floor(grid - 0.5F) + 0.5F;
    const float2 t = grid - whole;
    const float2 before = t * (t * (1.0F - 0.5F * t) - 0.5F);
    const float2 after = 0.5F * t * t * (t - 1.0F);
    const float2 middle = 1.0F - before - after;
    const float2 at = whole + t * (0.5F + t * (2.0F - 1.5F * t)) / middle;
    const float4 center = tap(at);
    const metal::float4x4 beside(tap(float2(whole.x - 1.0F, at.y)), tap(float2(whole.x + 2.0F, at.y)), tap(float2(at.x, whole.y - 1.0F)), tap(float2(at.x, whole.y + 2.0F)));
    const float4 weights = float4(before.x, after.x, before.y, after.y) * middle.yyxx;
    const float kept = middle.x * middle.y;
    const float4 low = metal::min(center, metal::min(metal::min(beside[0], beside[1]), metal::min(beside[2], beside[3])));
    const float4 high = metal::max(center, metal::max(metal::max(beside[0], beside[1]), metal::max(beside[2], beside[3])));
    return metal::clamp((kept * center + beside * weights) / (kept + metal::dot(weights, float4(1.0F))), low, high);
}

template <typename Layer>
[[gnu::always_inline]] static inline auto magnified(const thread effect_loupe& record, const thread effect_loupe_lens& lens, const Shape_contour outline, const Layer_site<Layer> at) -> float4 {
    const Site site = at.site;
    const float2 local = site.local();
    const float2 texel = record.pictured != 0U ? site.extent() / metal::max(site.image.size(), 1.0F) : site.pitch;
    const auto pictured = [&](const float2 place) {
        const float2 within = metal::saturate(0.5F + metal::min(place, site.bounds.zw - place) / texel);
        return within.x * within.y * site.image.sample(place / site.extent());
    };
    const auto tap = [&](const float2 grid) { return record.pictured != 0U ? pictured(grid * texel) : at.sample(site.bounds.xy + grid * texel); };
    const float shrunk = 1.0F / lens.zoom;
    const float2 moved = float2(lens.center) + (local - float2(lens.anchor)) * shrunk - local;
    const float depth = metal::saturate(safe_div(-outline.distance, lens.bezel, 1.0F));
    const float share = depth * depth * (3.0F - 2.0F * depth);
    const float2 bend = safe_div(6.0F * depth * (depth - 1.0F), lens.bezel) * outline.slope;
    const float scale = metal::mix(1.0F, shrunk, share);
    const float2 aside = float2(scale, 0.0F) + moved.x * bend;
    const float2 below = float2(0.0F, scale) + moved.y * bend;
    const float2 rates = metal::max(float2(metal::length(aside), metal::length(below)), FLT_EPSILON);
    const float2 widths(metal::length(aside * site.pitch), metal::length(below * site.pitch));
    const float2 footprint = metal::max(widths / texel, FLT_EPSILON);
    const float2 grid = (local + share * moved) / texel;
    const float2 seam = metal::rint(grid);
    const float squared = smootherstep(record.onset[0], record.onset[1], lens.zoom);
    const auto squares = [&] { return tap(seam + metal::clamp((grid - seam) / metal::min(footprint, 1.0F), -0.5F, 0.5F)); };
    const auto smooth = [&] { return sharp_cubic(tap, grid); };
    const float4 seen = squared >= 1.0F ? squares() : squared > 0.0F ? metal::mix(smooth(), squares(), squared) : smooth();
    const auto ruled = [&] {
        const float2 spans = texel / rates;
        const float2 pixel = widths / rates;
        const float2 apart = metal::abs(grid - seam) * spans;
        const float2 cell = metal::floor(float2(lens.center) / texel) + float2(lens.marked) + 0.5F;
        const float2 from = (metal::abs(grid - cell) - 0.5F) * spans;
        const float line = outline_coverage(metal::min(apart.x, apart.y), record.line, apart.x < apart.y ? pixel.x : pixel.y);
        const float frame = outline_coverage(metal::max(from.x, from.y), 2.0F * record.line, from.x > from.y ? pixel.x : pixel.y);
        return squared * source_over(premultiply(record.grid, line), premultiply(record.mark, frame));
    };
    const float4 content = source_over(premultiply(record.backing), site.linear(seen));
    return squared > 0.0F ? source_over(content, ruled()) : content;
}

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const thread effect_loupe& record, const Layer_site<Layer> at) -> float4 {
    struct Shown {
        float4 light;
        float open;
    };

    const Site site = at.site;
    const auto lenses = site.items<effect_loupe_lens>();
    const device auto* const regions = site.items<effect_layer_region, effect_loupe_lens>(record.lenses).first;
    const auto over = [&](const uint index, const Shown held) {
        const effect_loupe_lens lens = lenses[record.lenses - 1U - index];
        const Layer_mark mark = Layer_mark::of(site, lens.shape, regions + lens.first_region);
        const float cover = held.open * mark.cover;
        return cover > 0.0F ? Shown{held.light + cover * magnified(record, lens, mark.contour, at), held.open - cover} : held;
    };
    const Shown shown = fold(Steps<effect_loupe_most_lenses>(record.lenses), Shown{float4(0.0F), 1.0F}, over, [](const Shown held) { return held.open > 0.0F; });
    return shown.open < 1.0F ? site.shown(shown.light + shown.open * site.linear(site.color)) : site.color;
}

// --- [LEVELS]

[[gnu::always_inline]] static inline auto drawn(const thread effect_level& record, const Site at) -> float4 {
    const effect_level_surface surface = record.surface;
    const float2 local = at.local();
    const float2 down(surface.down);
    const float2 sideways(down.y, -down.x);
    const float fallen = metal::dot(local, down);
    const float below = surface.foot - surface.height;
    const Layer_mark mark = Layer_mark::of(at, record.shape);
    const float inside = below > 0.0F ? mark.cover : 0.0F;
    const auto body = [&](const float depth) { return at.blended(0U, record.colors, depth); };
    const auto moving = [&] {
        const float2 lengths(record.lengths);
        const float span = metal::max(surface.ends[1] - surface.ends[0], at.pixel());
        const float across = metal::dot(local, sideways) - surface.ends[0];
        const float room = metal::min(surface.height - surface.top, below);
        const float amplitude = metal::min(record.amplitude, 0.5F * room);
        const float meniscus = metal::min(record.meniscus, room);
        const auto climbing = [&]() __attribute__((always_inline)) {
            return meniscus * (metal::exp(metal::min(mark.contour.distance, 0.0F) / meniscus) * metal::abs(metal::dot(safe_normalize(mark.contour.slope), sideways)) - 2.0F * meniscus / span);
        };
        const float climbed = meniscus > 0.0F && mark.contour.distance < INFINITY ? climbing() : 0.0F;
        const auto stirred = [&] { return record.noise * perlin_noise(float3(across / metal::max(lengths.x, lengths.y), bearing(math_tau * record.phase[0])), record.seed); };
        const float sum = lengths.x + lengths.y;
        const float shift = record.noise > 0.0F && amplitude > 0.0F && sum > 0.0F ? stirred() : 0.0F;
        const auto above = [&](const float2 long_and_short, const float2 phase, const float height) {
            const float2 weight = long_and_short / metal::max(sum, FLT_MIN);
            const float2 pitch = metal::select(float2(span), long_and_short, long_and_short > 0.0F);
            const float2 turn = 2.0F * (across / pitch + phase + shift);
            const float2 mean = (metal::cospi(2.0F * phase) - metal::cospi(2.0F * (span / pitch + phase))) * pitch / (math_tau * span);
            const float2 waves = height * float2(metal::dot(metal::sinpi(turn) - mean, weight), metal::dot(metal::cospi(turn) * (math_tau / pitch), weight));
            return (surface.height - waves.x - climbed - fallen) * metal::rsqrt(1.0F + waves.y * waves.y);
        };
        const float near = above(lengths, float2(record.phase), amplitude);
        const float far = above(lengths.yx, float2(record.back_phase), record.back[0] * amplitude);
        const float4 color = body((fallen - surface.height) / below);
        const float glow = record.crest * record.rim.a * metal::exp(metal::min(near, 0.0F) / metal::max(amplitude + meniscus, at.pixel()));
        const float4 lit = float4(color.rgb + color.a * glow * record.rim.rgb, color.a) * shape_coverage(near, at.pixel());
        const float4 behind = body(0.0F) * (record.back[1] * shape_coverage(far, at.pixel()));
        return source_over(source_over(behind, lit), premultiply(record.rim, outline_coverage(near, record.width, at.pixel())));
    };
    const auto filled = [&] { return surface.height > surface.top ? moving() : body((fallen - surface.top) / below); };
    return inside > 0.0F ? overlaid(at, inside * filled()) : at.color;
}

// --- [PROGRESS]

[[gnu::always_inline]] static inline auto drawn(const thread effect_front& record, const Site at) -> float4 {
    struct Pictures {
        Site at;

        auto first(const float2) const -> float4 { return at.linear(at.color); }

        auto guided(const float2 uv, const bool smooth) const -> float4 {
            const auto nearest = [&] { return at.image.read(uint2(metal::min(uv * at.image.size(), at.image.size() - 1.0F))); };
            return !at.image.held() ? float4(0.0F) : smooth ? at.image.sample(uv) : nearest();
        }
    };

    const float inside = record.opacity * Layer_mark::of(at, record.shape).cover;
    const auto travelled = [&] {
        constexpr float whole = 1.0F / float(HALF_EPSILON);
        const Pictures pictures{at};
        const Transition_location place{.uv = at.uv(), .extent = at.extent(), .pixel = at.pitch};
        const auto field = Wipe_field<Pictures>::of(record.wipe, record.seed, place, pictures);
        const auto arrival = [&](const float2 beside) { return field(place.beside(beside)); };
        const float apart = record.progress - arrival(float2(0.0F));
        const float steepness = metal::length(central_difference(arrival, float2(0.0F), 0.5F) / at.pitch);
        return record.progress >= 2.0F ? whole : safe_div(apart, steepness, metal::copysign(whole, apart));
    };
    const auto marked = [&] {
        const float passed = travelled();
        const float inner = metal::min(record.width * (1.0F - record.feather), record.width - 0.5F * at.pixel());
        const float crest = metal::saturate(2.0F * record.width / at.pixel()) * (1.0F - metal::smoothstep(inner, metal::max(record.width, inner + at.pixel()), metal::abs(passed)));
        const float edge = record.pictured != 0U && crest > 0.0F ? at.image.sample(at.uv()).r : 0.0F;
        const float glow = record.glow[0] > 0.0F ? record.glow[1] * record.crest.a * metal::exp(-metal::max(passed, 0.0F) / record.glow[0]) : 0.0F;
        const float left = passed > 0.0F && record.wake > 0.0F ? metal::exp(-passed / record.wake) * metal::smoothstep(0.0F, metal::max(record.width, at.pixel()), passed) : 0.0F;
        const auto wake = [&] {
            const auto keyed = [&] {
                const uint2 texel = uint2(metal::clamp(at.uv() * at.image.size(), 0.0F, metal::max(at.image.size() - 1.0F, 0.0F)));
                const uint key = as_type<uint>(at.image.read(texel).g);
                return key != 0U ? unit_draws(key).x : 0.0F;
            };
            const auto ruled = [&] {
                const float2 local = at.local();
                const float2 apart = metal::abs(local - record.grid * metal::rint(local / record.grid));
                return record.guides * outline_coverage(metal::min(apart.x, apart.y), at.pixel(), at.pixel());
            };
            return left * source_over(premultiply(record.tint, record.pictured != 0U ? keyed() : 0.0F), premultiply(record.crest, record.grid > 0.0F ? ruled() : 0.0F));
        };
        const float4 body = premultiply(float4(record.fill.rgb + glow * record.crest.rgb, record.fill.a), shape_coverage(-passed, at.pixel()));
        return source_over(source_over(body, left > 0.0F ? wake() : float4(0.0F)), premultiply(record.crest, metal::saturate(crest * (record.base + edge))));
    };
    return inside > 0.0F ? overlaid(at, inside * marked()) : at.color;
}

// --- [ATTENTION]

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const thread effect_spotlight& record, const Layer_site<Layer> at) -> float4 {
    const Site site = at.site;
    const float distance = Layer_mark::of(site, record.shape).contour.distance;
    const bool measured = record.shape.source != effect_layer_outline_source_alpha;
    const auto falling = [&](const float share) {
        const float left = 1.0F - metal::smoothstep(0.0F, 1.0F, share);
        return left > 0.0F ? metal::powr(left, record.falloff) : 0.0F;
    };
    const float outside = 1.0F - (measured ? falling(distance / metal::max(record.feather, site.pixel())) : site.color.a);
    const float lit = measured && record.width > 0.0F && distance > 0.0F ? falling(distance / record.width) : 0.0F;
    const auto shaded = [&] {
        const float4 content = record.softening > 0.0F ? at.soft(site.position, metal::float2x2(outside * record.softening)) : site.linear(site.color);
        const float4 muted(metal::mix(content.rgb, float3(luminance(content.rgb)), outside * record.muting), content.a);
        return site.shown(source_over(source_over(muted, premultiply(record.dim, outside)), premultiply(record.rim, lit)));
    };
    return outside > 0.0F || lit > 0.0F ? shaded() : site.color;
}

// --- [ACTIVITY]

[[gnu::always_inline]] static inline auto drawn(const thread effect_orb& record, const Site at) -> float4 {
    const float radius = metal::max(at.pixel(), 0.5F * at.side() - record.rim);
    const float2 place = at.centered() / radius;
    const float distance = (metal::length(place) - 1.0F) * radius;
    const float coverage = shape_coverage(distance, at.pixel());
    const float halo = record.color.a * record.halo_gain * (record.resting + record.level) * (1.0F - coverage) * blurred_coverage(metal::max(distance, 0.0F), metal::max(record.rim, at.pixel()));
    const auto body = [&] {
        const float facing = metal::sqrt(metal::max(1.0F - metal::length_squared(place), 0.0F));
        const float step = 2.0F * facing / float(effect_orb_steps);
        const float kept = metal::exp(-record.depth * step);
        const float2 loop = bearing(math_tau * record.phase);
        const float offset = at.draw();
        const auto glowing = [&](const float3 inside) {
            const float reached = metal::length(inside);
            const float2 around = rotation(record.swirl * (1.0F + record.agitation) * (1.0F - reached) + loop.y) * inside.xz;
            const float3 spun = record.frequency * (1.0F + record.agitation) * float3(around.x, inside.y, around.y);
            const float3 drift(0.0F, loop);
            const float2 waves(perlin_noise(spun + drift, record.seed), perlin_noise(spun.yzx - drift, branch(record.seed, 1U)));
            const float2 across = waves * safe_div(record.turbulence, record.sheet);
            const float2 sheets = record.sheet > 0.0F ? metal::exp(-across * across) : float2(0.0F);
            const float3 shells = metal::saturate(1.0F - metal::abs(2.0F * reached - float3(0.0F, 1.0F, 2.0F)));
            const float energy = record.resting + record.level + metal::dot(float3(record.bands), shells);
            const float3 ribbons = record.ribbon.rgb * (record.ribbon.a * record.ribbon_gain * sheets.x * sheets.y);
            return record.haze * record.color.rgb + energy * (0.5F * (sheets.x + sheets.y) * record.color.rgb + ribbons);
        };
        const float4 marched = fold(Steps<uint(effect_orb_steps)>(), float4(0.0F, 0.0F, 0.0F, 1.0F), [&](const uint index, const float4 held) {
            return float4(held.rgb + held.a * (1.0F - kept) * glowing(float3(place, facing - step * (float(index) + offset))), held.a * kept);
        });
        return coverage * record.color.a * float4(record.emission * marched.rgb, metal::mix(record.opacity[1], record.opacity[0], marched.a));
    };
    const auto lit = [&] { return at.shown(Lit_layer{source_over(at.linear(at.color), coverage > 0.0F ? body() : float4(0.0F)), halo * record.color.rgb}); };
    return coverage > 0.0F || halo > float(HALF_EPSILON) ? lit() : at.color;
}

#endif
