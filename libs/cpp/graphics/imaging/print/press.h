#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "variation.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "inks.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Ink_wash {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet one wash of thin ink reaches, 0 for a full film");
    float size PARAMETER(parameter_unit_meter, 1.0e-4F, 1.0F, "Width of a pool");
    uint32_t layers PARAMETER(parameter_unit_one, 1.0F, 6.0F, "Washes laid one over another");
    float pooling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the film inside a pool");
    float tide PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Film pigment leaves where a pool dries, as a share of its thickness");
    float tide_width PARAMETER(parameter_unit_meter, 1.0e-5F, 0.05F, "Width of that line");
} Ink_wash;

typedef struct Ink_splatter {
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean distance between the largest drops, 0 for none");
    float size PARAMETER(parameter_unit_meter, 1.0e-5F, 0.1F, "Width of the largest drops");
    uint32_t halvings PARAMETER(parameter_unit_one, 0.0F, 7.0F, "Times the size halves and the number of drops doubles");
} Ink_splatter;

typedef struct Feed_roller {
    float lift PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the wet film of earlier plates the roller lifts at each later pass and lays down one turn on, 0 for none");
    float place PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Middle of its track across the sheet");
    float width PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of its track");
    float circumference PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length of sheet one turn covers");
} Feed_roller;

typedef struct Print_press {
    float film PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Thickness of the dry film of a solid, 0 for a die that carries no ink") USUAL(5.0e-7F, 3.0e-5F);
    float depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a tone the depth of the film carries in place of its area, 0 for dots of one film and near 1 for photogravure");
    float roughness PARAMETER(parameter_unit_one, 0.02F, 1.0F, "Roughness of the dry film, low for gloss");
    float spread PARAMETER(parameter_unit_meter, -0.0002F, 0.001F, "Creep of ink past the plate's edge, the cause of dot gain") USUAL(0.0F, 4.0e-5F);
    float raggedness PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Standard deviation of an edge along the fibers it meets");
    float rim PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Distance inside an edge where squeezed ink gathers");
    float rim_gain PARAMETER(parameter_unit_one, -1.0F, 4.0F, "Film added at that distance, as a share of its thickness");
    float bite PARAMETER(parameter_unit_meter, -0.0005F, 0.002F, "Depth the plate presses into the sheet, below 0 where paper is drawn up into an engraved line") USUAL(-0.0001F, 0.0002F);
    float starvation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a solid the ink fails to reach in the hollows of the sheet");
    float refusal PARAMETER(parameter_unit_one,
        -0.2F,
        1.0F,
        "Share of its film the unit fails to lay on ink still wet beneath it, 0.2 where a press room reads 80 % trapping. 0 on dry ink, below 0 where a tacky ink takes more") USUAL(0.0F, 0.4F);
    float dryness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet the thin streaks and hollows of a dry brush or roller leave bare");
    float wear PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Loss of a worn plate's edges");
    float misregistration PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Standard deviation of the plate from register");
    float skew PARAMETER(parameter_unit_radian, 0.0F, 0.05F, "Standard deviation of the plate's rotation");
    packed_float2 slur MEANING("Smear of every mark where sheet and plate slip, meters across and down");
    float ghost PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Film a second, faint image leaves, from set-off or a roller's last turn");
    packed_float2 ghost_offset MEANING("Place of the ghost from the picture, meters");
    Feed_roller feed MEANING("Rubber roller that pulls the sheet through and tracks ink that never dried, as on a stencil duplicator");
    Film_variation mottle MEANING("Clouds in a solid");
    Film_variation streaks MEANING("Lines from rollers, squeegees or the grain of a block");
    Film_variation chatter MEANING("Ridges a gouge leaves standing in cleared ground");
    Ink_wash wash MEANING("Pools of thin ink in place of an even film");
    Ink_splatter splatter MEANING("Drops thrown beside the picture");
} Print_press;

static_assert(sizeof(Ink_wash) == 24U && sizeof(Ink_splatter) == 12U && sizeof(Feed_roller) == 16U);
static_assert(sizeof(Print_press) == 176U && alignof(Print_press) == 4U && __builtin_offsetof(Print_press, mottle) == 92U && __builtin_offsetof(Print_press, wash) == 140U);

#ifdef __METAL_VERSION__

struct Printed_light {
    Band_spectrum passed;
    Band_spectrum front;
    Band_spectrum back;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FILMS]

static inline auto area_tone(const float tone, const float depth) -> float { return depth > 0.0F ? metal::powr(metal::saturate(tone), 1.0F - depth) : tone; }

static inline auto tone_film(const float tone, const float depth) -> float { return depth > 0.0F ? metal::powr(metal::saturate(tone), depth) : 1.0F; }

static inline auto washed(const Ink_wash wash, const float2 point, const float texel, const uint field) -> float2 {
    constexpr uint most_layers = 6U;
    const float least = normal_quantile(1.0F - wash.share);
    const auto pooled = [&](const uint layer, const float2 held) {
        const uint own = branch(field, layer);
        const float inside = (roughened(point, wash.size, texel, branch(own, 0U), 1.6F) - least) * wash.size;
        const float film = 1.0F + wash.pooling * roughened(point, 2.0F * wash.size, texel, branch(own, 1U)) + wash.tide * tide_mark(inside, wash.tide_width);
        const float reached = shape_coverage(-inside, texel);
        return float2(1.0F - (1.0F - held.x) * (1.0F - reached), held.y + metal::max(film, 0.0F) * reached);
    };
    return wash.share > 0.0F ? fold(Steps<most_layers>(wash.layers), float2(0.0F), pooled) : float2(1.0F);
}

// --- [LAYERS]

static inline auto ink_over(const Printed_light held, const Ink_layer ink, const float2 near, const float2 wide, const float contrast) -> Printed_light {
    const auto laid = [&](const float2 film) { return filmed(ink, metal::saturate(film.x), safe_div(film.y, film.x)); };
    const Ink_layer here = laid(near);
    const Ink_layer around = laid(wide);
    const float apart = contrast * near.x * (1.0F - near.x);
    const Band_spectrum returned = here.passed * around.passed + ink.passed.mapped([&](const float4 passed) { return apart * (1.0F - passed) * (1.0F - passed); });
    const Band_spectrum bounces = (held.front * here.reflected).mapped([](const float4 reflection) { return 1.0F / metal::max(1.0F - reflection, FLT_EPSILON); });
    const Band_spectrum upper = returned * bounces;
    const Band_spectrum lower = held.passed * bounces;
    return {upper * lower, here.reflected + upper * held.front, held.back + lower * here.reflected};
}

static inline auto printed_reflectance(const Band_spectrum paper, const Printed_light light) -> Band_spectrum {
    const Band_spectrum again = (paper * light.back).mapped([](const float4 returned) { return 1.0F / metal::max(1.0F - returned, FLT_EPSILON); });
    return light.front + paper * again * light.passed;
}

#endif
