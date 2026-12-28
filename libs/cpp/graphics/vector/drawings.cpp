#include "drawings.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <numeric>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/vectors.h"
#include "paints.h"
#include "paths.h"
#include "paths.hpp"

namespace {

using data::outcomes::borrowed;
using graphics::scheduling::Digest;
using graphics::scheduling::each_row;
using graphics::scheduling::entry_within_limits;
using graphics::scheduling::greatest_finite;
using graphics::scheduling::within;
using graphics::vector::Block;
using graphics::vector::Box;
using graphics::vector::Plane;
using graphics::vector::seed_of;

// --- [TYPES] ---------------------------------------------------------------------------

struct Path_rows {
    std::uint32_t first_curve;
    std::uint32_t curve_count;
    Box bounds;
    std::uint32_t seed;
};

struct Drawn_area {
    Box box{};
    double margin{};

    static auto of(const vector_item& item, std::span<const vector_stroke> strokes) -> Drawn_area {
        const bool stroked = item.stroke != vector_none;
        const auto reach = stroked ? static_cast<double>(vector_stroke_reach(strokes[item.stroke])) : 0.0;
        const bool scaled = stroked && strokes[item.stroke].space == vector_width_space_path;
        return item.curve_count > 0U ? Drawn_area{.box = Plane{item.transform}.around(Box{item.bounds}.grown(scaled ? reach : 0.0)), .margin = scaled ? 0.0 : reach} : Drawn_area{};
    }

    auto joined(const Drawn_area& other) const -> Drawn_area { return {.box = box.joined(other.box), .margin = std::max(margin, other.margin)}; }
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
    std::span<const vector_path> paths;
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
    shading_color_encoding encoding;

    explicit Drawing_rows(const vector_drawing& drawing)
        : Drawing_rows{drawing, vector_paths_outline(drawing.paths, nullptr, nullptr, nullptr)} {}

    Drawing_rows(const vector_drawing& drawing, const vector_outline& outline)
        : curves(outline.curve_count),
          contours(outline.contour_count),
          contours_before(drawing.paths.path_count + 1U),
          paths{borrowed(drawing.paths.paths, drawing.paths.path_count)},
          nodes{borrowed(drawing.nodes, drawing.node_count)},
          shapes{borrowed(drawing.shapes, drawing.shape_count)},
          groups{borrowed(drawing.groups, drawing.group_count)},
          instances{borrowed(drawing.instances, drawing.instances_count)},
          placements{borrowed(drawing.placements, drawing.placement_count)},
          strokes{borrowed(drawing.strokes, drawing.stroke_count)},
          dashes{borrowed(drawing.dashes, drawing.dash_count)},
          widths{borrowed(drawing.widths, drawing.width_count)},
          paints{borrowed(drawing.paints, drawing.paint_count)},
          stops{borrowed(drawing.stops, drawing.stop_count)},
          mesh_points{borrowed(drawing.mesh_points, drawing.mesh_point_count)},
          levels{borrowed(drawing.levels, drawing.level_count)},
          coordinates{borrowed(static_cast<const float*>(__builtin_assume_aligned(drawing.paths.points, alignof(float))), 2U * drawing.paths.point_count)},
          verb_count{drawing.paths.verb_count},
          encoding{drawing.encoding} {
        vector_paths_outline(drawing.paths, curves.data(), contours.data(), contours_before.data());
    }
};

// --- [CHECKS]

template <typename Row>
auto run_of(std::span<const Row> rows, std::uint32_t first, std::uint32_t count) -> std::span<const Row> {
    return rows.subspan(count > 0U ? first : 0U, count);
}

auto at_row(std::uint32_t row, std::expected<void, scheduling_refusal> checked) -> std::expected<void, scheduling_refusal> {
    return std::move(checked).transform_error([row](scheduling_refusal refusal) {
        refusal.row = row;
        return refusal;
    });
}

auto below(graphics::scheduling::Control_name control, std::uint32_t value, std::size_t count) -> std::expected<void, scheduling_refusal> {
    return within(control, value, 0.0, static_cast<double>(count) - 1.0);
}

auto below_or_none(graphics::scheduling::Control_name control, std::uint32_t value, std::size_t count) -> std::expected<void, scheduling_refusal> {
    return value == vector_none ? std::expected<void, scheduling_refusal>{} : below(control, value, count);
}

auto run_within(graphics::scheduling::Control_name control, std::uint32_t first, std::uint32_t count, std::size_t rows) -> std::expected<void, scheduling_refusal> {
    return within(control, static_cast<double>(first) + count, 0.0, count == 0U ? std::numeric_limits<double>::max() : static_cast<double>(rows));
}

auto finite_run(std::span<const float> values) -> std::size_t {
    return static_cast<std::size_t>(std::ranges::find_if_not(values, [](float value) static { return std::isfinite(value); }) - values.begin());
}

auto finite(graphics::scheduling::Control_name control, std::span<const float> values) -> std::expected<void, scheduling_refusal> {
    const auto run = finite_run(values);
    return run == values.size() ? std::expected<void, scheduling_refusal>{} : within(control, static_cast<double>(values[run]), -greatest_finite, greatest_finite);
}

auto checked(const vector_paint& paint, const Drawing_rows& rows) -> std::expected<void, scheduling_refusal> {
    const auto sorted = [&] {
        const auto own = run_of(rows.stops, paint.first, paint.count);
        const auto wrong = std::ranges::adjacent_find(own, std::ranges::greater{}, &vector_stop::position);
        return wrong == own.end() ? std::expected<void, scheduling_refusal>{}
                                  : within("stops.position", static_cast<double>(std::next(wrong)->position), static_cast<double>(wrong->position), greatest_finite);
    };
    switch (paint.kind) {
    case vector_paint_kind_solid:
        return {};
    case vector_paint_kind_image:
        return within("paints.image", paint.image.handle != 0U ? 1.0 : 0.0, 1.0, 1.0);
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

auto checked(const vector_node& node, std::uint32_t row, const Drawing_rows& rows) -> std::expected<void, scheduling_refusal> {
    const std::array counts{rows.shapes.size(), rows.groups.size(), rows.instances.size()};
    const auto matrix = std::array{node.transform.rows[0].x, node.transform.rows[0].y, node.transform.rows[1].x, node.transform.rows[1].y, node.transform.rows[2].x, node.transform.rows[2].y};
    return within("nodes.kind", node.kind, vector_node_kind_shape, vector_node_kind_instances)
        .and_then([&] { return below("nodes.item", node.item, counts[node.kind]); })
        .and_then([&] { return within("nodes.count", node.count, 0.0, node.kind == vector_node_kind_shape ? 0.0 : static_cast<double>(rows.nodes.size() - row)); })
        .and_then([&] { return entry_within_limits<&vector_drawing::nodes>(node, 0U, node.opacity); })
        .and_then([&] { return within("nodes.blend_mode", node.blend_mode, blending_mode_code_normal, blending_mode_code_hard_mix); })
        .and_then([&] { return finite("nodes.transform", matrix); });
}

auto checked(const Drawing_rows& rows) -> std::expected<void, scheduling_refusal> {
    const bool outlined = rows.paths.empty() || !rows.curves.empty() || rows.verb_count == 0U;
    return within("paths.verbs", outlined ? 0.0 : 1.0, 0.0, 0.0)
        .and_then([&] { return at_row(static_cast<std::uint32_t>(finite_run(rows.coordinates) / 2U + 1U), finite("paths.points", rows.coordinates)); })
        .and_then([&] { return within("paths.points", static_cast<double>(rows.curves.size()), 0.0, vector_curve_limit); })
        .and_then([&] {
            return each_row(rows.shapes, [&](const vector_shape& shape, std::uint32_t row) {
                return at_row(row, below("shapes.path", shape.path, rows.paths.size()).and_then([&] { return below_or_none("shapes.stroke", shape.stroke, rows.strokes.size()); }).and_then([&] {
                    return below("shapes.paint", shape.paint, rows.paints.size());
                }));
            });
        })
        .and_then([&] {
            return each_row(rows.groups, [&](const vector_group& group, std::uint32_t row) {
                return at_row(row,
                    below_or_none("groups.clip", group.clip, rows.paths.size()).and_then([&] { return run_within("groups.level_count", group.first_level, group.level_count, rows.levels.size()); }));
            });
        })
        .and_then([&] {
            return each_row(rows.instances, [&](const vector_instances& copies, std::uint32_t row) {
                return at_row(row, run_within("instances.placement_count", copies.first_placement, copies.placement_count, rows.placements.size()));
            });
        })
        .and_then([&] {
            return each_row(rows.strokes, [&](const vector_stroke& stroke, std::uint32_t row) {
                return at_row(row,
                    run_within("strokes.dash_count", stroke.first_dash, stroke.dash_count, rows.dashes.size())
                        .and_then([&] { return within("strokes.dash_count", stroke.dash_count, 0.0, vector_dash_limit); })
                        .and_then([&] { return run_within("strokes.width_count", stroke.first_width, stroke.width_count, rows.widths.size()); }));
            });
        })
        .and_then([&] { return each_row(rows.paints, [&](const vector_paint& paint, std::uint32_t row) { return at_row(row, checked(paint, rows)); }); })
        .and_then([&] { return each_row(rows.nodes, [&](const vector_node& node, std::uint32_t row) { return at_row(row, checked(node, row, rows)); }); });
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
        std::ranges::transform(std::views::zip(rows.contours_before, rows.contours_before | std::views::drop(1), rows.paths), std::back_inserter(paths_), [&](const auto& range) {
            const auto& [before, after, stated] = range;
            const auto own = std::span{rows.contours}.subspan(before, after - before);
            const auto first = own.empty() ? 0U : own.front().first_curve;
            const auto count = own.empty() ? 0U : own.back().first_curve + own.back().curve_count - first;
            return Path_rows{
                .first_curve = first, .curve_count = count, .bounds = Box::around(std::span{rows.curves}.subspan(first, count)), .seed = seed_of(stated, std::span{rows.curves}.subspan(first, count))
            };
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
            return std::move(held).and_then([&] { return within("nodes.count", rows_.get().nodes[node].count, 0U, end - node - 1U, static_cast<std::uint32_t>(node + 1U)); }).and_then([&] {
                return visit(node, around);
            });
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
            return shaped(row, space, around);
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

    auto shaped(std::size_t row, const Plane& space, const Surroundings& around) -> std::expected<void, scheduling_refusal> {
        const auto& node = rows_.get().nodes[row];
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
            .node = static_cast<std::uint32_t>(row),
            .seed = path.seed,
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
        const bool masked = group.mask_count > 0U;
        const bool covering = plain || (node.opacity == 1.0F && node.blend_mode == blending_mode_code_normal && group.mask_count == 0U && !knocks && !around.knocks);
        const auto level = static_cast<std::uint32_t>(made_.levels.size());
        const auto entered = [&] -> vector_level {
            const auto flags = stated(vector_level_flags_clipped, clipped)
                               | stated(vector_level_flags_held, !plain)
                               | stated(vector_level_flags_isolated, !mixes || group.isolated != 0U)
                               | stated(vector_level_flags_knockout, knocks)
                               | stated(vector_level_flags_shaped, group.opacity_is_shape != 0U)
                               | stated(vector_level_flags_opaque, covering && inherited(vector_level_flags_opaque))
                               | stated(vector_level_flags_linear, inherited(vector_level_flags_linear) && vector_mode_linear_above(node.blend_mode) && !(masked && bends(group)))
                               | stated(vector_level_flags_unseen, inherited(vector_level_flags_unseen))
                               | stated(vector_level_flags_masked, masked);
            return {
                .parent = around.level,
                .clip = clipped ? static_cast<std::uint32_t>(made_.items.size()) : uint32_t{vector_none},
                .depth = parent.depth + (plain ? 0U : 1U),
                .opacity = node.opacity,
                .id = node.id,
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
            .and_then([&] { return masked ? mask(row + 1U, group, inside) : std::expected<void, scheduling_refusal>{}; })
            .and_then([&] { return node.kind == vector_node_kind_instances ? repeated(row, inside) : visit(content, end, inside); })
            .transform(close);
    }

    auto bends(const vector_group& group) const -> bool {
        return group.level_count > 0U || (group.mask_source == vector_mask_source_luminance && rows_.get().encoding.transfer != shading_color_transfer_linear);
    }

    auto mask(std::size_t first, const vector_group& group, Surroundings around) -> std::expected<void, scheduling_refusal> {
        const auto& parent = made_.levels[around.level];
        const auto level = static_cast<std::uint32_t>(made_.levels.size());
        const auto flags = std::uint32_t{vector_level_flags_held}
                           | vector_level_flags_isolated
                           | vector_level_flags_mask
                           | vector_level_flags_unseen
                           | (bends(group) ? 0U : std::uint32_t{parent.flags} & vector_level_flags_linear)
                           | (group.mask_source != vector_mask_source_opacity ? std::uint32_t{vector_level_flags_colored} : 0U)
                           | (group.mask_source == vector_mask_source_luminance ? std::uint32_t{vector_level_flags_light} : 0U)
                           | (group.mask_inverted != 0U ? std::uint32_t{vector_level_flags_inverted} : 0U);
        made_.levels.push_back({
            .parent = around.level,
            .clip = vector_none,
            .depth = parent.depth + 1U,
            .first_value = group.first_level,
            .value_count = group.level_count,
            .opacity = 1.0F,
            .outside = 1.0F,
            .backdrop = {.x = group.mask_backdrop.x, .y = group.mask_backdrop.y, .z = group.mask_backdrop.z},
            .weights = group.mask_weights,
            .blend_mode = blending_mode_code_normal,
            .flags = static_cast<vector_level_flags>(flags),
        });
        around.level = level;
        around.tint = {1.0F, 1.0F, 1.0F, 1.0F};
        around.knocks = false;
        return visit(first, first + group.mask_count, around).transform([&] { made_.levels[level].last = static_cast<std::uint32_t>(made_.levels.size()); });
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
                const auto one = std::ranges::fold_left(
                    std::span{made_.items}.subspan(first), Drawn_area{}, [&](const Drawn_area& held, const vector_item& item) { return held.joined(Drawn_area::of(item, rows_.get().strokes)); });
                auto& batch = made_.batches.back();
                batch.bounds = std::ranges::fold_left(copies, Box{}, [&](const Box& held, const vector_placement& copy) { return held.joined(Plane{copy.transform}.around(one.box)); }).packed();
                batch.margin = static_cast<float>(one.margin);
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
        return !around.copied ? batched()
               : endless      ? at_row(node.item + 1U, within("instances.column", static_cast<double>(std::hypot(stated.column.x, stated.column.y)), 0.0, 0.0))
                              : expanded(Plane{});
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
    explicit Block_writer(std::span<std::byte> room [[clang::lifetimebound]])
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

// --- [CHANGES]

struct Look {
    std::uint64_t digest;
    Drawn_area area;
};

struct Level_look {
    std::uint64_t digest;
    Box box;
};

template <typename Row>
auto content(std::span<const Row> rows) -> std::uint64_t {
    return Digest{}.add(std::uint64_t{rows.size()}).add(std::as_bytes(rows)).value();
}

auto look_of(const auto& record, std::same_as<std::uint64_t> auto... parts) -> std::uint64_t {
    Digest digest{};
    digest.add(std::as_bytes(std::span{&record, 1UZ}));
    (digest.add(parts), ...);
    return digest.value();
}

auto looks_of(const Block& block) -> std::vector<Look> {
    const auto& header = block.header();
    const auto items = block.rows<vector_item>(header.items);
    const auto curves = block.rows<vector_curve>(header.curves);
    const auto spans = block.rows<vector_span>(header.spans);
    const auto strokes = block.rows<vector_stroke>(header.strokes);
    const auto dashes = block.rows<float>(header.dashes);
    const auto widths = block.rows<vector_width>(header.widths);
    const auto stops = block.rows<vector_stop>(header.stops);
    const auto points = block.rows<vector_mesh_point>(header.mesh_points);
    const auto values = block.rows<float>(header.values);

    // --- [ROWS]

    const auto contours = block.rows<vector_contour>(header.contours) | std::views::transform([&](vector_contour contour) {
        const auto drawn = content(run_of(curves, contour.first_curve, contour.curve_count));
        contour.first_curve = 0U;
        return look_of(contour, drawn);
    }) | std::ranges::to<std::vector>();
    const auto pens = strokes | std::views::transform([&](vector_stroke stroke) {
        const auto dashed = content(run_of(dashes, stroke.first_dash, stroke.dash_count));
        const auto shaped = content(run_of(widths, stroke.first_width, stroke.width_count));
        stroke.first_dash = 0U;
        stroke.first_width = 0U;
        return look_of(stroke, dashed, shaped);
    }) | std::ranges::to<std::vector>();
    const auto paints = block.rows<vector_paint>(header.paints) | std::views::transform([&](vector_paint paint) {
        const auto mixed = paint.kind == vector_paint_kind_mesh ? content(run_of(points, paint.source, paint.count))
                           : vector_paint_has_ramp(paint.kind)  ? content(run_of(stops, paint.source, paint.count))
                                                                : std::uint64_t{};
        paint.first = 0U;
        paint.source = 0U;
        return look_of(paint, mixed);
    }) | std::ranges::to<std::vector>();
    const auto item_look = [&](vector_item item, std::uint64_t level) {
        const auto first = item.curve_count > 0U ? spans[item.first_curve].contour : 0U;
        const auto end = item.curve_count > 0U ? spans[item.first_curve + item.curve_count - 1U].contour + 1U : 0U;
        const auto outline = content(std::span{contours}.subspan(first, end - first));
        const auto pen = item.stroke != vector_none ? pens[item.stroke] : std::uint64_t{};
        const auto paint = item.paint != vector_none ? paints[item.paint] : std::uint64_t{};
        item.first_curve = 0U;
        item.stroke = 0U;
        item.paint = 0U;
        item.level = 0U;
        item.node = 0U;
        return look_of(item, outline, pen, paint, level);
    };

    // --- [LEVELS]

    const Level_look page{.digest = look_of(header.encoding), .box = Box::endless()};
    std::vector<Level_look> levels{};
    const auto level_of = [&](std::uint32_t level) { return level != vector_none ? levels[level] : page; };
    const auto enter = [&](vector_level level, bool copied) {
        const auto around = level_of(level.parent);
        const bool clipped = level.clip != vector_none;
        const auto clip = clipped ? item_look(items[level.clip], 0U) : std::uint64_t{};
        const auto shaped = content(run_of(values, level.first_value, level.value_count));
        const auto box = clipped && !copied ? around.box.shared(Drawn_area::of(items[level.clip], strokes).box) : around.box;
        level.parent = 0U;
        level.last = 0U;
        level.clip = 0U;
        level.depth = 0U;
        level.first_value = 0U;
        levels.push_back({.digest = look_of(level, around.digest, clip, shaped), .box = box});
    };

    // --- [NODES]

    const auto shapes = [&](const vector_batch& batch) {
        return items.subspan(batch.first_item, batch.item_count) | std::views::filter([](const vector_item& item) static { return item.paint != vector_none; });
    };
    const auto each_item = [&](const vector_batch& batch, std::vector<Look>& made) {
        std::ranges::transform(shapes(batch), std::back_inserter(made), [&](const vector_item& item) {
            const auto level = level_of(item.level);
            const auto area = Drawn_area::of(item, strokes);
            return Look{.digest = item_look(item, level.digest), .area = {.box = area.box.shared(level.box), .margin = area.margin}};
        });
    };
    const auto each_copy = [&](const vector_batch& batch, std::vector<Look>& made) {
        const auto strays = [&](const vector_item& item) {
            return item.stroke != vector_none && (strokes[item.stroke].bristle_length > 0.0F || strokes[item.stroke].start.stray > 0.0F || strokes[item.stroke].end.stray > 0.0F);
        };
        const auto inside = shapes(batch) | std::views::transform([&](const vector_item& item) { return item_look(item, level_of(item.level).digest); }) | std::ranges::to<std::vector>();
        const auto one = std::ranges::fold_left(shapes(batch), Drawn_area{}, [&](const Drawn_area& held, const vector_item& item) { return held.joined(Drawn_area::of(item, strokes)); });
        const auto lattice = std::array{batch.column.x, batch.column.y, batch.row.x, batch.row.y, batch.row_shift};
        const auto cell = look_of(batch.transform, content(std::span<const std::uint64_t>{inside}), look_of(lattice));
        const bool endless = batch.column.x != 0.0F || batch.column.y != 0.0F;
        const bool drawn_apart = std::ranges::any_of(shapes(batch), strays);
        const auto placements = block.rows<vector_placement>(header.placements).subspan(batch.first_placement, batch.placement_count);
        std::ranges::transform(std::views::enumerate(placements), std::back_inserter(made), [&](const auto& row) {
            const auto& [copy, placement] = row;
            const auto box = endless ? Box::endless() : (Plane{batch.transform} * Plane{placement.transform}).around(one.box);
            return Look{.digest = look_of(placement, cell, drawn_apart ? static_cast<std::uint64_t>(copy) : std::uint64_t{}), .area = {.box = box.shared(Box{batch.clip}), .margin = one.margin}};
        });
    };
    return std::ranges::fold_left(block.rows<vector_batch>(header.batches), std::vector<Look>{}, [&](std::vector<Look> made, const vector_batch& batch) {
        const bool copied = batch.placement_count > 0U;
        std::ranges::for_each(block.rows<vector_level>(header.levels).subspan(batch.first_level, batch.level_count), [&](const vector_level& level) { enter(level, copied); });
        copied ? each_copy(batch, made) : each_item(batch, made);
        return made;
    });
}

MEANING("Area of all that is not in both in one order") auto differing(std::span<const Look> before, std::span<const Look> after) -> Drawn_area {
    struct Numbered {
        std::uint64_t digest;
        std::size_t row;

        auto operator<=>(const Numbered&) const = default;
    };

    struct Pair {
        std::size_t before;
        std::size_t after;
    };

    const auto numbered = [](std::span<const Look> looks) static {
        auto rows = std::views::zip_transform([](const Look& look, std::size_t row) static { return Numbered{.digest = look.digest, .row = row}; }, looks, std::views::indices(looks.size()))
                    | std::ranges::to<std::vector>();
        std::ranges::sort(rows);
        return rows;
    };
    const auto shared = [](const std::vector<Numbered>& own, const std::vector<Numbered>& other) static {
        std::vector<Numbered> found{};
        std::ranges::set_intersection(own, other, std::back_inserter(found), {}, &Numbered::digest, &Numbered::digest);
        return found;
    };
    const auto opening = std::ranges::mismatch(before, after, {}, &Look::digest, &Look::digest).in1 - before.begin();
    const auto old_rest = before.subspan(static_cast<std::size_t>(opening));
    const auto new_rest = after.subspan(static_cast<std::size_t>(opening));
    const auto closing = static_cast<std::size_t>(std::ranges::mismatch(old_rest | std::views::reverse, new_rest | std::views::reverse, {}, &Look::digest, &Look::digest).in1 - old_rest.rbegin());
    const auto old_looks = old_rest.first(old_rest.size() - closing);
    const auto new_looks = new_rest.first(new_rest.size() - closing);
    const auto old_rows = numbered(old_looks);
    const auto new_rows = numbered(new_looks);
    auto pairs =
        std::views::zip_transform([](const Numbered& one, const Numbered& other) static { return Pair{.before = one.row, .after = other.row}; }, shared(old_rows, new_rows), shared(new_rows, old_rows))
        | std::ranges::to<std::vector>();
    std::ranges::sort(pairs, {}, &Pair::after);

    std::vector<std::size_t> last{};
    std::vector<std::size_t> link(pairs.size());
    std::ranges::for_each(std::views::indices(pairs.size()), [&](std::size_t pair) {
        const auto place = static_cast<std::size_t>(std::ranges::lower_bound(last, pairs[pair].before, {}, [&](std::size_t held) { return pairs[held].before; }) - last.begin());
        link[pair] = place > 0U ? last[place - 1U] : 0U;
        last.resize(std::max(last.size(), place + 1U));
        last[place] = pair;
    });
    std::vector<Drawn_area> old_areas(std::from_range, old_looks | std::views::transform(&Look::area));
    std::vector<Drawn_area> new_areas(std::from_range, new_looks | std::views::transform(&Look::area));
    std::ranges::for_each(std::views::indices(last.size()), [&, pair = last.empty() ? 0UZ : last.back()](std::size_t) mutable {
        old_areas[pairs[pair].before] = {};
        new_areas[pairs[pair].after] = {};
        pair = link[pair];
    });
    return std::ranges::fold_left(
        std::array{std::span{old_areas}, std::span{new_areas}} | std::views::join, Drawn_area{}, [](const Drawn_area& held, const Drawn_area& area) static { return held.joined(area); });
}

// --- [DRAWING]

struct Prepared_drawing {
    Drawing_rows rows;
    Prepared_rows prepared;
    const void* _Nullable previous;
    vector_change* _Nullable changed;

    auto write(std::span<std::byte> room) const -> std::size_t {
        std::vector<vector_span> spans(rows.curves.size());
        vector_paths_measure(rows.curves.data(),
            static_cast<std::uint32_t>(rows.curves.size()),
            rows.contours.data(),
            static_cast<std::uint32_t>(rows.contours.size()),
            0U,
            {.c0 = {1.0F, 0.0F, 0.0F}, .c1 = {0.0F, 1.0F, 0.0F}, .c2 = {0.0F, 0.0F, 1.0F}},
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
            .encoding = rows.encoding,
            .depth = std::ranges::fold_left(prepared.levels | std::views::transform(&vector_level::depth), 0U, [](std::uint32_t most, std::uint32_t next) static { return std::max(most, next); }),
            .length = static_cast<std::uint32_t>(writer.used() / vector_block_alignment),
        };
        const bool fits = writer.used() <= room.size();
        std::ranges::copy(std::as_bytes(std::span{&block, 1UZ}).first(fits ? sizeof(block) : 0U), room.begin());
        std::ranges::for_each(borrowed(changed, fits ? 1UZ : 0UZ), [&](vector_change& into) {
            const auto looks = [](const void* _Nullable held) static { return held != nullptr ? looks_of(Block{held}) : std::vector<Look>{}; };
            const auto [box, margin] = differing(looks(previous), looks(room.data()));
            into = {
                .bounds = {static_cast<float>(box.left), static_cast<float>(box.top), static_cast<float>(box.right), static_cast<float>(box.bottom)},
                .margin = static_cast<float>(margin),
            };
        });
        return writer.used();
    }
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

std::size_t vector_drawing_write(const vector_drawing* const drawing,
    const void* _Nullable const previous,
    vector_change* _Nullable const changed,
    void* _Nullable const storage,
    const std::size_t size,
    scheduling_refusal* _Nullable const refusal) noexcept {
    return graphics::scheduling::stated(
        [&] {
            Drawing_rows rows{*drawing};
            return checked(rows).and_then([&] { return Preparation{rows}.run(); }).transform([&](Prepared_rows prepared) {
                return Prepared_drawing{.rows = std::move(rows), .prepared = std::move(prepared), .previous = previous, .changed = changed};
            });
        },
        storage,
        size,
        refusal);
}
