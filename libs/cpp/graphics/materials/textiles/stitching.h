#pragma once

#include "cordage.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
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
    field_stroke path MEANING("Drawn lines, each with a whole number of stitches from one corner to the next. A waypoint with a width gives the stitches that width");
    material_guide figure PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Distance from the edge of the area worked, below 0 inside. The whole face where it follows no field");
    float stitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length of a stitch along its line, or from one bead to the next") USUAL(0.0004F, 0.01F);
#ifdef __METAL_VERSION__
    auto sewn() const -> bool { return metal::any(pitch > 0.0F) || path.waypoints.count > 1U; }

    auto widest() const -> float;
    auto covering(Surface_location at) const -> Dual<2>;
    auto holds(struct Stitch_station own, float width) const -> bool;
    auto spacings(float step, float cycle = 1.0F) const -> metal::array<Pattern_steps, 3>;
    auto laid(Pattern_period period, float step, uint seed, float cycle = 1.0F, float width = 0.0F) const -> struct Stitch_rows;
#endif
} material_stitch_lines;

// --- [LAID_WORK]

typedef struct SUBJECT(pattern) material_cord_run {
    uint32_t cord ENTRY("cords", "Cord of the run, none for a gap as wide as its rows");
    uint32_t count PARAMETER(parameter_unit_one, 0, 65535, "Rows of it side by side");
} material_cord_run;

ROWS(material_cord_run);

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
    auto spacings() const -> metal::array<Pattern_steps, 3> { return lines.spacings(step(), metal::max(cycle(), 1.0F)); }

private:
    auto step() const -> float;
    auto cycle() const -> float;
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
    material_cord cord MEANING("Thread of the stitches, a diameter of 0 for a welded seam");
    material_course stitch
        MEANING("Course of the thread through one stitch: along in stitch lengths, across in stitch widths, up in thicknesses of the thread over what it is sewn on, below 0 under it");
    material_wadding wadding MEANING("Padding the seams of a quilt go through");
    float width PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of a stitch across its line, where no waypoint states one") USUAL(0.001F, 0.01F);
    float loft PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height of the padding under the middle of a wide stitch") USUAL(0.0F, 0.002F);
    float sinking PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth the thread draws the cloth down along itself") USUAL(0.0F, 0.0005F);
    float pucker PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height of the gathers each stitch draws up beside its line") USUAL(0.0F, 0.0005F);
    float gather PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance from the stitches the cloth is disturbed over") USUAL(0.001F, 0.01F);
    float pull PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Distance the thread draws the cloth in from either side, which material_drawn_cloth gives the yarns") USUAL(0.0F, 0.0005F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of a stitch from its place, in stitch lengths") USUAL(0.0F, 0.08F);
    uint32_t seed SEED("Draw of the stitches");
    STAGE
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<Pattern_steps, 3> { return lines.spacings(lines.stitch); }

    auto point(const uint index) const -> float3 { return float3(stitch.points.first[index].at); }

    auto segments() const -> uint { return metal::subsat(stitch.points.count, 1U); }

    auto spread() const -> float {
        return fold(
            Steps<field_rows_limit>(stitch.points.count), 0.0F, [&](const uint index, const float held) { return metal::max(held, metal::abs(point(index).y) * float(point(index).z > 0.0F)); });
    }

    auto breadth() const -> float { return spread() * metal::max(width, lines.widest()); }

private:
    auto drawn(Surface_location at, const thread struct Stitch_rows& rows) const -> struct Drawn_cloth;
    auto threaded(Surface_state ground, const thread struct Stitch_rows& rows) const -> Surface_state;
#endif
} material_stitching;

typedef struct ROLE(finish, 0.05F) material_drawn_cloth {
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
#ifdef __METAL_VERSION__
    auto surface(float tone) const -> metal_surface_properties;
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
    auto spacings() const -> metal::array<Pattern_steps, 3> { return lines.spacings(lines.stitch); }
#endif
} material_beadwork;

#ifdef __METAL_VERSION__

struct Stitch_station {
    float number;
    Dual<2> along MEANING("Meters from where the thread enters, straight toward where it leaves");
    Dual<2> across;
    metal::float2x2 axes MEANING("Its own direction, then the one across it");
    float length;
    float2 middle;

    auto sides(const float width) const -> metal::float2x2 { return {axes[0] * length, axes[1] * width}; }
};

struct Stitch_line {
    static constexpr constant float unending = 0x1p20F;

    float number MEANING("Its number, the same in every tile");
    Dual<2> along MEANING("Meters from the start of its first stitch");
    Dual<2> across;
    uint4 draw;
    float2 heading;
    float step MEANING("Length of a stitch along it");
    float passed MEANING("Meters along it to its nearest place");
    uint way MEANING("Direction of a straight line, 2 for a drawn one");
    float pitch MEANING("Meters to the line beside it, 0 for a drawn one") = 0.0F;
    float round MEANING("Meters after which it comes back to its start on the tile, 0 for never") = 0.0F;
    float count MEANING("Stitches from one corner to the next, 0 for a line without end") = 0.0F;
    float width MEANING("Width of a stitch across it") = 0.0F;
    float bend MEANING("Radians it turns in a meter") = 0.0F;

    auto apart() const -> Dual<2> { return count > 0.0F ? min(along, step * count - along) : Dual<2>(unending); }

    auto within(const float fade) const -> Dual<2> { return smoothstep(-fade, 0.0F, apart()); }

    auto station(const float2 point, const float at) const -> Stitch_station {
        const auto reached = [&](const float distance) {
            const float turned = 0.5F * bend * distance;
            return distance * safe_div(metal::sin(turned), turned, 1.0F) * bearing(turned);
        };
        const float start = at * step - passed;
        const float2 from = reached(start);
        const float2 chord = reached(start + step) - from;
        const float length = metal::length(chord);
        const metal::float2x2 turn = rotation(chord / length);
        const float2 place = (float2(along.value - passed, across.value) - from) * turn;
        const metal::float2x2 axes = rotation(rotation(heading) * turn[0]);
        return {at, {place.x, axes[0]}, {place.y, axes[1]}, axes, length, point + axes * float2(0.5F * length - place.x, -place.y)};
    }

    template <typename State, typename Step>
    [[gnu::always_inline]] auto stations(const float2 point, const State start, const Step visit) const -> State {
        const float first = metal::floor(along.value / step) - 1.0F;
        return fold(Steps<3U>(), start, [&](const uint index, const State held) {
            const float at = first + float(index);
            return count == 0.0F || (at >= 0.0F && at < count) ? visit(held, station(point, at)) : held;
        });
    }
};

struct Stitch_pass {
    uint leaf;
    float parameter;
    float2 point MEANING("Place asked about, in the copy of the drawing it passes through");
};

struct Stitch_passes {
    static constexpr constant uint most = 8U;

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
    uint seed;
    bool drawn;

    auto key(const Stitch_line line, const float at) const -> uint4 {
        const auto sown = [&] {
            const auto& laid = rows[line.way];
            const int before = int(metal::floor(line.number / laid.cycle));
            const int2 site = laid.repeat.wrapped(int2(int(at), before));
            return pcg(uint4(as_type<uint2>(int2(site.x, int(line.number) + (site.y - before) * int(laid.cycle))), seed, line.way));
        };
        return line.way < 2U ? sown() : pcg(uint4(line.draw.x, as_type<uint>(int(at)), seed, 2U));
    }

    auto covered(const Stitch_line line, const float band, const float pixel, const float lines = 1.0F) const -> Dual<2> {
        const float blur = metal::max(line.way < 2U ? metal::min(pixel, lines * line.pitch) : pixel, 0.01F * band);
        return smoothstep(-0.5F, 0.5F, (0.5F * band - abs(line.across)) / blur) * line.within(pixel) * metal::min(1.0F, band / blur);
    }

    template <typename State, typename Step>
    [[gnu::always_inline]] auto visited(const float2 point, const float reach, const State start, const Step visit, const uint ways = 7U, const float offset = 0.0F, const uint stream = 0U) const
        -> State;

private:
    auto straight(const uint way, const float2 point, const float number, const float offset, const uint stream) const -> Stitch_line;
    auto followed(const Stitch_pass pass) const -> Stitch_line;
    auto passes(const float2 point, const float reach) const -> Stitch_passes;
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
};

struct Sewn_pieces {
    Sewn_piece upper;
    Sewn_piece lower;

    auto joined(const Sewn_piece next) const -> Sewn_pieces {
        const bool highest = next.rise.value > upper.rise.value;
        return next.cover.value <= 0.0F ? *this : highest ? Sewn_pieces{next, upper} : next.rise.value > lower.rise.value ? Sewn_pieces{upper, next} : *this;
    }

    auto rise() const -> Dual<2> {
        const auto stood = [](const thread Sewn_piece& piece) { return piece.cover.value > 0.0F ? piece.rise : Dual<2>(); };
        return mix(lower.cover * stood(lower), stood(upper), upper.cover);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LINES]

inline auto material_stitch_lines::widest() const -> float {
    const auto drawn = [&] {
        const Path_tree tree = path.tree();
        const float4 widths(tree.nodes()[tree.held->first_node[tree.held->level_count - 1U]].width);
        return 2.0F * path.width * metal::max(metal::max(widths.x, widths.y), metal::max(widths.z, widths.w));
    };
    return path.waypoints.count > 1U ? drawn() : 0.0F;
}

inline auto material_stitch_lines::covering(const Surface_location at) const -> Dual<2> { return figure.field != 0U ? shape_coverage(figure(at)) : Dual<2>(1.0F); }

inline auto material_stitch_lines::holds(const Stitch_station own, const float width) const -> bool { return figure.field == 0U || figure.mean(own.middle, own.sides(width)) <= 0.0F; }

inline auto material_stitch_lines::spacings(const float step, const float cycle) const -> metal::array<Pattern_steps, 3> {
    const auto sown = [&](const uint way) {
        const float2 next = float2(stagger[way] * step, pitch[way]) * cycle * float(metal::max(round[way], 1U));
        return pitch[way] > 0.0F ? Pattern_steps{float2(step, 0.0F), next, direction[way]} : Pattern_steps{};
    };
    return {{sown(0U), sown(1U), path.waypoints.count > 1U ? grid_steps(float2(path.period)) : Pattern_steps{}}};
}

inline auto material_stitch_lines::laid(const Pattern_period period, const float step, const uint seed, const float cycle, const float width) const -> Stitch_rows {
    const float length = metal::max(step, FLT_EPSILON);
    const auto rowed = [&](const uint way) {
        return pitch[way] > 0.0F ? Laid_rows::fitted(direction[way], length, pitch[way], period, stagger[way] * length, cycle * float(metal::max(round[way], 1U))) : Laid_rows{};
    };
    const float2 stated(path.period);
    const float2 tile = Lattice_repeat::fitted(period, stated).pitch;
    return {{{rowed(0U), rowed(1U)}}, late, round, path.tree(), stated, metal::select(float2(1.0F), stated / tile, tile > 0.0F), length, width, path.width, seed, path.waypoints.count > 1U};
}

inline auto Stitch_rows::straight(const uint way, const float2 point, const float number, const float offset, const uint stream) const -> Stitch_line {
    const auto& laid = rows[way];
    const Laid_row own = laid.row(point, number, offset, branch(seed, 2U * stream + way));
    const uint place = round[way] > 0U ? uint(wrapped(own.number, float(round[way]))) : 0U;
    const Dual<2> along = own.along - 0.5F * laid.step * float(round[way] > 0U ? (late[way] >> place) & 1U : 0U);
    return {own.number, along, own.across, own.draw, laid.axes[0], laid.step, along.value, way, laid.pitch, laid.round, 0.0F, width};
}

inline auto Stitch_rows::followed(const Stitch_pass pass) const -> Stitch_line {
    const field_tree_leaf leaf = tree.leaves()[pass.leaf];
    const field_path_extent extent = tree.extents()[leaf.source];
    const Space_arc arc = Space_arc::of(leaf);
    const auto place = arc.at(pass.parameter, float3(pass.point, 0.0F));
    const float share = arc.traveled(pass.parameter);
    const float start = metal::isfinite(float2(extent.before).x) ? float2(extent.before).x : 0.0F;
    const float run = metal::max((metal::isfinite(float2(extent.after).x) ? float2(extent.after).x : extent.length) - start, FLT_EPSILON);
    const float count = metal::max(metal::rint(run / step), 1.0F);
    const float along = metal::mix(leaf.start_along, leaf.end_along, share) - start;
    const metal::float2x2 axes = rotation(safe_normalize(arc.heading(place.tangent).xy));
    const float2 aside = -place.position.xy * axes;
    const float2 entering = (arc.control - arc.start).xy;
    const float2 leaving = (arc.end - arc.control).xy;
    const float turned = metal::precise::atan2(entering.x * leaving.y - entering.y * leaving.x, metal::dot(entering, leaving));
    const float sharpest = M_PI_F * count / run;
    const float wide = 2.0F * factor * metal::mix(leaf.widths.x, leaf.widths.y, share);
    return {
        .number = float(leaf.contour),
        .along = {along + aside.x, axes[0]},
        .across = {aside.y, axes[1]},
        .draw = pcg(uint4(leaf.contour, uint(metal::rint(4.0F * wrapped(start, metal::max(extent.length, FLT_EPSILON)) / step)), seed, 3U)),
        .heading = axes[0],
        .step = run / count,
        .passed = along,
        .way = 2U,
        .count = count,
        .width = wide > 0.0F ? wide : width,
        .bend = metal::clamp(safe_div(turned, leaf.end_along - leaf.start_along), -sharpest, sharpest)
    };
}

inline auto Stitch_rows::passes(const float2 point, const float reach) const -> Stitch_passes {
    const float2 place = point * scale;
    const bool2 repeated = repeat > 0.0F;
    const device field_tree_node& root = tree.nodes()[tree.held->first_node[tree.held->level_count - 1U]];
    const auto least = [](const float4 lanes) { return metal::min(metal::min(lanes.x, lanes.y), metal::min(lanes.z, lanes.w)); };
    const float2 low(least(float4(root.low[0])), least(float4(root.low[1])));
    const float2 high(-least(-float4(root.high[0])), -least(-float4(root.high[1])));
    const float2 first = metal::select(float2(0.0F), metal::ceil((low - reach - place) / repeat), repeated);
    const uint2 images = uint2(metal::max(metal::select(float2(0.0F), metal::floor((high + reach - place) / repeat), repeated) - first + 1.0F, 0.0F));
    return fold(Steps<16U>(images.x * images.y), Stitch_passes{}, [&](const uint image, const Stitch_passes held) {
        const float2 seen = place + metal::select(float2(0.0F), repeat * (first + float2(image % images.x, image / images.x)), repeated);
        const float3 at(seen, 0.0F);
        return tree.walked(
            held,
            [&](const device field_tree_node& node) { return tree.apart(node, at); },
            [&](const Stitch_passes) { return reach; },
            [&](const field_tree_leaf leaf, const uint index, const Stitch_passes before) {
                const Space_arc arc = Space_arc::of(leaf);
                const field_path_extent extent = tree.extents()[leaf.source];
                const float t = arc.closest(at);
                const auto nearest = arc.at(t, at);
                const bool begins = leaf.start_along <= metal::max(float2(extent.before).x, 0.0F);
                const bool ends = leaf.end_along >= metal::min(float2(extent.after).x, extent.length);
                const bool own = (t > 0.0F || begins || metal::dot(nearest.position, nearest.tangent) <= 0.0F) && (t < 1.0F || ends);
                const bool kept = own && metal::length(nearest.position) < reach && before.count < Stitch_passes::most;
                Stitch_passes after = before;
                kept ? void(after.found[before.count] = Stitch_pass{index, t, seen}) : void();
                after.count = before.count + uint(kept);
                return after;
            });
    });
}

template <typename State, typename Step>
[[gnu::always_inline]] inline auto Stitch_rows::visited(const float2 point, const float reach, const State start, const Step visit, const uint ways, const float offset, const uint stream) const
    -> State {
    const auto spanned = [&](const uint way) {
        const auto& laid = rows[way];
        const auto among = [&] {
            const float place = metal::dot(point, laid.axes[1]) / laid.pitch - offset;
            const float side = reach / laid.pitch;
            const float first = metal::max(metal::ceil(place - side), metal::rint(place) - float(most / 2U));
            return float2(first, metal::clamp(metal::floor(place + side) - first + 1.0F, 0.0F, float(most)));
        };
        return laid.pitch > 0.0F && ((ways >> way) & 1U) != 0U ? among() : float2(0.0F);
    };
    const float2 one = spanned(0U);
    const float2 other = spanned(1U);
    const uint2 lines = uint2(float2(one.y, other.y));
    const Stitch_passes paths = drawn && (ways & 4U) != 0U ? passes(point, reach) : Stitch_passes{};
    return fold(Steps<2U * most + Stitch_passes::most>(lines.x + lines.y + paths.count), start, [&](const uint index, const State held) {
        const uint beyond = metal::subsat(index, lines.x);
        const Stitch_line line = index < lines.x    ? straight(0U, point, one.x + float(index), offset, stream)
                                 : beyond < lines.y ? straight(1U, point, other.x + float(beyond), offset, stream)
                                                    : followed(paths.found[beyond - lines.y]);
        return visit(held, line);
    });
}

// --- [LAID_WORK]

inline auto material_laid_work::step() const -> float {
    const device material_cord& cord = cords.first[0];
    const auto turning = [&] { return cord.formed().radius > 0.0F ? metal::abs(cord.turn) : safe_div(1.0F, metal::abs(cord.strand.ply_twist), cord.strand.reach); };
    return lines.stitch > 0.0F ? lines.stitch : turning();
}

inline auto material_laid_work::cycle() const -> float {
    return fold(Steps<field_rows_limit>(turns.count), 0.0F, [&](const uint index, const float sum) { return sum + float(turns.first[index].count); });
}

inline auto material_laid_work::operator()(const Surface_state held) const -> Surface_state {
    constexpr float loosest = 1.3F;
    constexpr float diving = 1.5F;
    constexpr float shoulder = 3.0F;
    const auto worked = [&] {
        const Steps<field_rows_limit> stock(cords.count);
        const Steps<field_rows_limit> runs(turns.count);
        const material_yarn strand = cords.first[0].strand;
        const Cord_form form = cords.first[0].formed();
        const float breadth = fold(stock, 0.0F, [&](const uint index, const float widest) { return metal::max(widest, cords.first[index].formed().breadth); });
        const float thickness = 2.0F * form.rise;
        const float length = step();
        const float round = cycle();
        const bool stitched = lines.stitch > 0.0F;
        const bool crossing = lines.pitch.y > 0.0F;
        const float pitch = lines.pitch.x > 0.0F ? lines.pitch.x : 2.0F * breadth;
        const float grooved = metal::sqrt(metal::max(thickness * thickness - 0.25F * pitch * pitch, 0.0F));
        const float below = (crossing ? thickness : grooved) * (1.0F - sinking);
        const Steps<material_laid_layers> stack(metal::max(layers, 1U));
        const Stitch_rows rows = lines.laid(held.period, length, seed, metal::max(round, 1.0F));
        const auto ways_of = [&](const uint layer) { return (1U << (crossing ? layer & 1U : 0U)) | (layer == 0U ? 4U : 0U); };
        const auto offset = [&](const uint layer) { return 0.5F + (crossing ? unit_draws(pcg(uint3(layer, seed, 1U))).x : 0.5F * float(layer & 1U)); };
        const auto counted = [&](const uint index) { return float(turns.first[index].count); };
        const auto cord_of = [&](const float number) { return round > 0.0F ? turns.first[weighted_index(runs, (wrapped(number, round) + 0.5F) / round, round, counted)].cord : 1U; };
        const auto sunk = [&](const Cloth_sample seen, const uint layer) { return with<&Cloth_sample::open>(seen, seen.open * (1.0F - fiber_horizon(below * float(layer), pitch))); };
        const Rubbed_crowns rubbed = wear.rubbed(held, float2(form.rise + loft, 1.5F * strand.unevenness * thickness));

        const auto near = [&](const float2 point, const metal::float2x2 footprint) {
            const float pixel = metal::max(metal::length(footprint[0]), metal::length(footprint[1]));
            const auto covered = [&](const uint layer, const Cloth_sample above) {
                const auto wound = [&](const Cloth_sample beside, const Stitch_line line) {
                    const metal::float2x2 axes = rotation(line.heading);
                    const float4 draw = unit_draws(line.draw);
                    const float start = stitched ? 0.0F : draw.x * length;
                    const float scale = length / line.step;
                    const Dual<2> along = line.along * scale + start;
                    const float cell = metal::floor(along.value / length);
                    const float middle = (cell + 0.5F) * length;
                    const auto bordered = [&]() -> Dual<2> {
                        const auto there = with<&Surface_location::point>(held.stock, float3(point - axes[1] * line.across.value, held.stock.point.z));
                        const Dual<2> edge = plane_field(there, lines.figure(there));
                        return {unevenness * pitch * normal_quantile(draw.w) - edge.value, -axes[0] * metal::dot(edge.slope, axes[0])};
                    };
                    const Dual<2> inside = min(line.apart(), lines.figure.field != 0U ? bordered() : Dual<2>(Stitch_line::unending));
                    const Dual<2> left = stitched ? min(inside, 0.5F * length - abs(along - middle)) : inside;
                    const Dual<2> hollow = 1.0F - saturate(inside / metal::max(shoulder * loft, FLT_EPSILON));
                    const Dual<2> dive = saturate(1.0F - left / (diving * thickness));
                    const Dual<2> lift = loft * sqrt(1.0F - squared(hollow)) - thickness * squared(dive) - below * float(layer);
                    const auto placed_at = [&](const float2 at) { return float2(along.value, line.across.value) + float2(scale, 1.0F) * ((at - point) * axes); };
                    const Cut_stretch cut = layer == 0U ? cut_stretch(stretches, point, held.period.length, along, 0.5F * pitch, placed_at) : Cut_stretch{};
                    const auto seen = [&] {
                        const Cloth_sample cord =
                            strung(cords,
                                cord_of(line.number),
                                cut,
                                wear,
                                rubbed,
                                {.along = along,
                                    .across = line.across,
                                    .heading = line.heading,
                                    .lift = lift,
                                    .key = line.draw.y,
                                    .pitch = pitch,
                                    .crown = {middle + (stitched ? 0.0F : 0.5F * length * (draw.z - 0.5F)), loft - below * float(layer) + form.rise, length, rows.key(line, cell).x},
                                    .round = line.round * scale},
                                {.point = point, .heading = line.heading, .pixel = pixel},
                                footprint)
                            * smoothstep(-0.5F * pixel, 0.5F * pixel, left);
                        return stacked(beside, cord, footprint);
                    };
                    return left.value > -0.5F * pixel ? seen() : beside;
                };
                return above + sunk(rows.visited(point, loosest * breadth + pixel, Cloth_sample{}, wound, ways_of(layer), offset(layer), layer), layer) * (1.0F - above.area());
            };
            return fold(stack, Cloth_sample{}, covered, [](const Cloth_sample above) { return above.cover < 1.0F; });
        };
        const auto far = [&](const float width) {
            const float lines_seen = round > 0.0F ? 8.0F : 1.0F;
            const auto lying = [&](const uint layer, const Cloth_sample above) {
                const auto averaged = [&](const Cloth_sample sum, const Stitch_line line) {
                    const uint entry = cord_of(line.number);
                    const auto mean = [&] {
                        const device material_cord& cord = cords.first[entry - 1U];
                        const Cord_form own = cord.formed();
                        const Dual<2> cover = rows.covered(line, 2.0F * own.breadth * average_yarn_width(cord.strand) / cord.strand.diameter, width, lines_seen);
                        const float left = 1.0F - wear.missing(rubbed, cord.breaking, 2.0F * own.rise, length);
                        return cover.value > 0.0F ? sum + cord.averaged(own, line.heading, rubbed.depth.value) * (cover * (left * metal::saturate(1.0F - sum.cover))) : sum;
                    };
                    return entry > 0U ? mean() : sum;
                };
                const float reach = breadth + 0.5F * metal::min(width, lines.pitch.x > 0.0F ? lines_seen * pitch : width);
                const Cloth_sample seen = sunk(rows.visited(held.stock.point.xy, reach, Cloth_sample{}, averaged, ways_of(layer), offset(layer), layer), layer);
                return above + with<&Cloth_sample::height>(seen, seen.height + (loft - below * float(layer)) * seen.cover) * metal::saturate(1.0F - above.cover);
            };
            return fold(stack, Cloth_sample{}, lying) * plane_field(held.stock, lines.covering(held.stock));
        };
        const Cloth_sample sample = sample_filtered_cloth<3U>(held.stock, metal::min(pitch, strand.diameter), near, far);
        return rubbed.marked(sample.bedded(held), sample, 0.1F * thickness);
    };
    return cords.count > 0U && lines.sewn() ? worked() : held;
}

// --- [CLOTH]

inline auto material_stitching::drawn(const Surface_location at, const thread Stitch_rows& rows) const -> Drawn_cloth {
    const metal::float2x2 steps(at.dx.xy, at.dy.xy);
    const float thickness = cord.strand.diameter > 0.0F ? 2.0F * cord.formed().rise : 0.0F;
    const float hole = 0.6F * thickness;
    const float pixel = at.footprint();
    const float edge = spread();
    const float pierced = hole > 0.0F ? frequency_clamp(pixel / (4.0F * hole)) : 0.0F;
    const float2 halfway = 0.5F * lines.pitch;
    const float padded = wadding.loft <= 0.0F ? 0.0F : wadding.reach > 0.0F ? wadding.reach : metal::max(halfway.x, halfway.y);
    const float reach = metal::max(breadth() + 4.0F * gather + 2.0F * hole + pixel, padded);
    const Drawn_cloth cloth = rows.visited(at.point.xy, reach, Drawn_cloth{}, [&](const Drawn_cloth below, const Stitch_line line) -> Drawn_cloth {
        const float side = edge * line.width;
        const Dual<2> across = line.across.pulled_back(steps);
        const Dual<2> outside = max(abs(across) - side, 0.0F);
        const auto gathered = [&] {
            const Dual<2> phase = line.along.pulled_back(steps) / line.step;
            const float seen = frequency_clamp(metal::length(phase.slope));
            const Dual<2> crest = cospi(phase * 2.0F) * seen + hidden(phase, 0.5F * math_tau * math_tau, seen);
            const Dual<2> distance = outside / gather;
            return crest * distance * exp(1.0F - distance) * pucker;
        };
        const Dual<2> puckered = pucker * gather > 0.0F ? gathered() : Dual<2>();
        const Dual<2> pressed = sinking > 0.0F ? exp(outside * (-1.0F / metal::max3(gather, thickness, FLT_EPSILON))) * -sinking : Dual<2>();
        const Dual<2> raised = loft * side > 0.0F ? squared(saturate(1.0F - squared(across / side))) * loft : Dual<2>();
        const auto punctured = [&](const Dual<2> open, const Stitch_station own) {
            return fold(Steps<field_rows_limit>(segments()), open, [&](const uint index, const Dual<2> most) {
                const float3 from = point(index);
                const float3 to = point(index + 1U);
                const auto dived = [&] {
                    const float3 through = metal::mix(from, to, from.z / (from.z - to.z));
                    const Dual<2> distance = length(own.along - through.x * own.length, own.across - through.y * line.width);
                    return max(most, Crease_profile{hole}(distance.pulled_back(steps)) * pierced);
                };
                return from.z * to.z < 0.0F ? dived() : most;
            });
        };
        const float extent = wadding.reach > 0.0F || line.way > 1U ? padded : halfway[line.way];
        return {
            below.rise + (puckered + pressed + raised) * line.within(line.step).pulled_back(steps),
            pierced > 0.0F && outside.value < 2.0F * hole ? line.stations(at.point.xy, below.holes, punctured) : below.holes,
            extent > 0.0F ? below.cushion * (1.0F - powr(max(1.0F - abs(across) / extent, 0.0F), wadding.fullness)) : below.cushion
        };
    });
    return with<&Drawn_cloth::rise>(cloth, cloth.rise + cloth.cushion * wadding.loft - cloth.holes * hole);
}

inline auto material_drawn_cloth::operator()(const Surface_state held) const -> Surface_state {
    const auto& sewn = stitching;
    const metal::float2x2 steps(held.site.dx.xy, held.site.dy.xy);
    const float fall = metal::max(sewn.gather, FLT_EPSILON);
    const auto crowded = [&](const Surface_location stock, const Stitch_line line) {
        const float side = metal::max(sewn.spread() * line.width, 0.5F * sewn.cord.strand.diameter + FLT_EPSILON);
        const Dual<2> across = line.across.pulled_back(steps);
        const Dual<2> beyond = abs(across) - side;
        const Dual<2> drawn = beyond.value < 0.0F ? across / side : exp(beyond * (-1.0F / fall)) * metal::sign(across.value);
        return stock.moved(float3(-line.heading.y, line.heading.x, 0.0F), drawn * line.within(line.step).pulled_back(steps) * sewn.pull);
    };
    const auto moved = [&] {
        const Stitch_rows rows = sewn.lines.laid(held.period, sewn.lines.stitch, sewn.seed, 1.0F, sewn.width);
        return held.with<&Surface_state::stock>(rows.visited(held.site.point.xy, sewn.breadth() + 6.0F * fall, held.stock, crowded));
    };
    return sewn.pull > 0.0F && sewn.lines.sewn() ? moved() : held;
}

// --- [THREADS]

inline auto material_stitching::threaded(const Surface_state ground, const thread Stitch_rows& rows) const -> Surface_state {
    const Cord_form form = cord.formed();
    const material_yarn whole = cord.whole(form);
    const float thickness = 2.0F * form.rise;
    const float stride = stitch.stride(float3(lines.stitch, width, thickness));

    const auto near = [&](const float2 point, const metal::float2x2 footprint) {
        const float reach = breadth() + thickness + metal::max(metal::length(footprint[0]), metal::length(footprint[1]));
        return rows.visited(point, reach, Cloth_sample{}, [&](const Cloth_sample below, const Stitch_line line) {
            const auto sewn = [&](const Cloth_sample stack, const Stitch_station own) {
                const auto followed = [&] {
                    const uint4 key = rows.key(line, own.number);
                    const float2 stray = unevenness * line.step * normal_quantile(unit_draws(key).xy);
                    const Cloth_sample seen = stitch.sampled(whole,
                        {.along = own.along - stray.x,
                            .across = own.across - stray.y,
                            .heading = own.axes[0],
                            .scale = float3(own.length, line.width, thickness),
                            .stride = stride,
                            .flatness = 1.0F - cord.compression,
                            .ground = 0.0F,
                            .key = key.z},
                        footprint);
                    return stacked(stack, seen, footprint);
                };
                return lines.holds(own, metal::max(line.width, thickness)) ? followed() : stack;
            };
            return line.stations(point, below, sewn);
        });
    };
    const auto far = [&](const float pixel) {
        const float3 scale(lines.stitch, width, thickness);
        const float3 shown = fold(Steps<field_rows_limit>(segments()), float3(0.0F), [&](const uint index, const float3 sum) {
            const float3 from = scale * point(index);
            const float3 way = scale * point(index + 1U) - from;
            const float length = metal::length(way.xy);
            const float2 moment = float2(way.x * way.x - way.y * way.y, 2.0F * way.x * way.y) * safe_div(1.0F, length);
            return from.z + 0.5F * way.z > 0.0F ? sum + float3(length, moment) : sum;
        });
        const float leaning = metal::any(shown.yz != 0.0F) ? 0.5F * metal::precise::atan2(shown.z, shown.y) : 0.0F;
        const auto sewn = [&](const Cloth_sample sum, const Stitch_line line) {
            const float band = 2.0F * (spread() * line.width + form.breadth);
            const float filled = metal::saturate(shown.x * 2.0F * form.breadth / (lines.stitch * band));
            const Dual<2> cover = rows.covered(line, band, pixel) * (filled * metal::saturate(1.0F - sum.cover));
            return cover.value > 0.0F ? sum + cord.averaged(form, rotation(line.heading) * bearing(leaning)) * cover : sum;
        };
        return rows.visited(ground.site.point.xy, breadth() + form.breadth + pixel, Cloth_sample{}, sewn) * plane_field(ground.site, lines.covering(ground.site));
    };
    const Cloth_sample sample = sample_filtered_cloth<3U>(ground.site, cord.strand.diameter, near, far);
    return sample.bedded(ground.with<&Surface_state::stock>(ground.site)).with<&Surface_state::stock>(ground.stock);
}

inline auto material_stitching::operator()(const Surface_state held) const -> Surface_state {
    const auto sewn = [&] {
        const Stitch_rows rows = lines.laid(held.period, lines.stitch, seed, 1.0F, width);
        const Drawn_cloth cloth = drawn(held.site, rows);
        const Dual<2> pulled = metric_relief(held.site, cloth.rise);
        const float strain = 1.0F - metal::rsqrt(1.0F + metal::length_squared(pulled.slope) + pulled.slope_variance());
        const Surface_state ground = held.raised(cloth.rise)
                                         .with<&Surface_state::wear, &Surface_state::pores, &Surface_state::local_visibility>(
                                             metal::max(held.wear, strain), max(held.pores, cloth.holes), held.local_visibility * (1.0F - 0.5F * cloth.holes.value));
        return cord.strand.diameter > 0.0F && stitch.points.count > 3U ? threaded(ground, rows) : ground;
    };
    return lines.sewn() ? sewn() : held;
}

// --- [BEADS]

inline auto material_trimming::surface(const float tone) const -> metal_surface_properties {
    const float3 own = metal::saturate(float3(color) * tone);
    return with<&metal_surface_properties::conductor,
        &metal_surface_properties::film_weight,
        &metal_surface_properties::film_thickness,
        &metal_surface_properties::film_ior,
        &metal_surface_properties::transmission,
        &metal_surface_properties::thin_wall>(
        dielectric_surface(own, roughness), float4(own, metallic), float(film > 0.0F), film, metal::max(film_ior, 1.0F), float4(own, clarity), float(clarity > 0.0F));
}

inline auto material_beadwork::operator()(const Surface_state held) const -> Surface_state {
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

    const auto sewn = [&](const Sewn_pieces pieces, const Stitch_line line) {
        const auto threaded = [&]() -> Sewn_piece {
            const Dual<2> cover = shape_coverage(abs(line.across.pulled_back(steps)) - 0.5F * thread_diameter) * line.within(pixel).pulled_back(steps);
            return {0.5F * thread_diameter + body * tall, cover, 1.0F, line.draw, false};
        };
        const auto hung = [&](const Sewn_pieces found, const Stitch_station own) {
            const auto placed_piece = [&]() -> Sewn_piece {
                const uint4 key = rows.key(line, own.number);
                const float4 draw = unit_draws(key);
                const float3 stray = normal_quantile(unit_draws(pcg(key)).xyz);
                const float size = lognormal(spread, stray.z);
                const float half_width = radius * size;
                const float half_length = tall * size;
                const float corner = half_width * squareness;
                const float2 offset = point - own.middle;
                const auto lying = [&] {
                    const float resting = metal::atan(safe_div(thickness, line.pitch));
                    const float stroke = brushed.mean(own.middle, own.sides(line.pitch > 0.0F ? line.pitch : 2.0F * tall)) * (1.0F + 2.0F * brink) - brink;
                    return bearing(metal::mix(resting, M_PI_F - resting, metal::smoothstep(-brink, brink, stroke - draw.x)));
                };
                const float2 turned = strung ? float2(1.0F, 0.0F) : lying();
                const float shortened = metal::copysign(metal::max(metal::abs(turned.x), steepest), turned.x);
                const float2 swung = bearing(strung ? lean * stray.x : 0.0F);
                const Dual<2> run = (own.along - 0.5F * own.length).pulled_back(steps);
                const Dual<2> beside = own.across.pulled_back(steps);
                const Dual<2> u = run * swung.x + beside * swung.y;
                const Dual<2> v = (beside * swung.x - run * swung.y) / shortened;
                const Dual<2> below = v - seat * half_length;
                const Dual<2> wide = max(abs(u) - corner, 0.0F);
                const Dual<2> outline = length(wide, max(abs(below) / elongation - corner, 0.0F)) + min(max(abs(u), abs(below) / elongation) - corner, 0.0F) - (half_width - corner);
                const Dual<2> cover = shape_coverage(strung ? outline : max(outline, hole * half_width - length(u, v)));
                const auto facing = [&](const float angle) { return sector * metal::rint(angle / sector); };
                const auto rounded = [&] {
                    const float rounding = half_width - corner;
                    const float least = flattest * half_width;
                    const Dual<2> girth = elongation * (corner + sqrt(max(rounding * rounding - squared(wide), least * least)));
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
                    return (v + half_length * (1.0F - seat)) * turned.y + (u * stray.x + v * stray.y) * lean + wall + thickness;
                };
                const float sag = bends.x - bends.y;
                const Dual<2> bridged(0.5F * (sag * metal::length_squared(offset) + bends.y * half_length * half_length), sag * offset, metal::float2x2(sag));
                const Dual<2> laid = !strung && thread_diameter > 0.0F && u.value > 0.0F ? shape_coverage(abs(beside) - 0.5F * thread_diameter) : Dual<2>();
                return {(strung ? rounded() : hanging() + laid * (0.5F * thread_diameter)) + bridged.pulled_back(steps), cover, laid, key, turned.x < 0.0F};
            };
            return lines.holds(own, 2.0F * tall) ? found.joined(placed_piece()) : found;
        };
        return line.stations(point, thread_diameter > 0.0F ? pieces.joined(threaded()) : pieces, hung);
    };
    const auto filled = [&](const Dual<2> sum, const Stitch_line line) {
        const float cut = strung ? 0.0F : 0.25F * M_PI_F * hole * hole;
        const float area = (4.0F - (4.0F - M_PI_F) * (1.0F - squareness) * (1.0F - squareness)) * radius * tall * (1.0F - cut);
        return sum + rows.covered(line, 2.0F * tall, pixel).pulled_back(steps) * (area / (line.step * 2.0F * tall));
    };

    const auto shown = [&](const Surface_state ground, const metal_surface_properties surface, const Dual<2> cover, const uint element) {
        const bool first = cover.value > 0.5F;
        return ground.replaced(surface, cover, held.constituent + 1U)
            .with<&Surface_state::element, &Surface_state::conductor>(first ? element : ground.element, first ? Band_spectrum{} : ground.conductor);
    };
    const auto pieced = [&](const Surface_state ground, const Sewn_piece piece) {
        const float tone = shade > 0.0F ? metal::exp(shade * normal_quantile(unit_draws(piece.key).y)) : 1.0F;
        const auto own = piece.turned ? back.surface(tone) : face.surface(tone);
        const float laid = piece.thread_cover.value;
        return piece.cover.value > 0.0F ? shown(ground, laid > 0.0F ? phase_mixed(own, dielectric_surface(float3(thread_color), 0.5F), laid) : own, piece.cover, piece.key.z) : ground;
    };
    const auto worked = [&] {
        const float reach = tall * (1.0F + seat) * (1.0F + 3.0F * spread) + pixel;
        const Sewn_pieces pieces = seen > 0.0F ? rows.visited(point, reach, Sewn_pieces{}, sewn) : Sewn_pieces{};
        const Surface_state close = pieced(pieced(held, pieces.lower), pieces.upper);
        const auto distant = [&] {
            const Dual<2> cover = -expm1(-rows.visited(point, tall + pixel, Dual<2>(), filled)) * lines.covering(at);
            const float turned = strung ? 0.0F : metal::saturate(brushed.mean(point, steps));
            const Surface_state far = shown(held, phase_mixed(face.surface(1.0F), back.surface(1.0F), turned), cover, held.element);
            const Surface_state met = seen > 0.0F ? close.with<&Surface_state::surface>(phase_mixed(far.surface, close.surface, seen)) : far;
            return met.raised(at.hidden((strung ? body * body : 2.0F * lean * lean + cup * cup) * cover.value, seen));
        };
        return (seen < 1.0F ? distant() : close).raised(pieces.rise() * seen);
    };
    return lines.sewn() ? worked() : held;
}

#endif
