#include "labels.hxx"

#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <memory>
#include <numbers>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/overloaded.hxx"
#include "formats.hxx"
#include "lettering.hxx"
#include "rhino/enumerations.hxx"
#include "rhino/identities.h"
#include "rhino/viewport/displays.hxx"
#include "rhino/viewport/passes.hxx"
#include "rhino/widgets/drawing/styles.hxx"
#include "rhino/widgets/drawing/views.hxx"
#include "rhino/widgets/hosts/scenes.hxx"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino/widgets/lists/display_lists.hxx"
#include "rhino/widgets/lists/evaluations.hxx"
#include "rhino/widgets/lists/motions.hxx"
#include "rhino/widgets/lists/rows.hxx"
#include "rhino/widgets/lists/scalars.hxx"
#include "rhino/widgets/primitives/paints.hxx"
#include "rhino/widgets/primitives/rulers.hxx"
#include "rhino/widgets/primitives/shapes.hxx"

using data::outcomes::borrowed;
using data::outcomes::One_of;
using data::outcomes::Overloaded;

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

template <typename Alignment>
struct Share {
    Alignment alignment;
    std::array<std::size_t, 2> between;
};

struct Flat_track {
    ON_PolylineCurve path;
    double station;

    auto lifted_at(double abscissa) const {
        const ON_Interval domain = path.Domain();
        const double distance = station + abscissa;
        const double fraction = domain.NormalizedParameterAt(distance);
        const bool closed = path.IsClosed();
        const double parameter = closed ? domain.ParameterAt(fraction - std::floor(fraction)) : std::clamp(distance, domain.Min(), domain.Max());
        const ON_2dVector tangent{path.TangentAt(parameter)};
        const ON_2dPoint base = ON_2dPoint{path.PointAt(parameter)} + ((closed ? 0.0 : distance - parameter) * tangent);
        return
            [base, normal = ON_2dVector{tangent.y, -tangent.x}, angle = std::atan2(-tangent.y, tangent.x)](double ordinate) { return Placed_glyph{.at = base + (ordinate * normal), .angle = angle}; };
    }

    auto anchor_of(const Run& run, const ON_2dPoint& origin, const ON_2dVector& shift, const ON_2dVector& inset, double dpi) const -> Anchor {
        Anchor anchor{.at = origin};
        std::ranges::for_each(run.lines, [&](const Line& line) {
            ON_BoundingBox box;
            const auto path_at = [&](double across, double up) { return lifted_at(shift.x + across)(shift.y + up).at; };
            const auto edge = [&](double across) { std::ranges::for_each(std::array{line.box.m_min.y, line.box.m_max.y}, [&](double up) { box.Set(ON_3dPoint{path_at(across, up)}, true); }); };
            const auto letter = [&](const Glyph& glyph) {
                const ON_2dPoint point = glyph.position + line.origin;
                const Placed_glyph placed = lifted_at(shift.x + point.x)(shift.y + point.y);
                anchor.glyphs.push_back(placed);
                const auto measured = valid(glyph.ink);
                std::ranges::for_each(measured, [&](const ON_BoundingBox& ink) {
                    const auto corner = [&](const ON_3dPoint& tip) { box.Set(ON_3dPoint{shifted(placed.at, placed.angle, ON_2dVector{tip})}, true); };
                    std::ranges::for_each(std::array{ink.m_min, ON_3dPoint{ink.m_min.x, ink.m_max.y, 0.0}, ink.m_max, ON_3dPoint{ink.m_max.x, ink.m_min.y, 0.0}}, corner);
                });
                edge(point.x);
            };
            const auto fallback = [&] { anchor.glyphs.push_back(lifted_at(shift.x + line.origin.x)(shift.y + line.origin.y)); };
            line.glyphs.empty() ? fallback() : static_cast<void>(std::ranges::for_each(line.glyphs, letter));
            edge(line.box.m_min.x);
            edge(line.box.m_max.x);
            const auto underline = [&](const Line& refused) {
                std::vector<double> stops = refused.glyphs | std::views::transform([&](const Glyph& glyph) { return glyph.position.x + refused.origin.x; }) | std::ranges::to<std::vector>();
                stops.append_range(std::array{refused.box.m_min.x, refused.box.m_max.x});
                std::ranges::sort(stops);
                anchor.underlines.append_range(stops | std::views::pairwise | std::views::transform([&](const auto& span) {
                    const auto [left, right] = span;
                    const double base = refused.box.m_min.y + dpi;
                    return ON_Line{path_at(left, base), path_at(right, base)};
                }) | std::views::filter(&ON_Line::IsValid));
            };
            const auto refused = borrowed(line.refused ? &line : nullptr);
            std::ranges::for_each(refused, underline);
            anchor.box.Union(box);
            anchor.fields.append_range(line.field.count != 0U ? std::optional{Field{.component = line.field.first, .format = line.format, .box = box, .accelerator = line.accelerator}} : std::nullopt);
        });
        anchor.box.m_min -= ON_3dVector{inset};
        anchor.box.m_max += ON_3dVector{inset};
        return anchor;
    }
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto Panel_footprint::overlaps(ON_BoundingBox other) const -> bool {
    other.m_min.z = 0.0;
    other.m_max.z = 0.0;
    const auto meets = [&] {
        const ON_3dVector extent = box.Diagonal();
        const double limit = 0.5 * std::min(extent.x, extent.y);
        const std::array tips{box.m_min, ON_3dPoint{box.m_max.x, box.m_min.y, 0.0}, box.m_max, ON_3dPoint{box.m_min.x, box.m_max.y, 0.0}};
        const std::array inward{ON_3dVector{1.0, 1.0, 0.0}, ON_3dVector{-1.0, 1.0, 0.0}, ON_3dVector{-1.0, -1.0, 0.0}, ON_3dVector{1.0, -1.0, 0.0}};
        return std::ranges::none_of(std::views::zip(tips, inward, corners), [&](const auto& corner) {
            const auto& [tip, inside, radius] = corner;
            const double r = std::clamp(radius, 0.0, limit);
            const ON_3dPoint center = tip + r * inside;
            const ON_3dPoint near = other.ClosestPoint(center);
            const ON_3dVector offset = near - center;
            const bool in_corner = offset.x * inside.x <= 0.0 && offset.y * inside.y <= 0.0;
            return in_corner && std::hypot(offset.x, offset.y) > r;
        });
    };
    return other.Intersection(box) && meets();
}

auto Panel_footprint::hides(const ON_3dPoint& root, const View& view) const -> bool {
    return view.viewport
        .transform([&](const ON_Viewport& camera) {
            ON_Line sight;
            double pixels = 0.0;
            const auto met = plane.and_then([&](const ON_Plane& flat) { return camera.GetFrustumLine(root.x, root.y, sight) ? crossing_of(sight, flat) : std::nullopt; });
            const double depth = met.transform([&camera](const ON_3dPoint& at) { return (camera.CameraLocation() - at) * camera.CameraZ(); }).value_or(farthest);
            const double pixel = camera.GetWorldToScreenScale(depth, &pixels) && pixels > 0.0 ? 1.0 / pixels : 0.0;
            return root.z - depth > pixel;
        })
        .value_or(false);
}

auto resolve_candidates(std::span<Label_slot> board, std::span<const Cover> covers, std::span<const Panel_footprint> panels, const View& view) -> void {
    struct Priced {
        double cost;
        std::uint32_t option;
        bool blocked;
        bool obstructed;
    };

    const ON_BoundingBox room = room_of(view);
    ON_RTree taken;
    ON_RTree strokes;
    ON_RTree obstacles;
    std::ranges::for_each(indices_of(panels), [&](std::uint32_t index) {
        const auto& box = panels[index].box;
        obstacles.Insert2d(box.m_min, box.m_max, static_cast<int>(index));
    });
    std::ranges::for_each(indices_of(covers), [&](std::uint32_t index) {
        const ON_BoundingBox box = covers[index].line.BoundingBox();
        strokes.Insert2d(box.m_min, box.m_max, static_cast<int>(index));
    });
    const auto covered = [&](const ON_BoundingBox& box) {
        double cost = 0.0;
        visit_overlaps(strokes, box, [&](std::size_t index) {
            const Cover& cover = covers[index];
            double from = 0.0;
            double to = 0.0;
            ON_3dPoint point;
            const bool met = box.GetClosestPoint(cover.line, point, &from, &to) == 3;
            cost += met ? cover.weight * cover.line.Length() * (to - from) : 0.0;
            return true;
        });
        return cost / view.dpi;
    };
    const auto blocked = [&](const ON_BoundingBox& box) { return !room.Includes(box) || any_overlap(taken, box, [](std::size_t) static { return true; }); };
    const auto place = [&](const Label_slot& slot) {
        Candidate& candidate = slot.candidate;
        const auto menu = slot.rows.and_then([&](const Rows& rows) { return rows.facts[candidate.part].menu; });
        const auto owns = [&](const Panel_footprint& panel) {
            return panel.part == candidate.part
                   || (menu && (panel.part == *menu || (slot.rows->facts[panel.part].menu == menu && slot.rows->parts[panel.part].group == slot.rows->parts[candidate.part].group)));
        };
        const auto lies_on = [&](const Panel_footprint& panel) {
            const bool below = panel.part < candidate.part && slot.rows && !slot.rows->facts[panel.part].menu;
            const ON_3dPoint& root = candidate.root;
            return below && (menu || (panel.box.IsPointIn(ON_3dPoint{root.x, root.y, 0.0}) && !panel.hides(root, view)));
        };
        const auto obstructed = [&](const ON_BoundingBox& box) {
            return any_overlap(obstacles, box, [&](std::size_t index) {
                const auto& panel = panels[index];
                return (panel.list != slot.list || !(owns(panel) || lies_on(panel))) && panel.overlaps(box);
            });
        };
        const auto price = [&](std::uint32_t index) {
            const Option& option = candidate.options[index];
            const auto& box = option.anchor.box;
            return box.IsValid() && std::isfinite(option.cost) ? Priced{.cost = option.cost + covered(box), .option = index, .blocked = blocked(box), .obstructed = obstructed(box)}
                                                               : Priced{.cost = std::numeric_limits<double>::infinity(), .option = index, .blocked = true, .obstructed = true};
        };
        const auto affordable = [&](double cost) { return std::isfinite(cost) && cost <= candidate.most; };
        const auto choose = [&] {
            const Priced best = std::ranges::min(indices_of(candidate.options) | std::views::transform(price), {}, [&](const Priced& option) {
                const auto& box = candidate.options[option.option].anchor.box;
                const double retained = candidate.chosen == option.option && box.IsValid() ? box.Diagonal().y / view.dpi : 0.0;
                return std::tuple{!std::isfinite(option.cost), option.obstructed, option.blocked, !candidate.stands && !affordable(option.cost), option.cost - retained};
            });
            candidate.anchor = candidate.options[best.option].anchor;
            candidate.chosen = best.option;
            return !best.obstructed && (candidate.stands ? std::isfinite(best.cost) && !room.IsDisjoint(candidate.anchor.box) : !best.blocked && affordable(best.cost));
        };
        const bool takes =
            candidate.options.empty() ? !obstructed(candidate.anchor.box) && (candidate.stands || (!blocked(candidate.anchor.box) && affordable(covered(candidate.anchor.box)))) : choose();
        candidate.verdict = takes && taken.Insert2d(candidate.anchor.box.m_min, candidate.anchor.box.m_max, 0) ? Verdict::accepted : Verdict::refused;
        auto& fields = candidate.anchor.fields;
        std::ranges::for_each(indices_of(fields), [&](std::uint32_t index) {
            fields[index].candidate = candidate_key_of(candidate);
            fields[index].occurrence = index;
        });
        std::erase_if(fields, [&](Field& field) { return !field.box.Intersection(room); });
    };
    std::ranges::stable_sort(board, {}, [](const Label_slot& slot) static {
        const Candidate& candidate = slot.candidate;
        return std::tuple{candidate.claim != Claim::handle, !candidate.stands, -std::int64_t{candidate.priority}, candidate.depth, candidate.part, candidate.primitive, candidate.run};
    });
    std::ranges::for_each(board, place);
}

// --- [PARTS]

namespace {

template <typename Shape>
auto primitives_of(const Reader& reader) {
    return indices_of(reader.row().primitives) | std::views::filter([&rows = reader.rows().primitives](std::uint32_t primitive) { return is_shape<Shape>(rows[primitive]); });
}

auto is_drawn(const Reader& reader) noexcept -> bool {
    const Placement& placement = reader.placement();
    return placement.visible && placement.opacity > 0.0;
}

auto is_active(const Reader& reader) noexcept -> bool {
    const rhino_style_state state = reader.placement().state;
    return state == rhino_style_state_pressed || state == rhino_style_state_hover || reader.list().interaction.focused == reader.part();
}

auto shows_panel(const Resolved_style& style) -> bool { return painted(style.ink, style.opacity) || painted(style.fill, style.opacity) || (style.width > 0.0 && painted(style.stroke, style.opacity)); }

auto screen_at(const View& view, const ON_3dPoint& point, std::span<const ON_PlaneEquation> sections = {}) -> std::optional<ON_2dPoint> {
    const bool admitted = !view.projection.clip || clip_interval(*view.projection.clip, ON_Line{point, point}, sections).has_value();
    return admitted ? screen_point(view.device, point) : std::nullopt;
}

auto clipped_line(const View& view, const ON_Line& line, std::span<const ON_PlaneEquation> sections) -> std::optional<ON_Line> {
    const auto span = view.projection.clip.transform([&](const ON_Xform& clip) { return clip_interval(clip, line, sections); }).value_or(std::optional{ON_Interval::ZeroToOne});
    return span.and_then([&](const ON_Interval& kept) { return screen_line(view.device, ON_Line{line.PointAt(kept.Min()), line.PointAt(kept.Max())}); });
}

auto sections_of(const Reader& reader, const CRhinoDisplayPipeline& pipeline, const ON_Xform& frame) -> ON_SimpleArray<ON_PlaneEquation> {
    const auto passes = passes_of(pipeline.DepthMode() == DM_ALWAYS_IN_FRONT, style_of(reader, reader.row().style));
    const ON_Xform inverse = (pipeline.ModelTransform() * frame).Inverse();
    return std::ranges::contains(passes, viewport::Depth_test::Shown::always) ? ON_SimpleArray<ON_PlaneEquation>{} : clip_planes(pipeline, inverse);
}

auto projected_box(const Reader& reader, const View& view) -> ON_BoundingBox {
    const Placement& placement = reader.placement();
    const Part_facts& facts = reader.rows().facts[reader.part()];
    return std::ranges::fold_left(std::views::indices(placement.copies), ON_BoundingBox::EmptyBoundingBox, [&](const ON_BoundingBox& prior, std::uint32_t copy) {
        const View placed = view_in(view, placement.frame.placed(copy));
        const auto seen = [&](std::uint32_t primitive) {
            const Primitive_cache& built = reader.cache(primitive);
            const auto corners = [&] {
                std::array<ON_Line, 12> edges{};
                const bool boxed = bounds_of(reader, primitive).GetEdges(edges.data());
                const auto screen = [&](const ON_Line& line) { return screen_line(placed.device, line, placed.projection.clip); };
                return std::ranges::fold_left(std::span{edges}.first(boxed ? edges.size() : 0U) | std::views::transform(screen) | std::views::join,
                    ON_BoundingBox::EmptyBoundingBox,
                    [](const ON_BoundingBox& box, const ON_Line& line) static { return united(box, line.BoundingBox()); });
            };
            return built.image_half ? built.image_box(placed.device, reader.evaluation().dpi) : corners();
        };
        return std::ranges::fold_left(facts.primitives_on(copy) | std::views::transform(seen), prior, united);
    });
}

}

auto screen_box_of(const Reader& reader) -> ON_BoundingBox { return projected_box(reader, reader.evaluation().view); }

// --- [CANDIDATES]

namespace {

auto ranked(const Reader& reader, const View& view, const ON_3dPoint& at, Candidate candidate) -> std::optional<Candidate> {
    candidate.stands = candidate.claim == Claim::handle || (candidate.claim == Claim::readout && is_active(reader)) || (candidate.claim == Claim::inset && candidate.options.size() == 1U);
    candidate.part = reader.part();
    candidate.depth = -(view.projection.camera * at).z;
    candidate.root = valid(candidate.root).value_or(rooted(view, at));
    const auto& kept = reader.evaluation().chosen;
    const auto found = candidate.options.empty() ? kept.end() : kept.find(candidate_key_of(candidate));
    candidate.chosen = found == kept.end() ? std::nullopt : std::optional{found->second};
    const bool viable = candidate.options.empty() ? candidate.anchor.box.IsValid()
                                                  : std::ranges::any_of(candidate.options, [](const Option& option) static { return option.anchor.box.IsValid() && std::isfinite(option.cost); });
    return viable && std::isfinite(candidate.depth) ? std::optional{std::move(candidate)} : std::nullopt;
}

constexpr auto horizontal_shares = std::to_array<Share<ON::TextHorizontalAlignment>>(
    {{.alignment = ON::TextHorizontalAlignment::Left, .between = {0U, 0U}},
        {.alignment = ON::TextHorizontalAlignment::Center, .between = {0U, 1U}},
        {.alignment = ON::TextHorizontalAlignment::Right, .between = {1U, 1U}},
        {.alignment = ON::TextHorizontalAlignment::Auto, .between = {0U, 0U}},
        {.alignment = ON::TextHorizontalAlignment::Justify, .between = {0U, 0U}}});

static_assert(indexed(horizontal_shares, &Share<ON::TextHorizontalAlignment>::alignment));

constexpr auto vertical_shares = std::to_array<Share<ON::TextVerticalAlignment>>(
    {{.alignment = ON::TextVerticalAlignment::Top, .between = {3U, 3U}},
        {.alignment = ON::TextVerticalAlignment::MiddleOfTop, .between = {2U, 3U}},
        {.alignment = ON::TextVerticalAlignment::BottomOfTop, .between = {2U, 2U}},
        {.alignment = ON::TextVerticalAlignment::Middle, .between = {0U, 1U}},
        {.alignment = ON::TextVerticalAlignment::MiddleOfBottom, .between = {4U, 5U}},
        {.alignment = ON::TextVerticalAlignment::Bottom, .between = {4U, 4U}},
        {.alignment = ON::TextVerticalAlignment::BottomOfBoundingBox, .between = {0U, 0U}}});

static_assert(indexed(vertical_shares, &Share<ON::TextVerticalAlignment>::alignment));

auto alignment_of(const std::array<double, 2>& across, const std::array<double, 6>& heights, const rhino_label_place& place) -> ON_2dVector {
    const auto shift = [](const auto& share, const auto& references) static { return -std::midpoint(references[share.between.front()], references[share.between.back()]); };
    return ON_2dVector{shift(horizontal_shares[place.horizontal], across), shift(vertical_shares[place.vertical], heights)};
}

auto options_around(const Reader& reader, const View& view, ON_2dPoint origin, const ON_2dVector& half, const rhino_style& style) -> std::vector<Option> {
    const double dpi = view.dpi;
    const ON_2dVector pull = pull_of(reader);
    const double gap = std::max(style.gap, style.pickbox_radius) * dpi;
    const double pitch = std::max({dpi, gap, half.y});
    const double extent = std::hypot(view.port.Width(), view.port.Height());
    const auto rings =
        std::views::iota(0) | std::views::transform([pitch](int step) { return std::ldexp(pitch, step) - pitch; }) | std::views::take_while([extent](double ring) { return ring <= extent; });
    const auto around = [&](double ring) {
        const double x = half.x + gap + ring;
        const double y = half.y + gap + ring;
        const std::array centers{ON_2dVector{x, -y}, ON_2dVector{x, y}, ON_2dVector{x, 0.0}, ON_2dVector{-x, -y}, ON_2dVector{-x, y}, ON_2dVector{-x, 0.0}, ON_2dVector{0.0, -y}, ON_2dVector{0.0, y}};
        return std::views::indices(centers.size()) | std::views::transform([&, ring, centers](std::size_t rank) {
            const ON_2dVector& center = centers[rank];
            const double ahead = std::max(0.0, center.UnitVector() * pull);
            return Option{.anchor = {.at = origin + center}, .cost = static_cast<double>(rank) + (ring + pitch * ahead) / dpi};
        });
    };
    return rings | std::views::transform(around) | std::views::join | std::ranges::to<std::vector>();
}

auto lettered(const Reader& reader, std::optional<Text>& held, rhino_range readout, const Resolved_style& style, rhino_style_state state, const View& view, bool on_track = false)
    -> const std::optional<Run>& {
    const double dpi = reader.evaluation().dpi;
    const rhino_style& row = style.row;
    const Text_key key{.lettering = lettering_of(reader), .values = readout_digest_of(reader, readout), .sizes = {style.font_size, dpi}, .font = font_of(row, state)};
    return current(held, key, [&](const Text_key& authored) {
        const std::vector<Word> words = readout_words_of(reader, readout, authored.font, document_of(view), format_space(view.serial));
        auto run = measure(words, reader.rows(), row, style.font_size, dpi, on_track);
        return std::ranges::any_of(run.lines, [](const Line& line) static { return line.shape != nullptr; }) ? std::optional{std::move(run)} : std::nullopt;
    }).run;
}

auto flat_track_of(const Track& track, const View& placed, const ON_2dPoint& origin, std::span<const ON_PlaneEquation> sections) -> std::optional<Flat_track> {
    const auto sampled = polyline_of(*track.curve, track.curve->Domain());
    const auto segment_at = [&](int index) { return clipped_line(placed, sampled->m_pline.Segment(index), sections).and_then(valid<ON_Line>); };
    auto segments = std::views::indices(sampled ? sampled->m_pline.SegmentCount() : 0) | std::views::transform(segment_at) | std::ranges::to<std::vector>();
    const auto adjacent = [](const std::optional<ON_Line>& left, const std::optional<ON_Line>& right) static { return left && right && left->to.DistanceTo(right->from) <= ON_ZERO_TOLERANCE; };
    const auto chain = [&](const auto& connected) -> std::optional<Flat_track> {
        const auto project = [&] {
            ON_3dPointArray points;
            points.Append(connected.front()->from);
            std::ranges::for_each(connected, [&](const auto& line) { points.Append(line->to); });
            Flat_track flat{.path = ON_PolylineCurve{points}, .station = 0.0};
            flat.path.SetArcLengthParameterization(ON_ZERO_TOLERANCE);
            return flat.path.IsValid() && flat.path.GetClosestPoint(ON_3dPoint{origin}, &flat.station) ? std::optional{std::move(flat)} : std::nullopt;
        };
        return connected.front() ? project() : std::nullopt;
    };
    const auto distance = [&origin](const Flat_track& flat) { return flat.path.PointAt(flat.station).DistanceTo(ON_3dPoint{origin}); };
    return std::ranges::fold_left(segments | std::views::chunk_by(adjacent) | std::views::transform(chain) | std::views::join | std::views::as_rvalue,
        std::optional<Flat_track>{},
        [&](std::optional<Flat_track> best, Flat_track next) { return !best || distance(next) < distance(*best) ? std::optional{std::move(next)} : std::move(best); });
}

auto label_of(const Reader& reader, const View& view, std::uint32_t primitive, std::uint32_t copy, const rhino_label& label, Clock::time_point now, const CRhinoDisplayPipeline& pipeline)
    -> std::optional<Candidate> {
    const double dpi = reader.evaluation().dpi;
    const Resolved_style resolved = resolved_style_of(reader, now);
    const rhino_style& style = resolved.row;
    const ON_Xform model = reader.placement().frame.placed(copy);
    const View placed = view_in(view, model);
    const auto sections = sections_of(reader, pipeline, model);
    const ON_3dPoint& at = reader.cache(primitive).anchor;
    const auto place = [&](const Run& run, const ON_2dPoint& origin) {
        const auto along = places_of(reader, label.along);
        const ON_2dVector direction = along.empty() ? ON_2dVector::ZeroVector
                                                    : clipped_line(placed, ON_Line{at, at + along.front()}, std::span{sections})
                                                          .transform([](const ON_Line& ray) static { return ON_2dVector{ray.Direction()}; })
                                                          .value_or(ON_2dVector::ZeroVector);
        const double angle = direction.Length() > ON_ZERO_TOLERANCE ? std::remainder(std::atan2(-direction.y, direction.x), std::numbers::pi) : 0.0;
        auto rows = run.lines | std::views::chunk_by([](const Line& left, const Line& right) static { return equal(left.origin.y, right.origin.y); });
        const auto band = [](const auto& row) static {
            return std::array{row.front().origin.y, std::ranges::max(row | std::views::transform([](const Line& line) static { return line.box.m_max.y; }))};
        };
        const auto [first_base, first_top] = band(rows.front());
        const auto [last_base, last_top] = band(rows.back());
        const std::array heights{run.min.y, run.max.y, first_base, first_top, last_base, last_top};
        const auto flat =
            label.track.count != 0U ? track_of(reader, label.track.first).and_then([&](const Track& track) { return flat_track_of(track, placed, origin, std::span{sections}); }) : std::nullopt;
        const auto option_at = [&](const rhino_label_place& stated) {
            const ON_2dVector shift = (dpi * std::bit_cast<ON_2dVector>(stated.offset)) + alignment_of({run.min.x, run.max.x}, heights, stated);
            return Option{
                .anchor = flat ? flat->anchor_of(run, origin, shift, dpi * std::bit_cast<ON_2dVector>(style.inset), dpi) : anchor_of(run, shifted(origin, angle, shift), angle, style, dpi),
                .cost = stated.cost
            };
        };
        return ranked(reader,
            view,
            model * at,
            {.options = slice(reader.rows().label_places, label.places) | std::views::transform(option_at) | std::ranges::to<std::vector>(),
                .origin = label.leads ? std::optional{origin} : std::nullopt,
                .most = label.most,
                .primitive = primitive,
                .run = copy,
                .priority = label.priority,
                .claim = Claim::label});
    };
    const std::optional<Run>& written = lettered(reader, reader.cache(primitive).text, label.readout, resolved, reader.placement().state, view, label.track.count != 0U);
    return written && shows_panel(resolved) ? screen_at(placed, at, std::span{sections}).and_then([&](const ON_2dPoint& origin) { return place(*written, origin); }) : std::nullopt;
}

auto ticks_of(const Reader& reader, CRhinoDisplayPipeline& pipeline, const View& drawn, const View& view, std::uint32_t primitive) {
    pipeline.PushModelTransform(pipeline.ModelTransform() * reader.placement().frame.sized);
    const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopModelTransform(); }};
    const rhino_ruler& ruler = *as<rhino_ruler>(reader.rows().primitives[primitive]);
    const auto& style = style_of(reader, ruler.label_style);
    const std::vector<Mark>& labels = marks_of(reader, primitive, drawn, pipeline).labels;
    return std::views::zip_transform(
               [&reader, &view, primitive, allowance = std::max(ruler.tick_spacing, style.gap)](std::uint32_t index, const Mark& mark) {
                   return ranked(
                       reader, view, reader.placement().frame.origin, {.anchor = mark.anchor, .root = mark.root, .most = allowance, .primitive = primitive, .run = index, .claim = Claim::tick});
               },
               indices_of(labels),
               labels)
           | std::views::join;
}

auto handles_of(const Reader& reader, const View& view, Clock::time_point now) {
    const bool active = is_active(reader);
    const double radius = active ? 0.5 * resolved_style_of(reader, now).extent * reader.evaluation().dpi : 0.0;
    const ON_2dVector reach{radius, radius};
    const auto points = active ? std::span{reader.rows().facts[reader.part()].points} : std::span<const std::uint32_t>{};
    return points | std::views::transform([&reader, &view, reach](std::uint32_t primitive) {
        const ON_3dPoint local = reader.cache(primitive).anchor;
        return std::views::indices(reader.placement().copies) | std::views::transform([&reader, &view, reach, local, primitive](std::uint32_t copy) {
            const ON_3dPoint point = reader.placement().frame.placed(copy) * local;
            return screen_at(view, point).and_then([&](const ON_2dPoint& at) {
                return ranked(reader, view, point, {.anchor = {.at = at, .box = ON_BoundingBox{at - reach, at + reach}}, .primitive = primitive, .run = copy, .claim = Claim::handle});
            });
        }) | std::views::join;
    }) | std::views::join;
}

auto insets_of(const Reader& reader, const View& view, std::uint32_t primitive, const rhino_inset& inset) -> std::vector<Candidate> {
    const double dpi = reader.evaluation().dpi;
    const double radius = evaluate(reader, inset.radius) * dpi;
    const double limit = evaluate(reader, inset.zoom);
    const auto model = borrowed(inset.source == rhino_inset_source_model ? &inset.data.model : nullptr);
    const auto edge = places_of(reader, model.transform(&rhino_inset_model::edge).value_or(rhino_range{}));
    const double minimum = model.transform([&reader](const rhino_inset_model& held) { return evaluate(reader, held.minimum); }).value_or(0.0);
    const ON_3dPoint center = place_of(reader, inset.center);
    const ON_3dPoint& anchor = reader.cache(primitive).anchor;
    const ON_2dVector half{radius, radius};
    const auto places = slice(reader.rows().label_places, inset.places);
    const auto positioned = [&](std::uint32_t copy) -> std::optional<Candidate> {
        const ON_Xform transform = reader.placement().frame.placed(copy);
        const View placed = view_in(view, transform);
        return screen_at(placed, anchor).and_then([&](const ON_2dPoint& origin) -> std::optional<Candidate> {
            const auto fit = [&] {
                return screen_at(placed, center)
                    .and_then([&](const ON_2dPoint& sample) {
                        return screen_at(placed, edge.front()).transform([&](const ON_2dPoint& end) {
                            const double span = sample.DistanceTo(end);
                            return span > 0.0 ? std::min(limit, radius / (std::numbers::sqrt2 * span)) : limit;
                        });
                    })
                    .value_or(0.0);
            };
            const double zoom = edge.empty() ? limit : fit();
            const auto located = [&] {
                const auto stated = [&](const rhino_label_place& place) {
                    const auto shift = dpi * std::bit_cast<ON_2dVector>(place.offset) + alignment_of({-radius, radius}, {-radius, radius, -radius, radius, -radius, radius}, place);
                    return Option{.anchor = {.at = ON_2dPoint{origin.x + shift.x, origin.y - shift.y}}, .cost = place.cost};
                };
                const rhino_style& style = style_of(reader, reader.row().style);
                auto options = places.empty() ? options_around(reader, view, origin, half, style) : places | std::views::transform(stated) | std::ranges::to<std::vector>();
                const double clearance = style.pickbox_radius * dpi;
                const auto pointer = reader.pointer();
                std::ranges::for_each(options, [&](Option& option) {
                    const ON_2dPoint at = option.anchor.at;
                    option.anchor.box = ON_BoundingBox{at - half, at + half};
                    option.cost += places.empty() && pointer && pointer->DistanceTo(at) <= radius + clearance ? std::numeric_limits<double>::infinity() : 0.0;
                });
                return ranked(reader,
                    view,
                    transform * anchor,
                    {.options = std::move(options), .origin = origin, .zoom = zoom, .primitive = primitive, .run = copy, .priority = std::numeric_limits<std::int32_t>::max(), .claim = Claim::inset});
            };
            return ON_IsValidPositiveNumber(zoom) && (edge.empty() || zoom >= minimum) ? located() : std::nullopt;
        });
    };
    const bool viable = radius >= 1.0 && radius <= 0.5 * std::min(std::abs(view.port.Width()), std::abs(view.port.Height())) && ON_IsValidPositiveNumber(limit);
    return std::views::indices(viable ? reader.placement().copies : 0U) | std::views::transform(positioned) | std::views::join | std::views::as_rvalue | std::ranges::to<std::vector>();
}

// --- [READOUTS]

auto clamped(const ON_Interval& room, double value, double otherwise) -> double { return room[0] <= room[1] ? std::clamp(value, room[0], room[1]) : otherwise; }

auto readout_beside(const Reader& reader, const Run& run, const View& view) -> std::optional<Candidate> {
    const rhino_style& style = style_of(reader, reader.row().readout_style);
    const double dpi = reader.evaluation().dpi;
    const double clearance = style.gap * dpi;
    const ON_BoundingBox plate = plate_of(run, style, dpi);
    const ON_2dVector half{0.5 * plate.Diagonal()};
    const ON_4iRect& port = view.port;
    const ON_BoundingBox drawn = projected_box(reader, view);
    const auto fixed = [](const ON_2dPoint& center) { return std::vector{Option{.anchor = {.at = center}}}; };
    const auto beside_ruler = [&](const Margin& margin) {
        const auto reach = [&plate](const ON_2dVector& direction) { return ON_PlaneEquation::CreateFromPointAndNormal(plate.Center(), direction).MaximumValueAt(plate); };
        const ON_2dVector along{margin.outward.y, -margin.outward.x};
        const ON_Interval room{margin.extent[0] + reach(along), margin.extent[1] - reach(along)};
        return fixed(margin.at + (along * clamped(room, 0.0, margin.extent.Mid())) + (margin.outward * (margin.reach + clearance + reach(margin.outward))));
    };
    const auto beyond_sector = [&](const rhino_sector& sector) {
        const ON_Plane plane = frame_at(reader, sector.origin, sector.xaxis, sector.yaxis);
        const ON_Xform placed = view.device * reader.placement().frame.sized;
        const double middle = std::midpoint(evaluate(reader, sector.from), evaluate(reader, sector.to));
        const double outer = evaluate(reader, sector.outer);
        return screen_point(placed, plane.PointAt(outer * std::cos(middle), outer * std::sin(middle))).and_then([&](const ON_2dPoint& rim) {
            return screen_point(placed, plane.origin).and_then([&](const ON_2dPoint& center) {
                const ON_2dVector outward = (rim - center).UnitVector();
                return outward.IsZero() ? std::nullopt : std::optional{fixed(ON_2dPoint{rim.x + (outward.x * (clearance + half.x)), rim.y + (outward.y * (clearance + half.y))})};
            });
        });
    };
    const auto beside_box = [&] {
        const auto place = [&](const ON_BoundingBox& box) {
            const double right = box.m_max.x + clearance + half.x;
            return fixed(ON_2dPoint{right + half.x <= std::max(port.left, port.right) ? right : box.m_min.x - clearance - half.x, box.Center().y});
        };
        return (drawn.IsValid() ? std::optional{drawn} : screen_point(view.device, reader.placement().frame.origin).transform([](const ON_2dPoint& origin) static {
            return ON_BoundingBox{origin, origin};
        })).transform(place);
    };
    const auto around_grip = [&] -> std::optional<std::vector<Option>> {
        const auto& interaction = reader.list().interaction;
        const bool pointing = interaction.hovered == reader.part() && !interaction.held();
        const bool gripped = drag_of(reader.rows(), reader.part()) || reader.row().input.kind == rhino_input_kind_choose;
        const auto place = [&] {
            return (pointing ? reader.pointer() : std::nullopt).or_else([&] { return screen_point(view.device, reader.placement().frame.origin); }).transform([&](const ON_2dPoint& at) {
                return options_around(reader, view, at, half, style);
            });
        };
        return gripped ? place() : std::nullopt;
    };
    const ON_BoundingBox room = room_of(view, std::max(style.gap, style.pickbox_radius) * dpi);
    const auto within_port = [&](const Option& option) {
        const ON_2dPoint center{
            clamped(ON_Interval{room.m_min.x + half.x, room.m_max.x - half.x}, option.anchor.at.x, option.anchor.at.x),
            clamped(ON_Interval{room.m_min.y + half.y, room.m_max.y - half.y}, option.anchor.at.y, option.anchor.at.y)
        };
        return Option{.anchor = anchor_of(run, shifted(center, 0.0, -ON_2dVector{plate.Center()}), 0.0, style, dpi), .cost = option.cost};
    };
    return (drawn.IsValid() || reader.row().primitives.count == 0U
                ? std::ranges::fold_left(primitives_of<rhino_ruler>(reader) | std::views::transform([&](std::uint32_t ruler) { return margin_of(reader, ruler, view); }) | std::views::join,
                      std::optional<Margin>{},
                      [](const std::optional<Margin>& widest, const Margin& next) { return widest && widest->reach >= next.reach ? widest : std::optional{next}; })
                      .transform(beside_ruler)
                      .or_else([&] {
                          auto sectors = primitives_of<rhino_sector>(reader);
                          return (sectors.empty() ? std::nullopt : as<rhino_sector>(reader.rows().primitives[sectors.front()])).and_then(beyond_sector);
                      })
                      .or_else(around_grip)
                      .or_else(beside_box)
                : std::nullopt)
        .and_then([&](std::vector<Option> options) {
            std::ranges::transform(options, options.begin(), within_port);
            return ranked(
                reader, view, reader.placement().frame.origin, {.options = std::move(options), .priority = std::numeric_limits<decltype(Candidate::priority)>::max(), .claim = Claim::readout});
        });
}

auto readout_of(const Reader& reader, const View& view, Clock::time_point now) -> std::optional<Candidate> {
    const Resolved_style style = readout_style_of(reader, now);
    const rhino_range readout = reader.placement().visible && style.opacity > 0.0 ? reader.row().readout : rhino_range{};
    const std::optional<Run>& written = lettered(reader, reader.evaluation().readouts[reader.part()], readout, style, readout_state_of(reader), view);
    return shows_panel(style) ? written.and_then([&](const Run& run) { return readout_beside(reader, run, view); }) : std::nullopt;
}

// --- [PLACEMENT]

auto collect_covers(const Reader& reader, const View& view, const CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> void {
    const Placement& placement = reader.placement();
    const Resolved_style style = resolved_style_of(reader, now);
    const double weight = style.row.get().cover;
    const bool halo = style.halo_width > 0.0 && painted(style.halo, style.opacity);
    const auto traced = [&](std::uint32_t primitive) {
        Primitive_cache& built = reader.cache(primitive);
        const bool graded = !built.fill && ramp_of(built, style);
        return std::span{built.strokes} | std::views::filter([&, graded](const Stroke& stroke) {
            return halo || (style.width > 0.0 && (painted(stroke.inked ? style.ink : style.stroke, style.opacity) || (!stroke.inked && graded)));
        });
    };
    std::ranges::for_each(std::views::indices(weight > 0.0 ? placement.copies : 0U), [&](std::uint32_t copy) {
        const ON_Xform model = placement.frame.placed(copy);
        const View placed = view_in(view, model);
        const auto sections = sections_of(reader, pipeline, model);
        const auto cover = [&](const ON_Line& line) {
            return clipped_line(placed, line, std::span{sections}).and_then(valid<ON_Line>).transform([weight](const ON_Line& segment) { return Cover{.line = segment, .weight = weight}; });
        };
        std::ranges::for_each(reader.rows().facts[reader.part()].strokes_on(copy) | std::views::transform(traced) | std::views::join,
            [&](Stroke& stroke) { reader.evaluation().covers.append_range(stroke.lines(stroke.curve->Domain()) | std::views::transform(cover) | std::views::join); });
    });
}

auto collect_panels(const List& list, Evaluation& held, const CRhinoDisplayPipeline& pipeline, Clock::time_point at, std::vector<Panel_footprint>& panels) -> void {
    const auto reader_of = [&](std::uint32_t part) { return Reader{list, held, part}; };
    const auto collect = [&](const Reader& reader) {
        const Resolved_style style = resolved_style_of(reader, at);
        const float halo = painted(style.halo, style.opacity) ? pixel_length(style, style.halo_width) : 0.0F;
        const bool inked = halo > 0.0F || painted(style.fill, style.opacity) || (style.width > 0.0 && painted(style.stroke, style.opacity));
        const auto& placement = reader.placement();
        const auto& facts = reader.rows().facts[reader.part()];
        auto corners = style.corners;
        std::ranges::transform(corners, corners.begin(), [&](double corner) { return static_cast<double>(pixel_length(style, corner) + halo); });
        const auto on_copy = [&](std::uint32_t copy) {
            const ON_Xform model = pipeline.ModelTransform() * placement.frame.placed(copy);
            const ON_Xform device = held.view.device * model;
            const auto footprint = [&](std::uint32_t primitive) {
                return as<rhino_path>(reader.rows().primitives[primitive])
                    .and_then([&](const rhino_path& path) { return panel_box_of(path, reader.cache(primitive), style, device); })
                    .transform([&](const ON_BoundingBox& projected) {
                        ON_4fRect drawn = rectangle_of(projected);
                        drawn.InflateRect(halo, halo);
                        const ON_3dPoint low{static_cast<double>(drawn.left), static_cast<double>(drawn.top), 0.0};
                        const ON_3dPoint high{static_cast<double>(drawn.right), static_cast<double>(drawn.bottom), 0.0};
                        const Primitive_cache& built = reader.cache(primitive);
                        ON_Plane plane;
                        const bool flat = !built.strokes.empty() && built.strokes.front().curve->IsPlanar(&plane) && plane.Transform(model);
                        ON_BoundingBox seen = built.bounds;
                        const bool placed = seen.Transform(held.view.projection.camera * model);
                        return Panel_footprint{
                            .box = ON_BoundingBox{low, high},
                            .corners = corners,
                            .list = list.handle,
                            .part = reader.part(),
                            .plane = flat ? std::optional{plane} : std::nullopt,
                            .farthest = placed ? -seen.m_min.z : std::numeric_limits<double>::infinity()
                        };
                    });
            };
            panels.append_range(facts.strokes_on(copy) | std::views::transform(footprint) | std::views::join);
        };
        std::ranges::for_each(std::views::indices(inked ? placement.copies : 0U), on_copy);
    };
    std::ranges::for_each(indices_of(list.rows->parts) | std::views::transform(reader_of) | std::views::filter(is_drawn), collect);
}

auto unlabeled_frame_of(const Evaluation& held, const ON_Xform& model, std::span<const ON_PlaneEquation> sections) -> std::optional<const Frame&> {
    const bool current = held.labels_placed() && held.labeled->model == model && std::ranges::equal(held.labeled->sections, sections);
    return held.frame && !current ? std::optional<const Frame&>{*held.frame} : std::nullopt;
}

auto refresh_candidates(const List& list, Evaluation& held, CRhinoDisplayPipeline& pipeline, const Frame& frame, std::span<const ON_PlaneEquation> sections) -> void {
    const ON_Xform model = pipeline.ModelTransform();
    const View view = view_in(held.view, model);
    auto drawn = indices_of(list.rows->parts) | std::views::transform([&](std::uint32_t part) { return Reader{list, held, part}; }) | std::views::filter(is_drawn);
    const auto append = [&](auto candidates) { held.candidates.append_range(candidates | std::views::as_rvalue); };
    held.remember();
    held.covers.clear();
    std::ranges::for_each(drawn, [&](const Reader& reader) {
        std::ranges::for_each(indices_of(reader.row().primitives), [&](std::uint32_t primitive) {
            list.rows->primitives[primitive].shape.visit(Overloaded{
                [&](const rhino_label& label) {
                    const Part_facts& facts = reader.rows().facts[reader.part()];
                    const auto copies = std::views::indices(reader.placement().copies);
                    append(copies | std::views::filter([&](std::uint32_t copy) { return std::ranges::contains(facts.strokes_on(copy), primitive); }) | std::views::transform([&](std::uint32_t copy) {
                        return label_of(reader, view, primitive, copy, label, frame.at, pipeline);
                    }) | std::views::join);
                },
                [&](const rhino_ruler&) { append(ticks_of(reader, pipeline, held.view, view, primitive)); },
                [&](const rhino_inset& inset) { append(insets_of(reader, view, primitive, inset)); },
                [](const One_of<rhino_geometry_primitive, rhino_place, rhino_sector, rhino_path, rhino_shape, rhino_image, rhino_uuid, rhino_field, rhino_burst, rhino_picture> auto&) static {}
            });
        });
        append(reader.row().readout.count != 0U ? readout_of(reader, view, frame.at) : std::nullopt);
        append(handles_of(reader, view, frame.at));
        collect_covers(reader, view, pipeline, frame.at);
    });
    std::ranges::sort(held.candidates, {}, candidate_key_of);
    held.labeled = Label_key{.refreshes = held.refreshes, .model = model, .sections = sections | std::ranges::to<std::vector>()};
}

}

auto declutter(const Scene& state, List& drawing, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline) -> void {
    const ON_Xform model = pipeline.ModelTransform();
    const auto sections = clip_planes(pipeline);
    std::ranges::for_each(unlabeled_frame_of(evaluation, model, std::span{sections}), [&](const Frame& frame) {
        const auto port = viewport::active_viewport_of(pipeline);
        const auto neighbors =
            state.lists.entries() | std::views::values | std::views::filter([&](const std::shared_ptr<List>& list) { return port && list.get() != &drawing; }) | std::ranges::to<std::vector>();
        const auto reading = [&](const std::shared_ptr<List>& list) { return list->reading(frame.at); };
        const auto readings = neighbors | std::views::transform(reading) | std::ranges::to<std::vector>();
        const auto nested = evaluation.read_level != 0U ? std::span{neighbors} : std::span<const std::shared_ptr<List>>{};
        const auto scratch = nested | std::views::transform(reading) | std::ranges::to<std::vector>();
        const auto shown = [&](const List& list) {
            const auto output = [&] {
                return std::ranges::any_of(list.rows->parts, outputs)
                       && std::ranges::any_of(hosts_of(state, list.handle) | std::views::values, [&](const auto& host) { return host->outputs(pipeline); });
            };
            return !magic_enum::enum_flags_test(list.rows->presence, rhino_presence_flags_hidden) && (evaluation.complete ? output() : hosted(state, list.handle, *port, &Host::shows));
        };
        std::vector<Label_slot> board;
        std::vector<Cover> covers;
        std::vector<Panel_footprint> panels;
        const auto insert = [&](const List& list, Evaluation& held) {
            std::ranges::for_each(unlabeled_frame_of(held, model, std::span{sections}), [&](const Frame& pending) { refresh_candidates(list, held, pipeline, pending, std::span{sections}); });
            board.append_range(held.candidates | std::views::transform([&list](Candidate& candidate) { return Label_slot{.candidate = candidate, .list = list.handle, .rows = *list.rows}; }));
            covers.append_range(held.covers);
            collect_panels(list, held, pipeline, frame.at, panels);
        };
        insert(drawing, evaluation);
        std::ranges::for_each(neighbors | std::views::transform([](const auto& list) static -> List& { return *list; }) | std::views::filter(shown),
            [&](List& list) { std::ranges::for_each(prepare_frame(list, pipeline, frame.at), std::bind_front(insert, std::cref(list))); });
        resolve_candidates(board, covers, panels, evaluation.view);
    });
}

auto draw_labels(const List_snapshot& list, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) -> void {
    const auto together = [](const Candidate& left, const Candidate& right) static { return left.part == right.part && left.primitive == right.primitive; };
    const auto selected = [&, parts = parts_of(list, selection)](std::span<const Candidate> alike) {
        const Reader reader{list, evaluation, alike.front().part};
        return contains(parts, reader.part()) && (!evaluation.complete || outputs(reader.row())) && is_selected(reader, selection);
    };
    const auto drawn = [&](Claim claim) {
        return std::ranges::equal_range(std::span<const Candidate>{evaluation.candidates}, claim, {}, &Candidate::claim) | std::views::chunk_by(together) | std::views::filter(selected);
    };
    const auto visible_candidates = std::views::filter([](const Candidate& candidate) static { return candidate.verdict == Verdict::accepted; });
    std::ranges::for_each(drawn(Claim::tick), [&](std::span<const Candidate> ticks) {
        const Candidate& first = ticks.front();
        const Reader reader{list, evaluation, first.part};
        Marks& marks = reader.cache(first.primitive).marks;
        const Resolved_style style = resolved_style_of(reader, as<rhino_ruler>(reader.rows().primitives[first.primitive])->label_style, reader.placement().state, now);
        std::ranges::for_each(ticks | visible_candidates | std::views::filter([&marks](const Candidate& tick) { return tick.run < marks.labels.size(); }), [&](const Candidate& tick) {
            const Mark& mark = marks.labels[tick.run];
            label(pipeline, *marks.majors->graduations[mark.graduation][mark.major].run, tick.anchor, fade(style, mark.fade), false, reader.rows());
        });
    });
    std::ranges::for_each(drawn(Claim::readout) | std::views::join | visible_candidates, [&](const Candidate& candidate) {
        const Reader reader{list, evaluation, candidate.part};
        const Resolved_style style = readout_style_of(reader, now);
        label(pipeline, *evaluation.readouts[candidate.part]->run, candidate.anchor, style, reader.list().interaction.focused == candidate.part, reader.rows());
    });
}

// --- [DRAWING]

auto label(CRhinoDisplayPipeline& pipeline, Run& run, const Anchor& anchor, const Resolved_style& style, bool focused, std::optional<const Rows&> rows) -> void {
    const ON_4fRect box = rectangle_of(anchor.box);
    draw_panel(pipeline, box, style, rows);
    draw_rounded_rectangle(pipeline, box, focused ? std::optional{style.inner} : std::nullopt, style);
    write(pipeline, run, anchor, style);
}

// --- [CAPTIONS]

auto measured(std::optional<Caption>& held, const Caption_key& caption) -> Run& {
    return current(held, caption, [](const Caption_key& key) {
        return measure(std::array{Word{.text = key.text, .font = key.style->font}}, *key.rows, *key.style, key.measures[0], key.measures[1]);
    }).run;
}

}
