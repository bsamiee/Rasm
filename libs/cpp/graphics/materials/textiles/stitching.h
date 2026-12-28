#pragma once

#include "cordage.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "motif.h"
#include "yarn.h"
#ifdef __METAL_VERSION__
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_stitches_beside = 3 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.05F) material_embroidery {
    material_yarn yarn;
    material_weave_figure figure MEANING("Area the stitches cover");
    material_weave_figure cut MEANING("Holes cut through cloth and stitches, over the same ground");
    float heading PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the stitches run in");
    float spacing PARAMETER(parameter_unit_meter, 0.00005F, 0.01F, "Distance from one thread to the next") USUAL(0.0002F, 0.0005F);
    float stitch PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Length of a stitch of a filled area, 0 for satin stitch from edge to edge") USUAL(0.003F, 0.004F);
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of each row of stitches over the one before, in stitches") USUAL(0.2F, 0.5F);
    float loft PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height the threads stand at in the middle of the area, over the padding below") USUAL(0.0002F, 0.002F);
    float compression PARAMETER(parameter_unit_one, 0.0F, 0.99F, "Thickness a thread loses to its width") USUAL(0.2F, 0.6F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of where a thread ends, in spacings") USUAL(0.1F, 0.5F);
    uint32_t seed MEANING("Draw of the threads");
    STAGE
} material_embroidery;

// --- [STITCHES]

typedef struct material_stitch_lines {
    simd_float2 pitch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between the lines of each direction, 0 for a direction without") USUAL(0.002F, 0.15F);
    simd_float2 direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the lines run in");
    simd_float2 stagger PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Start of each line after the one before, in stitches");
    simd_uint2 late MEANING("Lines of each direction that start half a stitch late, one bit each, repeated after 32 lines");
} material_stitch_lines;

typedef struct ROLE(finish, 0.05F) material_stitching {
    material_cord thread MEANING("Thread of the stitches, a diameter of 0 for none");
    material_course stitch MEANING("Course of the thread through one stitch: along in stitch lengths, across in stitch widths, up in thicknesses of the thread over the cloth, below 0 under it");
    material_cord couched MEANING("Cord laid along the lines for the stitches to hold down, a diameter of 0 for none");
    material_stitch_lines lines MEANING("Straight lines sewn all over");
    field_stroke path MEANING("Drawn lines, sewn with a whole number of stitches from one corner to the next. A waypoint with a width gives the stitches that width");
    material_guide figure PARAMETER(
        parameter_unit_meter, -1.0F, 1.0F, "Distance from the edge of the area sewn, below 0 inside, read over each whole stitch. The whole face where it follows no field");
    simd_float2 size PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length of a stitch along its line and width across it") USUAL(0.002F, 0.01F);
    float loft PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height of the padding under the middle of a wide stitch") USUAL(0.0F, 0.002F);
    float sinking PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth the thread draws the cloth down along itself") USUAL(0.0F, 0.0005F);
    float pucker PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height of the gathers each stitch draws up beside its line") USUAL(0.0F, 0.0005F);
    float gather PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance from the stitches the cloth is disturbed over") USUAL(0.001F, 0.01F);
    float pull PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Distance the thread draws the cloth in from either side, which material_drawn_cloth gives the yarns") USUAL(0.0F, 0.0005F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of a stitch from its place, in stitch lengths") USUAL(0.0F, 0.08F);
    uint32_t seed MEANING("Draw of the stitches");
    STAGE
#ifdef __METAL_VERSION__
    auto sewn() const -> bool { return metal::any(lines.pitch > 0.0F) || path.waypoints.count > 0U; }

    auto drawing() const -> Path_tree { return {reinterpret_cast<const device field_tree*>(path.waypoints.first)}; }

    auto points() const -> uint { return stitch.count; }

    auto point(const uint index) const -> float3 { return float3(stitch.points[index]); }

    auto spread() const -> float {
        return fold(Steps<material_course_points>(points()), 0.0F, [&](const uint index, const float held) { return metal::max(held, metal::abs(point(index).y)); });
    }

    auto breadth() const -> float;

    auto lined(Pattern_period period) const -> struct Stitch_lines;

    template <typename State, typename Step>
    auto visited(const Dual_vector<2, 2> at, struct Stitch_lines laid, float reach, State start, Step step) const -> State;

    auto drawn(Surface_state held) const -> struct Drawn_cloth;

    auto threaded(Surface_state ground) const -> Surface_state;
#endif
} material_stitching;

typedef struct ROLE(finish, 0.05F) material_drawn_cloth {
    material_stitching stitching MEANING("Stitches to come, laid before the cloth so its yarns crowd toward them");
    STAGE
} material_drawn_cloth;

// --- [PADDING]

typedef struct ROLE(finish, 0.3F) material_quilting {
    material_stitching seam MEANING("Seams through the padding, a thread of no diameter for welded ones");
    float loft PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height of the padding between seams") USUAL(0.002F, 0.02F);
    float fullness PARAMETER(parameter_unit_one, 1.0F, 8.0F, "Section of the padding, round at 2 and flat on top above it");
    float reach PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from a seam at which the padding stands at its height, 0 for halfway to the next straight line") USUAL(0.01F, 0.08F);
    STAGE
#ifdef __METAL_VERSION__
    template <typename Finish>
    auto over(const Surface_state held, const Finish finish) const -> Surface_state;
#endif
} material_quilting;

#ifdef __METAL_VERSION__

struct Stitch {
    Dual<2> height;
    Dual<2> shown;
};

struct Stitch_lines {
    metal::array<Laid_rows, 2> rows;
    float2 tile;
    float2 scale;
};

struct Stitch_line {
    Dual<2> along;
    Dual<2> across;
    float2 heading;
    float stitch;
    float width;
    float count;
    int2 row;
    uint way;
    uint key;

    auto run() const -> float { return stitch * count; }

    auto within(const float reach) const -> Dual<2> { return count > 0.0F ? smoothstep(-reach, 0.0F, along) * smoothstep(-reach, 0.0F, run() - along) : Dual<2>(1.0F); }

    auto center(const float2 point, const float number) const -> float2 { return point + heading * ((number + 0.5F) * stitch - along.value) - float2(-heading.y, heading.x) * across.value; }
};

struct Drawn_cloth {
    Dual<2> rise = 0.0F;
    Dual<2> holes = 0.0F;
};

struct Stitch_branch {
    Path_place place;
    float along;
    uint contour;
    float2 point;
};

struct Stitch_branches {
    static constexpr constant uint most = 4U;

    metal::array<Stitch_branch, most> found;
    uint count = 0U;

    auto joined(const Stitch_branch next, const float apart) const -> Stitch_branches {
        const uint same = fold(Steps<most>(count), count, [&](const uint index, const uint held) {
            const thread Stitch_branch& known = found[index];
            return held == count && known.contour == next.contour && metal::abs(known.along - next.along) < apart && metal::distance(known.point, next.point) < apart ? index : held;
        });
        const bool nearer = same < count ? next.place.distance < found[same].place.distance : count < most;
        Stitch_branches after = *this;
        nearer ? void(after.found[same] = next) : void();
        after.count = metal::max(count, nearer ? same + 1U : 0U);
        return after;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STITCH_PROFILE]

static inline auto sample_stitch(const Dual<2> along, const float length, const float covering, const float diameter, const float pixel) -> Stitch {
    const auto dived = [&]() -> Stitch {
        const float rate = 2.0F / (covering * length);
        const Dual<2> place = (along - (metal::floor(along.value / length) + 0.5F) * length) * rate;
        const Dual<2> dip = min(squared(place), 1.0F);
        const float blur = metal::max(0.5F * pixel * rate, 0x1p-12F);
        return {-squared(dip) * diameter, smoothstep(-blur, blur, 1.0F - abs(place))};
    };
    return length * covering > 0.0F ? dived() : Stitch{0.0F, float(length == 0.0F)};
}

// --- [EMBROIDERY]

inline auto material_embroidery::operator()(const Surface_state held) const -> Surface_state {
    constexpr float edge = 0.5F;
    const auto turn = rotation(heading);
    const float cell = figure.cell();
    const auto padded = [&](const Dual<2> ink) {
        const Dual<2> inside = saturate(ink / edge - 1.0F);
        return loft * sqrt(inside * (2.0F - inside));
    };
    const auto near = [&](const float2 point, const metal::float2x2 footprint) {
        const float pixel = metal::length(turn[0] * footprint);
        const float2 local = point * turn;
        const float first = metal::floor(local.y / spacing - 0.5F);
        const auto sewn = [&](const uint index) {
            const float row = first + float(index);
            const uint key = pcg(uint3(as_type<uint>(int(row)), seed, 1U)).x;
            const Yarn_irregularity wander = Yarn_irregularity::drawn(key, local.x / cell);
            const Dual<2> along(local.x, turn[0]);
            const Dual<2> shifted = along + unevenness * spacing * wander.at(along / cell, 0U);
            const float center = (row + 0.5F) * spacing;
            const Dual_vector<2, 2> site{{{shifted * turn[0].x + center * turn[1].x, shifted * turn[0].y + center * turn[1].y}}};
            const Dual<2> ink = composed<2>(figure.share(site.value()), site);
            const float reach = metal::max(pixel / cell, 0x1p-12F);
            const Dual<2> mask = smoothstep(edge - reach, edge + reach, ink);
            const Stitch lay = sample_stitch(along + stagger * row * stitch, stitch, 1.0F, yarn.diameter, pixel);
            const auto threaded = [&] {
                return yarn_section(yarn,
                    {.along = along,
                        .across = {local.y - center, turn[1]},
                        .heading = turn[0],
                        .lift = padded(ink) + lay.height,
                        .flatness = 1.0F - compression,
                        .radius = 0.5F * yarn.diameter,
                        .key = key},
                    footprint)
                    .covered(lay.shown * mask);
            };
            return mask.value * lay.shown.value > 0.0F ? threaded() : Yarn_section{};
        };
        const metal::array<Yarn_section, 2> sections{{sewn(0U), sewn(1U)}};
        return composite_yarn_sections(sections, [&](const uint index) { return shade_yarn_section(yarn, sections[index], float3(yarn.color), footprint); }, footprint);
    };
    const auto far = [&](const float width) {
        const float2 point = held.stock.point.xy;
        const Cloth_sample level = average_yarn_appearance(yarn, float3(yarn.color), turn[0], 0.0F, compression);
        const float packing = metal::saturate(average_yarn_width(yarn) * metal::rsqrt(1.0F - compression) / spacing);
        const Dual<2> ink = figure.share(point);
        const Dual<2> lift = padded(ink);
        return with<&Cloth_sample::height, &Cloth_sample::grade>(level, lift.value, lift.slope) * (packing * figure.inside(ink, width));
    };
    const Surface_state sewn = figure.drawn() ? sample_filtered_cloth<3U>(held.stock, spacing, near, far).bedded(held) : held;
    const auto pierced = [&] {
        const float width = held.stock.footprint();
        const float2 frayed = held.stock.point.xy + unevenness * spacing * Yarn_irregularity::drawn(seed, metal::dot(held.stock.point.xy, float2(1.0F, M_SQRT2_F)) / spacing).value.xy;
        const float span = metal::max(width / cut.cell(), 0x1p-12F);
        const Dual<2> ink = cut.share(frayed);
        const float open = metal::mix(metal::saturate(edge + (ink.value - edge) / span), cut.inside(ink, width).value, metal::smoothstep(0.5F, 1.0F, span));
        return sewn.with<&Surface_state::surface>(with<&metal_surface_properties::opacity>(sewn.surface, sewn.surface.opacity * (1.0F - open)));
    };
    return cut.drawn() ? pierced() : sewn;
}

// --- [LINES]

inline auto material_stitching::breadth() const -> float {
    const auto widest = [&] {
        const Path_tree tree = drawing();
        const field_tree held = *tree.held;
        const float4 widths(tree.nodes()[held.first_node[held.level_count - 1U]].width);
        return 2.0F * path.width * metal::max(metal::max(widths.x, widths.y), metal::max(widths.z, widths.w));
    };
    return spread() * (path.waypoints.count > 1U ? metal::max(size.y, widest()) : size.y);
}

inline auto material_stitching::lined(const Pattern_period period) const -> Stitch_lines {
    const auto rowed = [&](const uint way) {
        const bool laid = lines.pitch[way] > 0.0F;
        return Laid_rows::fitted(lines.direction[way], metal::max(size.x, FLT_EPSILON), laid ? lines.pitch[way] : 1.0F, laid ? period : Pattern_period{}, lines.stagger[way] * size.x);
    };
    const float2 stated(path.period);
    const float2 tile = Lattice_repeat::fitted(period, stated).pitch;
    return {{{rowed(0U), rowed(1U)}}, stated, metal::select(float2(1.0F), stated / tile, tile > 0.0F)};
}

template <typename State, typename Step>
inline auto material_stitching::visited(const Dual_vector<2, 2> at, const Stitch_lines laid, const float reach, const State start, const Step step) const -> State {
    constexpr uint beside = 3U;
    const float2 point = at.value();
    const auto straight = [&](const uint index, const State held) {
        const uint way = index / beside;
        const auto met = [&] {
            const thread Laid_rows& rows = laid.rows[way];
            const float number = metal::rint(metal::dot(point, rows.axes[1]) / rows.pitch) + float(index % beside) - 1.0F;
            const int2 site = rows.repeat.wrapped(int2(0, int(number)));
            const float late = 0.5F * float((lines.late[way] >> (as_type<uint>(int(number)) & 31U)) & 1U);
            const Dual<2> across = dot(at, rows.axes[1]) - number * rows.pitch;
            const Dual<2> along = dot(at, rows.axes[0]) + (float(site.x) - late) * rows.step - number * rows.slide;
            return metal::abs(across.value) < reach ? step(held, Stitch_line{along, across, rows.axes[0], rows.step, size.y, 0.0F, site, way, 0U}) : held;
        };
        return lines.pitch[way] > 0.0F ? met() : held;
    };
    const State sown = fold(Steps<2U * beside>(), start, straight);

    const auto drawn_lines = [&] {
        const Path_tree tree = drawing();
        const float2 place = point * laid.scale;
        const bool2 repeated = laid.tile > 0.0F;
        const float2 cell = metal::select(place, place - laid.tile * metal::floor(place / laid.tile), repeated);
        const bool2 low = cell < 0.5F * laid.tile;
        const float2 onward = metal::select(-laid.tile, laid.tile, low);
        const float2 border = metal::select(laid.tile - cell, cell, low);
        const Path_search search{reach};
        const Stitch_branches branches = fold(Steps<4U>(), Stitch_branches{}, [&](const uint image, const Stitch_branches held) {
            const bool2 moved((image & 1U) != 0U, (image & 2U) != 0U);
            const float3 seen(cell + metal::select(float2(0.0F), onward, moved), 0.0F);
            const auto walk = [&] {
                return tree.walked(
                    held,
                    [&](const device field_tree_node& node) { return tree.apart(node, seen); },
                    [&](const Stitch_branches) { return reach; },
                    [&](const field_tree_leaf leaf, const uint index, const Stitch_branches before) {
                        const Path_place found = tree.nearer(seen, search, leaf, index, Path_place::beyond(reach));
                        const auto known = [&] {
                            const float along = metal::mix(leaf.start_along, leaf.end_along, Space_arc::of(leaf).traveled(found.parameter));
                            return before.joined({found, along, leaf.contour, seen.xy}, 2.0F * reach);
                        };
                        return found.found() ? known() : before;
                    });
            };
            return metal::all(!moved || (repeated && border < reach)) ? walk() : held;
        });
        return fold(Steps<Stitch_branches::most>(branches.count), sown, [&](const uint index, const State held) {
            const Stitch_branch branch = branches.found[index];
            const field_nearest nearest = tree.answer(float3(branch.point, 0.0F), branch.place);
            const field_path_extent extent = tree.extents()[nearest.source];
            const float2 heading = safe_normalize(float3(nearest.heading).xy);
            const float2 normal(-heading.y, heading.x);
            const float2 offset = nearest.distance * float3(nearest.direction).xy;
            const float2 behind(extent.before);
            const float2 ahead(extent.after);
            const float first = metal::isfinite(behind.x) ? behind.x : 0.0F;
            const float run = metal::max((metal::isfinite(ahead.x) ? ahead.x : extent.length) - first, FLT_EPSILON);
            const float count = metal::max(metal::rint(run / metal::max(size.x, FLT_EPSILON)), 1.0F);
            const float width = 2.0F * path.width * nearest.width;
            const Dual<2> along = dot(at, heading) + (nearest.along + metal::dot(offset, heading) - first - metal::dot(point, heading));
            const Dual<2> across = dot(at, normal) + (metal::dot(offset, normal) - metal::dot(point, normal));
            const uint key = pcg(uint3(nearest.contour, uint(metal::rint(wrapped(first, metal::max(extent.length, FLT_EPSILON)) / size.x)), seed)).x;
            return step(held, Stitch_line{along, across, heading, run / count, width > 0.0F ? width : size.y, count, int2(0), 2U, key});
        });
    };
    return path.waypoints.count > 0U ? drawn_lines() : sown;
}

// --- [CLOTH]

inline auto material_stitching::drawn(const Surface_state held) const -> Drawn_cloth {
    const Surface_location at = held.site;
    const auto place = Dual_vector<2, 2>{{{plane_axis(at, float2(1.0F, 0.0F)), plane_axis(at, float2(0.0F, 1.0F))}}};
    const float thickness = thread.strand.diameter > 0.0F ? 2.0F * thread.formed().rise : 0.0F;
    const float hole = 0.6F * thickness;
    const float width = at.footprint();
    const float edge = spread();
    const float reach = breadth() + 4.0F * gather + 2.0F * hole + width;
    const float pierced = hole > 0.0F ? frequency_clamp(width / (4.0F * hole)) : 0.0F;
    return visited(place, lined(held.period), reach, Drawn_cloth{}, [&](const Drawn_cloth below, const Stitch_line line) -> Drawn_cloth {
        const float side = edge * line.width;
        const Dual<2> outside = max(abs(line.across) - side, 0.0F);
        const Dual<2> ended = line.within(line.stitch);
        const auto gathered = [&] {
            const Dual<2> phase = line.along / line.stitch;
            const float seen = frequency_clamp(metal::length(phase.slope));
            const Dual<2> crest = cospi(phase * 2.0F) * seen + hidden(phase, 0.5F * math_tau * math_tau, seen);
            const Dual<2> distance = outside / gather;
            return crest * distance * exp(1.0F - distance) * pucker;
        };
        const Dual<2> pressed = sinking > 0.0F ? exp(outside * (-1.0F / metal::max(gather, thickness))) * -sinking : Dual<2>();
        const auto padded = [&] {
            const Dual<2> crown = saturate(1.0F - squared(line.across / side));
            return squared(crown) * loft;
        };
        const auto punctured = [&] {
            const float first = metal::floor(line.along.value / line.stitch) - 1.0F;
            const uint segments = points() > 0U ? points() - 1U : 0U;
            return fold(Steps<uint(material_stitches_beside) * material_course_points>(uint(material_stitches_beside) * segments), below.holes, [&](const uint index, const Dual<2> open) {
                const float number = first + float(index / segments);
                const float3 from = point(index % segments);
                const float3 to = point(index % segments + 1U);
                const auto dived = [&] {
                    const float3 through = metal::mix(from, to, from.z / (from.z - to.z));
                    const Dual<2> distance = length(line.along - (number + through.x) * line.stitch, line.across - through.y * line.width);
                    return max(open, Crease_profile{hole}(distance)*pierced);
                };
                return from.z * to.z < 0.0F && (line.count == 0.0F || (number >= 0.0F && number < line.count)) ? dived() : open;
            });
        };
        return {
            below.rise + ((pucker * gather > 0.0F ? gathered() : Dual<2>()) + pressed + (loft * side > 0.0F && metal::abs(line.across.value) < side ? padded() : Dual<2>())) * ended,
            pierced > 0.0F && outside.value < 2.0F * hole ? punctured() : below.holes
        };
    });
}

inline auto material_drawn_cloth::operator()(const Surface_state held) const -> Surface_state {
    struct Shift {
        float2 distance = 0.0F;
        float2 across = 0.0F;
        float2 down = 0.0F;
    };

    const Surface_location at = held.site;
    const float2 dx = at.dx.xy;
    const float2 dy = at.dy.xy;
    const float spread = stitching.spread();
    const float fall = metal::max(stitching.gather, FLT_EPSILON);
    const auto place = Dual_vector<2, 2>{{{plane_axis(at, float2(1.0F, 0.0F)), plane_axis(at, float2(0.0F, 1.0F))}}};
    const auto moved = [&] {
        const Shift shift = stitching.visited(place, stitching.lined(held.period), stitching.breadth() + 6.0F * fall, Shift{}, [&](const Shift sum, const Stitch_line line) -> Shift {
            const float side = metal::max(spread * line.width, 0.5F * stitching.thread.strand.diameter + FLT_EPSILON);
            const float beyond = metal::abs(line.across.value) - side;
            const bool under = beyond < 0.0F;
            const float held_back = metal::exp(-metal::max(beyond, 0.0F) / fall);
            const float amount = stitching.pull * line.within(line.stitch).value;
            const float drawn = amount * (under ? line.across.value / side : metal::sign(line.across.value) * held_back);
            const float rate = amount * (under ? 1.0F / side : -held_back / fall);
            const float2 normal(-line.heading.y, line.heading.x);
            return {sum.distance + normal * drawn, sum.across + normal * (rate * metal::dot(normal, dx)), sum.down + normal * (rate * metal::dot(normal, dy))};
        });
        const Surface_location stock = held.stock;
        return held.with<&Surface_state::stock>(with<&Surface_location::point, &Surface_location::dx, &Surface_location::dy>(
            stock, stock.point + float3(shift.distance, 0.0F), stock.dx + float3(shift.across, 0.0F), stock.dy + float3(shift.down, 0.0F)));
    };
    return stitching.pull > 0.0F && stitching.sewn() ? moved() : held;
}

// --- [THREADS]

inline auto material_stitching::threaded(const Surface_state ground) const -> Surface_state {
    const bool sewing = thread.strand.diameter > 0.0F && points() > 3U;
    const bool holding = couched.strand.diameter > 0.0F;
    const Cord_form form = thread.formed();
    const Cord_form laid = couched.formed();
    const material_yarn whole = thread.whole(form);
    const float thickness = 2.0F * form.rise;
    const float edge = spread();
    const float stride = stitch.stride(float3(size, thickness));
    const Stitch_lines set = lined(ground.period);

    const auto near = [&](const float2 point, const metal::float2x2 footprint) {
        const float pixel = metal::max(metal::length(footprint[0]), metal::length(footprint[1]));
        const float reach = metal::max(breadth() + thickness, 1.5F * laid.breadth) + pixel;
        return visited(Dual_vector<2, 2>::variables(point), set, reach, Cloth_sample{}, [&](const Cloth_sample below, const Stitch_line line) {
            const auto corded = [&] {
                const Cloth_sample seen =
                    couched.sampled(laid, {.along = line.along, .across = line.across, .heading = line.heading, .lift = laid.rise, .key = line.key ^ as_type<uint>(line.row.y)}, footprint);
                return stacked(below, seen * line.within(pixel), footprint);
            };
            const Cloth_sample held = holding ? corded() : below;
            const float first = metal::floor(line.along.value / line.stitch) - 1.0F;
            const auto stitched = [&](const uint index, const Cloth_sample stack) {
                const float number = first + float(index);
                const auto formed = [&] {
                    const uint4 key =
                        line.way < 2U ? pcg(uint4(as_type<uint2>(set.rows[line.way].repeat.wrapped(int2(int(number), line.row.y))), seed, line.way)) : pcg(uint4(line.key, uint(number), seed, 2U));
                    const float2 middle = line.center(point, number);
                    const metal::float2x2 sides(line.heading * line.stitch, float2(-line.heading.y, line.heading.x) * metal::max(line.width, thickness));
                    const float2 stray = unevenness * line.stitch * normal_quantile(unit_draws(key).xy);
                    const auto followed = [&] {
                        const Cloth_sample seen = stitch.sampled(whole,
                            {.along = line.along - number * line.stitch - stray.x,
                                .across = line.across - stray.y,
                                .heading = line.heading,
                                .scale = float3(line.stitch, line.width, thickness),
                                .stride = stride,
                                .flatness = 1.0F - thread.compression,
                                .ground = 0.0F,
                                .key = key.z},
                            footprint);
                        return stacked(stack, seen, footprint);
                    };
                    return figure.field == 0U || figure.mean(middle, sides) <= 0.0F ? followed() : stack;
                };
                return line.count == 0.0F || (number >= 0.0F && number < line.count) ? formed() : stack;
            };
            return sewing ? fold(Steps<uint(material_stitches_beside)>(), held, stitched) : held;
        });
    };
    const auto far = [&](const float width) {
        const auto seen_length = [&](const uint index, const float3 sum) {
            const float3 from = float3(size, thickness) * point(index);
            const float3 way = float3(size, thickness) * point(index + 1U) - from;
            const float length = metal::length(way.xy);
            const float2 moment = float2(way.x * way.x - way.y * way.y, 2.0F * way.x * way.y) * safe_div(1.0F, length);
            return from.z + 0.5F * way.z > 0.0F ? sum + float3(length, moment) : sum;
        };
        const float3 shown = fold(Steps<material_course_points>(sewing ? points() - 1U : 0U), float3(0.0F), seen_length);
        const float leaning = metal::any(shown.yz != 0.0F) ? 0.5F * metal::precise::atan2(shown.z, shown.y) : 0.0F;
        const float across = 2.0F * edge * size.y + 2.0F * form.breadth;
        const float filled = metal::saturate(shown.x * 2.0F * form.breadth / (size.x * across));
        const auto covered = [&](const Stitch_line line, const float band) {
            const float blur = metal::max(line.way < 2U ? metal::min(width, lines.pitch[line.way]) : width, 0.01F * band);
            return smoothstep(-0.5F, 0.5F, (0.5F * band - abs(line.across)) / blur) * metal::min(1.0F, band / blur);
        };
        const float reach = 0.5F * metal::max(across, 2.0F * laid.breadth) + width;
        const float inside =
            figure.field == 0U ? 1.0F : metal::saturate(0.5F - figure.mean(ground.site.point.xy, metal::float2x2(ground.site.dx.xy, ground.site.dy.xy)) / metal::max(width, FLT_EPSILON));
        return visited(Dual_vector<2, 2>::variables(ground.site.point.xy), set, reach, Cloth_sample{}, [&](const Cloth_sample sum, const Stitch_line line) {
            const Dual<2> ended = line.within(width);
            const Cloth_sample threads = sewing ? thread.averaged(form, rotation(line.heading) * bearing(leaning)) * (covered(line, across) * ended * (filled * inside)) : Cloth_sample{};
            const Cloth_sample cords = holding ? couched.averaged(laid, line.heading) * (covered(line, 2.0F * laid.breadth) * ended) : Cloth_sample{};
            const Cloth_sample seen = threads + cords * (1.0F - threads.area());
            return sum + seen * (1.0F - metal::min(sum.cover, 1.0F));
        });
    };
    const auto shown = [&] {
        const float finest = sewing ? thread.strand.diameter : couched.strand.diameter;
        const Surface_state flat = ground.with<&Surface_state::stock>(ground.site);
        const Cloth_sample sample = sample_filtered_cloth<3U>(ground.site, finest, near, far);
        return sample.bedded(flat).with<&Surface_state::stock>(ground.stock);
    };
    return (sewing || holding) && sewn() ? shown() : ground;
}

inline auto material_stitching::operator()(const Surface_state held) const -> Surface_state {
    const auto pulled = [&] {
        const Drawn_cloth cloth = drawn(held);
        const float hole = 0.6F * thread.strand.diameter;
        const Surface_state ground = held.raised(cloth.rise - cloth.holes * hole);
        return threaded(ground.with<&Surface_state::pores, &Surface_state::local_visibility>(max(ground.pores, cloth.holes), ground.local_visibility * (1.0F - 0.5F * cloth.holes.value)));
    };
    return sewn() ? pulled() : held;
}

// --- [QUILTING]

template <typename Finish>
inline auto material_quilting::over(const Surface_state held, const Finish finish) const -> Surface_state {
    const Surface_location at = held.site;
    const float hole = 0.6F * seam.thread.strand.diameter;
    const float2 halfway = metal::select(float2(0.0F), 0.5F * seam.lines.pitch, seam.lines.pitch > 0.0F);
    const float farthest = reach > 0.0F ? reach : metal::max(halfway.x, halfway.y);
    const auto place = Dual_vector<2, 2>{{{plane_axis(at, float2(1.0F, 0.0F)), plane_axis(at, float2(0.0F, 1.0F))}}};
    const auto cushioned = [&](const Dual<2> below, const Stitch_line line) {
        const float extent = reach > 0.0F ? reach : line.way < 2U ? halfway[line.way] : farthest;
        const Dual<2> middle = 1.0F - abs(line.across) / extent;
        return below * (1.0F - powr(max(middle, 0.0F), fullness));
    };
    const bool stitched = seam.sewn();
    const Dual<2> cushion = stitched && loft > 0.0F ? seam.visited(place, seam.lined(held.period), farthest, Dual<2>(loft), cushioned) : Dual<2>();
    const Drawn_cloth cloth = stitched ? seam.drawn(held) : Drawn_cloth{};
    const Dual<2> rise = cushion + cloth.rise - cloth.holes * hole;
    const Dual<2> pulled = metric_relief(at, rise);
    const float strain = 1.0F - metal::rsqrt(1.0F + metal::length_squared(pulled.slope) + pulled.slope_variance());
    const Surface_state backing = finish(held.with<&Surface_state::wear>(metal::max3(held.wear, strain, cloth.holes.value)));
    const float sunk = cloth.holes.value * hole;
    return seam.threaded(backing.raised(rise).with<&Surface_state::pores, &Surface_state::local_visibility>(
        max(backing.pores, cloth.holes), backing.local_visibility * (1.0F - fiber_horizon(sunk, metal::max(hole, FLT_MIN)))));
}

inline auto material_quilting::operator()(const Surface_state held) const -> Surface_state {
    return over(held, [](const Surface_state backing) { return backing; });
}

#endif
