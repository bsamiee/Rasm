#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/solids.h"
#include "graphics/shading/fields/pressing.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/ridges.h"
#include "graphics/materials/weathering/fronts.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_glass_line_kinds = 2 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_glass_constituent : uint32_t {
    material_glass_constituent_wire = material_solid_constituent_count,
    material_glass_constituent_coating,
    material_glass_constituent_backing,
    material_glass_constituent_filler,
    material_glass_constituent_came,
    material_glass_constituent_solder,
    material_glass_constituent_spacer,
    material_glass_constituent_seal
} material_glass_constituent;

typedef struct material_glass_lines {
    float height PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Rise of a line over the glass beside it, 0 for none") USUAL(0.0F, 0.0003F);
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean distance to the next line") USUAL(0.0005F, 0.03F);
    float run PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length over which a line comes and goes, 0 for lines without an end") USUAL(0.0F, 1.0F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Spread of the logarithm of the height between strong lines and faint ones") USUAL(0.0F, 1.2F);
#ifdef __METAL_VERSION__
    auto operator()(const Dual<2> across, const Dual<2> along, const int2 cells, const uint field) const -> Dual<2>;
#endif
} material_glass_lines;

typedef struct material_glass_spin {
    packed_float2 center PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Middle of the disc the pane was cut from");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Radius the disc was spun out to, 0 for glass that was never spun") USUAL(0.05F, 0.7F);
    float wobble PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Deviation of a ring from a circle") USUAL(0.0F, 0.004F);
    material_glass_lines rings MEANING("Rings the melt kept, broad ones and fine ones between them")[material_glass_line_kinds];
    float bullion PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Glass left standing at the center") USUAL(0.0F, 0.02F);
    float bullion_radius PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius over which it thins out") USUAL(0.01F, 0.08F);
    float scar PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height of the torn ring where the iron broke off") USUAL(0.0F, 0.004F);
    float scar_radius PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Radius of that scar") USUAL(0.004F, 0.02F);
    float rim PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Rise of the folded edge of a whole disc, 0 for a pane cut from one") USUAL(0.0F, 0.002F);
    float rim_width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Breadth of that fold") USUAL(0.0005F, 0.004F);
    uint32_t seed MEANING("Draw of the disc");
#ifdef __METAL_VERSION__
    auto guide(const Surface_location at) const -> Strand_guide;
    auto operator()(const Surface_location at) const -> Dual<2>;
#endif
} material_glass_spin;

typedef struct material_glass_draw {
    material_glass_lines lines MEANING("Lines that run the way the sheet was drawn or its cylinder blown, broad ones and fine ones")[material_glass_line_kinds];
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction it was drawn in, which seeds follow too");
    uint32_t seed MEANING("Draw of the sheet");
#ifdef __METAL_VERSION__
    auto operator()(const Surface_location at, const Pattern_period period) const -> Dual<2>;
#endif
} material_glass_draw;

typedef struct material_glass_roller {
    field_pressing figure MEANING("Figure engraved in the roller, its lengths in meters");
    float scatter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Irregularity of dishes hammered into the roller by hand, 0 for an engraved figure in ranks");
    float chill PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the figure the melt left unfilled as it set, which lowers it and blunts its seams") USUAL(0.0F, 0.4F);
    float girth PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Travel of the sheet over one turn of the roller, 0 where no joint shows") USUAL(0.3F, 1.5F);
    float joint PARAMETER(parameter_unit_meter, -0.002F, 0.002F, "Height of the line the joint of the engraving prints once a turn") USUAL(-0.0001F, 0.0001F);
    uint32_t seed MEANING("Draw of the hammered dishes");
#ifdef __METAL_VERSION__
    auto operator()(const Surface_location at, const Pattern_period period) const -> Dual<2>;
#endif
} material_glass_roller;

typedef struct material_glass_trails {
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between threads of glass that run down the face, 0 for none") USUAL(0.01F, 0.1F);
    float width PARAMETER(parameter_unit_meter, 0.00001F, 0.1F, "Half the width of a thread at a third of its height") USUAL(0.0005F, 0.004F);
    float height PARAMETER(parameter_unit_meter, -0.01F, 0.01F, "Rise of a thread above the face, a groove below 0") USUAL(0.0002F, 0.002F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction from one thread to the next");
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Deviation of a thread from its line") USUAL(0.0F, 0.002F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Length over which it strays") USUAL(0.02F, 0.2F);
    float drop PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Radius of the drops that hang on a thread, 0 for none") USUAL(0.001F, 0.01F);
    float drop_height PARAMETER(parameter_unit_meter, -0.01F, 0.01F, "Rise of a drop above the face") USUAL(0.0003F, 0.003F);
    float drop_spacing PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between drops of one thread") USUAL(0.02F, 0.2F);
    uint32_t seed MEANING("Draw of the threads");
#ifdef __METAL_VERSION__
    auto operator()(const Surface_location at, const Pattern_period period) const -> Dual<2>;
#endif
} material_glass_trails;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STRETCHED_MELT]

inline auto material_glass_lines::operator()(const Dual<2> across, const Dual<2> along, const int2 cells, const uint field) const -> Dual<2> {
    const auto kept = [&] {
        constexpr float grouped = 0.2F;
        const int groups = cells.x > 0 ? metal::max(int(metal::rint(grouped * float(cells.x))), 1) : 0;
        const auto drawn_at = [&](const Dual<2> place, const int count, const uint stream) {
            return gradient_noise(branch(field, stream)).tiled(int2(count, cells.y))(Place<2, 2, true>{{{{place, along}}}, metal::float2x2(1.0F), int2(0), 0U, 0U}) / noise_deviation;
        };
        const Dual<2> line = drawn_at(across, cells.x, 1U) * (0.5F * height);
        return spread > 0.0F ? line * exp(drawn_at(across * (groups > 0 ? float(groups) / float(cells.x) : grouped), groups, 2U) * spread - 0.5F * spread * spread) : line;
    };
    return height * pitch > 0.0F ? kept() : Dual<2>();
}

inline auto material_glass_spin::guide(const Surface_location at) const -> Strand_guide {
    const Strand_guide polar = round_guide(at, float2(center));
    return wobble > 0.0F ? polar.steered(unit_fields(at, 0.5F * radius, 1.0F, branch(seed, 1U))[0] * wobble) : polar;
}

inline auto material_glass_spin::operator()(const Surface_location at) const -> Dual<2> {
    const auto spun = [&] {
        const Strand_guide path = guide(at);
        const auto torn = [&] {
            constexpr float2 lip(0.72F, 0.14F);
            constexpr float crispness = 4.5F;
            const Dual<2> jag = unit_fields(at, 0.35F * scar_radius, 0.5F, branch(seed, 2U))[0];
            const Dual<2> away = path.across - (lip.x + jag * lip.y) * scar_radius;
            return max(1.0F - abs(away) * (crispness / scar_radius), 0.0F) * max(0.7F + jag * 0.4F, 0.0F) * scar;
        };
        const auto folded = [&] { return exp(-squared((path.across - radius + rim_width) * (2.0F / rim_width))) * rim; };
        const Dual<2> thinned = bullion * bullion_radius > 0.0F ? exp(-squared(path.across / bullion_radius)) * bullion : Dual<2>();
        const Dual<2> made = thinned + (scar * scar_radius > 0.0F ? torn() : Dual<2>()) + (rim * rim_width > 0.0F ? folded() : Dual<2>());
        return fold(Steps<material_glass_line_kinds>(), made, [&](const uint index, const Dual<2> held) {
            const float run = rings[index].run;
            const int arcs = run > 0.0F ? int(metal::max(metal::rint(math_tau * radius / run), 1.0F)) : 0;
            return held + rings[index](path.across * safe_div(1.0F, rings[index].pitch), path.along * float(arcs), int2(0, arcs), branch(seed, index + 3U));
        });
    };
    return radius > 0.0F ? spun() : Dual<2>();
}

inline auto material_glass_draw::operator()(const Surface_location at, const Pattern_period period) const -> Dual<2> {
    return fold(Steps<material_glass_line_kinds>(), Dual<2>(), [&](const uint index, const Dual<2> held) {
        const auto drawn = [&] {
            const float pitch = lines[index].pitch;
            const float run = lines[index].run;
            const Repeating_lattice tile = repeating(metal::float2x2(float2(pitch, 0.0F), float2(0.0F, run)), period, direction + M_PI_2_F);
            const metal::float2x2 axes = metal::transpose(tile.stated);
            return lines[index](plane_axis(at, axes[0]) / pitch, plane_axis(at, axes[1]) * safe_div(1.0F, run), tile.cells(), branch(seed, index + 1U));
        };
        return lines[index].height * lines[index].pitch > 0.0F ? held + drawn() : held;
    });
}

// --- [IMPRESSED_FIGURES]

inline auto material_glass_roller::operator()(const Surface_location at, const Pattern_period period) const -> Dual<2> {
    const auto pressed = [&] {
        const float2 pitch(figure.pitch);
        const auto engraved = [&] {
            const float unit = figure.alternation > 0.0F ? 2.0F : 1.0F;
            const Repeating_guide tile = straight_guide(at, figure.turn, unit * pitch, period);
            const Strand_guide axes = tile.path;
            const auto filled_in = with<&field_pressing::pitch, &field_pressing::depth, &field_pressing::fillet>(
                figure, packed_float2(tile.step / unit), figure.depth * (1.0F - chill), figure.fillet + 0.25F * chill * pitch.x);
            return filled_in(axes.along - metal::dot(float2(figure.origin), bearing(figure.turn)), axes.across - wedge(bearing(figure.turn), float2(figure.origin)), figure.corners.first);
        };
        const auto hammered = [&] {
            const Repeating_lattice tile = repeating(metal::float2x2(float2(pitch.x, 0.0F), float2(0.0F, pitch.y)), period, figure.turn);
            const metal::float2x2 axes = metal::transpose(tile.stated);
            const Place<2, 2, true, true> place{{{{plane_axis(at, axes[0]) / pitch.x, plane_axis(at, axes[1]) / pitch.y}}}, metal::float2x2(1.0F), tile.cells(), seed, 0U};
            const Dual<2> inward = Cells<>{{}, scatter, 0.0F}(place).border();
            const float rounding = figure.fillet / metal::min(pitch.x, pitch.y) + 0.25F * chill;
            const Dual<2> inset = rounding > 0.0F ? squared(inward) / (length(inward, Dual<2>(rounding)) + rounding) : inward;
            return -expm1(squared(inset) * -16.0F) * (figure.depth * (1.0F - chill));
        };
        const auto printed = [&] {
            constexpr float breadth = 0.0008F;
            const Repeating_guide turned = straight_guide(at, figure.turn, float2(0.0F, girth), period);
            const Dual<2> across = turned.path.across;
            return mound(across - metal::rint(across.value / turned.step.y) * turned.step.y, breadth, at.footprint()) * joint;
        };
        const Dual<2> relief = scatter > 0.0F && pitch.y > 0.0F ? hammered() : engraved();
        return girth > 0.0F && joint != 0.0F ? relief + printed() : relief;
    };
    return figure.pitch.x > 0.0F && figure.depth != 0.0F ? pressed() : Dual<2>();
}

inline auto material_glass_trails::operator()(const Surface_location at, const Pattern_period period) const -> Dual<2> {
    const auto laid = [&] {
        const float pixel = at.footprint();
        const Repeating_lattice tile = repeating(metal::float2x2(float2(drop_spacing, 0.0F), float2(0.0F, spacing)), period, direction + M_PI_2_F);
        const metal::float2x2 axes = metal::transpose(tile.stated);
        const Dual<2> across = plane_axis(at, axes[1]);
        const float line = metal::floor(across.value / spacing);
        const uint filament = pcg(uint3(as_type<uint>(Repeating_lines{tile.stated, tile.rows()}.wrapped(int(line))), seed, 1U)).x;
        const auto swayed = [&] {
            const Place<2, 2, true> place{{{{plane_axis(at, float2(1.0F, 0.0F)), plane_axis(at, float2(0.0F, 1.0F))}}}, metal::float2x2(1.0F), int2(0), 0U, 0U};
            return gradient_noise(filament).repeating(period.length, reach)(place) * (wander / noise_deviation);
        };
        const Dual<2> beside = across - (line + 0.5F) * spacing + (wander > 0.0F ? swayed() : Dual<2>());
        const auto hung = [&] {
            const Dual<2> run = plane_axis(at, axes[0]) / drop_spacing;
            const float place = metal::floor(run.value);
            const float2 draw = unit_draws(tile.wrapped(int2(int(place), int(line))), branch(seed, 2U)).xy;
            const float room = 1.0F - metal::min(2.0F * drop / drop_spacing, 1.0F);
            const Dual<2> from = (run - place - 0.5F - room * (draw.x - 0.5F)) * drop_spacing;
            return mound<2>(length(from, beside), drop * (0.5F + 0.5F * draw.y), pixel) * drop_height;
        };
        const Dual<2> risen = mound(beside, width, pixel) * height;
        const auto merged = [&] {
            const Dual<2> bead = hung();
            return height * drop_height < 0.0F ? risen + bead : drop_height < 0.0F ? min(risen, bead) : max(risen, bead);
        };
        return drop * metal::abs(drop_height) > 0.0F ? merged() : risen;
    };
    return spacing > 0.0F ? laid() : Dual<2>(0.0F);
}

#endif
