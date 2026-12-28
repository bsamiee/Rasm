#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/interlacing.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/materials/structure/solids.h"
#include "graphics/shading/fields/pressing.h"
#include "graphics/shading/fields/rows.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/structure/ridges.h"
#include "graphics/materials/weathering/liquids.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_glass_line_kinds = 2, material_glass_plies = 3 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_glass_constituent : uint32_t {
    material_glass_constituent_wire = material_solid_constituent_count,
    material_glass_constituent_coating,
    material_glass_constituent_backing,
    material_glass_constituent_filler,
    material_glass_constituent_came,
    material_glass_constituent_solder,
    material_glass_constituent_spacer,
    material_glass_constituent_seal,
    material_glass_constituent_frame
} material_glass_constituent;

// --- [MELT]

typedef struct SUBJECT(relief) material_glass_lines {
    float height PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Rise of a line over the glass beside it, 0 for none") USUAL(0.0F, 0.0003F);
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean distance to the next line") USUAL(0.0005F, 0.03F);
    float run PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length over which a line comes and goes, 0 for lines without an end") USUAL(0.0F, 1.0F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Spread of the logarithm of the height between strong lines and faint ones") USUAL(0.0F, 1.2F);
#ifdef __METAL_VERSION__
    auto operator()(const Dual<2> across, const Dual<2> along, const int2 cells, const uint field) const -> Dual<2>;
#endif
} material_glass_lines;

typedef struct SUBJECT(form) material_glass_forming {
    material_glass_lines lines MEANING("Lines the melt kept as it was stretched, broad ones and fine ones between them")[material_glass_line_kinds];
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction a sheet was drawn or its cylinder blown in, which seeds follow too");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Radius a disc was spun out to, whose lines run round it, 0 for a sheet drawn or blown") USUAL(0.05F, 0.7F);
    packed_float2 center PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Middle of that disc, from the middle of the piece where the surface is laid in pieces, each with a disc of its own");
    float wobble PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Deviation of a ring from a circle") USUAL(0.0F, 0.004F);
    float bullion PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Glass left standing at the center") USUAL(0.0F, 0.02F);
    float bullion_radius PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius over which it thins out") USUAL(0.01F, 0.08F);
    float scar PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height of the torn ring where the iron broke off") USUAL(0.0F, 0.004F);
    float scar_radius PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Radius of that scar") USUAL(0.004F, 0.02F);
    float rim PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Rise of the folded edge of a whole disc, 0 for a pane cut from one") USUAL(0.0F, 0.002F);
    float rim_width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Breadth of that fold") USUAL(0.0005F, 0.004F);
    uint32_t seed SEED("Draw of the sheet or the disc");
#ifdef __METAL_VERSION__
    auto guide(const Surface_location at) const -> Strand_guide;
    auto operator()(const Surface_location at, const Pattern_period period) const -> Dual<2>;
#endif
} material_glass_forming;

typedef struct SUBJECT(relief) material_glass_roller {
    field_pressing figure MEANING("Figure engraved in the roller, its lengths in meters");
    float scatter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Irregularity of dishes hammered into the roller by hand, 0 for an engraved figure in ranks");
    float chill PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the figure the melt left unfilled as it set, which lowers it and blunts its seams") USUAL(0.0F, 0.4F);
    float girth PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Travel of the sheet over one turn of the roller, 0 where no joint shows") USUAL(0.3F, 1.5F);
    float joint PARAMETER(parameter_unit_meter, -0.002F, 0.002F, "Height of the line the joint of the engraving prints once a turn") USUAL(-0.0001F, 0.0001F);
    uint32_t seed SEED("Draw of the hammered dishes");
#ifdef __METAL_VERSION__
    auto operator()(const Surface_location at, const Pattern_period period) const -> Dual<2>;
#endif
} material_glass_roller;

typedef struct SUBJECT(light) material_glass_trails {
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between threads of glass that run down the face, 0 for none") USUAL(0.01F, 0.1F);
    float width PARAMETER(parameter_unit_meter, 0.00001F, 0.1F, "Half the width of a thread at a third of its height") USUAL(0.0005F, 0.004F);
    float height PARAMETER(parameter_unit_meter, -0.01F, 0.01F, "Rise of a thread above the face, a groove below 0") USUAL(0.0002F, 0.002F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction from one thread to the next");
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Deviation of a thread from its line") USUAL(0.0F, 0.002F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Length over which it strays") USUAL(0.02F, 0.2F);
    float drop PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Radius of the drops that hang on a thread, 0 for none") USUAL(0.001F, 0.01F);
    float drop_height PARAMETER(parameter_unit_meter, -0.01F, 0.01F, "Rise of a drop above the face") USUAL(0.0003F, 0.003F);
    float drop_spacing PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between drops of one thread") USUAL(0.02F, 0.2F);
    uint32_t seed SEED("Draw of the threads");
#ifdef __METAL_VERSION__
    auto operator()(const Surface_location at, const Pattern_period period) const -> Dual<2>;
#endif
} material_glass_trails;

typedef struct SUBJECT(form) material_glass_ply {
    material_constituent medium MEANING("Glass, interlayer or color of the ply");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Thickness of the ply, 0 for none") USUAL(0.0002F, 0.012F);
} material_glass_ply;

typedef struct SUBJECT(color) material_glass_color {
    material_constituent medium MEANING("Glass the pieces are cut from");
    float share PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Pieces of that glass, over the sum of all shares");
} material_glass_color;

ROWS(material_glass_color);

typedef struct ROLE(substance, 0.5F) SUBJECT(form) material_glass {
    material_solid sheet MEANING("Near ply: its melt, what hangs in it, its cracks and both faces of the pane");
    material_glass_ply plies
        MEANING("Plies behind it in turn, as an interlayer and a second pane, or clear glass under a flash of color. Clear plies in front of a cloudy one color what it sends back")
        [material_glass_plies];
    material_glass_forming forming MEANING("How the maker stretched the melt");
    material_glass_roller roller;
    material_glass_trails trails MEANING("Threads and drops laid on the near face");
    material_face mold MEANING("Form the sheet sagged into in the kiln, which bends both faces alike");
    material_glass_color_rows palette MEANING("Glasses the near ply of a piece is cut from, none for that of the sheet");
    float tint_spread PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation between pieces of the logarithm of the light they absorb") USUAL(0.0F, 0.4F);
    float bleed PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance inside a piece over which fused color thins toward its border, 0 for a cut edge") USUAL(0.0F, 0.004F);
    float rim PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Breadth of the seam or flange along each edge of a piece, 0 for none") USUAL(0.0F, 0.012F);
    float rim_depth PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Further glass light crosses there") USUAL(0.0F, 0.06F);
    uint32_t seed SEED("Draw of the color of a piece");
    uint32_t side PARAMETER(parameter_unit_one, 0, 1, "Face in view: the near one at 0, the far one at 1");
    uint32_t pane PARAMETER(parameter_unit_one, 0, 1, "A body whose far face the model holds at 0, a pane modelled as one face seen from both sides at 1");
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<Pattern_steps, 3>;
    auto dyed(const Surface_state held) const -> material_constituent;
    auto stacked(const material_constituent near, const float depth) const -> struct Glass_stack;
    auto molten(const Surface_location at, const struct Glass_stack stack) const -> material_solid;
#endif
    STAGE
} material_glass;

// --- [IN_THE_SHEET]

typedef struct ROLE(finish, 0.2F) SUBJECT(pattern) material_wires {
    material_interlacing net MEANING("Wires rolled into the sheet, as a square net, a welded one or the hexagons of chicken wire");
    packed_float3 color REFLECTANCE("Reflectance of the metal head-on, linear Rec.709");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the metal");
    float anisotropy PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Stretch of a highlight across the round of a wire");
    float depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth of the net over the thickness");
    float stray PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Standard deviation of the distance the rollers dragged the net from its place");
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<Pattern_steps, 1> { return {{net.step()}}; }
#endif
    STAGE
} material_wires;

typedef struct ROLE(finish, 0.2F) SUBJECT(light) material_fluorescence {
    packed_float3 color TINT("Light given off over white light of the same energy, linear Rec.709");
    float yield PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Photons given off over photons absorbed") USUAL(0.05F, 0.6F);
    float emission PARAMETER(parameter_unit_micrometer, 0.3F, 1.0F, "Mean wavelength of the light given off") USUAL(0.42F, 0.65F);
    packed_float2 band PARAMETER(parameter_unit_micrometer, 0.0F, 1.0F, "Center of the band that excites it, and its width at half height") USUAL(0.03F, 0.45F);
    float absorption PARAMETER(parameter_unit_per_meter, 0.0F, 1000000.0F, "Light the ions absorb at the center of that band, 0 for a glass that never glows") USUAL(1.0F, 2000.0F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance inside the edge of a piece over which trapped light leaves it") USUAL(0.001F, 0.01F);
    STAGE
} material_fluorescence;

typedef struct ROLE(finish, 0.3F) SUBJECT(light) material_temper {
    float wave PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Height of the wave the rollers left in the hot sheet, crest to trough") USUAL(0.0F, 0.00013F);
    float wavelength PARAMETER(parameter_unit_meter, 0.0F, 5.0F, "Travel of the sheet over one turn of a roller") USUAL(0.15F, 0.4F);
    float travel PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the sheet travelled through the furnace");
    packed_float2 jets PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between quench jets across the travel and along it, a zero second distance for air slots that run along")
        USUAL(0.0F, 0.08F);
    float retardation PARAMETER(parameter_unit_micrometer, 0.0F, 5.0F, "Distance light of one polarization falls behind the other between jets, 0 for annealed glass") USUAL(0.0F, 0.2F);
    float drift PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Spread of the logarithm of that distance between places") USUAL(0.0F, 0.6F);
    float polarized PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the arriving light that is polarized, most from clear sky a quarter turn from the sun or through a filter") USUAL(0.0F, 1.0F);
    uint32_t seed SEED("Draw of the quench");
    STAGE
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<Pattern_steps, 2> {
        return {{{float2(wave > 0.0F ? wavelength : 0.0F, 0.0F), float2(0.0F), travel}, grid_steps(retardation > 0.0F ? float2(jets) : float2(0.0F), travel + M_PI_2_F)}};
    }

    auto rolled(const Surface_location at, const Pattern_period period) const -> Dual<2>;
    auto tint(const Surface_location at, const Pattern_period period) const -> float3;
#endif
} material_temper;

// --- [LAID_OVER]

typedef struct ROLE(finish, 0.5F) SUBJECT(light) material_cover_glass {
    material_constituent glass MEANING("Glass, and what holds it down");
    material_face face MEANING("Its near face");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Thickness of the sheet, 0 for none") USUAL(0.002F, 0.01F);
    STAGE
} material_cover_glass;

#ifdef __METAL_VERSION__

struct Glass_stack {
    float3 absorbed MEANING("Light absorbed on one way through the body") = 0.0F;
    float3 scattered = 0.0F;
    float forward = 0.0F;
    float2 bent MEANING("Index and dispersion, each by the thickness that has it") = 0.0F;
    float thickness = 0.0F;
    float clouded MEANING("Turns light has lost its way by on one way through the body") = 0.0F;
    float3 tint MEANING("Light absorbed on one way through the clear plies in front of it") = 0.0F;
    float front MEANING("Thickness of those plies") = 0.0F;

    auto medium(const material_constituent otherwise) const -> material_constituent {
        const float inverse = safe_div(1.0F, thickness);
        const float turned = metal::dot(scattered, float3(1.0F / 3.0F));
        const auto stacked = [&] {
            const auto body = otherwise.attenuating(absorbed * inverse, scattered * inverse, safe_div(forward, turned));
            return with<&material_constituent::ior, &material_constituent::dispersion>(body, bent.x * inverse, bent.y * inverse);
        };
        return thickness > 0.0F ? stacked() : otherwise;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STRETCHED_MELT]

inline auto material_glass_lines::operator()(const Dual<2> across, const Dual<2> along, const int2 cells, const uint field) const -> Dual<2> {
    constexpr float grouped = 0.2F;
    const int groups = cells.x > 0 ? metal::max(int(metal::rint(grouped * float(cells.x))), 1) : 0;
    const auto drawn_at = [&](const Dual<2> place, const int count, const uint stream) {
        return gradient_noise(branch(field, stream)).tiled(int2(count, cells.y))(Place<2, 2, true>{{{{place, along}}}, metal::float2x2(1.0F), int2(0), 0U, 0U});
    };
    const Dual<2> line = drawn_at(across, cells.x, 1U) * (0.5F * height);
    return spread > 0.0F ? line * exp(drawn_at(across * (groups > 0 ? float(groups) / float(cells.x) : grouped), groups, 2U) * spread - 0.5F * spread * spread) : line;
}

inline auto material_glass_forming::guide(const Surface_location at) const -> Strand_guide {
    const auto spun = [&] {
        const Strand_guide polar = round_guide(at, float2(center));
        return wobble > 0.0F ? polar.steered(unit_fields(at, 0.5F * radius, 1.0F, branch(seed, 1U))[0] * wobble) : polar;
    };
    return radius > 0.0F ? spun() : straight_guide(at, direction);
}

inline auto material_glass_forming::operator()(const Surface_location at, const Pattern_period period) const -> Dual<2> {
    const Strand_guide path = guide(at);
    const auto middle = [&] {
        const auto torn = [&] {
            constexpr float2 lip(0.72F, 0.14F);
            constexpr float crispness = 4.5F;
            const Dual<2> jag = unit_fields(at, 0.35F * scar_radius, 0.5F, branch(seed, 2U))[0];
            const Dual<2> away = path.across - (lip.x + jag * lip.y) * scar_radius;
            return max(1.0F - abs(away) * (crispness / scar_radius), 0.0F) * max(0.7F + jag * 0.4F, 0.0F) * scar;
        };
        const auto folded = [&] { return exp(-squared((path.across - radius + rim_width) * (2.0F / rim_width))) * rim; };
        const Dual<2> thinned = bullion * bullion_radius > 0.0F ? exp(-squared(path.across / bullion_radius)) * bullion : Dual<2>();
        return thinned + (scar * scar_radius > 0.0F ? torn() : Dual<2>()) + (rim * rim_width > 0.0F ? folded() : Dual<2>());
    };
    return fold(Steps<material_glass_line_kinds>(), radius > 0.0F ? middle() : Dual<2>(), [&](const uint index, const Dual<2> held) {
        const material_glass_lines own = lines[index];
        const uint field = branch(seed, index + 3U);
        const auto round = [&] {
            const int arcs = own.run > 0.0F ? int(metal::max(metal::rint(math_tau * radius / own.run), 1.0F)) : 0;
            return own(path.across / own.pitch, path.along * float(arcs), int2(0, arcs), field);
        };
        const auto straight = [&] {
            const Repeating_lattice tile = repeating(metal::float2x2(float2(own.pitch, 0.0F), float2(0.0F, own.run)), period, direction + M_PI_2_F);
            const metal::float2x2 axes = metal::transpose(tile.stated);
            return own(plane_axis(at, axes[0]) / own.pitch, plane_axis(at, axes[1]) * safe_div(1.0F, own.run), tile.cells(), field);
        };
        return own.height * own.pitch > 0.0F ? held + (radius > 0.0F ? round() : straight()) : held;
    });
}

// --- [IMPRESSED_FIGURES]

inline auto material_glass_roller::operator()(const Surface_location at, const Pattern_period period) const -> Dual<2> {
    const auto pressed = [&] {
        const float2 pitch(figure.pitch);
        const auto engraved = [&] {
            const auto filled_in = with<&field_pressing::depth, &field_pressing::fillet>(figure, figure.depth * (1.0F - chill), figure.fillet + 0.25F * chill * pitch.x);
            return filled_in(at, period, figure.corners.first);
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
        const uint filament = pcg(uint3(as_type<uint>(wrapped_index(int(line), tile.rows())), seed, 1U)).x;
        const auto swayed = [&] {
            const Place<2, 2, true> place{{{{plane_axis(at, float2(1.0F, 0.0F)), plane_axis(at, float2(0.0F, 1.0F))}}}, metal::float2x2(1.0F), int2(0), 0U, 0U};
            return gradient_noise(filament).repeating(period.length, reach)(place) * wander;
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

// --- [PANE]

inline auto material_glass::spacings() const -> metal::array<Pattern_steps, 3> {
    return {
        {roller.figure.steps(),
            grid_steps(float2(0.0F, roller.joint != 0.0F ? roller.girth : 0.0F), roller.figure.turn),
            grid_steps(trails.spacing > 0.0F ? float2(trails.drop_spacing, trails.spacing) : float2(0.0F), trails.direction + M_PI_2_F)}
    };
}

[[gnu::always_inline]] inline auto material_glass::dyed(const Surface_state held) const -> material_constituent {
    const float4 draw = unit_draws(held.unit.own.element, seed, 1U);
    const Steps<field_rows_limit> colors(palette.count);
    const auto weight = [&](const uint index) { return palette.first[index].share; };
    const float total = fold(colors, 0.0F, [&](const uint index, const float sum) { return sum + weight(index); });
    const auto cut = [&] { return palette.first[weighted_index(colors, draw.x, total, weight)].medium; };
    const material_constituent chosen = (total > 0.0F ? cut() : sheet.matrix).solved();
    const float strength = metal::exp(tint_spread * normal_quantile(draw.y)) * (bleed > 0.0F ? 1.0F - 0.5F * metal::exp(metal::min(held.edge.value, 0.0F) / bleed) : 1.0F);
    return strength != 1.0F ? chosen.attenuating(float3(chosen.absorption) * strength, float3(chosen.scattering), chosen.asymmetry) : chosen;
}

inline auto material_glass::stacked(const material_constituent near, const float depth) const -> Glass_stack {
    constexpr uint count = material_glass_plies + 1U;
    constexpr float cloudy = 0.25F;
    return fold(Steps<count>(), Glass_stack{}, [&](const uint index, const Glass_stack held) {
        const uint place = side > 0U ? count - 1U - index : index;
        const material_constituent medium = place > 0U ? plies[place - 1U].medium.solved() : near;
        const float crossed = place > 0U ? plies[place - 1U].thickness : depth;
        const float3 turned = crossed * float3(medium.scattering);
        const float mean = metal::dot(turned, float3(1.0F / 3.0F));
        const float clouded = (1.0F - medium.asymmetry) * mean;
        const bool covered = clouded >= cloudy && held.clouded < cloudy;
        const Glass_stack below = covered ? Glass_stack{.tint = held.absorbed, .front = held.thickness} : held;
        return Glass_stack{
            below.absorbed + crossed * float3(medium.absorption),
            below.scattered + turned,
            below.forward + medium.asymmetry * mean,
            below.bent + crossed * float2(medium.ior, medium.dispersion),
            below.thickness + crossed,
            below.clouded + clouded,
            below.tint,
            below.front
        };
    });
}

[[gnu::always_inline]] inline auto material_glass::molten(const Surface_location at, const Glass_stack stack) const -> material_solid {
    material_solid body = with<&material_solid::matrix, &material_solid::thickness>(sheet, stack.medium(sheet.matrix), stack.thickness);
    const float stretched = forming.radius > 0.0F ? math_tau * forming.guide(at).along.value + M_PI_2_F : forming.direction;
    each(Steps<material_solid_inclusions>(), [&](const uint index) { body.inclusions[index].direction += stretched; });
    each(Steps<2U>(side > 0U ? 2U : 0U), [&](const uint index) {
        const material_face opposite = sheet.faces[1U - index];
        body.faces[index] = opposite;
    });
    return body;
}

[[gnu::always_inline]] inline auto material_glass::operator()(const Surface_state held) const -> Surface_state {
    const uint piece = held.unit.own.element;
    const bool turned = side > 0U;
    const auto own = with<&material_glass_forming::seed>(forming, forming.seed ^ piece);
    const Surface_state melt = piece > 0U && forming.radius > 0.0F ? held.with<&Surface_state::stock>(held.unit.within * wall_axes) : held;
    const Glass_stack stack = stacked(dyed(held), sheet.thickness + (rim > 0.0F ? unit_coverage(-held.edge - rim, 0.5F * rim).value * rim_depth : 0.0F));
    const material_solid body = molten(melt.stock, stack);
    const auto formed = [&](const Surface_state at) {
        const Dual<2> figure = roller(at.stock, at.period) + own(at.stock, at.period) + trails(at.stock, at.period);
        const Surface_state made = body.formed(at, turned ? Dual<2>() : figure);
        const auto thickened = [&] { return material_constituent::of(made.surface).filling(made.surface, metal::max(made.surface.thickness + figure.value, 0.0F)); };
        const auto shown = turned && figure.value != 0.0F ? thickened() : made.surface;
        const auto cased = stack.front > 0.0F ? overlaid(shown, metal::exp(-2.0F * stack.tint), shown.ior, body.faces[0].roughness, stack.front) : shown;
        return made.with<&Surface_state::surface, &Surface_state::height>(cased, made.height - stack.front).raised(mold(at.stock, branch(mold.seed, 1U)));
    };
    const Surface_state made = body.cleaved(melt, formed);
    return made.with<&Surface_state::stock, &Surface_state::surface, &Surface_state::pieces>(
        held.stock, pane > 0U ? sheeted(made.surface) : made.surface, piece > 0U ? made.pieces.parted(held.unit.piece(held.edge)) : made.pieces);
}

// --- [IN_THE_SHEET]

[[gnu::always_inline]] static inline auto behind_glass(const Surface_state held, const float depth, const metal_surface_properties body, const Dual<2> area, const uint kind) -> Surface_state {
    const auto& glass = held.surface;
    const float below = depth * glass.thickness;
    const auto seen = below > 0.0F ? overlaid(body, material_constituent::of(glass).transmitted(2.0F * below).rgb, glass.ior, glass.roughness, below) : body;
    return held.replaced(seen, area, kind).with<&Surface_state::height>(select(held.height, held.height - below, area.value > 0.5F));
}

[[gnu::always_inline]] inline auto material_wires::operator()(const Surface_state held) const -> Surface_state {
    const auto meshed = [&] {
        const float reach = 4.0F * net.ways.first[0].pitch;
        const Dual<2> dragged = material_roughness{.amplitude = stray, .wavelength = reach, .hurst = 2.0F, .ductility = 1.0F}(held.stock, net.seed);
        const Interlacing_sample seen = net(held.stock.moved(float3(1.0F, 1.0F, 0.0F), dragged), held.period);
        const auto wire = with<&metal_surface_properties::anisotropy>(metallic_beneath(held.surface, float3(color), roughness, 0.0F), seen.heading * -anisotropy);
        return behind_glass(held, depth, wire, seen.area, material_glass_constituent_wire);
    };
    return net.ways.count > 0U ? meshed() : held;
}

[[gnu::always_inline]] inline auto material_fluorescence::operator()(const Surface_state held) const -> Surface_state {
    const auto glowing = [&] {
        const auto& surface = held.surface;
        const float index = metal::max(surface.ior, 1.0F);
        const float cone = 1.0F - metal::sqrt(metal::max(1.0F - 1.0F / (index * index), 0.0F));
        const float lost = 1.0F - material_constituent::of(surface).transmitted(surface.thickness).a;
        const float facing = 0.5F * metal::mix(cone, 1.0F, lost);
        const float2 half_extent = float3(held.unit.half_extent).xy;
        const float gathered = metal::all(metal::isfinite(half_extent)) && reach > 0.0F ? half_extent.x * half_extent.y / ((half_extent.x + half_extent.y) * reach) : 0.0F;
        const float edging = (1.0F - 2.0F * facing) * gathered * metal::exp(safe_div(metal::min(held.edge.value, 0.0F), reach, -INFINITY));
        const float strongest = metal::max3(color.x, color.y, color.z);
        const float returned = yield * band.x / emission * -expm1(-absorption * surface.thickness) * (facing + edging) * strongest;
        return with<&metal_surface_properties::fluorescence, &metal_surface_properties::fluorescence_band>(surface, float4(float3(color) / strongest, metal::saturate(returned)), float2(band));
    };
    return absorption * yield > 0.0F ? held.with<&Surface_state::surface>(glowing()) : held;
}

inline auto material_temper::rolled(const Surface_location at, const Pattern_period period) const -> Dual<2> {
    const auto waved = [&] {
        const Dual<2> phase = plane_axis(at, metal::transpose(repeating(spacings()[0], period).stated)[0]) * (math_tau / wavelength);
        const float cosine = metal::cos(phase.value);
        return phase.mapped(cosine, -metal::sin(phase.value), -cosine) * (0.5F * wave * frequency_clamp(at.footprint() / wavelength));
    };
    return wave * wavelength > 0.0F ? waved() : Dual<2>();
}

inline auto material_temper::tint(const Surface_location at, const Pattern_period period) const -> float3 {
    constexpr float grouped = 4.0F;
    const float2 place = repeating(spacings()[1], period).stated * at.point.xy;
    const float pixel = at.footprint();
    const auto between = [&](const float way, const float pitch) {
        const float sine = metal::sinpi(way / pitch);
        return pitch > 0.0F ? metal::mix(0.5F, sine * sine, frequency_clamp(pixel / pitch)) : 0.0F;
    };
    const float cooled = (1.0F - between(place.x, jets.x)) * (1.0F - between(place.y, jets.y));
    const float delay = retardation * (1.0F - cooled) * uneven(at.point, grouped * metal::max(jets.x, jets.y), brownian, drift, pixel, seed);
    const float3 crossed = metal::sinpi(delay / rgb_wavelengths);
    return 1.0F - polarized * crossed * crossed;
}

[[gnu::always_inline]] inline auto material_temper::operator()(const Surface_state held) const -> Surface_state {
    const auto strained = [&] {
        const auto& surface = held.surface;
        const float3 seen = tint(held.stock, held.period);
        const float3 cleared = surface.transmission.rgb * metal::powr(seen, float3(safe_div(surface.transmission_depth, surface.thickness)));
        return with<&metal_surface_properties::transmission, &metal_surface_properties::specular>(
            surface, float4(cleared, surface.transmission.a), float4(surface.specular.rgb * seen, surface.specular.a));
    };
    const Surface_state waved = held.raised(rolled(held.stock, held.period));
    return retardation * polarized > 0.0F ? waved.with<&Surface_state::surface>(strained()) : waved;
}

// --- [LAID_OVER]

[[gnu::always_inline]] inline auto material_cover_glass::operator()(const Surface_state held) const -> Surface_state {
    const auto covered = [&] {
        const Dual<2> inside = unit_coverage(held.edge);
        const Dual<2> top = max((metal::isfinite(held.bed.value) ? held.bed : Dual<2>()) + face(held.site, face.seed) + thickness, held.coat);
        const auto below = submerged(held.surface, glass, face.roughness, top.value - held.coat.value);
        return held.with<&Surface_state::surface, &Surface_state::coat>(phase_mixed(held.surface, below, inside.value), mix(held.coat, top, inside));
    };
    return thickness > 0.0F ? covered() : held;
}

#endif
