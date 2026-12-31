#include "drawings.hxx"

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/limits.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"

#include "drawings.h"
#include "paints.h"
#include "paths.h"
#include "paths.hxx"

namespace {

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::iterate;
using graphics::scheduling::Control_name;
using graphics::scheduling::Digest;
using graphics::scheduling::entry_within_limits;
using graphics::scheduling::every;
using graphics::scheduling::finite;
using graphics::scheduling::greatest_finite;
using graphics::scheduling::within;
using graphics::vector::at_row;
using graphics::vector::Block;
using graphics::vector::Box;
using graphics::vector::channels_of;
using graphics::vector::Cubic;
using graphics::vector::met;
using graphics::vector::Outlined_paths;
using graphics::vector::Projective;
using graphics::vector::Rows_writer;
using graphics::vector::seed_of;

// --- [TYPES] ---------------------------------------------------------------------------

struct Drawn_area {
    Box box{};
    double margin{};
    double viewport{};
    double drawing{};

    static auto of(const Box& bounds, const Projective& space, std::optional<const vector_stroke&> pen) -> Drawn_area {
        const auto reach = pen ? static_cast<double>(vector_stroke_reach(*pen)) : 0.0;
        const bool scaled = pen && pen->unit == vector_unit_user;
        return {
            .box = space.around(bounds.grown(scaled ? reach : 0.0)),
            .margin = pen && pen->unit == vector_unit_pixels ? reach : 0.0,
            .viewport = pen && pen->unit > vector_unit_pixels && pen->unit < vector_unit_drawing ? reach : 0.0,
            .drawing = pen && pen->unit == vector_unit_drawing ? reach : 0.0
        };
    }

    auto joined(const Drawn_area& other) const -> Drawn_area {
        return {.box = box.joined(other.box), .margin = std::max(margin, other.margin), .viewport = std::max(viewport, other.viewport), .drawing = std::max(drawing, other.drawing)};
    }

    MEANING("Part that shows through a clip, no area where none does. Lines sized in pixels reach into one their path lies beside") auto shown(const Box& clip) const -> Drawn_area {
        const Box nearest{.low = simd_clamp(box.low, clip.low, clip.high), .high = simd_clamp(box.high, clip.low, clip.high)};
        const auto seen = (margin > 0 || viewport > 0 || drawing > 0) && !box.empty() && !clip.empty() ? nearest : box.shared(clip);
        return seen.empty() ? Drawn_area{} : Drawn_area{.box = seen, .margin = margin, .viewport = viewport, .drawing = drawing};
    }
};

struct Look {
    std::uint64_t digest;
    packed_float4 box;
    float margin;
    float viewport;
    double drawing;

    static auto of(std::uint64_t digest, const Drawn_area& area) -> Look {
        return {.digest = digest, .box = area.box.corners(), .margin = static_cast<float>(area.margin), .viewport = static_cast<float>(area.viewport), .drawing = area.drawing};
    }

    auto area() const -> Drawn_area { return {.box = Box::of(box), .margin = static_cast<double>(margin), .viewport = static_cast<double>(viewport), .drawing = drawing}; }
};

struct Path_rows {
    std::uint32_t first_curve;
    std::uint32_t curve_count;
    Box bounds;
    std::uint32_t seed;
    std::uint64_t look;
};

struct Position {
    std::uint32_t items;
    std::uint32_t levels;
    std::uint32_t batches;
    std::uint32_t placements;
    std::uint32_t measured;
    std::uint32_t uneven;
    std::uint32_t looks;

    auto operator==(const Position&) const -> bool = default;
};

struct Branch {
    std::uint64_t source;
    std::uint64_t context;
    Position first;
    Position end;
};

struct Surroundings {
    simd_float4 tint{1, 1, 1, 1};
    Box clip{Box::endless()};
    std::uint64_t look{};
    Projective space{};
    std::uint32_t level{vector_none};
    std::uint32_t depth{};
    bool knocks{};
    bool copied{};
};

struct Drawing_rows {
    Outlined_paths outlines;
    std::span<const vector_node> nodes;
    std::span<const vector_shape> shapes;
    std::span<const vector_group> groups;
    std::span<const vector_instances> instances;
    std::span<const vector_placement> placements;
    std::span<const vector_stroke> strokes;
    std::span<const float> dashes;
    std::span<const vector_station> stations;
    std::span<const vector_paint> paints;
    std::span<const vector_stop> stops;
    std::span<const vector_mesh_point> mesh_points;
    std::span<const vector_color_site> sites;
    std::span<const float> levels;
    shading_color_encoding encoding;
    std::uint32_t inks;
    vector_process process;

    Drawing_rows(const vector_drawing& drawing, Outlined_paths traced)
        : outlines{std::move(traced)},
          nodes{borrowed(drawing.nodes, drawing.node_count)},
          shapes{borrowed(drawing.shapes, drawing.shape_count)},
          groups{borrowed(drawing.groups, drawing.group_count)},
          instances{borrowed(drawing.instances, drawing.instances_count)},
          placements{borrowed(drawing.placements, drawing.placement_count)},
          strokes{borrowed(drawing.strokes, drawing.stroke_count)},
          dashes{borrowed(drawing.dashes, drawing.dash_count)},
          stations{borrowed(drawing.stations, drawing.station_count)},
          paints{borrowed(drawing.paints, drawing.paint_count)},
          stops{borrowed(drawing.stops, drawing.stop_count)},
          mesh_points{borrowed(drawing.mesh_points, drawing.mesh_point_count)},
          sites{borrowed(drawing.sites, drawing.site_count)},
          levels{borrowed(drawing.levels, drawing.level_count)},
          encoding{drawing.inks == 0U ? drawing.encoding : shading_color_encoding{}},
          inks{drawing.inks},
          process{drawing.process} {}

    auto paint_rows() const -> std::uint32_t { return std::max(1U, vector_steps(inks, 3U)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CHECKS]

template <typename Row>
auto run_of(std::span<const Row> rows [[clang::lifetimebound]], std::uint32_t first, std::uint32_t count) -> std::span<const Row> {
    return rows.subspan(count > 0U ? first : 0U, count);
}

auto below(Control_name control, std::uint32_t value, std::size_t count) -> std::expected<void, scheduling_refusal> { return within(control, value, 0.0, static_cast<double>(count) - 1.0); }

auto below_or_none(Control_name control, std::uint32_t value, std::size_t count) -> std::expected<void, scheduling_refusal> {
    return value == vector_none ? std::expected<void, scheduling_refusal>{} : below(control, value, count);
}

auto run_within(Control_name control, std::uint32_t first, std::uint32_t count, std::size_t rows) -> std::expected<void, scheduling_refusal> {
    return within(control, static_cast<double>(first) + count, 0.0, count == 0U ? std::numeric_limits<double>::max() : static_cast<double>(rows));
}

auto checked(const vector_paint& paint, const Drawing_rows& rows) -> std::expected<void, scheduling_refusal> {
    const auto parted = [&] {
        return each(run_of(rows.stops, paint.first, paint.count), [](const vector_stop& stop) static {
            return every(within("stops.position", stop.position, -greatest_finite, greatest_finite), entry_within_limits<&vector_drawing::stops>(stop, 0U, stop.midpoint));
        });
    };
    const auto shaped = [&] { return entry_within_limits<&vector_drawing::paints>(paint, 0U, paint.smoothness, paint.kind == vector_paint_kind_conic ? paint.sweep : paint.focal_radius); };
    const auto sorted = [&] {
        const auto own = run_of(rows.stops, paint.first, paint.count);
        const auto wrong = std::ranges::adjacent_find(own, std::ranges::greater{}, &vector_stop::position);
        return wrong == own.end() ? std::expected<void, scheduling_refusal>{} : within("stops.position", std::next(wrong)->position, wrong->position, greatest_finite);
    };
    switch (paint.kind) {
    case vector_paint_kind_solid:
        return {};
    case vector_paint_kind_image:
        return within("paints.image", paint.image.handle != 0U ? 1.0 : 0.0, 1.0, 1.0);
    case vector_paint_kind_linear:
    case vector_paint_kind_radial:
    case vector_paint_kind_conic:
        return run_within("paints.count", paint.first, paint.count, rows.stops.size()).and_then(parted).and_then(sorted).and_then(shaped);
    case vector_paint_kind_freeform:
        return run_within("paints.count", paint.first, paint.count, rows.sites.size()).and_then([&] {
            return each(run_of(rows.sites, paint.first, paint.count), [](const vector_color_site& site) static { return within("sites.spread", site.spread, 0.0, greatest_finite); });
        });
    case vector_paint_kind_mesh:
        return every(
            run_within("paints.count", paint.first, paint.count, rows.mesh_points.size()), within("paints.columns", vector_mesh_drawable(paint.count, paint.columns) ? 1.0 : 0.0, 1.0, 1.0), shaped());
    }
    return within("paints.kind", paint.kind, vector_paint_kind_solid, vector_paint_kind_image);
}

auto checked(const vector_node& node, const Drawing_rows& rows) -> std::expected<void, scheduling_refusal> {
    const std::array counts{rows.shapes.size(), rows.groups.size(), rows.instances.size()};
    return within("nodes.kind", node.kind, vector_node_kind_shape, vector_node_kind_instances).and_then([&] {
        return every(below("nodes.item", node.item, counts[node.kind]),
            within("nodes.count", node.count, 0.0, node.kind == vector_node_kind_shape ? 0.0 : static_cast<double>(rows.nodes.size())),
            entry_within_limits<&vector_drawing::nodes>(node, 0U, node.opacity),
            within("nodes.blend_mode", node.blend_mode, shading_blend_mode_normal, shading_blend_mode_hard_mix),
            finite("nodes.transform", node.transform));
    });
}

auto same_plate_geometry(const vector_paint& first, const vector_paint& next, const Drawing_rows& rows) -> bool {
    const auto alike = [](const auto& left, const auto& right) static { return std::ranges::equal(std::as_bytes(std::span{&left, 1UZ}), std::as_bytes(std::span{&right, 1UZ})); };
    const auto shape = [](auto point) static {
        point.color = packed_float4{0.0F, 0.0F, 0.0F, point.color.w};
        return point;
    };
    const auto site = [&](vector_color_site point) {
        const bool line = std::islessgreater(point.start.x, point.end.x) || std::islessgreater(point.start.y, point.end.y);
        point.end_color = packed_float4{0.0F, 0.0F, 0.0F, line ? point.end_color.w : 0.0F};
        return point.spread > 0.0F ? shape(point) : vector_color_site{};
    };
    const auto aligned = [&](const auto& points, const auto geometry) {
        return std::ranges::equal(run_of(points, first.first, first.count), run_of(points, next.first, next.count), alike, geometry, geometry);
    };
    const auto shared = [&](const auto... member) { return (... && alike(first.*member, next.*member)); };
    return first.kind == next.kind && alike(first.tint.w, next.tint.w)
           && shared(&vector_paint::count,
               &vector_paint::frame,
               &vector_paint::across,
               &vector_paint::down,
               &vector_paint::columns,
               &vector_paint::smoothness,
               &vector_paint::sweep,
               &vector_paint::focal_radius,
               &vector_paint::focal_point)
           && (!vector_paint_has_ramp(first.kind) || aligned(rows.stops, shape)) && (first.kind != vector_paint_kind_mesh || aligned(rows.mesh_points, shape))
           && (first.kind != vector_paint_kind_freeform || aligned(rows.sites, site));
}

auto checked(const Drawing_rows& rows) -> std::expected<void, scheduling_refusal> {
    const auto shape_checked = [&](const vector_shape& shape) {
        return every(below("shapes.path", shape.path, rows.outlines.paths().size()),
            below_or_none("shapes.stroke", shape.stroke, rows.strokes.size()),
            run_within("shapes.paint", shape.paint, rows.paint_rows(), rows.paints.size()))
            .and_then([&] {
                const auto paints = run_of(rows.paints, shape.paint, rows.paint_rows());
                const bool aligned = std::ranges::all_of(paints.subspan(1U), [&](const vector_paint& paint) { return same_plate_geometry(paints.front(), paint, rows); });
                return within("shapes.paint", aligned ? 1U : 0U, 1U, 1U);
            });
    };
    const auto group_checked = [&](const vector_group& group) {
        return every(within("groups.mask_source", group.mask_source, vector_mask_source_opacity, rows.inks == 0U || group.mask_count == 0U ? vector_mask_source_luminance : vector_mask_source_opacity),
            below_or_none("groups.clip", group.clip, rows.outlines.paths().size()),
            run_within("groups.level_count", group.first_level, group.level_count, rows.levels.size()));
    };
    const auto copies_checked = [&](const vector_instances& copies) {
        return every(run_within("instances.placement_count", copies.first_placement, copies.placement_count, rows.placements.size()),
            finite("instances.step", copies.step),
            finite("instances.column", copies.column),
            finite("instances.row", copies.row),
            finite("instances.row_shift", copies.row_shift),
            within("instances.step_count", static_cast<double>(std::max(copies.placement_count, 1U)) * std::max(copies.step_count, 1U), 0U, std::uint32_t{vector_instance_limit}));
    };
    const auto stroke_checked = [&](const vector_stroke& stroke) {
        return every(run_within("strokes.dash_count", stroke.first_dash, stroke.dash_count, rows.dashes.size()),
            entry_within_limits<&vector_drawing::strokes>(stroke, 0U, stroke.dash_count),
            run_within("strokes.station_count", stroke.first_station, stroke.station_count, rows.stations.size()));
    };
    const auto paint_checked = [&](const vector_paint& paint) { return every(finite("paints.frame", paint.frame), finite("paints.focal_point", paint.focal_point), checked(paint, rows)); };
    constexpr auto numbered = vector_none - 1U;
    return every(within("drawing", std::max({rows.nodes.size(), rows.shapes.size(), rows.groups.size(), rows.instances.size(), rows.placements.size(), rows.levels.size()}), 0U, numbered),
        within("drawing", std::max({rows.strokes.size(), rows.dashes.size(), rows.stations.size(), rows.paints.size(), rows.stops.size(), rows.mesh_points.size(), rows.sites.size()}), 0U, numbered))
        .and_then([&] { return within("inks", rows.inks, rows.process, vector_ink_limit); })
        .and_then([&] { return within("process", rows.process, rows.process <= vector_process_black ? vector_process_none : vector_process_cmy, vector_process_cmyk); })
        .and_then([&] { return each(rows.paints, paint_checked, at_row); })
        .and_then([&] { return each(rows.shapes, shape_checked, at_row); })
        .and_then([&] { return each(rows.groups, group_checked, at_row); })
        .and_then([&] { return each(rows.instances, copies_checked, at_row); })
        .and_then([&] { return each(rows.placements, [](const vector_placement& copy) static { return finite("placements.transform", copy.transform); }, at_row); })
        .and_then([&] { return each(rows.strokes, stroke_checked, at_row); })
        .and_then([&] { return each(rows.nodes, [&](const vector_node& node) { return checked(node, rows); }, at_row); });
}

// --- [LOOKS]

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

MEANING("Area of all that is not in both in one order") auto differing(std::span<const Look> before, std::span<const Look> after) -> Drawn_area {
    const auto alike = [](const auto& one, const auto& other) static {
        return static_cast<std::size_t>(std::ranges::distance(one.begin(), std::ranges::mismatch(one, other, {}, &Look::digest, &Look::digest).in1));
    };
    const auto opening = alike(before, after);
    const auto old_rest = before.subspan(opening);
    const auto new_rest = after.subspan(opening);
    const auto closing = alike(old_rest | std::views::reverse, new_rest | std::views::reverse);
    const auto old_looks = old_rest.first(old_rest.size() - closing);
    const auto new_looks = new_rest.first(new_rest.size() - closing);
    const auto split = old_looks.size();
    const auto numbered = [](const Look& look, std::size_t row) static { return std::pair{look.digest, row}; };
    auto rows = std::views::zip_transform(numbered, std::views::concat(old_looks, new_looks), std::views::indices(split + new_looks.size())) | std::ranges::to<std::vector>();
    std::ranges::sort(rows);
    std::vector<std::size_t> matches(new_looks.size(), split);
    const auto same = [](const auto& one, const auto& other) static { return one.first == other.first; };
    std::ranges::for_each(rows | std::views::chunk_by(same), [&](const auto& group) {
        const auto middle = std::ranges::lower_bound(group, split, {}, &std::pair<std::uint64_t, std::size_t>::second);
        std::ranges::for_each(std::views::zip(std::ranges::subrange(group.begin(), middle), std::ranges::subrange(middle, group.end())), [&](const auto& pair) {
            const auto& [old_row, new_row] = pair;
            matches[new_row.second - split] = old_row.second;
        });
    });

    std::vector<std::size_t> last{};
    std::vector<std::size_t> link(matches.size());
    const auto previous = [&](std::size_t row) { return matches[row]; };
    std::ranges::for_each(std::views::indices(matches.size()) | std::views::filter([&](std::size_t row) { return matches[row] != split; }), [&](std::size_t row) {
        const auto place = static_cast<std::size_t>(std::ranges::lower_bound(last, matches[row], {}, previous) - last.begin());
        link[row] = place > 0U ? last[place - 1U] : 0U;
        last.resize(std::max(last.size(), place + 1U));
        last[place] = row;
    });
    auto kept = last.empty() ? 0UZ : last.back();
    std::ranges::for_each(last | std::views::reverse, [&](std::size_t& pair) {
        pair = kept;
        kept = link[kept];
    });
    const auto changed = [&](std::span<const Look> looks, auto index) {
        return std::ranges::fold_left(std::views::indices(last.size() + 1UZ), Drawn_area{}, [&](const Drawn_area& held, std::size_t gap) {
            const auto first = gap == 0UZ ? 0UZ : index(last[gap - 1UZ]) + 1UZ;
            const auto end = gap == last.size() ? looks.size() : index(last[gap]);
            return std::ranges::fold_left(looks.subspan(first, end - first), held, [](const Drawn_area& area, const Look& look) static { return area.joined(look.area()); });
        });
    };
    return changed(old_looks, previous).joined(changed(new_looks, std::identity{}));
}

// --- [BLOCK]

auto color_contour(std::span<const vector_curve> curves, std::span<vector_span> spans, const vector_contour& contour) -> void {
    const auto own = spans.subspan(contour.first_curve, contour.curve_count);
    const auto start = own.front().next != vector_none && met(Cubic::of(curves[contour.first_curve]).leaving(), simd_double2{}) ? own.front().next : contour.first_curve;
    const auto closing = graphics::vector::wide(curves[contour.first_curve].start) - graphics::vector::wide(curves[contour.first_curve + contour.curve_count - 1U].end);
    const bool closes = !met(closing, simd_double2{});
    const auto turns = [&](std::size_t index) {
        const bool seam = index == own.size();
        const auto next = seam ? start : own[index].next;
        const auto arriving = seam ? closing : Cubic::of(curves[contour.first_curve + index]).arriving();
        const auto leaving = next == vector_none && closes ? closing : Cubic::of(curves[next == vector_none ? start : next]).leaving();
        const auto along = simd_dot(arriving, leaving);
        return std::abs(arriving.x * leaving.y - arriving.y * leaving.x) > double{std::numeric_limits<float>::epsilon()} * along;
    };
    const auto channels = channels_of(own.size() + (closes ? 1UZ : 0UZ), turns);
    std::ranges::for_each(std::views::indices(own.size()), [&](std::size_t index) { own[index].channels = static_cast<std::uint16_t>(channels[index]); });
    own.back().closing = static_cast<std::uint16_t>(channels.back());
}

class Preparation {
public:
    Preparation(Drawing_rows rows, std::optional<Block> previous, std::span<vector_change> changed [[clang::lifetimebound]])
        : rows_{std::move(rows)}, previous_{previous}, changed_{changed}, first_items_(rows_.nodes.size() + 1U), branches_(rows_.nodes.size()) {
        const auto paths = rows_.outlines.paths();
        paths_.reserve(paths.size());
        std::ranges::transform(std::views::indices(paths.size()), std::back_inserter(paths_), [&](std::size_t index) {
            const auto own = rows_.outlines.path(index);
            const auto first = own.empty() ? 0U : own.front().first_curve;
            const auto drawn = rows_.outlines.pieces(own);
            Digest digest{};
            std::ranges::for_each(own, [&](const vector_contour& contour) { digest.add(std::uint64_t{contour.curve_count} << 32U | contour.closed); });
            return Path_rows{
                .first_curve = first,
                .curve_count = static_cast<std::uint32_t>(drawn.size()),
                .bounds = Box::around(drawn),
                .seed = seed_of(paths[index], drawn),
                .look = digest.add(std::as_bytes(drawn)).value()
            };
        });
        std::ranges::transform(rows_.strokes, std::back_inserter(pens_), [&](vector_stroke stroke) {
            const auto dashed = content(run_of(rows_.dashes, stroke.first_dash, stroke.dash_count));
            const auto stations = run_of(rows_.stations, stroke.first_station, stroke.station_count);
            stroke.excursion = vector_stroke_excursion(stroke.width, stations.data(), stations.size());
            strokes_.push_back(stroke);
            const auto shaped = content(stations);
            stroke.first_dash = 0U;
            stroke.first_station = 0U;
            return look_of(stroke, dashed, shaped);
        });
    }

    auto run() -> std::expected<void, scheduling_refusal> {
        const auto mix = [&](vector_paint paint) {
            const bool mesh = paint.kind == vector_paint_kind_mesh;
            const bool ramp = vector_paint_has_ramp(paint.kind);
            const bool freeform = paint.kind == vector_paint_kind_freeform;
            auto& offset = mesh ? mixed_points_ : ramp ? mixed_stops_ : mixed_sites_;
            const auto count = mesh || ramp || freeform ? paint.count : 0U;
            const auto first = std::exchange(paint.first, 0U);
            paint.mixing = rows_.inks == 0U ? paint.mixing : shading_color_mixing_linear;
            paint.source = 0U;
            return within("paints.count", std::uint64_t{offset} + count, 0U, vector_none - 1U).transform([&] {
                const auto colors = [&](const auto& entries) { return content(run_of(entries, first, count)); };
                inks_.push_back(look_of(paint, mesh ? colors(rows_.mesh_points) : ramp ? colors(rows_.stops) : freeform ? colors(rows_.sites) : std::uint64_t{}));
                paint.source = first;
                paint.first = count > 0U ? offset : 0U;
                paints_.push_back(paint);
                offset += count;
            });
        };
        const auto old = prior<Branch>(&vector_block::branches);
        const auto remember = [&](std::size_t row) {
            const auto& node = rows_.nodes[row];
            const auto source = look_of(node, source_of(node));
            branches_[row].source = source;
            differences_.push_back(differences_.back() + (row < old.size() && old[row].source == source ? 0U : 1U));
            const bool blends = node.blend_mode != shading_blend_mode_normal && node.blend_mode != shading_blend_mode_dissolve;
            const bool overprints = rows_.inks != 0U && node.kind == vector_node_kind_shape && rows_.shapes[node.item].overprint != 0U;
            mixing_.push_back(mixing_.back() + (blends || overprints ? 1U : 0U));
        };
        return each(rows_.paints, mix, at_row)
            .and_then([&] {
                std::ranges::for_each(std::views::indices(rows_.nodes.size()), remember);
                open_batch({.transform = Projective{}.plane(), .cells = {1U, 1U}});
                return visit(0U, rows_.nodes.size(), {.look = look_of(rows_.encoding, std::uint64_t{rows_.inks}, std::uint64_t{rows_.process})});
            })
            .transform([this] {
                close_batch();
                first_items_.back() = static_cast<std::uint32_t>(items_.size());
            });
    }

    auto write(std::span<std::byte> room) const -> std::size_t {
        const auto& [source, curves, contours, openings] = rows_.outlines;
        Rows_writer writer{room, sizeof(vector_block), vector_block_alignment};
        const auto offset = [&] { return writer.fits() ? static_cast<std::uint32_t>(writer.used() / vector_block_alignment) : 0U; };
        const auto measured = [&] {
            const auto first = offset();
            const auto space = writer.reserve(curves.size() * sizeof(vector_span));
            auto measured_spans = space.empty() ? std::nullopt : std::optional<std::vector<vector_span>>{std::in_place, curves.size()};
            std::ranges::for_each(measured_spans, [&](std::vector<vector_span>& spans) {
                graphics::vector::measure(curves, contours, 0U, {}, spans);
                std::ranges::for_each(contours, [&](const vector_contour& contour) { color_contour(curves, spans, contour); });
                std::ranges::copy(std::as_bytes(std::span{spans}), space.begin());
            });
            return vector_rows{.first = first, .count = static_cast<std::uint32_t>(curves.size())};
        };
        const auto stored = [&](const auto& rows) {
            const auto first = offset();
            writer.store(rows);
            return vector_rows{.first = first, .count = static_cast<std::uint32_t>(std::ranges::size(rows))};
        };
        const vector_block block{
            .items = stored(items_),
            .levels = stored(levels_),
            .batches = stored(batches_),
            .placements = stored(placements_),
            .curves = stored(curves),
            .contours = stored(contours),
            .spans = measured(),
            .strokes = stored(strokes_),
            .dashes = stored(rows_.dashes),
            .stations = stored(rows_.stations),
            .paints = stored(paints_),
            .stops = stored(rows_.stops),
            .mesh_points = stored(rows_.mesh_points),
            .sites = stored(rows_.sites),
            .values = stored(rows_.levels),
            .nodes = stored(first_items_),
            .drawn = stored(drawn_),
            .measured = stored(measured_),
            .uneven = stored(uneven_),
            .looks = stored(looks_),
            .branches = stored(branches_),
            .mixed_stops = mixed_stops_,
            .mixed_points = mixed_points_,
            .mixed_sites = mixed_sites_,
            .encoding = rows_.encoding,
            .depth = static_cast<std::uint16_t>(std::ranges::fold_left(levels_ | std::views::transform(&vector_level::depth), 0U, std::ranges::max)),
            .inks = static_cast<std::uint16_t>(rows_.inks),
            .length = offset(),
            .process = rows_.process,
        };
        std::ranges::for_each(changed_.first(writer.fits() ? changed_.size() : 0UZ), [this](vector_change& into) {
            const auto [box, margin, viewport, drawing] = differing(prior<Look>(&vector_block::looks), looks_);
            into = box.empty() ? vector_change{.bounds = Box{}.corners()}
                               : vector_change{.bounds = box.grown(drawing).corners(), .margin = static_cast<float>(margin), .viewport_margin = static_cast<float>(viewport)};
        });
        return writer.finish(block);
    }

private:
    Drawing_rows rows_;
    std::optional<Block> previous_;
    std::span<vector_change> changed_;
    std::vector<std::uint32_t> first_items_;
    std::vector<Branch> branches_;
    std::vector<std::uint32_t> differences_{0U};
    std::vector<Path_rows> paths_{};
    std::vector<vector_stroke> strokes_{};
    std::vector<std::uint64_t> pens_{};
    std::vector<vector_paint> paints_{};
    std::vector<std::uint64_t> inks_{};
    std::vector<std::uint32_t> mixing_{0U};
    std::uint32_t mixed_stops_{};
    std::uint32_t mixed_points_{};
    std::uint32_t mixed_sites_{};
    std::vector<vector_item> items_{};
    std::vector<vector_level> levels_{};
    std::vector<vector_batch> batches_{};
    std::vector<vector_placement> placements_{};
    std::vector<std::uint64_t> drawn_{0U};
    std::vector<std::uint32_t> measured_{};
    std::vector<std::uint32_t> uneven_{};
    std::vector<Look> looks_{};

    template <typename Row>
    auto prior(vector_rows vector_block::* member) const [[clang::lifetimebound]] -> std::span<const Row> {
        return previous_ ? previous_->rows<Row>(previous_->header().*member) : std::span<const Row>{};
    }

    auto ink_of(const vector_shape& shape) const -> std::uint64_t {
        const auto inks = run_of(std::span<const std::uint64_t>{inks_}, shape.paint, rows_.paint_rows());
        return inks.size() == 1U ? inks.front() : content(inks);
    }

    auto source_of(const vector_node& node) const -> std::uint64_t {
        const auto path = [&](std::uint32_t index) {
            const auto& held = paths_[index];
            return look_of(held.first_curve, held.look, std::uint64_t{held.seed});
        };
        switch (node.kind) {
        case vector_node_kind_shape: {
            const auto& shape = rows_.shapes[node.item];
            return look_of(shape, path(shape.path), shape.stroke == vector_none ? std::uint64_t{} : pens_[shape.stroke], ink_of(shape));
        }
        case vector_node_kind_group: {
            const auto& group = rows_.groups[node.item];
            return look_of(group, group.clip == vector_none ? std::uint64_t{} : path(group.clip), content(run_of(rows_.levels, group.first_level, group.level_count)));
        }
        case vector_node_kind_instances: {
            const auto& copies = rows_.instances[node.item];
            return look_of(copies, content(run_of(rows_.placements, copies.first_placement, copies.placement_count)));
        }
        }
        return {};
    }

    auto position() const -> Position {
        const auto count = [](const auto& rows) static { return static_cast<std::uint32_t>(rows.size()); };
        return {
            .items = count(items_),
            .levels = count(levels_),
            .batches = count(batches_),
            .placements = count(placements_),
            .measured = count(measured_),
            .uneven = count(uneven_),
            .looks = count(looks_)
        };
    }

    auto reuse(std::size_t row, std::size_t count, const Branch& held) -> std::expected<void, scheduling_refusal> {
        const auto& [source, context, first, end] = held;
        const auto append = [&]<typename Row>(
                                std::vector<Row>& into, vector_rows vector_block::* member, std::uint32_t last) { into.append_range(prior<Row>(member).subspan(into.size(), last - into.size())); };
        std::ranges::copy(prior<Branch>(&vector_block::branches).subspan(row, count), std::span{branches_}.subspan(row).begin());
        std::ranges::copy(prior<std::uint32_t>(&vector_block::nodes).subspan(row, count), std::span{first_items_}.subspan(row).begin());
        const auto old = prior<vector_batch>(&vector_block::batches);
        std::ranges::for_each(old.subspan(first.batches, end.batches - first.batches) | std::views::take(1), [&](const vector_batch& next) {
            batches_.back().item_count = next.first_item - batches_.back().first_item;
            batches_.back().level_count = next.first_level - batches_.back().first_level;
        });
        append(batches_, &vector_block::batches, end.batches);
        append(placements_, &vector_block::placements, end.placements);
        append(items_, &vector_block::items, end.items);
        append(levels_, &vector_block::levels, end.levels);
        append(measured_, &vector_block::measured, end.measured);
        append(uneven_, &vector_block::uneven, end.uneven);
        append(looks_, &vector_block::looks, end.looks);
        const auto curves = prior<std::uint64_t>(&vector_block::drawn).subspan(first.items, end.items - first.items + 1U);
        std::ranges::transform(curves.subspan(1U), std::back_inserter(drawn_), [delta = drawn_.back() - curves.front()](std::uint64_t value) { return value + delta; });
        return {};
    }

    auto visit(std::size_t first, std::size_t end, const Surroundings& around) -> std::expected<void, scheduling_refusal> {
        const auto next = [&](std::size_t row) -> std::expected<std::optional<std::size_t>, scheduling_refusal> {
            const auto drawn = [&] {
                return within("nodes.count", rows_.nodes[row].count, 0U, end - row - 1U, static_cast<std::uint32_t>(row) + 1U).and_then([&] { return visit(row, around); }).transform([&] {
                    return std::optional{row + 1U + rows_.nodes[row].count};
                });
            };
            return row < end ? drawn() : std::expected<std::optional<std::size_t>, scheduling_refusal>{};
        };
        return iterate(first, next).transform([](std::size_t) static {});
    }

    auto visit(std::size_t row, const Surroundings& around) -> std::expected<void, scheduling_refusal> {
        const auto& node = rows_.nodes[row];
        const auto count = std::size_t{node.count} + 1UZ;
        const auto old = prior<Branch>(&vector_block::branches);
        const auto context =
            look_of(around.space, around.look, look_of(around.clip), std::uint64_t{around.level}, std::uint64_t{around.depth}, std::uint64_t{around.knocks}, std::uint64_t{around.copied});
        const bool same = !around.copied && differences_[row] == differences_[row + count] && old[row].context == context && old[row].first == position();
        const auto draw = [&] {
            auto& branch = branches_[row];
            branch.context = context;
            branch.first = position();
            return visit_node(row, around).transform([&] { branch.end = position(); });
        };
        return same ? reuse(row, count, old[row]) : draw();
    }

    auto visit_node(std::size_t row, const Surroundings& around) -> std::expected<void, scheduling_refusal> {
        const auto& node = rows_.nodes[row];
        first_items_[row] = static_cast<std::uint32_t>(items_.size());
        std::ranges::fill(std::span{first_items_}.subspan(row + 1U, node.kind == vector_node_kind_instances ? node.count : 0U), first_items_[row]);
        auto inside = around;
        inside.space = around.space * Projective::of(node.transform);
        ++inside.depth;
        const auto drawn = [&] {
            switch (node.kind) {
            case vector_node_kind_shape:
                return shaped(row, inside);
            case vector_node_kind_group:
                return grouped(row, rows_.groups[node.item], inside);
            case vector_node_kind_instances: {
                const vector_group plain{.clip = vector_none, .knockout = vector_knockout_inherited};
                return node.opacity == 1.0F && node.blend_mode == shading_blend_mode_normal ? repeated(row, inside) : grouped(row, plain, inside);
            }
            }
            return std::expected<void, scheduling_refusal>{};
        };
        return within("nodes", around.depth, 0U, vector_nesting_limit / 2U, static_cast<std::uint32_t>(row) + 1U).and_then(drawn);
    }

    auto shaped(std::size_t row, const Surroundings& around) -> std::expected<void, scheduling_refusal> {
        const auto& node = rows_.nodes[row];
        const auto& shape = rows_.shapes[node.item];
        const auto& path = paths_[shape.path];
        const auto number = static_cast<std::uint32_t>(items_.size());
        const auto pen = shape.stroke != vector_none ? borrowed(&strokes_[shape.stroke]) : std::nullopt;
        const auto area = Drawn_area::of(path.bounds, around.space, pen);
        const bool lengths = pen && path.curve_count > 0U && pen->unit != vector_unit_user && vector_stroke_measured(*pen);
        vector_item item{
            .transform = around.space.plane(),
            .bounds = path.bounds.packed(),
            .tint = {around.tint.x, around.tint.y, around.tint.z, around.tint.w * node.opacity},
            .overprint = shape.overprint,
            .id = node.id,
            .seed = path.seed,
            .fill_rule = shape.fill_rule,
            .paint_space = shape.paint_space,
            .blend_mode = node.blend_mode,
        };
        const auto look = look_of(item, path.look, pen ? pens_[shape.stroke] : std::uint64_t{}, ink_of(shape), around.look);
        looks_.push_back(Look::of(look, area.shown(around.clip)));
        measured_.append_range(std::views::repeat(number, lengths ? 1 : 0));
        uneven_.append_range(std::views::repeat(number, lengths && (pen->unit == vector_unit_drawing || !around.space.even()) ? 1 : 0));
        item.stroke = shape.stroke;
        item.paint = shape.paint;
        item.level = around.level;
        item.node = static_cast<std::uint32_t>(row);
        return placed(item, path);
    }

    auto placed(vector_item item, const Path_rows& path) -> std::expected<void, scheduling_refusal> {
        item.first_curve = path.first_curve;
        item.curve_count = path.curve_count;
        items_.push_back(item);
        drawn_.push_back(drawn_.back() + path.curve_count);
        return within("nodes", items_.size(), 0U, std::uint32_t{vector_item_limit});
    }

    static auto raised(vector_level_flags flag, bool stated) -> std::uint32_t { return stated ? std::uint32_t{flag} : 0U; }

    auto grouped(std::size_t row, const vector_group& group, const Surroundings& around) -> std::expected<void, scheduling_refusal> {
        const auto& node = rows_.nodes[row];
        const auto first = row + 1U + group.mask_count;
        const auto end = row + 1U + node.count;
        const auto number = static_cast<std::uint32_t>(levels_.size());
        const auto clip = group.clip != vector_none ? borrowed(&paths_[group.clip]) : std::nullopt;
        const bool masked = group.mask_count > 0U;
        const bool mixes = first <= end && mixing_[end] != mixing_[first];
        const bool knocks = group.knockout == vector_knockout_on || (group.knockout == vector_knockout_inherited && around.knocks);
        const bool covering = node.opacity == 1.0F && node.blend_mode == shading_blend_mode_normal && !masked && !knocks && !around.knocks;
        const bool plain = covering && (group.isolated == 0U || !mixes);
        const bool levelled = clip || !plain;
        const auto parent = around.level != vector_none ? levels_[around.level] : vector_level{.flags = static_cast<vector_level_flags>(vector_level_flags_opaque | vector_level_flags_linear)};
        const auto inherited = [&](vector_level_flags flag) { return (parent.flags & flag) != 0; };
        const auto flags = raised(vector_level_flags_clipped, clip.has_value())
                           | raised(vector_level_flags_held, !plain)
                           | raised(vector_level_flags_isolated, !mixes || group.isolated != 0U)
                           | raised(vector_level_flags_knockout, knocks)
                           | raised(vector_level_flags_shaped, group.opacity_is_shape != 0U)
                           | raised(vector_level_flags_opaque, covering && inherited(vector_level_flags_opaque))
                           | raised(vector_level_flags_linear, inherited(vector_level_flags_linear) && vector_mode_linear_above(node.blend_mode) && !(masked && bends(group)))
                           | raised(vector_level_flags_unseen, inherited(vector_level_flags_unseen))
                           | raised(vector_level_flags_masked, masked);
        vector_level level{.opacity = node.opacity, .id = node.id, .blend_mode = static_cast<std::uint16_t>(node.blend_mode), .flags = static_cast<vector_level_flags>(flags)};
        vector_item outline{
            .transform = around.space.plane(),
            .bounds = (clip ? clip->bounds : Box{}).packed(),
            .tint = {1.0F, 1.0F, 1.0F, 1.0F},
            .stroke = vector_none,
            .paint = vector_none,
            .id = vector_none,
            .fill_rule = group.clip_rule,
        };
        auto inside = around;
        inside.level = levelled ? number : around.level;
        inside.look = levelled ? look_of(level, around.look, clip ? look_of(outline, clip->look) : std::uint64_t{}) : around.look;
        inside.clip = clip ? around.clip.shared(around.space.around(clip->bounds)) : around.clip;
        inside.knocks = plain ? around.knocks : knocks;
        level.parent = around.level;
        level.clip = clip ? static_cast<std::uint32_t>(items_.size()) : std::uint32_t{vector_none};
        level.depth = parent.depth + (plain ? 0U : 1U);
        outline.level = number;
        levels_.append_range(std::views::repeat(level, levelled ? 1 : 0));
        return within("groups.mask_count", group.mask_count, 0U, node.count)
            .and_then([&] { return clip ? placed(outline, *clip) : std::expected<void, scheduling_refusal>{}; })
            .and_then([&] { return masked ? mask(row + 1U, group, inside) : std::expected<std::uint64_t, scheduling_refusal>{inside.look}; })
            .and_then([&](std::uint64_t look) {
                inside.look = look;
                return node.kind == vector_node_kind_instances ? repeated(row, inside) : visit(first, end, inside);
            })
            .transform([&] { close_levels(number, levelled); });
    }

    MEANING("Look of the nodes the mask is over") auto mask(std::size_t first, const vector_group& group, Surroundings around) -> std::expected<std::uint64_t, scheduling_refusal> {
        const auto parent = levels_[around.level];
        const auto number = static_cast<std::uint32_t>(levels_.size());
        const auto flags = std::uint32_t{vector_level_flags_held}
                           | vector_level_flags_isolated
                           | vector_level_flags_mask
                           | vector_level_flags_unseen
                           | raised(vector_level_flags_linear, !bends(group) && (parent.flags & vector_level_flags_linear) != 0)
                           | raised(vector_level_flags_colored, group.mask_source != vector_mask_source_opacity)
                           | raised(vector_level_flags_light, group.mask_source == vector_mask_source_luminance)
                           | raised(vector_level_flags_inverted, group.mask_inverted != 0U);
        vector_level level{
            .value_count = group.level_count,
            .opacity = 1.0F,
            .outside = 1.0F,
            .backdrop = {.x = group.mask_backdrop.x, .y = group.mask_backdrop.y, .z = group.mask_backdrop.z},
            .weights = group.mask_weights,
            .blend_mode = shading_blend_mode_normal,
            .flags = static_cast<vector_level_flags>(flags),
        };
        around.look = look_of(level, around.look, content(run_of(rows_.levels, group.first_level, group.level_count)));
        level.parent = std::exchange(around.level, number);
        level.clip = vector_none;
        level.depth = parent.depth + 1U;
        level.first_value = group.first_level;
        around.tint = simd_float4{1, 1, 1, 1};
        around.knocks = false;
        levels_.push_back(level);
        return visit(first, first + group.mask_count, around).transform([&] {
            close_levels(number, true);
            return around.look;
        });
    }

    auto close_levels(std::uint32_t number, bool levelled) -> void {
        std::ranges::for_each(std::span{levels_}.subspan(number, levelled ? 1U : 0U), [&](vector_level& own) { own.last = static_cast<std::uint32_t>(levels_.size()); });
    }

    auto bends(const vector_group& group) const -> bool {
        return group.level_count > 0U || (group.mask_source == vector_mask_source_luminance && rows_.encoding.transfer != shading_color_transfer_linear);
    }

    auto copies_of(const vector_instances& stated) const -> std::vector<vector_placement> {
        const vector_placement one{.transform = Projective{}.plane(), .tint = {1.0F, 1.0F, 1.0F, 1.0F}};
        const auto own = stated.placement_count > 0U ? rows_.placements.subspan(stated.first_placement, stated.placement_count) : std::span{&one, 1UZ};
        const auto step = Projective::of(stated.step);
        const auto count = std::max(stated.step_count, 1U);
        std::vector<vector_placement> made;
        made.reserve(own.size() * count);
        std::ranges::for_each(own, [&](const vector_placement& placement) {
            made.push_back(placement);
            auto space = Projective::of(placement.transform);
            std::ranges::for_each(std::views::indices(count - 1U), [&](std::uint32_t) {
                space = space * step;
                made.push_back({.transform = space.plane(), .tint = placement.tint});
            });
        });
        return made;
    }

    auto repeated(std::size_t row, const Surroundings& around) -> std::expected<void, scheduling_refusal> {
        const auto& node = rows_.nodes[row];
        const auto& stated = rows_.instances[node.item];
        const auto copies = copies_of(stated);
        const bool endless = stated.column.x != 0.0F || stated.column.y != 0.0F;
        const auto batched = [&] {
            const auto first_item = items_.size();
            const auto first_look = looks_.size();
            close_batch();
            open_batch({
                .transform = around.space.plane(),
                .column = stated.column,
                .row = stated.row,
                .row_shift = stated.row_shift,
                .cells = {1U, 1U},
                .first_placement = static_cast<std::uint32_t>(placements_.size()),
                .placement_count = static_cast<std::uint32_t>(copies.size()),
                .clip = around.clip.packed(),
            });
            placements_.append_range(copies);
            auto inside = around;
            inside.space = {};
            inside.copied = true;
            inside.clip = Box::endless();
            return visit(row + 1U, row + 1U + node.count, inside).transform([&] {
                const auto strays = [&](const vector_item& item) {
                    const auto pen = item.stroke != vector_none ? borrowed(&strokes_[item.stroke]) : std::nullopt;
                    return pen && (pen->start.cap == vector_cap_brushed || pen->end.cap == vector_cap_brushed || pen->start.stray > 0.0F || pen->end.stray > 0.0F);
                };
                const auto shown = std::span{looks_}.subspan(first_look);
                const auto one = std::ranges::fold_left(shown, Drawn_area{}, [](const Drawn_area& held, const Look& look) static { return held.joined(look.area()); });
                const auto digests = shown | std::views::transform(&Look::digest) | std::ranges::to<std::vector>();
                const bool apart = std::ranges::any_of(std::span{items_}.subspan(first_item), strays);
                auto& batch = batches_.back();
                const auto cell =
                    look_of(batch.transform, content(std::span<const std::uint64_t>{digests}), look_of(std::array{stated.column.x, stated.column.y, stated.row.x, stated.row.y, stated.row_shift}));
                batch.bounds =
                    std::ranges::fold_left(copies, Box{}, [&](const Box& held, const vector_placement& copy) { return held.joined(Projective::of(copy.transform).around(one.box)); }).packed();
                batch.margin = static_cast<float>(one.margin);
                batch.viewport_margin = static_cast<float>(one.viewport);
                batch.drawing_margin = static_cast<float>(one.drawing);
                looks_.resize(first_look);
                std::ranges::transform(std::views::enumerate(copies), std::back_inserter(looks_), [&](const auto& entry) {
                    const auto& [copy, placement] = entry;
                    const Drawn_area area{
                        .box = endless ? Box::endless() : (around.space * Projective::of(placement.transform)).around(one.box), .margin = one.margin, .viewport = one.viewport, .drawing = one.drawing
                    };
                    return Look::of(look_of(placement, cell, apart ? static_cast<std::uint64_t>(copy) : std::uint64_t{}), area.shown(around.clip));
                });
                close_batch();
                open_batch({.transform = Projective{}.plane(), .cells = {1U, 1U}});
            });
        };
        const auto expanded = [&] {
            return each(copies, [&](const vector_placement& copy) {
                auto inside = around;
                inside.space = around.space * Projective::of(copy.transform);
                inside.tint = around.tint * simd_float4(copy.tint);
                return visit(row + 1U, row + 1U + node.count, inside);
            });
        };
        return !around.copied ? batched() : endless ? within("instances.column", std::hypot(stated.column.x, stated.column.y), 0.0, 0.0, node.item + 1U) : expanded();
    }

    auto open_batch(vector_batch batch) -> void {
        batch.first_item = static_cast<std::uint32_t>(items_.size());
        batch.first_level = static_cast<std::uint32_t>(levels_.size());
        batches_.push_back(batch);
    }

    auto close_batch() -> void {
        auto& batch = batches_.back();
        batch.item_count = static_cast<std::uint32_t>(items_.size()) - batch.first_item;
        batch.level_count = static_cast<std::uint32_t>(levels_.size()) - batch.first_level;
    }
};

}

// --- [INTERFACE]

std::size_t vector_drawing_write(const vector_drawing* const drawing,
    const void* _Nullable const previous,
    vector_change* _Nullable const changed,
    void* _Nullable const storage,
    const std::size_t size,
    scheduling_refusal* _Nullable const refusal) noexcept {
    return graphics::scheduling::stated(
        [&] {
            return Outlined_paths::trace(drawing->paths).and_then([&](Outlined_paths outlines) {
                Drawing_rows rows{*drawing, std::move(outlines)};
                return checked(rows).and_then([&] -> std::expected<Preparation, scheduling_refusal> {
                    const auto before = borrowed(static_cast<const vector_block*>(previous)).transform([](const vector_block& header [[clang::lifetimebound]]) static { return Block{header}; });
                    Preparation made{std::move(rows), before, borrowed(changed, 1UZ)};
                    return made.run().and_then([&] { return within("drawing", made.write({}) / vector_block_alignment, 1U, std::numeric_limits<std::uint32_t>::max()); }).transform([&] {
                        return std::move(made);
                    });
                });
            });
        },
        storage,
        size,
        refusal);
}
