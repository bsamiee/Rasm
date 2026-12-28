#pragma once

#include "cordage.h"
#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/materials/fibers/strands.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/textures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_laid_layers = 6 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [LINES]

typedef struct SUBJECT(pattern) material_stitch_lines {
    simd_float2 pitch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between the straight lines of each direction, 0 for a direction without") USUAL(0.0002F, 0.15F);
    simd_float2 direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction those lines run in");
    simd_float2 stagger PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Start of each line after the one before, in stitches") USUAL(0.0F, 0.5F);
    simd_uint2 late MEANING("Lines of each direction that start half a stitch late, one bit each");
    simd_uint2 round PARAMETER(parameter_unit_one, 0, 32, "Lines after which that order comes back, 0 where every line starts alike");
    field_stroke path MEANING("Drawn lines, each with a whole number of stitches from one corner to the next. A waypoint with a width gives the stitches that width. Where two lines cross, the one "
                              "whose waypoints stand higher there lies on top, the later one where they stand alike, and both lie over the straight ones");
    material_guide figure PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Distance from the edge of the area worked, below 0 inside. The whole face where it follows no field");
    float stitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length of a stitch along its line, or from one bead to the next") USUAL(0.0004F, 0.01F);
    float echo PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between the rows that follow each drawn line on either side, 0 for the line alone") USUAL(0.0002F, 0.02F);
    uint32_t echoes PARAMETER(parameter_unit_one, 0, 1024, "Rows on either side of it");
    uint32_t returning PARAMETER(parameter_unit_one, 0, 1, "1 where one cord runs through those rows and turns back in a hairpin at the ends of the line");
#ifdef __METAL_VERSION__
    auto drawn() const -> bool { return path.waypoints.count > 1U; }

    auto sewn() const -> bool { return metal::any(pitch > 0.0F) || drawn(); }

    auto widest() const -> float { return drawn() ? 2.0F * path.width * path.tree().widest() : 0.0F; }

    auto covering(const Surface_location& at) const -> Dual<2> { return figure.stated() ? shape_coverage(figure.edge(at)) : Dual<2>(1.0F); }

    auto holds(struct Stitch_station own, float width, float3 point) const -> bool;
    auto spacings(float step, float cycle = 1.0F) const -> metal::array<shading_pattern_steps, 3>;
    auto laid(Pattern_period period, float step, uint seed, float cycle = 1.0F, float width = 0.0F, float thickness = 0.0F) const -> struct Stitch_rows;
#endif
} material_stitch_lines;

// --- [LAID_WORK]

typedef struct ROLE(finish, 0.05F) SUBJECT(pattern) material_laid_work {
    material_stitch_lines lines
        MEANING("Lines the cords lie along. Every other layer takes the second direction where one is stated. A stitch dives at both its ends, one of no length runs from edge to edge");
    material_cord_rows cords MEANING("Threads, cords, ropes or wires laid side by side, and those that mend them. The first is the one laid where no order names another");
    material_cord_run_rows turns MEANING("Order the cords are laid in, line beside line, none for the first cord throughout");
    material_strand_stretch_rows stretches MEANING("Stretches of single cords cut out, or mended with another cord");
    material_strand_wear wear;
    uint32_t layers PARAMETER(parameter_unit_one, 0, material_laid_layers, "Layers in sight over the ground, at least 1. Layers of one direction lie in the grooves of the one below");
    float sinking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far tension draws a layer into the one below, 0 where round cords only touch") USUAL(0.0F, 0.4F);
    float loft PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height of the padding under the middle of the area") USUAL(0.0002F, 0.002F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of where a cord ends, in pitches") USUAL(0.1F, 0.5F);
    uint32_t seed SEED("Draw of the cords");
    STAGE
#ifdef __METAL_VERSION__
    auto step() const -> float { return lines.stitch > 0.0F || cords.count == 0U ? lines.stitch : cords.first[0].repeat(); }

    auto spacings() const -> metal::array<shading_pattern_steps, 3> { return lines.spacings(step(), metal::max(Cordage::cycle(turns), 1.0F)); }
#endif
} material_laid_work;

// --- [STITCHES]

typedef struct SUBJECT(relief) material_wadding {
    float loft PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height between the seams, 0 for cloth sewn without") USUAL(0.002F, 0.02F);
    float fullness PARAMETER(parameter_unit_one, 1.0F, 8.0F, "Section between them, round at 2 and flat on top above it");
    float reach PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from a seam at which it stands at its height, 0 for halfway to the next straight line") USUAL(0.01F, 0.08F);
} material_wadding;

typedef struct ROLE(finish, 0.05F) SUBJECT(pattern) material_stitching {
    material_stitch_lines lines;
    material_cord_rows cords MEANING("Threads of the stitches, and those that mend them, none for a welded seam. The first is the one sewn where no order names another");
    material_cord_run_rows turns MEANING("Order the threads are taken in, line beside line and one drawn line after the other, none for the first thread throughout");
    material_strand_stretch_rows stretches MEANING("Stretches of single lines whose stitches came out, or were sewn anew with another thread");
    material_strand_wear wear;
    material_course stitch
        MEANING("Course of the thread through one stitch: along in stitch lengths, across in stitch widths, up in thicknesses of the thread over what it is sewn on, below 0 under it");
    material_wadding wadding MEANING("Padding the seams of a quilt go through");
    float width PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of a stitch across its line, where no waypoint states one") USUAL(0.001F, 0.01F);
    float loft PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height of the padding under the middle of a wide stitch") USUAL(0.0F, 0.002F);
    float sinking PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth the thread draws the cloth down along itself") USUAL(0.0F, 0.0005F);
    float pucker PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height of the gathers each stitch draws up beside its line") USUAL(0.0F, 0.0005F);
    float gather PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance from the stitches the cloth is disturbed over") USUAL(0.001F, 0.01F);
    float gathering PARAMETER(
        parameter_unit_meter, 0.0F, 0.1F, "Distance between the gathers of a full cloth drawn up on its thread, two running into one farther from the seam, 0 for one to each stitch")
        USUAL(0.0008F, 0.002F);
    float pull PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Distance the thread draws the cloth in from either side, which material_drawn_cloth gives the yarns") USUAL(0.0F, 0.0005F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of a stitch from its place, in stitch lengths") USUAL(0.0F, 0.08F);
    uint32_t seed SEED("Draw of the stitches");
    STAGE
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<shading_pattern_steps, 3> { return lines.spacings(lines.stitch, metal::max(Cordage::cycle(turns), 1.0F)); }

    auto segments() const -> uint { return metal::subsat(stitch.points.count, 1U); }

    auto threaded() const -> bool { return cords.count > 0U && cords.first[0].strand.diameter > 0.0F && stitch.drawn(); }

    auto thickness() const -> float { return threaded() ? 2.0F * cords.first[0].formed().rise : 0.0F; }

    auto spread() const -> float {
        return fold(Steps<field_rows_limit>(stitch.points.count), 0.0F, [&](const uint index, const float held) {
            return metal::max(held, metal::abs(stitch.point(index).y) * float(stitch.point(index).z > 0.0F));
        });
    }

    auto breadth() const -> float { return spread() * metal::max(width, lines.widest()); }

    auto rows(Pattern_period period) const -> struct Stitch_rows;

private:
    auto drawn(Surface_location at, const struct Stitch_rows& rows) const -> struct Drawn_cloth;
    auto sewn(const Surface_state& ground, const struct Stitch_rows& rows) const -> Surface_state;
#endif
} material_stitching;

typedef struct ROLE(finish, 0.05F) SUBJECT(pattern) material_drawn_cloth {
    material_stitching stitching MEANING("Stitches to come, laid before the cloth so its yarns crowd toward them");
    STAGE
} material_drawn_cloth;

// --- [BEADS]

typedef struct SUBJECT(form) material_trimming {
    packed_float3 color COLOR("Color of the body, or of its metal, linear Rec.709");
    float metallic PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light it mirrors as metal, plain plastic or glass at 0");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of its polish") USUAL(0.05F, 0.4F);
    float clarity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light a clear body lets through") USUAL(0.0F, 0.9F);
    float film PARAMETER(parameter_unit_micrometer, 0.0F, 10.0F, "Thickness of a film that gives colors changing with the view, 0 for none") USUAL(0.0F, 0.6F);
    float film_ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Refractive index of that film") USUAL(1.3F, 2.4F);
    packed_float3 core COLOR("Color of the opaque glass, paint or metal that lines a clear body, linear Rec.709");
    float lining PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Radius of that core over the radius of the body, 0 for none") USUAL(0.3F, 0.7F);
#ifdef __METAL_VERSION__
    MEANING("Radius the core seems to have from outside, over that of the body") auto magnified() const -> float { return metal::min(1.5F * lining, 1.0F); }

    auto surface(float tone, float cored) const -> shading_surface_properties;
#endif
} material_trimming;

typedef struct ROLE(finish, 0.1F) SUBJECT(pattern) material_beadwork {
    material_stitch_lines lines MEANING("Lines the pieces are sewn along, one to a stitch. A flat one hangs a quarter turn from its line, over the line below");
    material_trimming face MEANING("Bead, or the side of a sequin seen while it hangs");
    material_trimming back MEANING("Side of a sequin seen once it is brushed over");
    material_guide brushed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sequins a hand has turned over, read where each one is sewn. Those at the edge of a stroke stand up");
    float radius PARAMETER(parameter_unit_meter, 0.0002F, 0.1F, "Half the width of a piece along its line") USUAL(0.0005F, 0.01F);
    float elongation PARAMETER(parameter_unit_one, 0.1F, 10.0F, "Size of a piece across its line over that width") USUAL(0.3F, 2.0F);
    float squareness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Outline of a piece from an oval at 0 to a rectangle at 1");
    float body PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Thickness of a bead over its size across the thread that runs through it, 1 for a round one and 0 for a sequin");
    float hole PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Radius of the hole of a sequin over that of the piece") USUAL(0.1F, 0.3F);
    float seat PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Place of the thread from the middle of the piece at 0 to its top at 1");
    float cup PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Slope of the wall of a cupped sequin, 0 for a flat one") USUAL(0.0F, 0.5F);
    uint32_t facets PARAMETER(parameter_unit_one, 0U, 32U, "Flat facets pressed into that wall or cut around a bead, 0 for a round one");
    float lean PARAMETER(parameter_unit_radian, 0.0F, 1.0F, "Standard deviation of the lean of a sequin, which makes each flash alone, or of the turn of a bead against its thread") USUAL(0.03F, 0.3F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Standard deviation of size between pieces") USUAL(0.0F, 0.08F);
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of tone between pieces") USUAL(0.0F, 0.2F);
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Thickness of a sequin") USUAL(0.00005F, 0.0003F);
    packed_float3 thread_color COLOR("Color of the thread that runs from piece to piece, linear Rec.709");
    float thread_diameter PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Diameter of that thread") USUAL(0.0001F, 0.0003F);
    uint32_t seed SEED("Draw of the pieces");
    STAGE
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<shading_pattern_steps, 3> { return lines.spacings(lines.stitch); }
#endif
} material_beadwork;

#ifdef __METAL_VERSION__

struct Stitch_station {
    float number;
    metal::array<float4, 4> holes MEANING("Its own two holes between those of its neighbors, each in meters from the place sampled, then the way its line runs there");

    auto middle() const -> float2 { return 0.5F * (holes[1].xy + holes[2].xy); }

    auto sides(const float width) const -> metal::float2x2 {
        const float2 chord = holes[2].xy - holes[1].xy;
        return {chord, width * safe_normalize(float2(-chord.y, chord.x))};
    }

    MEANING("Place this many stitches along and meters across, from the place sampled. A stitch runs straight from hole to hole and spreads square to its line") auto placed(
        const float along, const float across) const -> float2 {
        const float before = metal::clamp(metal::floor(along), -1.0F, 1.0F);
        const float4 from = holes[uint(before + 1.0F)];
        const float4 to = holes[uint(before + 2.0F)];
        const float2 way = safe_normalize(metal::mix(from.zw, to.zw, metal::saturate(along - before)));
        return metal::mix(from.xy, to.xy, along - before) + across * float2(-way.y, way.x);
    }
};

struct Stitch_line {
    float number MEANING("Its number, the same in every tile");
    Dual<2> along MEANING("Meters from the start of its first stitch");
    Dual<2> across;
    uint4 draw;
    float2 heading;
    float step MEANING("Length of a stitch along it");
    uint way MEANING("Direction of a straight line, 2 for a drawn one");
    float pitch MEANING("Meters to the line beside it, 0 for a drawn one") = 0.0F;
    float round MEANING("Meters after which it comes back to its start on the tile, 0 for never") = 0.0F;
    float width MEANING("Width of a stitch across it") = 0.0F;
    float count MEANING("Stitches from one corner to the next, 0 for a line without end") = 0.0F;
    float begun MEANING("Meters along the drawing to the first of them") = 0.0F;
    uint leaf MEANING("Piece of the drawing the place lies on") = 0U;
    float2 drawing MEANING("Place asked about, in the copy of the drawing it was found in") = 0.0F;
    float beside MEANING("Meters its row lies to the left of the drawing, or to the right below 0") = 0.0F;
    float2 turned MEANING("Meters it runs on past its start and its end, round a hairpin") = 0.0F;
    Dual<2> over MEANING("Share of its thickness it climbs, 1 where it crosses a line drawn before it") = 0.0F;

    auto apart() const -> Dual<2> { return count > 0.0F ? min(along + turned.x, step * count + turned.y - along) : Dual<2>(0x1p20F); }

    auto within(const float fade) const -> Dual<2> { return fade > 0.0F ? smoothstep(-fade, 0.0F, apart()) : Dual<2>(float(apart().value >= 0.0F)); }
};

struct Stitch_pass {
    uint leaf;
    uint contour;
    float along MEANING("Meters along its drawn line");
    float share MEANING("Share of its piece of the drawing before it");
    float2 beside MEANING("Meters from the line to the place asked about, along it past an end and then across it");
    float2 heading;
    float2 drawing;
    float level MEANING("Height the drawing states there, by which one line passes over another");

    MEANING("How far it climbs a line across this way that lies so far to its side here") auto over(const float2 aside, const float distance, const float climb) const -> Dual<2> {
        const float slant = metal::dot(aside, heading);
        const Dual<2> apart(distance - beside.y * metal::dot(aside, float2(-heading.y, heading.x)), slant * heading);
        return climb > 0.0F ? slant * slant * (1.0F - smoothstep(0.0F, climb, abs(apart))) : Dual<2>();
    }

    MEANING("How far it climbs another line it passes over within this distance") auto over(const Stitch_pass other, const float climb) const -> Dual<2> {
        const bool later = contour != other.contour ? contour > other.contour : along - other.along > 4.0F * climb;
        const bool above = level != other.level ? level > other.level : later;
        return above ? over(float2(-other.heading.y, other.heading.x), other.beside.y, climb) : Dual<2>();
    }
};

struct Stitch_passes {
    static constexpr constant uint most = 12U;

    metal::array<Stitch_pass, most> found;
    uint count = 0U;
};

struct Stitch_rows {
    static constexpr constant uint most = 11U;

    metal::array<Laid_rows, 2> rows;
    uint2 late;
    uint2 round;
    Path_tree tree;
    float2 repeat MEANING("Tile of the drawing as stated, 0 for none");
    float2 scale MEANING("Meters in that tile for each on the cloth");
    float step;
    float width MEANING("Width of a stitch where no waypoint states one");
    float factor MEANING("On the widths of waypoints");
    float climb MEANING("Distance over which a drawn line climbs one it crosses, 0 where none does");
    float echo MEANING("Meters between the rows beside a drawn line");
    float echoes;
    uint seed;
    bool returning;
    bool drawn;

    auto key(const Stitch_line& line, const float at) const -> uint4 {
        const int place = line.way < 2U ? wrapped_index(int(at), int(metal::rint(rows[line.way].lap.round / rows[line.way].step))) : int(at);
        return pcg(uint4(line.draw.x, as_type<uint>(place), seed, line.way));
    }

    auto covered(const Stitch_line& line, const float band, const float pixel, const float lines = 1.0F) const -> Dual<2> {
        const float blur = metal::max3(line.pitch > 0.0F ? metal::min(pixel, lines * line.pitch) : pixel, 0.01F * band, FLT_EPSILON);
        return smoothstep(-0.5F, 0.5F, (0.5F * band - abs(line.across)) / blur) * line.within(pixel) * metal::min(1.0F, band / blur);
    }

    MEANING("Folds the lines that pass within reach of a place") template <typename State, typename Step>
    [[gnu::always_inline]] auto visited(const float2 point, const float reach, const State start, const Step visit, const uint ways = 7U, const float offset = 0.0F, const uint stream = 0U) const
        -> State;

    MEANING("Folds the stitches of a line that can reach a place") template <typename State, typename Step>
    [[gnu::always_inline]] auto stitched(const Stitch_line& line, const State start, const Step visit) const -> State {
        const float first = metal::floor(line.along.value / line.step) - 1.0F;
        const auto near = holes(line, first - 1.0F);
        return fold(Steps<3U>(), start, [&](const uint index, const State held) __attribute__((always_inline)) {
            const float number = first + float(index);
            return line.count == 0.0F || (number >= 0.0F && number < line.count) ? visit(held, Stitch_station{number, {{near[index], near[index + 1U], near[index + 2U], near[index + 3U]}}}) : held;
        });
    }

private:
    auto straight(const uint way, const float2 point, const float number, const float offset, const uint stream) const -> Stitch_line;
    auto followed(const Stitch_passes& passes, const uint index, const float2 point, const float offset) const -> Stitch_line;
    auto echoed(const Stitch_line& line, const Stitch_pass pass, const float row) const -> Stitch_line;
    auto passes(const float2 point, const float reach) const -> Stitch_passes;
    auto holes(const Stitch_line& line, const float first) const -> metal::array<float4, 6>;
};

struct Drawn_cloth {
    Dual<2> rise = 0.0F;
    Dual<2> holes = 0.0F;
    Dual<2> cushion = 1.0F;
};

struct Sewn_piece {
    Dual<2> rise = -0x1p20F;
    Dual<2> cover = 0.0F;
    Dual<2> thread_cover = 0.0F;
    uint4 key = 0U;
    bool turned = false;
    float cored MEANING("Share of the pixel that sees the core of a clear bead") = 0.0F;
};

struct Sewn_pieces {
    Sewn_piece upper;
    Sewn_piece lower;

    [[gnu::always_inline]] auto joined(const Sewn_piece& next) const -> Sewn_pieces {
        const bool highest = next.rise.value > upper.rise.value;
        return next.cover.value <= 0.0F ? *this : highest ? Sewn_pieces{next, upper} : next.rise.value > lower.rise.value ? Sewn_pieces{upper, next} : *this;
    }

    auto rise() const -> Dual<2> {
        const auto stood = [](const Sewn_piece& piece) { return piece.cover.value > 0.0F ? piece.rise : Dual<2>(); };
        return mix(lower.cover * stood(lower), stood(upper), upper.cover);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LINES]

inline auto material_stitch_lines::holds(const Stitch_station own, const float width, const float3 point) const -> bool {
    return !figure.stated() || figure.mean(point + float3(own.middle(), 0.0F), own.sides(width)) <= 0.0F;
}

inline auto material_stitch_lines::spacings(const float step, const float cycle) const -> metal::array<shading_pattern_steps, 3> {
    const auto sown = [&](const uint way) {
        const float2 next = float2(stagger[way] * step, pitch[way]) * cycle * float(metal::max(round[way], 1U));
        return pitch[way] > 0.0F ? shading_pattern_steps{float2(step, 0.0F), next, direction[way]} : shading_pattern_steps{};
    };
    return {{sown(0U), sown(1U), drawn() ? grid_steps(float2(path.period)) : shading_pattern_steps{}}};
}

[[gnu::always_inline]] inline auto material_stitch_lines::laid(const Pattern_period period, const float step, const uint seed, const float cycle, const float width, const float thickness) const
    -> Stitch_rows {
    return by_reference([&]() __attribute__((always_inline)) -> Stitch_rows {
        constexpr float climbing = 2.5F;
        const float length = metal::max(step, FLT_EPSILON);
        const auto rowed = [&](const uint way) {
            return pitch[way] > 0.0F ? Laid_rows::fitted(direction[way], length, pitch[way], period, stagger[way] * length, cycle * float(metal::max(round[way], 1U))) : Laid_rows{};
        };
        const float2 stated(path.period);
        const float2 tile = Lattice_repeat::fitted(period, stated).pitch;
        return {
            {{rowed(0U), rowed(1U)}},
            late,
            round,
            path.tree(),
            stated,
            safe_div(stated, tile, float2(1.0F)),
            length,
            width,
            path.width,
            climbing * thickness,
            echo,
            echo > 0.0F ? float(echoes) : 0.0F,
            seed,
            returning != 0U,
            drawn()
        };
    });
}

[[gnu::always_inline]] inline auto Stitch_rows::straight(const uint way, const float2 point, const float number, const float offset, const uint stream) const -> Stitch_line {
    const auto& laid = rows[way];
    const Laid_row own = laid.row(point, number, offset, branch(seed, 2U * stream + way));
    const uint place = uint(wrapped_index(int(own.number), int(round[way])));
    const Dual<2> along = own.along - 0.5F * laid.step * float(round[way] > 0U ? (late[way] >> place) & 1U : 0U);
    return {own.number, along, own.across, own.draw, laid.axes[0], laid.step, way, laid.pitch, laid.lap.round, width};
}

[[gnu::always_inline]] inline auto Stitch_rows::followed(const Stitch_passes& passes, const uint index, const float2 point, const float offset) const -> Stitch_line {
    return by_reference([&]() __attribute__((always_inline)) -> Stitch_line {
        const Stitch_pass pass = passes.found[index];
        const field_tree_leaf leaf = tree.leaves()[pass.leaf];
        const field_path_extent extent = tree.extents()[leaf.source];
        const float start = metal::isfinite(float2(extent.before).x) ? float2(extent.before).x : 0.0F;
        const float run = metal::max((metal::isfinite(float2(extent.after).x) ? float2(extent.after).x : extent.length) - start, FLT_EPSILON);
        const float count = metal::max(metal::rint(run / step), 1.0F);
        const float wide = 2.0F * factor * metal::mix(leaf.widths.x, leaf.widths.y, pass.share);
        const metal::float2x2 axes = rotation(pass.heading);
        const Dual<2> laid = fold(Steps<2U>(), Dual<2>(), [&](const uint way, const Dual<2> held) {
            const float place = safe_div(metal::dot(point, rows[way].axes[1]), rows[way].pitch) - offset;
            return rows[way].pitch > 0.0F ? max(held, pass.over(rows[way].axes[1], (place - metal::rint(place)) * rows[way].pitch, climb)) : held;
        });
        return {
            .number = float(pass.contour),
            .along = {pass.along - start + pass.beside.x, axes[0]},
            .across = {pass.beside.y, axes[1]},
            .draw = pcg(uint4(pass.contour, uint(metal::rint(4.0F * wrapped(start, metal::max(extent.length, FLT_EPSILON)) / step)), seed, 3U)),
            .heading = pass.heading,
            .step = run / count,
            .way = 2U,
            .width = wide > 0.0F ? wide : width,
            .count = count,
            .begun = start,
            .leaf = pass.leaf,
            .drawing = pass.drawing,
            .over = fold(Steps<Stitch_passes::most>(passes.count), laid, [&](const uint other, const Dual<2> held) { return max(held, pass.over(passes.found[other], climb)); })
        };
    });
}

MEANING("A row beside a drawn line, which runs on round a hairpin into the next one where they are one cord") [[gnu::always_inline]] inline auto Stitch_rows::echoed(
    const Stitch_line& line, const Stitch_pass pass, const float row) const -> Stitch_line {
    const float half_way = 0.5F * echo;
    const float aside = line.across.value - row * echo;
    const bool even = row == 2.0F * metal::floor(0.5F * row);
    const float past = metal::sign(pass.beside.x);
    const auto partner = [&](const float end) { return (even ? 1.0F : -1.0F) * end; };
    const auto joined = [&](const float end) { return returning && metal::abs(row + partner(end)) <= echoes ? 0x1p20F : 0.0F; };
    const float2 turned(joined(-1.0F), joined(1.0F));
    const float side = partner(past);
    const float2 spoke(metal::abs(pass.beside.x), half_way - side * aside);
    const bool rounds = past != 0.0F && (past > 0.0F ? turned.y : turned.x) > 0.0F;
    const metal::float2x2 axes = rotation(line.heading);
    const auto bent = [&]() __attribute__((always_inline)) -> Stitch_line {
        const float reach = metal::length(spoke);
        const float2 turn = safe_div(spoke.yx, float2(reach), float2(1.0F, 0.0F));
        const float2 heading = axes * float2(turn.x, past * side * turn.y);
        const float angle = metal::precise::atan2(turn.y, turn.x);
        const float start = line.along.value - pass.beside.x;
        return with<&Stitch_line::along, &Stitch_line::across, &Stitch_line::heading>(
            line, Dual<2>(start + past * angle * half_way, heading), Dual<2>(side * (half_way - reach), float2(-heading.y, heading.x)), heading);
    };
    const Stitch_line own = rounds ? bent() : with<&Stitch_line::across>(line, Dual<2>(aside, axes[1]));
    const int cord = returning ? 0 : int(row);
    return with<&Stitch_line::number, &Stitch_line::draw, &Stitch_line::pitch, &Stitch_line::beside, &Stitch_line::turned>(
        own, returning ? line.number : row, pcg(uint4(line.draw.x, as_type<uint>(cord), seed, 4U)), echo, row * echo, rounds && spoke.y < 0.0F ? float2(0.0F) : turned);
}

[[gnu::always_inline]] inline auto Stitch_rows::passes(const float2 point, const float reach) const -> Stitch_passes {
    return by_reference([&]() __attribute__((always_inline)) -> Stitch_passes {
        const float2 place = point * scale;
        const bool2 repeated = repeat > 0.0F;
        const float2 cell = metal::select(place, place - repeat * metal::floor(safe_div(place, repeat)), repeated);
        return fold(Steps<9U>(), Stitch_passes{}, [&](const uint image, const Stitch_passes& held) __attribute__((always_inline)) {
            const int2 side = int2(uint2(image % 3U, image / 3U)) - 1;
            const float2 seen = cell + float2(side) * repeat;
            const float3 at(seen, 0.0F);
            const float within = metal::any(side != 0 && !repeated) ? 0.0F : reach;
            return tree.walked(
                held,
                [&](const device field_tree_node& node) { return tree.apart(node, at); },
                [&](const Stitch_passes&) { return within; },
                [&](const field_tree_leaf leaf, const uint index, const Stitch_passes& before) __attribute__((always_inline)) {
                    const Space_arc arc = Space_arc::of(leaf);
                    const field_path_extent extent = tree.extents()[leaf.source];
                    const float t = arc.closest(at);
                    const auto nearest = arc.at(t, at);
                    const bool begins = leaf.start_along <= metal::max(float2(extent.before).x, 0.0F);
                    const bool ends = leaf.end_along >= metal::min(float2(extent.after).x, extent.length);
                    const bool own = (t > 0.0F || begins || metal::dot(nearest.position, nearest.tangent) <= 0.0F) && (t < 1.0F || ends);
                    const float2 heading = safe_normalize(arc.heading(nearest.tangent).xy);
                    const float share = arc.traveled(t);
                    const Stitch_pass pass{
                        index, leaf.contour, metal::mix(leaf.start_along, leaf.end_along, share), share, -nearest.position.xy * rotation(heading), heading, seen, nearest.position.z
                    };
                    const bool kept = own && metal::length(nearest.position.xy) < reach && before.count < Stitch_passes::most;
                    Stitch_passes after = before;
                    kept ? void(after.found[before.count] = pass) : void();
                    after.count = before.count + uint(kept);
                    return after;
                });
        });
    });
}

inline auto Stitch_rows::holes(const Stitch_line& line, const float first) const -> metal::array<float4, 6> {
    constexpr uint kept = 6U;
    constexpr float rounding = 0x1p-12F;
    const auto even =
        collected<kept>([&](const uint index) { return float4(rotation(line.heading) * float2((first + float(index)) * line.step - line.along.value, -line.across.value), line.heading); });
    const auto followed = [&] {
        const uint source = tree.leaves()[line.leaf].source;
        const float length = metal::max(tree.extents()[source].length, FLT_EPSILON);
        const float run = line.count * line.step;
        const float seam = line.begun < 0.0F || line.begun + run > length * (1.0F + rounding) ? length : 0.0F;
        const float3 at(line.drawing, 0.0F);
        const float reach = 4.0F * line.step + metal::abs(line.across.value) + metal::abs(line.beside);
        return tree.walked(
            even,
            [&](const device field_tree_node& node) { return tree.apart(node, at); },
            [&](const metal::array<float4, kept>) { return reach; },
            [&](const field_tree_leaf& leaf, const uint, const metal::array<float4, kept> held) {
                const uint2 ends(metal::min(source, leaf.source), metal::max(source, leaf.source));
                const uint met = fold(
                    Steps<64U>(),
                    ends.y,
                    [&](const uint, const uint waypoint) { return tree.waypoints()[waypoint].from; },
                    [&](const uint waypoint) { return waypoint > ends.x && waypoint != field_none; });
                const float middle = 0.5F * (leaf.start_along + leaf.end_along);
                const Space_arc arc = Space_arc::of(leaf);
                const auto found = [&](const uint index) {
                    const float number = first + float(index);
                    const float ended = metal::clamp(number, 0.0F, line.count);
                    const float asked = line.begun + ended * line.step;
                    const float share = (asked - seam * metal::rint((asked - middle) / length) - leaf.start_along) / (leaf.end_along - leaf.start_along);
                    const auto placed = [&] {
                        const float t = fold(Steps<3U>(), metal::saturate(share), [&](const uint, const float held_at) { return metal::saturate(held_at + share - arc.traveled(held_at)); });
                        const auto place = arc.at(t, at);
                        const float2 way = safe_normalize(arc.heading(place.tangent).xy);
                        return float4(place.position.xy + way * ((number - ended) * line.step) + float2(-way.y, way.x) * line.beside, way);
                    };
                    return metal::abs(share - 0.5F) <= 0.5F + rounding ? placed() : held[index];
                };
                return met == ends.x && wrapped(middle - line.begun, length) < run ? collected<kept>(found) : held;
            });
    };
    return line.count > 0.0F ? followed() : even;
}

template <typename State, typename Step>
[[gnu::always_inline]] inline auto Stitch_rows::visited(const float2 point, const float reach, const State start, const Step visit, const uint ways, const float offset, const uint stream) const
    -> State {
    return by_reference([&]() __attribute__((always_inline)) -> State {
        const auto spans = collected<2U>([&](const uint way) {
            const auto& laid = rows[way];
            const auto among = [&] {
                const float place = metal::dot(point, laid.axes[1]) / laid.pitch - offset;
                const float side = reach / laid.pitch;
                const float first = metal::max(metal::ceil(place - side), metal::rint(place) - float(most / 2U));
                return float2(first, metal::clamp(metal::floor(place + side) - first + 1.0F, 0.0F, float(most)));
            };
            return laid.pitch > 0.0F && ((ways >> way) & 1U) != 0U ? among() : float2(0.0F);
        });
        const uint2 lines = uint2(float2(spans[0].y, spans[1].y));
        const bool followed_too = drawn && (ways & 4U) != 0U;
        const Stitch_passes paths = followed_too ? passes(point, reach + climb + echoes * echo) : Stitch_passes{};
        const auto away = [&](const uint index) { return metal::length(paths.found[index].beside); };
        const uint nearest = fold(Steps<Stitch_passes::most>(paths.count), 0U, [&](const uint index, const uint held) { return away(index) < away(held) ? index : held; });
        const auto among_echoes = [&] {
            const float place = paths.found[nearest].beside.y / echo;
            const float side = metal::max(reach / echo, 0.5F * float(returning));
            const float first = metal::max3(metal::ceil(place - side), metal::rint(place) - float(most / 2U), -echoes);
            return float2(first, metal::clamp(metal::min(metal::floor(place + side), echoes) - first + 1.0F, 0.0F, float(most)));
        };
        const float2 beside = echoes > 0.0F && paths.count > 0U ? among_echoes() : float2(0.0F);
        const uint sown_lines = lines.x + lines.y;
        const State drawn_along =
            fold(Steps<2U * most + Stitch_passes::most>(sown_lines + (echoes > 0.0F ? 0U : paths.count)), start, [&](const uint index, const State held) __attribute__((always_inline)) {
                const uint way = uint(index >= lines.x);
                const uint row = index - way * lines.x;
                const bool sown = index < sown_lines;
                const auto line = [&]()
                                      __attribute__((always_inline)) { return sown ? straight(way, point, spans[way].x + float(row), offset, stream) : followed(paths, row - lines.y, point, offset); };
                return sown || away(row - lines.y) < reach ? visit(held, line()) : held;
            });
        return fold(Steps<most>(beside.y), drawn_along, [&](const uint index, const State held) __attribute__((always_inline)) {
            return visit(held, echoed(followed(paths, nearest, point, offset), paths.found[nearest], beside.x + float(index)));
        });
    });
}

// --- [LAID_WORK]

[[gnu::always_inline]] inline auto material_laid_work::operator()(const Surface_state held) const -> Surface_state {
    constexpr float loosest = 1.3F;
    constexpr float diving = 1.5F;
    constexpr float shoulder = 3.0F;
    const auto worked = [&]() __attribute__((always_inline)) {
        const material_yarn strand = cords.first[0].strand;
        const Cord_form form = cords.first[0].formed();
        const float breadth = fold(Steps<field_rows_limit>(cords.count), 0.0F, [&](const uint index, const float widest) { return metal::max(widest, cords.first[index].formed().breadth); });
        const float thickness = 2.0F * form.rise;
        const float length = step();
        const float round = Cordage::cycle(turns);
        const bool stitched = lines.stitch > 0.0F;
        const bool crossing = lines.pitch.y > 0.0F;
        const float pitch = lines.pitch.x > 0.0F ? lines.pitch.x : lines.echo > 0.0F ? lines.echo : 2.0F * breadth;
        const float grooved = metal::sqrt(metal::max(thickness * thickness - 0.25F * pitch * pitch, 0.0F));
        const float below = (crossing ? thickness : grooved) * (1.0F - sinking);
        const Steps<material_laid_layers> stack(metal::max(layers, 1U));
        const Stitch_rows rows = lines.laid(held.period.on(held.stock), length, seed, metal::max(round, 1.0F), 0.0F, thickness);
        const auto ways_of = [&](const uint layer) { return (1U << (crossing ? layer & 1U : 0U)) | (layer == 0U ? 4U : 0U); };
        const auto offset = [&](const uint layer) { return 0.5F + (crossing ? unit_draws(pcg(uint3(layer, seed, 1U))).x : 0.5F * float(layer & 1U)); };
        const Cordage work = Cordage::of(cords, turns, wear, held, float2(form.rise + loft, 1.5F * strand.unevenness * thickness), seed);

        const auto near = [&](const float2 point, const metal::float2x2 footprint) {
            const float pixel = footprint_width(footprint);
            const auto covered = [&](const uint layer, const Cloth_sample above) {
                const float sunk = below * float(layer);
                const auto wound = [&](const Cloth_sample beside, const Stitch_line& line) {
                    const metal::float2x2 axes = rotation(line.heading);
                    const float4 draw = unit_draws(line.draw);
                    const float scale = length / line.step;
                    const Dual<2> along = line.along * scale + (stitched ? 0.0F : draw.x * length);
                    const float cell = metal::floor(along.value / length);
                    const float middle = (cell + 0.5F) * length;
                    const auto bordered = [&]() -> Dual<2> {
                        const auto there = with<&Surface_location::point>(held.stock, float3(point - axes[1] * line.across.value, held.stock.point.z));
                        const Dual<2> edge = plane_field(there, lines.figure(there));
                        return {unevenness * pitch * normal_quantile(draw.w) - edge.value, -axes[0] * metal::dot(edge.slope, axes[0])};
                    };
                    const Dual<2> inside = min(line.apart(), lines.figure.stated() ? bordered() : Dual<2>(0x1p20F));
                    const Dual<2> left = stitched ? min(inside, 0.5F * length - abs(along - middle)) : inside;
                    const Dual<2> hollow = 1.0F - saturate(inside / metal::max(shoulder * loft, FLT_EPSILON));
                    const Dual<2> dive = saturate(1.0F - left / (diving * thickness));
                    const Dual<2> climbed = thickness * line.over;
                    const Strand_crown crown{middle + (stitched ? 0.0F : 0.5F * length * (draw.z - 0.5F)), loft + climbed.value - sunk + form.rise, length, rows.key(line, cell).x};
                    const Cord_path path{
                        .along = along,
                        .across = line.across,
                        .heading = line.heading,
                        .lift = loft * sqrt(1.0F - squared(hollow)) - thickness * squared(dive) - sunk + climbed,
                        .left = left,
                        .sunk = sunk,
                        .number = line.number,
                        .key = line.draw.y,
                        .pitch = pitch,
                        .round = line.round * scale,
                        .crown = crown
                    };
                    const Cut_stretch cut = layer == 0U ? work.cut(stretches, along, line.across, 0.5F * pitch, point) : Cut_stretch{};
                    return work.strung(beside, work.named(line.number), cut, layer == 0U ? work.loosened(stretches, path, 0.5F * pitch, point) : path, point, footprint);
                };
                return above + rows.visited(point, loosest * breadth + Cordage::gaping(stretches) + pixel, Cloth_sample{}, wound, ways_of(layer), offset(layer), layer) * (1.0F - above.area());
            };
            return fold(stack, Cloth_sample{}, covered, [](const Cloth_sample above) { return above.cover < 1.0F; });
        };
        const auto far = [&](const float width) {
            const float lines_seen = round > 0.0F ? 8.0F : 1.0F;
            const float reach = breadth + 0.5F * metal::min(width, lines.pitch.x > 0.0F ? lines_seen * pitch : width);
            const auto lying = [&](const uint layer, const Cloth_sample above) __attribute__((always_inline)) {
                const float sunk = below * float(layer);
                const auto averaged = [&](const Cloth_sample sum, const Stitch_line& line) {
                    const uint named = work.named(line.number);
                    const Dual<2> cover = rows.covered(line, work.width(named), width, lines_seen) * metal::saturate(1.0F - sum.cover);
                    const Cord_path path{
                        .along = line.along, .across = line.across, .heading = line.heading, .lift = loft - sunk, .number = line.number, .key = line.draw.y, .pitch = pitch, .round = line.round
                    };
                    return cover.value > 0.0F ? sum + work.averaged(named, path, length, width) * cover : sum;
                };
                const Cloth_sample seen = rows.visited(held.stock.point.xy, reach, Cloth_sample{}, averaged, ways_of(layer), offset(layer), layer);
                return above + with<&Cloth_sample::open>(seen, seen.open * (1.0F - fiber_horizon(sunk, pitch))) * metal::saturate(1.0F - above.cover);
            };
            return fold(stack, Cloth_sample{}, lying) * plane_field(held.stock, lines.covering(held.stock));
        };
        return work.laid<false>(held, metal::min(pitch, strand.diameter), near, far);
    };
    return cords.count > 0U && lines.sewn() ? by_reference(worked) : held;
}

// --- [CLOTH]

[[gnu::always_inline]] inline auto material_stitching::rows(const Pattern_period period) const -> Stitch_rows {
    return lines.laid(period, lines.stitch, seed, metal::max(Cordage::cycle(turns), 1.0F), width, thickness());
}

[[gnu::always_inline]] inline auto material_stitching::drawn(const Surface_location at, const Stitch_rows& rows) const -> Drawn_cloth {
    return by_reference([&]() __attribute__((always_inline)) -> Drawn_cloth {
        const metal::float2x2 steps(at.dx.xy, at.dy.xy);
        const float thick = thickness();
        const float hole = 0.6F * thick;
        const float pixel = at.footprint();
        const float edge = spread();
        const float pierced = hole > 0.0F ? frequency_clamp(pixel / (4.0F * hole)) : 0.0F;
        const float2 halfway = 0.5F * lines.pitch;
        const float padded = wadding.loft <= 0.0F ? 0.0F : wadding.reach > 0.0F ? wadding.reach : metal::max(halfway.x, halfway.y);
        const float reach = metal::max(breadth() + 4.0F * gather + 2.0F * hole + pixel, padded);
        const Drawn_cloth cloth = rows.visited(at.point.xy, reach, Drawn_cloth{}, [&](const Drawn_cloth& below, const Stitch_line& line) __attribute__((always_inline)) -> Drawn_cloth {
            const float side = edge * line.width;
            const Dual<2> across = line.across.pulled_back(steps);
            const Dual<2> outside = max(abs(across) - side, 0.0F);
            const auto drawn_up = [&]() __attribute__((always_inline)) {
                constexpr uint merged = 3U;
                constexpr float wandering = 0.12F;
                const Dual<2> distance = outside / gather;
                const Dual<2> level = log(1.0F + distance) * (2.0F * M_LOG2E_F);
                const float run = line.round > 0.0F ? line.round : line.step * line.count;
                const float whole = metal::exp2(float(merged - 1U));
                const float pitched = run > 0.0F ? run / (whole * metal::max(metal::rint(run / (whole * gathering)), 1.0F)) : gathering;
                const Dual<2> phase = line.along.pulled_back(steps) / pitched + undulation(at, float3(6.0F * gathering), branch(seed, 32U)) * wandering;
                const Dual<2> folds = fold(Steps<merged>(), Dual<2>(), [&](const uint index, const Dual<2> sum) __attribute__((always_inline)) {
                    const Dual<2> waves = phase * metal::exp2(-float(index));
                    const float seen = frequency_clamp(metal::length(waves.slope));
                    const Dual<2> near = index + 1U < merged ? max(1.0F - abs(level - float(index)), 0.0F) : saturate(level - float(index - 1U));
                    return near.value > 0.0F ? sum + (cospi(waves * 2.0F) * seen + unresolved_slopes(waves, 0.5F * math_tau * math_tau, seen)) * near : sum;
                });
                return folds * exp(-distance) * pucker;
            };
            const auto gathered = [&]() __attribute__((always_inline)) {
                const Dual<2> phase = line.along.pulled_back(steps) / line.step;
                const float seen = frequency_clamp(metal::length(phase.slope));
                const Dual<2> crest = cospi(phase * 2.0F) * seen + unresolved_slopes(phase, 0.5F * math_tau * math_tau, seen);
                const Dual<2> distance = outside / gather;
                return crest * distance * exp(1.0F - distance) * pucker;
            };
            const Dual<2> puckered = pucker * gather > 0.0F ? (gathering > 0.0F ? drawn_up() : gathered()) : Dual<2>();
            const Dual<2> pressed = sinking > 0.0F ? exp(outside * (-1.0F / metal::max3(gather, thick, FLT_EPSILON))) * -sinking : Dual<2>();
            const Dual<2> raised = loft * side > 0.0F ? squared(saturate(1.0F - squared(across / side))) * loft : Dual<2>();
            const auto punctured = [&](const Dual<2> open, const Stitch_station own) {
                return fold(Steps<field_rows_limit>(segments()), open, [&](const uint index, const Dual<2> most) {
                    const float3 from = stitch.point(index);
                    const float3 to = stitch.point(index + 1U);
                    const auto dived = [&] {
                        const float3 through = metal::mix(from, to, from.z / (from.z - to.z));
                        const float2 way = own.placed(through.x, through.y * line.width);
                        const Dual<2> distance = length(Dual<2>(-way.x, float2(1.0F, 0.0F)), Dual<2>(-way.y, float2(0.0F, 1.0F)));
                        return max(most, Crease_profile{hole}(distance.pulled_back(steps)) * pierced);
                    };
                    return from.z * to.z < 0.0F ? dived() : most;
                });
            };
            const float extent = wadding.reach > 0.0F || line.way > 1U ? padded : halfway[line.way];
            return {
                below.rise + (puckered + pressed + raised) * line.within(line.step).pulled_back(steps),
                pierced > 0.0F && outside.value < 2.0F * hole ? rows.stitched(line, below.holes, punctured) : below.holes,
                extent > 0.0F ? below.cushion * (1.0F - powr(max(1.0F - abs(across) / extent, 0.0F), wadding.fullness)) : below.cushion
            };
        });
        return with<&Drawn_cloth::rise>(cloth, cloth.rise + cloth.cushion * wadding.loft - cloth.holes * hole);
    });
}

[[gnu::always_inline]] inline auto material_drawn_cloth::operator()(const Surface_state held) const -> Surface_state {
    const auto& sewn = stitching;
    const metal::float2x2 steps(held.site.dx.xy, held.site.dy.xy);
    const float fall = metal::max(sewn.gather, FLT_EPSILON);
    const auto crowded = [&](const Surface_location stock, const Stitch_line& line) __attribute__((always_inline)) {
        const float side = metal::max(sewn.spread() * line.width, 0.5F * sewn.thickness() + FLT_EPSILON);
        const Dual<2> across = line.across.pulled_back(steps);
        const Dual<2> beyond = abs(across) - side;
        const Dual<2> drawn = beyond.value < 0.0F ? across / side : exp(beyond * (-1.0F / fall)) * metal::sign(across.value);
        return stock.moved(float3(-line.heading.y, line.heading.x, 0.0F), drawn * line.within(line.step).pulled_back(steps) * sewn.pull);
    };
    const auto moved = [&]() __attribute__((always_inline)) {
        return held.with<&Surface_state::stock>(sewn.rows(held.period).visited(held.site.point.xy, sewn.breadth() + 6.0F * fall, held.stock, crowded));
    };
    return sewn.pull > 0.0F && sewn.lines.sewn() ? moved() : held;
}

// --- [THREADS]

[[gnu::always_inline]] inline auto material_stitching::sewn(const Surface_state& ground, const Stitch_rows& rows) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        constexpr float bowed = 0.15F;
        const float thick = thickness();
        const float3 scale(rows.step, width, thick);
        const float stride = stitch.stride(scale);
        const Cord_form form = cords.first[0].formed();
        const Strand_crown crown = stitch.crown(stride, thick);
        const Surface_state faced = ground.with<&Surface_state::stock>(ground.site);
        const Cordage work = Cordage::of(cords, turns, wear, faced, float2(crown.top, 1.5F * cords.first[0].strand.unevenness * thick), seed);

        const auto near = [&](const float2 point, const metal::float2x2 footprint) {
            const float reach = breadth() + thick + bowed * rows.step * float(lines.drawn()) + footprint_width(footprint);
            return rows.visited(point, reach, Cloth_sample{}, [&](const Cloth_sample below, const Stitch_line& line) __attribute__((always_inline)) {
                const Cut_stretch cut = work.cut(stretches, line.along, line.across, metal::max(0.5F * line.width, thick), point);
                return rows.stitched(line, below, [&](const Cloth_sample& stack, const Stitch_station own) {
                    const float middle = (own.number + 0.5F) * line.step;
                    const bool anew = cut.apart.value < 0x1p20F && (cut.length <= 0.0F || metal::abs(middle - cut.place.x) < 0.5F * cut.length);
                    const uint4 key = rows.key(line, own.number);
                    const float2 stray = unevenness * line.step * normal_quantile(unit_draws(key).xy);
                    const auto placed = [&](const float3 at) { return float3(own.placed(at.x + stray.x / line.step, at.y * line.width + stray.y), at.z * thick); };
                    const Cord_path path{
                        .along = own.number * line.step,
                        .heading = line.heading,
                        .lift = thick * line.over,
                        .ground = 0.0F,
                        .number = line.number,
                        .key = key.z,
                        .pitch = line.pitch,
                        .round = line.round,
                        .crown = with<&Strand_crown::top>(crown, crown.top + thick * line.over.value)
                    };
                    return lines.holds(own, metal::max(line.width, thick), float3(point, ground.site.point.z))
                               ? work.strung(stack, anew ? cut.cord : work.named(line.number), stitch, placed, stride, path, point, footprint)
                               : stack;
                });
            });
        };
        const auto far = [&](const float pixel) {
            const float span = spread();
            const float side = span * width + form.breadth;
            const float half_width = form.mean;
            const float2 box(rows.step, 2.0F * side + half_width);
            const Course_view shown = course_mean<64U>(box, [&](const float2 place) { return stitch.met(place, scale, half_width, rows.step, 0.0F, Course_view{}); }, float4(scale, half_width));
            const float share = metal::min(shown.cover * box.y / (2.0F * side), 1.0F);
            const auto averaged = [&](const Cloth_sample sum, const Stitch_line& line) {
                const float band = 2.0F * (span * line.width + form.breadth);
                const Dual<2> cover = rows.covered(line, band, pixel) * (share * metal::saturate(1.0F - sum.cover));
                const Cord_path path{.along = line.along, .heading = line.heading, .lift = shown.height, .number = line.number, .key = line.draw.y, .round = line.round};
                return cover.value > 0.0F ? sum + work.averaged(work.named(line.number), path, shown.way, rows.step, pixel) * cover : sum;
            };
            return rows.visited(ground.site.point.xy, breadth() + form.breadth + pixel, Cloth_sample{}, averaged) * plane_field(ground.site, lines.covering(ground.site));
        };
        return work.laid<false>(faced, cords.first[0].strand.diameter, near, far).with<&Surface_state::stock>(ground.stock);
    });
}

[[gnu::always_inline]] inline auto material_stitching::operator()(const Surface_state held) const -> Surface_state {
    const auto worked = [&]() __attribute__((always_inline)) {
        const Stitch_rows laid = rows(held.period);
        const Drawn_cloth cloth = drawn(held.site, laid);
        const Dual<2> pulled = metric_relief(held.site, cloth.rise);
        const float strain = 1.0F - metal::rsqrt(1.0F + metal::length_squared(pulled.slope) + pulled.slope_variance());
        const Surface_state ground = held.raised(cloth.rise)
                                         .with<&Surface_state::wear, &Surface_state::pores, &Surface_state::local_visibility>(
                                             metal::max(held.wear, strain), max(held.pores, cloth.holes), held.local_visibility * (1.0F - 0.5F * cloth.holes.value));
        return threaded() ? sewn(ground, laid) : ground;
    };
    return lines.sewn() ? by_reference(worked) : held;
}

// --- [BEADS]

[[gnu::always_inline]] inline auto material_trimming::surface(const float tone, const float cored) const -> shading_surface_properties {
    return by_reference([&]() __attribute__((always_inline)) -> shading_surface_properties {
        const float3 own = metal::saturate(float3(color) * tone);
        const auto body = with<&shading_surface_properties::conductor,
            &shading_surface_properties::film_weight,
            &shading_surface_properties::film_thickness,
            &shading_surface_properties::film_ior,
            &shading_surface_properties::transmission,
            &shading_surface_properties::thin_wall>(
            dielectric_surface(own, roughness), float4(own, metallic), float(film > 0.0F), film, metal::max(film_ior, 1.0F), float4(own, clarity), float(clarity > 0.0F));
        const auto lined = [&]() __attribute__((always_inline)) {
            return with<&shading_surface_properties::base>(dielectric_surface(own, roughness), float4(float3(core) * metal::powr(own, 1.0F - lining), 1.0F));
        };
        return cored > 0.0F ? phase_mixed(body, lined(), cored) : body;
    });
}

[[gnu::always_inline]] inline auto material_beadwork::operator()(const Surface_state held) const -> Surface_state {
    constexpr float brink = 0.12F;
    constexpr float steepest = 0.12F;
    constexpr float flattest = 0.05F;
    const Surface_location at = held.site;
    const float2 point = at.point.xy;
    const metal::float2x2 steps(at.dx.xy, at.dy.xy);
    const float pixel = at.footprint();
    const float tall = radius * elongation;
    const float seen = frequency_clamp(pixel / metal::min(radius, tall));
    const bool strung = body > 0.0F;
    const float sector = math_tau / float(metal::max(facets, 1U));
    const float2 convexity = held.shape(tall).convexity;
    const float2 bends = metal::max(float2(convexity.x, -convexity.y), 0.0F);
    const Stitch_rows rows = lines.laid(held.period, lines.stitch, seed);

    const auto sewn = [&](const Sewn_pieces& pieces, const Stitch_line& line) __attribute__((always_inline)) {
        const auto threaded = [&]() __attribute__((always_inline)) -> Sewn_piece {
            const Dual<2> cover = shape_coverage(abs(line.across.pulled_back(steps)) - 0.5F * thread_diameter) * line.within(pixel).pulled_back(steps) * lines.covering(at);
            return {.rise = 0.5F * thread_diameter + body * tall, .cover = cover, .thread_cover = 1.0F, .key = line.draw};
        };
        const auto hung = [&](const Sewn_pieces& found, const Stitch_station own) __attribute__((always_inline)) {
            const auto placed_piece = [&]() __attribute__((always_inline)) -> Sewn_piece {
                const uint4 key = rows.key(line, own.number);
                const float4 draw = unit_draws(key);
                const float3 stray = normal_quantile(unit_draws(pcg(key)).xyz);
                const float size = lognormal(spread, stray.z);
                const float half_width = radius * size;
                const float half_length = tall * size;
                const float corner = half_width * squareness;
                const float2 offset = -own.middle();
                const metal::float2x2 sides = own.sides(line.pitch > 0.0F ? line.pitch : 2.0F * tall);
                const metal::float2x2 axes = rotation(safe_normalize(sides[0]));
                const auto lying = [&] {
                    const float resting = metal::atan(safe_div(thickness, line.pitch));
                    const float stroke = brushed.mean(at.point - float3(offset, 0.0F), sides) * (1.0F + 2.0F * brink) - brink;
                    return bearing(metal::mix(resting, M_PI_F - resting, metal::smoothstep(-brink, brink, stroke - draw.x)));
                };
                const float2 turned = strung ? float2(1.0F, 0.0F) : lying();
                const float shortened = metal::copysign(metal::max(metal::abs(turned.x), steepest), turned.x);
                const float2 swung = bearing(strung ? lean * stray.x : 0.0F);
                const Dual<2> run = Dual<2>(metal::dot(offset, axes[0]), axes[0]).pulled_back(steps);
                const Dual<2> beside = Dual<2>(metal::dot(offset, axes[1]), axes[1]).pulled_back(steps);
                const Dual<2> u = run * swung.x + beside * swung.y;
                const Dual<2> v = (beside * swung.x - run * swung.y) / shortened;
                const Dual<2> below = v - seat * half_length;
                const Dual<2> wide = max(abs(u) - corner, 0.0F);
                const Dual<2> outline = length(wide, max(abs(below) / elongation - corner, 0.0F)) + min(max(abs(u), abs(below) / elongation) - corner, 0.0F) - (half_width - corner);
                const Dual<2> cover = shape_coverage(strung || hole <= 0.0F ? outline : max(outline, hole * half_width - length(u, v)));
                const auto facing = [&](const float angle) { return sector * metal::rint(angle / sector); };
                const float rounding = half_width - corner;
                const float least = flattest * half_width;
                const Dual<2> girth = elongation * (corner + sqrt(max(rounding * rounding - squared(wide), least * least)));
                const auto rounded = [&] {
                    const auto cut = [&] {
                        const float start = sector * (draw.z - 0.5F);
                        const float2 normal = bearing(start + facing(metal::asin(metal::clamp(v.value / girth.value, -1.0F, 1.0F)) - start));
                        return (girth * metal::cos(0.5F * sector) - v * normal.y) / metal::max(normal.x, 0.1F);
                    };
                    return (half_length + (facets > 2U ? cut() : sqrt(max(squared(girth) - squared(v), least * least)))) * body;
                };
                const auto hanging = [&] {
                    const auto walled = [&] {
                        const float2 normal = bearing(facing(metal::precise::atan2(below.value, u.value)));
                        return u * normal.x + below * (normal.y / elongation);
                    };
                    const Dual<2> wall = cup != 0.0F ? (facets > 0U ? walled() : length(u, below / elongation)) * metal::copysign(cup, cup * turned.x) : Dual<2>();
                    const float shingled = 2.0F * half_width > line.step ? thickness / line.step : 0.0F;
                    return (v + half_length * (1.0F - seat)) * turned.y + (u * stray.x + v * stray.y) * lean + u * shingled + wall + thickness;
                };
                const float sag = bends.x - bends.y;
                const Dual<2> bridged(0.5F * (sag * metal::length_squared(offset) + bends.y * half_length * half_length), sag * offset, metal::float2x2(sag));
                const Dual<2> laid = !strung && thread_diameter > 0.0F && u.value > 0.0F ? shape_coverage(abs(beside) - 0.5F * thread_diameter) : Dual<2>();
                const float cored = strung && face.lining > 0.0F ? shape_coverage(abs(v) - girth * face.magnified()).value : 0.0F;
                return {(strung ? rounded() : hanging() + laid * (0.5F * thread_diameter)) + bridged.pulled_back(steps), cover, laid, key, turned.x < 0.0F, cored};
            };
            return lines.holds(own, 2.0F * tall, at.point) ? found.joined(placed_piece()) : found;
        };
        return rows.stitched(line, thread_diameter > 0.0F ? pieces.joined(threaded()) : pieces, hung);
    };
    const auto filled = [&](const Dual<2> sum, const Stitch_line& line) __attribute__((always_inline)) {
        const float cut = strung ? 0.0F : M_PI_F * hole * hole * radius * radius;
        const float area = metal::max((4.0F - (4.0F - M_PI_F) * (1.0F - squareness) * (1.0F - squareness)) * radius * tall - cut, 0.0F);
        return sum + rows.covered(line, 2.0F * tall, pixel).pulled_back(steps) * (area / (line.step * 2.0F * tall));
    };

    const auto shown = [&](const Surface_state& ground, const shading_surface_properties& surface, const Dual<2> cover, const uint element) __attribute__((always_inline)) {
        const bool first = cover.value > 0.5F;
        return ground.replaced(surface, cover, held.constituent + 1U)
            .with<&Surface_state::element, &Surface_state::conductor>(first ? element : ground.element, first ? Band_spectrum{} : ground.conductor);
    };
    const auto pieced = [&](const Surface_state& ground, const Sewn_piece& piece) __attribute__((always_inline)) {
        const float tone = shade > 0.0F ? metal::exp(shade * normal_quantile(unit_draws(piece.key).y)) : 1.0F;
        const auto own = piece.turned ? back.surface(tone, piece.cored) : face.surface(tone, piece.cored);
        const float laid = piece.thread_cover.value;
        return piece.cover.value > 0.0F ? shown(ground, laid > 0.0F ? phase_mixed(own, dielectric_surface(float3(thread_color), 0.5F), laid) : own, piece.cover, piece.key.z) : ground;
    };
    const auto worked = [&]() __attribute__((always_inline)) {
        const float reach = metal::length(float2(radius, tall * (1.0F + seat))) * (1.0F + 3.0F * spread) + pixel;
        const Sewn_pieces pieces = seen > 0.0F ? rows.visited(point, reach, Sewn_pieces{}, sewn) : Sewn_pieces{};
        const Surface_state close = pieced(pieced(held, pieces.lower), pieces.upper);
        const auto distant = [&]() __attribute__((always_inline)) {
            const Dual<2> cover = -expm1(-rows.visited(point, tall + pixel, Dual<2>(), filled)) * lines.covering(at);
            const float turned = strung ? 0.0F : metal::saturate(brushed.mean(at.point, steps));
            const Surface_state far = shown(held, phase_mixed(face.surface(1.0F, strung ? face.magnified() : 0.0F), back.surface(1.0F, 0.0F), turned), cover, held.element);
            const Surface_state met = seen > 0.0F ? close.with<&Surface_state::surface>(phase_mixed(far.surface, close.surface, seen)) : far;
            return met.raised(at.unresolved_slopes((strung ? body * body : 2.0F * lean * lean + cup * cup) * cover.value, seen));
        };
        return (seen < 1.0F ? by_reference(distant) : close).raised(pieces.rise() * seen);
    };
    return lines.sewn() ? by_reference(worked) : held;
}

#endif
