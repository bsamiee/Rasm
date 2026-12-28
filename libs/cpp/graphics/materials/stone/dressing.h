#pragma once

#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/slots.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/materials/structure/tool_marks.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_blade {
    material_cut cut MEANING("Edge of a saw, a chisel, a boaster or a claw, and the scores it leaves");
    material_lay lay MEANING("Way it was led over the face, its direction measured from the arris in a margin");
} material_blade;

ROWS(material_blade);

typedef struct material_margin {
    material_blade_rows blades MEANING("Chisels that dressed it");
    float width PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the band dressed along the edges of a block, 0 for none") USUAL(0.0F, 0.05F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Rise of the panel above it") USUAL(0.0F, 0.02F);
    float shoulder PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Width the panel falls to it over") USUAL(0.0F, 0.02F);
    uint32_t reserved;
} material_margin;

typedef struct ROLE(finish, 0.3F) material_dressing {
    material_blade_rows blades MEANING("Saws and chisels that went over the face, their marks crossing where two did");
    material_marks_rows blows MEANING("Points, bush hammers and picks, the deepest mark showing where two of them met");
    material_margin margin MEANING("Band along the edges the other tools leave out");
    material_patches place MEANING("Part of the face that was worked, all of it at a share of 1");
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
#ifdef __METAL_VERSION__
    auto worked(const Surface_state held, const Dual<2> top) const -> struct Dressed_face;
#endif
    WEAR
} material_dressing;

#ifdef __METAL_VERSION__

#include "graphics/materials/weathering/abrasion.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/gaussian_field.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/iteration.h"

struct Dressed_face {
    Dual<2> loss MEANING("Meters the tools took from the face they met, below 0 where a break stands over its line");
    Dual<2> reached MEANING("Share of the face a tool touched");
    Dual<2> area MEANING("Share of the face that was worked");
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MARKS]

static inline auto scored(const material_blade_rows blades, const Surface_location at, const float arris, const uint seed) -> Dual<2> {
    return fold(Steps<field_rows_limit>(blades.count), Dual<2>(), [&](const uint index, const Dual<2>& before) {
        const material_blade blade = blades.first[index];
        const material_lay lay = with<&material_lay::direction>(blade.lay, blade.lay.direction + arris);
        const Edge_marks marks = cut_by(blade.cut, tool_path(lay, at, branch(seed, index)), INFINITY);
        return blade.cut.feed > 0.0F ? max(before, blade.cut.ridge() + blade.cut.runout - marks.height) : before;
    });
}

[[gnu::always_inline]] static inline auto split_open(const Surface_state held, const float steepest) -> Dual<2> {
    constexpr float4 levels(0.0694318442F, 0.330009478F, 0.669990522F, 0.930568156F);
    constexpr float4 weights(0.173927423F, 0.326072577F, 0.326072577F, 0.173927423F);
    const float limit = steepest * steepest;
    const Dual<2> plane = held.constituent_cleavage;
    const float tilt = metal::min(metal::length_squared(metric_relief(held.stock, plane).slope), 1.0F);
    const auto parted = [&] {
        const float scale = steepest * metal::rsqrt(tilt + limit * (1.0F - tilt));
        return max(0.5F * held.constituent_breadth * metal::sqrt(tilt) * scale - plane * scale, 0.0F);
    };
    const auto unseen = [&] {
        const float4 upright = levels * levels;
        return held.stock.hidden(metal::dot(weights, limit * (1.0F - upright) / (1.0F - upright + limit * upright)));
    };
    return tilt > 0.0F ? parted() : unseen();
}

static inline auto arris_angle(const Surface_location at, const Dual<2> edge) -> float {
    const metal::float3x3 axes = surface_axes(at);
    const float2 rise = metric_relief(at, edge).slope;
    const float2 outward = axes[0].xy * rise.x + axes[1].xy * rise.y;
    return metal::any(outward != 0.0F) ? metal::precise::atan2(outward.x, -outward.y) : 0.0F;
}

// --- [DRESSING]

[[gnu::always_inline]] inline auto material_dressing::worked(const Surface_state held, const Dual<2> top) const -> Dressed_face {
    constexpr float apart = 4.0F;
    constexpr float softest = 0.05F;
    constexpr float volume = 0.9F;

    enum Stream : uint { pieces, panels, bands, breaks };

    const Surface_location frame = held.unit.own.element != 0U ? held.unit.within : held.site;
    const float3 start = apart * float3(unit_draws(int2(as_type<int>(held.element), 0), branch(seed, pieces)).xy, 0.0F);
    const Surface_location at{frame.point + float(held.element != 0U) * start, frame.dx, frame.dy};

    const Dual<2> area = place.share < 1.0F ? place(held.site) : Dual<2>(1.0F);
    const bool bordered = margin.width > 0.0F && held.edge.value > -FLT_MAX;
    const Dual<2> panel = bordered ? shape_coverage(held.edge + (margin.width + 0.5F * margin.shoulder), margin.shoulder) : Dual<2>(1.0F);
    const Dual<2> band = 1.0F - panel;

    const auto dressed = [&]() -> Dressed_face {
        const bool inside = panel.value > 0.5F;
        const bool broken = breaking.active();
        const bool struck = depth > 0.0F;
        const bool parted = broken && !struck;
        const bool faced = struck || broken || blades.count > 0U;
        const Dual<2> scores = scored(inside ? blades : margin.blades, at, inside ? 0.0F : arris_angle(at, held.edge), branch(seed, inside ? panels : bands)) * abs(panel * 2.0F - 1.0F);
        const Dual<2> burst = broken ? breaking(at, branch(seed, breaks)) * panel : Dual<2>();
        const Dual<2> line = (metal::isfinite(held.bed.value) ? held.bed.without_unresolved_variance() : Dual<2>()) - held.leveled.field();
        const Dual<2> standing = struck ? top - line + depth : Dual<2>();
        const Dual<2> cut = standing + band * margin.depth + scores - burst;
        const Dual<2> swept = parted ? Dual<2>(1.0F) : positive_share(cut + finest_relief) * (faced ? Dual<2>(1.0F) : band);

        const Dual<2> yielding = reference > 0.0F ? powr(reference / max(held.hardness, softest), volume) : Dual<2>(1.0F);
        const Impression blow = landed(blows, at, lay);
        const Dual<2> pressed = blow.pressed * panel;
        const Dual<2> reached = swept + (1.0F - swept) * pressed;
        const Dual<2> split = splitting > 0.0F && metal::isfinite(held.constituent_breadth) ? split_open(held, splitting) * reached : Dual<2>();
        return {((parted ? cut : positive_part(cut)) - blow.rise * yielding * panel + split) * area, reached * area, area};
    };
    return area.value > 0.0F ? dressed() : Dressed_face{};
}

[[gnu::always_inline]] inline auto material_dressing::lost(const Surface_state held) const -> Dual<2> {
    const Dual<2> body = held.body_hardness > 0.0F ? Dual<2>(held.body_hardness) : held.hardness;
    return max(worked(held.with<&Surface_state::hardness, &Surface_state::constituent_breadth>(body, INFINITY), held.coat).loss, 0.0F);
}

[[gnu::always_inline]] inline auto material_dressing::operator()(const Surface_state held, const Dual<2> taken) const -> Surface_state {
    const Dressed_face own = worked(held, held.coat + taken);
    const float share = own.reached.value * (1.0F - held.opened().value);
    const Abraded face{.renewed = share, .scattered = share, .crushed = bruising * share};
    const Dual<2> loss = own.loss.value > 0.0F ? own.loss.without_unresolved_variance() : own.loss;
    return held.with<&Surface_state::surface, &Surface_state::leveled>(face.finished(held.surface), held.leveled.field() + own.area * depth).raised(taken.without_unresolved_variance() - loss);
}

#endif
