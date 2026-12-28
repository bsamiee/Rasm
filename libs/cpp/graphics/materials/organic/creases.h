#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(relief) material_creases {
    material_fracture_network lines MEANING("Order the creases formed in, each ending on an older one. Their opening is the width of a crease at half its depth, closing by its taper toward an end "
                                            "and toward a line that stayed shut");
    float steepness PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Depth of a crease over half its width, none at 0 and a ridge below it") USUAL(0.1F, 1.5F);
    float fullness PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Section of a cell, a cushion with sharp creases below 1 and a plate with steep sides above it") USUAL(0.7F, 3.0F);
    float strain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far bending opened the skin along these creases");
#ifdef __METAL_VERSION__
    auto formed() const -> bool { return steepness != 0.0F && fullness > 0.0F; }
#endif
} material_creases;

#ifdef __METAL_VERSION__

struct Crease_relief {
    Dual<2> depth = 0.0F;
    Dual<2> edge MEANING("Meters to the nearest crease, negative inside a cell") = -FLT_MAX;
    Dual<2> openness MEANING("Share of the face inside a crease") = 0.0F;
    float seen MEANING("Share of the cells a pixel tells apart") = 1.0F;
    uint element = 0U;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto crease_profile(const Dual<2> distance, const Dual<2> reach, const float fullness, const Dual<2> pixel) -> Dual<2> {
    constexpr float faded = 3.8F;
    const auto fallen = [&] {
        const Dual<2> span = length(distance, 0.5F * pixel);
        return span.value > 0.0F ? exp(-M_LN2_F * exp(min(fullness * (log(span) - log(reach)), faded))) : Dual<2>(1.0F);
    };
    return metal::min(reach.value, fullness) > 0.0F ? fallen() : Dual<2>();
}

static inline auto sample_creases(const material_creases& set, const Fracture_ground ground) -> Crease_relief {
    constexpr float halvings = 12.0F;
    constexpr float sharpest = 0.5F;
    const material_fracture_network& lines = set.lines;
    const material_fractures cracks{.network = lines};
    const Dual<2> pixel = max(ground.stock.pixel(), FLT_MIN);
    const float tail = 0.5F * metal::powr(halvings, 1.0F / metal::max(set.fullness, sharpest)) * lines.aperture * metal::exp(lines.aperture_spread);
    const Fracture_frame frame = framed(cracks, ground, tail, 0.5F * lines.finest);
    const auto found = fractures(lines, frame, Crease_relief{}, [&](const Fracture_approach near, const float radius, const Crease_relief& held) {
        const Fractured line = opened(cracks, frame, near, radius, Fractured{.stock = ground.stock});
        const auto pressed = [&] {
            const Dual<2> away = max(line.edge + line.opening, 0.0F);
            const Dual<2> breadth = length(line.opening, 0.5F * pixel);
            const Dual<2> depth = line.presence * line.opening * crease_profile(away, line.opening, set.fullness, pixel);
            const Dual<2> bared = line.presence * (line.opening / breadth) * crease_profile(away, breadth, set.fullness, 0.0F);
            return Crease_relief{held.depth + squared(squared(depth)), smooth_maximum(held.edge, -away, radius), max(held.openness, bared)};
        };
        return metal::isfinite(line.edge.value) && line.presence.value * line.opening.value > 0.0F ? pressed() : held;
    });
    const float youngest = lines.divides() ? lines.aperture * metal::powr(lines.finest / metal::sqrt(lines.spacing * lines.length), lines.scaling) : 0.0F;
    const float lost =
        frame.gathered.value * lines.share * set.steepness * set.steepness * metal::min(safe_div(youngest, lines.finest), 1.0F) * (1.0F - frequency_clamp(safe_div(pixel.value, youngest, 1.0F)));
    return {
        sqrt(sqrt(found.state.depth)) * set.steepness + ground.stock.hidden(lost),
        found.state.edge,
        found.state.openness,
        frequency_clamp(safe_div(pixel.value, lines.finest, 1.0F)),
        found.piece.identity
    };
}

#endif
