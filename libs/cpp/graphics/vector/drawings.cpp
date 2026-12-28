#include "drawings.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <exception>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <numeric>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/vectors.h"
#include "paints.h"
#include "paths.h"

namespace {

using graphics::scheduling::greatest_finite;
using graphics::scheduling::listed;
using graphics::scheduling::within;
using graphics::vector::Box;
using graphics::vector::Plane;

// --- [TYPES] ---------------------------------------------------------------------------

struct Path_rows {
    std::uint32_t first_curve;
    std::uint32_t curve_count;
    Box bounds;
};

struct Surroundings {
    Plane space;
    std::array<float, 4> tint;
    std::uint32_t level;
    Box clip;
    bool knocks;
    bool copied;
    std::uint32_t depth;
};

struct Drawing_rows {
    std::vector<vector_curve> curves;
    std::vector<vector_contour> contours;
    std::vector<std::uint32_t> contours_before;
    std::span<const vector_node> nodes;
    std::span<const vector_shape> shapes;
    std::span<const vector_group> groups;
    std::span<const vector_instances> instances;
    std::span<const vector_placement> placements;
    std::span<const vector_stroke> strokes;
    std::span<const float> dashes;
    std::span<const vector_width> widths;
    std::span<const vector_paint> paints;
    std::span<const vector_stop> stops;
    std::span<const vector_mesh_point> mesh_points;
    std::span<const float> levels;
    std::span<const float> coordinates;
    std::size_t verb_count;

    explicit Drawing_rows(const vector_drawing& drawing)
        : curves(vector_paths_outline(drawing.paths, nullptr, nullptr, nullptr).curve_count),
          contours(vector_paths_outline(drawing.paths, nullptr, nullptr, nullptr).contour_count),
          contours_before(drawing.paths.path_count + 1U),
          nodes{listed(drawing.nodes, drawing.node_count)},
          shapes{listed(drawing.shapes, drawing.shape_count)},
          groups{listed(drawing.groups, drawing.group_count)},
          instances{listed(drawing.instances, drawing.instances_count)},
          placements{listed(drawing.placements, drawing.placement_count)},
          strokes{listed(drawing.strokes, drawing.stroke_count)},
          dashes{listed(drawing.dashes, drawing.dash_count)},
          widths{listed(drawing.widths, drawing.width_count)},
          paints{listed(drawing.paints, drawing.paint_count)},
          stops{listed(drawing.stops, drawing.stop_count)},
          mesh_points{listed(drawing.mesh_points, drawing.mesh_point_count)},
          levels{listed(drawing.levels, drawing.level_count)},
          coordinates{listed(static_cast<const float*>(__builtin_assume_aligned(drawing.paths.points, alignof(float))), 2U * drawing.paths.point_count)},
          verb_count{drawing.paths.verb_count} {
        vector_paths_outline(drawing.paths, curves.data(), contours.data(), contours_before.data());
    }

    auto path_count() const -> std::size_t { return contours_before.size() - 1U; }
};

// --- [CHECKS]

auto at_row(std::size_t row, std::expected<void, scheduling_refusal> checked) -> std::expected<void, scheduling_refusal> {
    return std::move(checked).transform_error([row](scheduling_refusal refusal) {
        refusal.row = static_cast<std::uint32_t>(row + 1U);
        return refusal;
    });
}

auto below(const char* control, std::uint32_t value, std::size_t count) -> std::expected<void, scheduling_refusal> { return within(control, value, 0.0, static_cast<double>(count) - 1.0); }

auto below_or_none(const char* control, std::uint32_t value, std::size_t count) -> std::expected<void, scheduling_refusal> {
    return value == vector_none ? std::expected<void, scheduling_refusal>{} : below(control, value, count);
}

auto run_within(const char* control, std::uint32_t first, std::uint32_t count, std::size_t rows) -> std::expected<void, scheduling_refusal> {
    return within(control, static_cast<double>(first) + count, 0.0, count == 0U ? std::numeric_limits<double>::max() : static_cast<double>(rows));
}

auto finite_run(std::span<const float> values) -> std::size_t {
    return static_cast<std::size_t>(std::ranges::find_if_not(values, [](float value) static { return std::isfinite(value); }) - values.begin());
}

auto finite(const char* control, std::span<const float> values) -> std::expected<void, scheduling_refusal> {
    const auto run = finite_run(values);
    return run == values.size() ? std::expected<void, scheduling_refusal>{} : within(control, static_cast<double>(values[run]), -greatest_finite, greatest_finite);
}

template <std::ranges::random_access_range Rows, typename Check>
auto every(const Rows& rows, Check check) -> std::expected<void, scheduling_refusal> {
    return std::ranges::fold_left(std::views::indices(std::ranges::size(rows)), std::expected<void, scheduling_refusal>{}, [&](std::expected<void, scheduling_refusal> held, std::size_t row) {
        return std::move(held).and_then([&] { return at_row(row, std::invoke(check, rows[row], row)); });
    });
}

auto checked(const vector_paint& paint, const Drawing_rows& rows) -> std::expected<void, scheduling_refusal> {
    const auto sorted = [&] {
        const auto own = rows.stops.subspan(paint.first, paint.count);
        const auto wrong = std::ranges::adjacent_find(own, std::ranges::greater{}, &vector_stop::position);
        return wrong == own.end() ? std::expected<void, scheduling_refusal>{}
                                  : within("stops.position", static_cast<double>(std::next(wrong)->position), static_cast<double>(wrong->position), greatest_finite);
    };
    switch (paint.kind) {
    case vector_paint_kind_solid:
    case vector_paint_kind_image:
        return {};
    case vector_paint_kind_linear:
    case vector_paint_kind_radial:
    case vector_paint_kind_conic:
        return run_within("paints.count", paint.first, paint.count, rows.stops.size()).and_then(sorted);
    case vector_paint_kind_mesh:
        return run_within("paints.count", paint.first, paint.count, rows.mesh_points.size()).and_then([&] {
            return within("paints.columns", vector_mesh_drawable(paint.count, paint.columns) ? 1.0 : 0.0, 1.0, 1.0);
        });
    }
    return within("paints.kind", paint.kind, vector_paint_kind_solid, vector_paint_kind_image);
}

auto checked(const vector_node& node, std::size_t row, const Drawing_rows& rows) -> std::expected<void, scheduling_refusal> {
    const std::array counts{rows.shapes.size(), rows.groups.size(), rows.instances.size()};
    const auto matrix = std::array{node.transform.rows[0].x, node.transform.rows[0].y, node.transform.rows[1].x, node.transform.rows[1].y, node.transform.rows[2].x, node.transform.rows[2].y};
    return within("nodes.kind", node.kind, vector_node_kind_shape, vector_node_kind_instances)
        .and_then([&] { return below("nodes.item", node.item, counts[node.kind]); })
        .and_then([&] { return within("nodes.count", node.count, 0.0, node.kind == vector_node_kind_shape ? 0.0 : static_cast<double>(rows.nodes.size() - row - 1U)); })
        .and_then([&] { return within("nodes.opacity", static_cast<double>(node.opacity), 0.0, 1.0); })
        .and_then([&] { return within("nodes.blend_mode", node.blend_mode, blending_mode_code_normal, blending_mode_code_hard_mix); })
        .and_then([&] { return finite("nodes.transform", matrix); });
}

auto checked(const Drawing_rows& rows) -> std::expected<void, scheduling_refusal> {
    const bool outlined = rows.path_count() == 0U || !rows.curves.empty() || rows.verb_count == 0U;
    return within("paths.verbs", outlined ? 0.0 : 1.0, 0.0, 0.0)
        .and_then([&] { return at_row(finite_run(rows.coordinates) / 2U, finite("paths.points", rows.coordinates)); })
        .and_then([&] { return within("paths.points", static_cast<double>(rows.curves.size()), 0.0, vector_curve_limit); })
        .and_then([&] {
            return every(rows.shapes, [&](const vector_shape& shape, std::size_t) {
                return below("shapes.path", shape.path, rows.path_count()).and_then([&] { return below_or_none("shapes.stroke", shape.stroke, rows.strokes.size()); }).and_then([&] {
                    return below("shapes.paint", shape.paint, rows.paints.size());
                });
            });
        })
        .and_then([&] {
            return every(rows.groups, [&](const vector_group& group, std::size_t) {
                return below_or_none("groups.clip", group.clip, rows.path_count()).and_then([&] { return run_within("groups.level_count", group.first_level, group.level_count, rows.levels.size()); });
            });
        })
        .and_then([&] {
            return every(rows.instances,
                [&](const vector_instances& copies, std::size_t) { return run_within("instances.placement_count", copies.first_placement, copies.placement_count, rows.placements.size()); });
        })
        .and_then([&] {
            return every(rows.strokes, [&](const vector_stroke& stroke, std::size_t) {
                return run_within("strokes.dash_count", stroke.first_dash, stroke.dash_count, rows.dashes.size())
                    .and_then([&] { return within("strokes.dash_count", stroke.dash_count, 0.0, vector_dash_limit); })
                    .and_then([&] { return run_within("strokes.width_count", stroke.first_width, stroke.width_count, rows.widths.size()); });
            });
        })
        .and_then([&] { return every(rows.paints, [&](const vector_paint& paint, std::size_t) { return checked(paint, rows); }); })
        .and_then([&] { return every(rows.nodes, [&](const vector_node& node, std::size_t row) { return checked(node, row, rows); }); });
}

// --- [PREPARATION]

struct Prepared_rows {
    std::vector<vector_item> items{};
    std::vector<vector_level> levels{};
    std::vector<vector_batch> batches{};
    std::vector<vector_placement> placements{};
    std::vector<std::uint32_t> measured{};
    std::vector<std::uint32_t> first_items{};
};

struct Siblings {
    std::vector<std::size_t> rows{};
    std::size_t next{};
};

class Preparation {
public:
    explicit Preparation(const Drawing_rows& rows)
        : rows_{std::cref(rows)} {
        made_.first_items.resize(rows.nodes.size() + 1U);
        std::ranges::transform(std::views::zip(rows.contours_before, rows.contours_before | std::views::drop(1)), std::back_inserter(paths_), [&](const auto& range) {
            const auto [before, after] = range;
            const auto own = std::span{rows.contours}.subspan(before, after - before);
            const auto first = own.empty() ? 0U : own.front().first_curve;
            const auto count = own.empty() ? 0U : own.back().first_curve + own.back().curve_count - first;
            return Path_rows{.first_curve = first, .curve_count = count, .bounds = Box::around(std::span{rows.curves}.subspan(first, count))};
        });
        std::vector<std::uint32_t> mixing(rows.nodes.size() + 1U);
        std::ranges::transform(rows.nodes, std::next(mixing.begin()), [](const vector_node& node) static {
            return node.blend_mode != blending_mode_code_normal && node.blend_mode != blending_mode_code_dissolve ? 1U : 0U;
        });
        std::inclusive_scan(mixing.begin(), mixing.end(), std::back_inserter(mixing_));
    }

    auto run() -> std::expected<Prepared_rows, scheduling_refusal> {
        begin_batch({.transform = Plane{}.packed(), .cells = {1U, 1U}});
        return visit(0U, rows_.get().nodes.size(), {.space = {}, .tint = {1.0F, 1.0F, 1.0F, 1.0F}, .level = vector_none, .clip = Box::endless(), .knocks = false, .copied = false, .depth = 0U})
            .transform([&] {
                end_batch();
                made_.first_items.back() = static_cast<std::uint32_t>(made_.items.size());
                return std::move(made_);
            });
    }

private:
    // --- [NODES]

    auto siblings(std::size_t first, std::size_t end) const -> std::vector<std::size_t> {
        return std::ranges::fold_left(std::views::iota(first, end), Siblings{.next = first}, [this](Siblings held, std::size_t node) {
            const bool reached = node == held.next;
            held.rows.append_range(std::views::repeat(node, reached ? 1 : 0));
            held.next += reached ? 1U + rows_.get().nodes[node].count : 0U;
            return held;
        }).rows;
    }

    auto visit(std::size_t first, std::size_t end, const Surroundings& around) -> std::expected<void, scheduling_refusal> {
        return std::ranges::fold_left(siblings(first, end), std::expected<void, scheduling_refusal>{}, [&](std::expected<void, scheduling_refusal> held, std::size_t node) {
            return std::move(held).and_then([&] { return visit(node, around); });
        });
    }

    auto visit(std::size_t row, const Surroundings& around) -> std::expected<void, scheduling_refusal> {
        const auto& node = rows_.get().nodes[row];
        made_.first_items[row] = static_cast<std::uint32_t>(made_.items.size());
        std::ranges::fill(std::span{made_.first_items}.subspan(row + 1U, node.count), made_.first_items[row]);
        const auto space = around.space * Plane{node.transform};
        const auto inner = [&] {
            auto inside = around;
            ++inside.depth;
            return inside;
        };
        return within("nodes", around.depth, 0U, vector_nesting_limit / 2U, static_cast<std::uint32_t>(row + 1U)).and_then([&] { return visit(row, space, inner()); });
    }

    auto visit(std::size_t row, const Plane& space, const Surroundings& around) -> std::expected<void, scheduling_refusal> {
        const auto& node = rows_.get().nodes[row];
        switch (node.kind) {
        case vector_node_kind_shape:
            return shaped(node, space, around);
        case vector_node_kind_group:
            return grouped(row, rows_.get().groups[node.item], space, around);
        case vector_node_kind_instances: {
            const vector_group plain{.clip = vector_none, .knockout = vector_knockout_inherited};
            const bool whole = node.opacity == 1.0F && node.blend_mode == blending_mode_code_normal;
            auto inside = around;
            inside.space = space;
            return whole ? repeated(row, inside) : grouped(row, plain, space, around);
        }
        }
        return {};
    }

    auto shaped(const vector_node& node, const Plane& space, const Surroundings& around) -> std::expected<void, scheduling_refusal> {
        const auto& shape = rows_.get().shapes[node.item];
        const auto& path = paths_[shape.path];
        const bool lengths = shape.stroke != vector_none && rows_.get().strokes[shape.stroke].space == vector_width_space_pixels && vector_stroke_measured(rows_.get().strokes[shape.stroke]);
        auto tint = around.tint;
        tint[3] *= node.opacity;
        made_.measured.append_range(std::views::repeat(static_cast<std::uint32_t>(made_.items.size()), lengths ? 1 : 0));
        return placed({
            .transform = space.packed(),
            .bounds = path.bounds.packed(),
            .tint = {tint[0], tint[1], tint[2], tint[3]},
            .first_curve = path.first_curve,
            .curve_count = path.curve_count,
            .stroke = shape.stroke,
            .paint = shape.paint,
            .level = around.level,
            .overprint = shape.overprint,
            .id = node.id,
            .fill_rule = shape.fill_rule,
            .paint_space = shape.paint_space,
            .blend_mode = node.blend_mode,
        });
    }

    auto placed(const vector_item& item) -> std::expected<void, scheduling_refusal> {
        made_.items.push_back(item);
        return within("nodes", static_cast<double>(made_.items.size()), 0.0, vector_item_limit);
    }

    auto grouped(std::size_t row, const vector_group& group, const Plane& space, const Surroundings& around) -> std::expected<void, scheduling_refusal> {
        const auto& node = rows_.get().nodes[row];
        const auto content = row + 1U + group.mask_count;
        const auto end = row + 1U + node.count;
        const bool mixes = content <= end && mixing_[end] != mixing_[content];
        const bool knocks = group.knockout == vector_knockout_on || (group.knockout == vector_knockout_inherited && around.knocks);
        const bool alone = group.isolated == 0U || !mixes;
        const bool plain = node.opacity == 1.0F && node.blend_mode == blending_mode_code_normal && group.mask_count == 0U && alone && !knocks && !around.knocks;
        const bool clipped = group.clip != vector_none;
        const auto parent = around.level != vector_none ? made_.levels[around.level] : vector_level{.flags = static_cast<vector_level_flags>(vector_level_flags_opaque | vector_level_flags_linear)};
        const auto stated = [&](vector_level_flags flag, bool raised) { return raised ? std::uint32_t{flag} : 0U; };
        const auto inherited = [&](vector_level_flags flag) { return (parent.flags & flag) != 0; };
        const bool curved = group.mask_count > 0U && group.level_count > 0U;
        const bool covering = plain || (node.opacity == 1.0F && node.blend_mode == blending_mode_code_normal && group.mask_count == 0U && !knocks && !around.knocks);
        const auto level = static_cast<std::uint32_t>(made_.levels.size());
        const auto entered = [&] -> vector_level {
            const auto flags = stated(vector_level_flags_clipped, clipped)
                               | stated(vector_level_flags_held, !plain)
                               | stated(vector_level_flags_isolated, !mixes || group.isolated != 0U)
                               | stated(vector_level_flags_knockout, knocks)
                               | stated(vector_level_flags_shaped, group.opacity_is_shape != 0U)
                               | stated(vector_level_flags_opaque, covering && inherited(vector_level_flags_opaque))
                               | stated(vector_level_flags_linear, inherited(vector_level_flags_linear) && vector_mode_linear_above(node.blend_mode) && !curved)
                               | stated(vector_level_flags_unseen, inherited(vector_level_flags_unseen));
            return {
                .parent = around.level,
                .clip = clipped ? static_cast<std::uint32_t>(made_.items.size()) : uint32_t{vector_none},
                .depth = parent.depth + (plain ? 0U : 1U),
                .opacity = node.opacity,
                .outside = group.mask_count > 0U ? unmasked(group) : 1.0F,
                .blend_mode = static_cast<std::uint16_t>(node.blend_mode),
                .flags = static_cast<vector_level_flags>(flags),
            };
        };
        const auto clip = [&]() -> std::expected<void, scheduling_refusal> {
            const auto& path = paths_[group.clip];
            return placed({
                .transform = space.packed(),
                .bounds = path.bounds.packed(),
                .tint = {1.0F, 1.0F, 1.0F, 1.0F},
                .first_curve = path.first_curve,
                .curve_count = path.curve_count,
                .stroke = vector_none,
                .paint = vector_none,
                .level = level,
                .id = vector_none,
                .fill_rule = group.clip_rule,
            });
        };
        const bool levelled = clipped || !plain;
        const auto inside = Surroundings{
            .space = space,
            .tint = around.tint,
            .level = levelled ? level : around.level,
            .clip = clipped ? around.clip.shared(space.around(paths_[group.clip].bounds)) : around.clip,
            .knocks = plain ? around.knocks : knocks,
            .copied = around.copied,
            .depth = around.depth,
        };
        const auto close = [&] {
            std::ranges::for_each(std::span{made_.levels}.subspan(level, levelled ? 1U : 0U), [&](vector_level& own) { own.last = static_cast<std::uint32_t>(made_.levels.size()); });
        };
        made_.levels.append_range(std::views::repeat(entered(), levelled ? 1 : 0));
        return within("groups.mask_count", group.mask_count, 0.0, node.count)
            .and_then([&] { return clipped ? clip() : std::expected<void, scheduling_refusal>{}; })
            .and_then([&] { return group.mask_count > 0U ? masked(row + 1U, group, inside) : std::expected<void, scheduling_refusal>{}; })
            .and_then([&] { return node.kind == vector_node_kind_instances ? repeated(row, inside) : visit(content, end, inside); })
            .transform(close);
    }

    auto masked(std::size_t first, const vector_group& group, Surroundings around) -> std::expected<void, scheduling_refusal> {
        const auto& parent = made_.levels[around.level];
        const auto level = static_cast<std::uint32_t>(made_.levels.size());
        const std::uint32_t linear = group.level_count == 0U ? std::uint32_t{parent.flags} & vector_level_flags_linear : 0U;
        const auto flags = std::uint32_t{vector_level_flags_held}
                           | vector_level_flags_isolated
                           | vector_level_flags_mask
                           | vector_level_flags_unseen
                           | linear
                           | (group.mask_source == vector_mask_source_luminosity ? std::uint32_t{vector_level_flags_luminosity} : 0U)
                           | (group.mask_inverted != 0U ? std::uint32_t{vector_level_flags_inverted} : 0U);
        made_.levels.push_back({
            .parent = around.level,
            .clip = vector_none,
            .depth = parent.depth + 1U,
            .first_value = group.first_level,
            .value_count = group.level_count,
            .opacity = 1.0F,
            .outside = 1.0F,
            .backdrop = group.mask_backdrop,
            .blend_mode = blending_mode_code_normal,
            .flags = static_cast<vector_level_flags>(flags),
        });
        around.level = level;
        around.tint = {1.0F, 1.0F, 1.0F, 1.0F};
        around.knocks = false;
        return visit(first, first + group.mask_count, around).transform([&] { made_.levels[level].last = static_cast<std::uint32_t>(made_.levels.size()); });
    }

    auto unmasked(const vector_group& group) const -> float {
        const simd_float4 color = group.mask_backdrop;
        const auto read = group.mask_source == vector_mask_source_luminosity ? 0.3F * color.x + 0.59F * color.y + 0.11F * color.z : 0.0F;
        const auto value = group.mask_inverted != 0U ? 1.0F - read : read;
        const auto curve = rows_.get().levels.subspan(group.level_count > 0U ? group.first_level : 0U, group.level_count);
        const auto curved = [&] {
            const auto at = std::clamp(value, 0.0F, 1.0F) * static_cast<float>(curve.size() - 1U);
            const auto below = std::min(static_cast<std::size_t>(at), curve.size() - 1U);
            return std::lerp(curve[below], curve[std::min(below + 1U, curve.size() - 1U)], at - static_cast<float>(below));
        };
        return curve.empty() ? value : curved();
    }

    // --- [COPIES]

    auto copies_of(const vector_instances& stated) const -> std::vector<vector_placement> {
        const vector_placement one{.transform = Plane{}.packed(), .tint = {1.0F, 1.0F, 1.0F, 1.0F}};
        const auto own = stated.placement_count > 0U ? rows_.get().placements.subspan(stated.first_placement, stated.placement_count) : std::span{&one, 1UZ};
        const auto stepped = [&](const vector_placement& placement) {
            std::vector<vector_placement> made{placement};
            auto space = Plane{placement.transform};
            const auto advance = [&] {
                space = space * Plane{stated.step};
                return vector_placement{.transform = space.packed(), .tint = placement.tint};
            };
            std::ranges::generate_n(std::back_inserter(made), std::max(stated.step_count, 1U) - 1U, advance);
            return made;
        };
        return own | std::views::transform(stepped) | std::views::join | std::ranges::to<std::vector>();
    }

    auto repeated(std::size_t row, const Surroundings& around) -> std::expected<void, scheduling_refusal> {
        const auto& node = rows_.get().nodes[row];
        const auto& stated = rows_.get().instances[node.item];
        const auto copies = copies_of(stated);
        const bool endless = stated.column.x != 0.0F || stated.column.y != 0.0F;
        const auto batched = [&]() -> std::expected<void, scheduling_refusal> {
            end_batch();
            begin_batch({
                .transform = around.space.packed(),
                .column = stated.column,
                .row = stated.row,
                .row_shift = stated.row_shift,
                .cells = {1U, 1U},
                .first_placement = static_cast<std::uint32_t>(made_.placements.size()),
                .placement_count = static_cast<std::uint32_t>(copies.size()),
                .clip = around.clip.packed(),
            });
            made_.placements.append_range(copies);
            const auto first = made_.items.size();
            auto inside = around;
            inside.space = {};
            inside.copied = true;
            inside.clip = Box::endless();
            return visit(row + 1U, row + 1U + node.count, inside).transform([&] {
                const auto one = std::ranges::fold_left(std::span{made_.items}.subspan(first), Box{}, [&](const Box& held, const vector_item& item) { return held.joined(drawn_bounds(item)); });
                made_.batches.back().bounds =
                    std::ranges::fold_left(copies, Box{}, [&](const Box& held, const vector_placement& copy) { return held.joined(Plane{copy.transform}.around(one)); }).packed();
                end_batch();
                begin_batch({.transform = Plane{}.packed(), .cells = {1U, 1U}});
            });
        };
        const auto expanded = [&](const Plane& moved) {
            return std::ranges::fold_left(copies, std::expected<void, scheduling_refusal>{}, [&](std::expected<void, scheduling_refusal> held, const vector_placement& copy) {
                auto inside = around;
                inside.space = around.space * moved * Plane{copy.transform};
                std::ranges::transform(inside.tint, std::array{copy.tint.x, copy.tint.y, copy.tint.z, copy.tint.w}, inside.tint.begin(), std::multiplies{});
                return std::move(held).and_then([&] { return visit(row + 1U, row + 1U + node.count, inside); });
            });
        };
        return !around.copied ? batched() : endless ? at_row(node.item, within("instances.column", static_cast<double>(std::hypot(stated.column.x, stated.column.y)), 0.0, 0.0)) : expanded(Plane{});
    }

    auto drawn_bounds(const vector_item& item) const -> Box {
        const auto reach = item.stroke != vector_none ? vector_stroke_reach(rows_.get().strokes[item.stroke]) : 0.0F;
        return Plane{item.transform}.around(Box{item.bounds}.grown(static_cast<double>(reach)));
    }

    auto begin_batch(vector_batch batch) -> void {
        batch.first_item = static_cast<std::uint32_t>(made_.items.size());
        batch.first_level = static_cast<std::uint32_t>(made_.levels.size());
        made_.batches.push_back(batch);
    }

    auto end_batch() -> void {
        auto& batch = made_.batches.back();
        batch.item_count = static_cast<std::uint32_t>(made_.items.size()) - batch.first_item;
        batch.level_count = static_cast<std::uint32_t>(made_.levels.size()) - batch.first_level;
    }

    std::reference_wrapper<const Drawing_rows> rows_;
    Prepared_rows made_{};
    std::vector<Path_rows> paths_{};
    std::vector<std::uint32_t> mixing_{};
};

// --- [BLOCK]

struct Mixed_paints {
    std::vector<vector_paint> rows;
    std::uint32_t stops;
    std::uint32_t points;
};

auto mixed(std::span<const vector_paint> paints) -> Mixed_paints {
    return std::ranges::fold_left(paints, Mixed_paints{}, [](Mixed_paints held, vector_paint paint) static {
        const bool mesh = paint.kind == vector_paint_kind_mesh;
        const bool ramp = vector_paint_has_ramp(paint.kind);
        paint.source = paint.first;
        paint.first = mesh ? held.points : ramp ? held.stops : 0U;
        held.points += mesh ? paint.count : 0U;
        held.stops += ramp ? paint.count : 0U;
        held.rows.push_back(paint);
        return held;
    });
}

class Block_writer {
public:
    explicit Block_writer(std::span<std::byte> room)
        : room_{room} {}

    template <std::ranges::contiguous_range Rows>
    auto rows(const Rows& items) -> vector_rows {
        const auto bytes = std::as_bytes(std::span{items});
        const vector_rows placed{.first = static_cast<std::uint32_t>(used_ / vector_block_alignment), .count = static_cast<std::uint32_t>(std::ranges::size(items))};
        const auto fits = used_ + bytes.size() <= room_.size();
        std::ranges::copy(bytes.first(fits ? bytes.size() : 0U), room_.subspan(fits ? used_ : 0U).begin());
        used_ += (bytes.size() + vector_block_alignment - 1U) / vector_block_alignment * vector_block_alignment;
        return placed;
    }

    auto used() const -> std::size_t { return used_; }

private:
    std::span<std::byte> room_;
    std::size_t used_{sizeof(vector_block)};
};

auto written(const vector_drawing& drawing, const Drawing_rows& rows, const Prepared_rows& prepared, std::span<std::byte> room) -> std::size_t {
    std::vector<vector_span> spans(rows.curves.size());
    vector_paths_measure(rows.curves.data(),
        static_cast<std::uint32_t>(rows.curves.size()),
        rows.contours.data(),
        static_cast<std::uint32_t>(rows.contours.size()),
        0U,
        simd_matrix(simd_float3{1.0F, 0.0F, 0.0F}, simd_float3{0.0F, 1.0F, 0.0F}, simd_float3{0.0F, 0.0F, 1.0F}),
        spans.data());
    const auto paints = mixed(rows.paints);
    Block_writer writer{room};
    const vector_block block{
        .items = writer.rows(prepared.items),
        .levels = writer.rows(prepared.levels),
        .batches = writer.rows(prepared.batches),
        .placements = writer.rows(prepared.placements),
        .curves = writer.rows(rows.curves),
        .contours = writer.rows(rows.contours),
        .spans = writer.rows(spans),
        .strokes = writer.rows(rows.strokes),
        .dashes = writer.rows(rows.dashes),
        .widths = writer.rows(rows.widths),
        .paints = writer.rows(paints.rows),
        .stops = writer.rows(rows.stops),
        .mesh_points = writer.rows(rows.mesh_points),
        .values = writer.rows(rows.levels),
        .nodes = writer.rows(prepared.first_items),
        .measured = writer.rows(prepared.measured),
        .mixed_stops = paints.stops,
        .mixed_points = paints.points,
        .encoding = drawing.encoding,
        .depth = std::ranges::fold_left(prepared.levels | std::views::transform(&vector_level::depth), 0U, [](std::uint32_t most, std::uint32_t next) static { return std::max(most, next); }),
        .length = static_cast<std::uint32_t>(writer.used() / vector_block_alignment),
    };
    std::ranges::copy(std::as_bytes(std::span{&block, 1UZ}).first(writer.used() <= room.size() ? sizeof(block) : 0U), room.begin());
    return writer.used();
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

std::size_t vector_drawing_write(const vector_drawing* const drawing,
    const void* _Nullable const previous,
    packed_float4* _Nullable const changed,
    void* _Nullable const storage,
    const std::size_t size,
    scheduling_refusal* _Nullable const refusal) noexcept {
#pragma clang unsafe_buffer_usage begin
    const std::span room{static_cast<std::byte*>(storage), storage != nullptr ? size : 0U};
    const std::span told{refusal, refusal != nullptr ? 1U : 0U};
    const std::span moved{static_cast<float*>(__builtin_assume_aligned(changed, alignof(float))), changed != nullptr ? 4UZ : 0UZ};
#pragma clang unsafe_buffer_usage end
    const auto refused = [&](const scheduling_refusal& reason) {
        std::ranges::fill(told, reason);
        return 0UZ;
    };
    try {
        const Drawing_rows rows{*drawing};
        const auto prepare = [&]() -> std::expected<std::size_t, scheduling_refusal> {
            return Preparation{rows}.run().transform([&](const Prepared_rows& prepared) { return written(*drawing, rows, prepared, room); });
        };
        const auto made = checked(rows).and_then(prepare);
        const auto same = [&] {
            const auto bytes = made.value_or(0U);
            const auto length = previous != nullptr ? std::size_t{static_cast<const vector_block*>(previous)->length} * vector_block_alignment : 0U;
            return length != 0U && length == bytes && bytes <= room.size() && std::memcmp(previous, room.data(), bytes) == 0;
        };
        const auto endless = Box::endless().packed();
        const auto corners = same() ? std::array<float, 4>{} : std::array{endless.x, endless.y, endless.z, endless.w};
        std::ranges::copy(std::span{corners}.first(moved.size()), moved.begin());
        return made ? *made : refused(made.error());
    } catch (const std::exception&) {
        return refused({});
    }
}
