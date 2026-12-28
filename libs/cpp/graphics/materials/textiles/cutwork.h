#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.05F) material_cutwork {
    material_guide openings PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Distance from the edge of a drawn opening, below 0 inside. None where it follows no field");
    simd_float2 pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between round eyelets across and down, every other row moved by half") USUAL(0.005F, 0.05F);
    float radius PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Radius of those eyelets, 0 for none") USUAL(0.001F, 0.008F);
    float raggedness PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Standard deviation of the cut from its line, as cut yarns end where they please") USUAL(0.0F, 0.0003F);
    float roll PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Width of the edge turned under") USUAL(0.0F, 0.002F);
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness of the cloth, doubled where the edge is turned") USUAL(0.0001F, 0.001F);
    uint32_t seed MEANING("Draw of the cut");
    STAGE
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<Pattern_steps, 1> { return {{radius > 0.0F ? Pattern_steps{float2(pitch.x, 0.0F), float2(0.0F, 2.0F * pitch.y), 0.0F} : Pattern_steps{}}}; }
#endif
} material_cutwork;

typedef struct ROLE(join, 1.0F) material_applique {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the patch still in place");
    material_guide outline PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Distance from the edge of the patch, below 0 inside. The whole face where it follows no field");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height of the patch over the cloth under it") USUAL(0.0002F, 0.002F);
    float roll PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Width of the edge turned under, 0 for a raw one") USUAL(0.0F, 0.006F);
    float leveling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the patch hides the relief of the cloth under it") USUAL(0.5F, 1.0F);
    float raggedness PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Standard deviation of a raw edge from its line") USUAL(0.0F, 0.0005F);
    uint32_t seed MEANING("Draw of the edge");
    JOIN
} material_applique;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EDGES]

static inline auto frayed_edge(const Dual<2> distance, const Surface_location at, const float raggedness, const uint seed) -> Dual<2> {
    const auto strayed = [&] {
        const float width = 2.0F * raggedness;
        const Dual<2> noise = gradient_noise(seed)(at.point.xy / width, at.footprint() / width);
        return distance + noise.pulled_back(metal::float2x2(at.dx.xy, at.dy.xy) * (1.0F / width)) * (raggedness / noise_deviation);
    };
    return raggedness > 0.0F ? strayed() : distance;
}

static inline auto turned_edge(const Dual<2> inside, const float roll, const float thickness) -> Dual<2> {
    const auto turned = [&] {
        const Dual<2> lip = saturate(inside / thickness);
        const Dual<2> fall = smoothstep(roll, roll + 2.0F * thickness, inside);
        return thickness * (sqrt(max(lip * (2.0F - lip), 0x1p-12F)) - fall);
    };
    return roll * thickness > 0.0F ? turned() : Dual<2>();
}

// --- [OPENINGS]

inline auto material_cutwork::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location at = held.site;
    const bool eyeleted = radius > 0.0F && metal::all(pitch > 0.0F);
    const auto eyelet = [&] {
        const Lattice_repeat grid = Lattice_repeat::fitted(held.period, pitch, float2(1.0F, 2.0F));
        const float row = metal::rint(at.point.y / grid.pitch.y);
        const auto beside = [&](const float number) {
            const float shift = 0.5F * float(as_type<uint>(int(number)) & 1U);
            const float column = metal::rint(at.point.x / grid.pitch.x - shift);
            return length(plane_axis(at, float2(1.0F, 0.0F)) - (column + shift) * grid.pitch.x, plane_axis(at, float2(0.0F, 1.0F)) - number * grid.pitch.y) - radius;
        };
        return min(beside(row), beside(row + (at.point.y > row * grid.pitch.y ? 1.0F : -1.0F)));
    };
    const Dual<2> drawn = openings.field != 0U ? openings(at) : Dual<2>(INFINITY);
    const Dual<2> nearest = eyeleted ? min(eyelet(), drawn) : drawn;
    const auto cut = [&] {
        const Dual<2> edge = frayed_edge(nearest, at, raggedness, seed);
        const Dual<2> cloth = shape_coverage(-edge);
        const Surface_state turned = held.raised(turned_edge(max(edge, 0.0F), roll, thickness) * cloth);
        return turned.with<&Surface_state::surface, &Surface_state::edge>(with<&metal_surface_properties::opacity>(held.surface, held.surface.opacity * cloth.value), max(held.edge, -edge));
    };
    return eyeleted || openings.field != 0U ? cut() : held;
}

// --- [PATCHES]

inline auto material_applique::operator()(const Surface_state held, const Surface_state second, const Dual<2> area) const -> Surface_state {
    const Surface_location at = held.site;
    const Dual<2> inside = outline.field != 0U ? frayed_edge(-outline(at), at, raggedness, seed) : Dual<2>(INFINITY);
    const float carried = 1.0F - leveling;
    const Dual<2> rim = outline.field != 0U ? turned_edge(max(inside, 0.0F), roll, thickness) : Dual<2>();
    const Surface_state patch = second.raised(held.coat * carried + thickness + rim);
    const Dual<2> cover = (outline.field != 0U ? shape_coverage(-inside) : Dual<2>(1.0F)) * area * second.surface.opacity;
    return covered(held, patch.with<&Surface_state::surface>(with<&metal_surface_properties::opacity>(patch.surface, 1.0F)), cover, carried);
}

#endif
