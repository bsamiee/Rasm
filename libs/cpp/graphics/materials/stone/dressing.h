#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/slots.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/materials/tooling/tool_marks.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(form) material_margin {
    material_tool_marks_rows blades MEANING("Chisels that dressed it, their directions measured from the arris. Without any, and level with the panel, it keeps the face it had");
    float width PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the band along the edges of a block, 0 for none") USUAL(0.0F, 0.05F);
    packed_float4 spared PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that width each side of a block goes without, 1 on three of them leaving a nosing along the fourth")
        LANES("left", "right", "lower", "upper");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Rise of the panel above it") USUAL(0.0F, 0.02F);
    float shoulder PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Width the panel falls to it over") USUAL(0.0F, 0.02F);
    float bruising PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Light the skin its chisels crushed scatters over that of the sound matter") USUAL(0.0F, 2.0F);
#ifdef __METAL_VERSION__
    auto active(const Surface_state& held) const -> bool { return width > 0.0F && held.edge.value > -FLT_MAX && metal::any(float4(spared) < 1.0F); }

    auto chiselled() const -> bool { return blades.count > 0U || depth > 0.0F; }

    MEANING("Meters inside the panel it borders, below 0 on the band") auto inside(const Surface_state& held) const -> Dual<2>;
#endif
} material_margin;

static_assert(sizeof(material_margin) == 48U && alignof(material_margin) == 8U && __builtin_offsetof(material_margin, spared) == 20U);

typedef struct ROLE(finish, 0.3F) SUBJECT(relief) material_dressing {
    material_tool_marks_rows blades MEANING("Saws, chisels, boasters and claws that went over the face, their marks crossing where two did");
    material_marks_rows blows MEANING("Points, bush hammers and picks, the deepest mark showing where two of them met");
    material_margin margin MEANING("Band along the edges the other tools leave out");
    material_patches place MEANING("Part of the face that was worked, all of it at a share of 1") PER_SURFACE;
    material_roughness breaking MEANING("Relief of matter that burst under a flame or broke from a wedge, of no amplitude where none did");
    float depth PARAMETER(parameter_unit_meter,
        0.0F,
        0.2F,
        "Depth below the line of the face that it was struck back to, what lies deeper keeping its skin. 0 for tools that only mark it, a break then running about that line") USUAL(0.0F, 0.03F);
    float lay PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the blows run in where they are longer than wide");
    float reference PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Mohs over 10 of the matter the blows reach their depth in, softer matter giving more and harder less, 0 for blows that sink alike into everything")
        USUAL(0.2F, 0.7F);
    float splitting PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Steepest slope of the planes its crystals split along under a flame or a blow, 0 breaking them flat") USUAL(0.0F, 1.0F);
    float bruising PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Light the skin crushed by a blade, a blow or a flame scatters over that of the sound matter") USUAL(0.0F, 3.0F);
    uint32_t seed SEED("Draw of the scores, the blows and the break");
    MARKS
#ifdef __METAL_VERSION__

private:
    auto worked(const Surface_state& held) const -> struct Dressed_face;
#endif
} material_dressing;

#ifdef __METAL_VERSION__

struct Dressed_face {
    Dual<2> loss MEANING("Meters the tools took from the face they met, below 0 where a break stands over its line");
    Dual<2> reached MEANING("Share of the face a tool touched");
    Dual<2> area MEANING("Share of the face that was worked");
    float crushed MEANING("Light its crushed skin scatters over that of the sound matter") = 0.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_margin::inside(const Surface_state& held) const -> Dual<2> {
    const float4 bands = width * (1.0F - float4(spared));
    const float2 half_extent = float3(held.unit.half_extent).xy;
    const auto parted = [&] {
        const auto beyond = [&](const int axis, const float low, const float high) {
            const Dual<2> place = plane_axis(held.unit.within, axis == 0 ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F));
            const auto side = [&](const float band, const Dual<2> along) { return band > 0.0F ? along + (half_extent[axis] - band) : Dual<2>(INFINITY); };
            return min(side(low, place), side(high, -place));
        };
        return min(beyond(0, bands.x, bands.y), beyond(1, bands.z, bands.w));
    };
    const float widest = bands[highest_lane(bands)];
    return present(half_extent) && metal::any(bands < widest) ? parted() : -held.edge - widest;
}

[[gnu::always_inline]] inline auto material_dressing::worked(const Surface_state& held) const -> Dressed_face {
    return by_reference([&]() __attribute__((always_inline)) -> Dressed_face {
        constexpr float apart = 4.0F;
        constexpr float volume = 0.9F;

        enum Stream : uint { pieces, panels, bands, breaks };

        const Surface_location frame = worked_frame(held);
        const uint block = held.unit.own.element;
        const float3 start = apart * float3(unit_draws(int2(as_type<int>(block), 0), branch(seed, pieces)).xy, 0.0F);
        const Surface_location at = block != 0U ? frame.shifted(start) : frame;

        const Dual<2> area = place.share < 1.0F ? place(held.site) : Dual<2>(1.0F);
        const Dual<2> panel = margin.active(held) ? shape_coverage(0.5F * margin.shoulder - margin.inside(held), margin.shoulder) : Dual<2>(1.0F);
        const Dual<2> band = margin.chiselled() ? 1.0F - panel : Dual<2>();
        const Dual<2> met = panel + band;

        const auto cleavage = [&] {
            constexpr float4 levels(0.0694318442F, 0.330009478F, 0.669990522F, 0.930568156F);
            constexpr float4 weights(0.173927423F, 0.326072577F, 0.326072577F, 0.173927423F);
            const float limit = splitting * splitting;
            const Dual<2> plane = held.constituent_cleavage;
            const float tilt = metal::min(metal::length_squared(metric_relief(held.stock, plane).slope), 1.0F);
            const auto parted = [&] {
                const float scale = splitting * metal::rsqrt(tilt + limit * (1.0F - tilt));
                return max(0.5F * held.constituent_breadth * metal::sqrt(tilt) * scale - plane * scale, 0.0F);
            };
            const auto unseen = [&] {
                const float4 upright = levels * levels;
                return held.stock.unresolved_slopes(metal::dot(weights, limit * (1.0F - upright) / (1.0F - upright + limit * upright)));
            };
            return tilt > 0.0F ? parted() : unseen();
        };
        const auto angle = [&] {
            const metal::float3x3 axes = surface_axes(at);
            const float2 rise = metric_relief(at, held.edge).slope;
            const float2 outward = axes[0].xy * rise.x + axes[1].xy * rise.y;
            return metal::any(outward != 0.0F) ? metal::precise::atan2(outward.x, -outward.y) : 0.0F;
        };
        const auto dressed = [&]() __attribute__((always_inline)) -> Dressed_face {
            const bool inside = panel.value > 0.5F;
            const bool broken = breaking.active();
            const bool struck = depth > 0.0F;
            const bool parted = broken && !struck;
            const bool faced = struck || broken || blades.count > 0U;
            const Worked_relief scores = worked_by(inside ? blades : margin.blades, held, Tool_contact().grained(held), at, branch(seed, inside ? panels : bands), inside ? 0.0F : angle());
            const Dual<2> burst = broken ? breaking(at, branch(seed, breaks)) * panel : Dual<2>();
            const Dual<2> standing = struck ? (held.coat - face_line(held) + depth) * met : Dual<2>();
            const Dual<2> cut = standing + band * margin.depth - scores.height * abs(panel * 2.0F - 1.0F) - burst;
            const Dual<2> swept = parted ? met : positive_share(cut + finest_relief) * (faced ? met : band);

            const Impression blow = landed(blows, at, lay);
            const Dual<2> pressed = blow.pressed * panel;
            const Dual<2> reached = swept + (1.0F - swept) * pressed;
            const Dual<2> split = splitting > 0.0F && metal::isfinite(held.constituent_breadth) ? cleavage() * reached : Dual<2>();
            return {
                ((parted ? cut : positive_part(cut)) - blow.rise * yielding(held.hardness, reference, volume) * panel + split) * area,
                reached * area,
                area * met,
                metal::mix(margin.bruising, bruising, panel.value)
            };
        };
        return area.value > 0.0F ? dressed() : Dressed_face{};
    });
}

[[gnu::always_inline]] inline auto material_dressing::lost(const Surface_state held) const -> Surface_loss {
    const Dual<2> body = held.body_hardness > 0.0F ? Dual<2>(held.body_hardness) : held.hardness;
    const Dressed_face own = worked(held.with<&Surface_state::hardness, &Surface_state::constituent_breadth>(body, INFINITY));
    return {max(own.loss, 0.0F), own.reached.value};
}

[[gnu::always_inline]] inline auto material_dressing::operator()(const Surface_state held, const Local_loss taken) const -> Surface_state {
    const Dressed_face own = worked(restored(held, taken.depth));
    const float share = own.reached.value * (1.0F - held.opened().value);
    const Abraded face{.renewed = share, .scattered = share, .crushed = own.crushed * share};
    const Dual<2> loss = own.loss.value > 0.0F ? own.loss.without_unresolved_variance() : own.loss;
    return held.with<&Surface_state::surface, &Surface_state::leveled>(face.seen(taken).finished(held.surface), held.leveled.field() + own.area * depth)
        .raised(taken.depth.without_unresolved_variance() - loss);
}

#endif
