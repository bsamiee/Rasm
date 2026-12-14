#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstdint>
#include <functional>
#include <limits>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <type_traits>
#include <vector>

#include "rhino/core/decoding.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/rulers.hpp"
#include "rhino/interactive/scene/screen.hpp"

namespace rasm::rhino::scene {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PARTS]

template <typename Shape>
auto primitives_of(const Reader& reader) {
    return indices_of(reader.row().primitives) | std::views::filter([&rows = reader.rows().primitives](std::uint32_t primitive) { return as<Shape>(rows[primitive]).has_value(); });
}

template <typename Shape>
auto first_of(const Reader& reader) -> std::optional<const Shape&> {
    auto found = primitives_of<Shape>(reader);
    return found.empty() ? std::nullopt : as<Shape>(reader.rows().primitives[found.front()]);
}

auto in_model(const Reader& reader) noexcept -> bool {
    const Placement& placement = reader.placement();
    return placement.visible && placement.opacity > 0.0 && reader.row().frame_kind != rasm_rhino_frame_kind_screen && !reader.rows().facts[reader.part()].in_cell;
}

auto is_active(const Reader& reader) noexcept -> bool {
    const rasm_rhino_style_state state = reader.placement().state;
    return state == rasm_rhino_style_state_pressed || state == rasm_rhino_style_state_hover || reader.list().interaction.focused == reader.part();
}

// --- [CANDIDATES]

auto ranked(const Reader& reader, const View& view, Candidate candidate) -> std::optional<Candidate> {
    const bool stands = candidate.claim == Claim::handle || !in_model(reader) || (candidate.claim == Claim::readout && is_active(reader));
    candidate.part = reader.part();
    candidate.depth = -(view.camera * reader.placement().origin).z;
    candidate.verdict = stands ? Verdict::accepted : Verdict::pending;
    return candidate.anchor.box.IsValid() && std::isfinite(candidate.depth) ? std::optional{candidate} : std::nullopt;
}

constexpr std::array<std::array<double, 2>, 5> horizontal_shares{{{0.0, 0.0}, {0.5, 0.5}, {0.0, 1.0}, {0.0, 0.0}, {0.0, 0.0}}};

constexpr std::array<std::array<double, 2>, 7> vertical_shares{{{0.0, 1.0}, {0.5, 0.5}, {0.0, 0.0}, {0.5, 0.5}, {0.5, 0.5}, {0.0, 0.0}, {1.0, 0.0}}};

static_assert(horizontal_shares.size() == magic_enum::enum_count<ON::TextHorizontalAlignment>() && vertical_shares.size() == magic_enum::enum_count<ON::TextVerticalAlignment>());

auto alignment_of(const Run& run, const rasm_rhino_label& label) -> ON_2dVector {
    const auto [left, right] = horizontal_shares[label.horizontal];
    const auto [bottom, top] = vertical_shares[label.vertical];
    return ON_2dVector{-((left * run.min.x) + (right * run.max.x)), -((bottom * run.min.y) + (top * run.max.y))};
}

auto add_labels(const Reader& reader, const View_canvas& canvas, std::uint32_t primitive) -> void {
    const auto label = as<rasm_rhino_label>(reader.rows().primitives[primitive]);
    const rasm_rhino_style& style = style_of(reader, reader.row().style);
    const std::vector<Run>& runs = reader.cache(primitive).runs;
    const double dpi = reader.evaluation().dpi;
    const ON_Xform placed = canvas.device * reader.placement().sized;
    const ON_3dPoint at = place_of(reader, label->at);
    const ON_2dPoint origin{placed * at};
    const std::span<const rasm_rhino_scalar> along = slice(reader.rows().scalars, label->along);
    const ON_2dVector direction =
        along.size() == coordinates ? ON_2dPoint{placed * (at + place_of(reader, rasm_rhino_place{.x = along[0], .y = along[1], .z = along[2]}))} - origin : ON_2dVector::ZeroVector;
    const double angle = direction.Length() > ON_ZERO_TOLERANCE ? std::remainder(std::atan2(-direction.y, direction.x), std::numbers::pi) : 0.0;
    reader.evaluation().candidates.append_range(std::views::zip_transform(
                                                    [&](std::uint32_t index, const Run& run) {
                                                        const ON_2dVector shift = (dpi * std::bit_cast<ON_2dVector>(label->offset)) + alignment_of(run, *label);
                                                        return ranked(reader,
                                                            canvas.view,
                                                            {
                                                                .anchor = anchor_of(run, ON_2dPoint{origin.x + shift.x, origin.y - shift.y}, angle, style, dpi),
                                                                .primitive = primitive,
                                                                .run = index,
                                                                .priority = label->priority,
                                                                .claim = Claim::label,
                                                            });
                                                    },
                                                    indices_of(runs),
                                                    runs)
                                                | std::views::join);
}

auto add_ticks(const Reader& reader, CRhinoDisplayPipeline& pipeline, const View_canvas& canvas, std::uint32_t primitive) -> void {
    pipeline.PushModelTransform(pipeline.ModelTransform() * canvas.prefix * reader.placement().sized);
    const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopModelTransform(); }};
    const std::vector<Mark>& labels = marks_of(reader, primitive, canvas.view, pipeline).labels;
    reader.evaluation().candidates.append_range(
        std::views::zip_transform(
            [&](std::uint32_t index, const Mark& mark) { return ranked(reader, canvas.view, {.anchor = mark.anchor, .primitive = primitive, .run = index, .claim = Claim::tick}); },
            indices_of(labels),
            labels)
        | std::views::join);
}

auto grip_radius_of(const Reader& reader, Clock::time_point now) -> double { return 0.5 * look_of(reader, now).extent * reader.evaluation().dpi; }

auto add_handles(const Reader& reader, const View_canvas& canvas, Clock::time_point now) -> void {
    const double radius = grip_radius_of(reader, now);
    const ON_2dVector reach{radius, radius};
    const ON_Xform placed = canvas.device * reader.placement().sized;
    reader.evaluation().candidates.append_range(primitives_of<rasm_rhino_place>(reader) | std::views::transform([&](std::uint32_t primitive) {
        const ON_2dPoint at{placed * place_of(reader, *as<rasm_rhino_place>(reader.rows().primitives[primitive]))};
        return ranked(reader, canvas.view, {.anchor = {.at = at, .box = ON_BoundingBox{at - reach, at + reach}}, .primitive = primitive, .claim = Claim::handle});
    }) | std::views::join);
}

// --- [READOUTS]

auto clamped(const ON_Interval& room, double value, double otherwise) -> double { return room[0] <= room[1] ? std::clamp(value, room[0], room[1]) : otherwise; }

auto widest_margin_of(const Reader& reader, const View& view, Clock::time_point now) -> std::optional<Margin> {
    const Rows& rows = reader.rows();
    const bool ruled = first_of<rasm_rhino_ruler>(reader).has_value();
    const std::optional<Grip> grip = (ruled || rows.rulers.empty() || !in_model(reader) ? std::nullopt : first_of<rasm_rhino_place>(reader)).transform([&](const rasm_rhino_place& point) {
        return Grip{.point = reader.placement().sized * place_of(reader, point), .radius = grip_radius_of(reader, now)};
    });
    auto margins = rows.rulers
                   | std::views::filter([&](std::uint32_t ruler) { return (ruled ? rows.owners[ruler] == reader.part() : grip.has_value()) && in_model(reader.at(rows.owners[ruler])); })
                   | std::views::transform([&](std::uint32_t ruler) { return margin_of(reader.at(rows.owners[ruler]), ruler, view, grip); })
                   | std::views::join;
    return std::ranges::fold_left(
        margins, std::optional<Margin>{}, [](const std::optional<Margin>& widest, const Margin& next) { return widest && widest->reach >= next.reach ? widest : std::optional{next}; });
}

auto readout_of(const Reader& reader, const Run& run, const View_canvas& canvas, const ON_4iRect& port, Clock::time_point now) -> std::optional<Candidate> {
    const rasm_rhino_style& style = style_of(reader, reader.row().readout_style);
    const double dpi = reader.evaluation().dpi;
    const double clearance = style.gap * dpi;
    const ON_BoundingBox plate = anchor_of(run, ON_2dPoint::Origin, 0.0, style, dpi).box;
    const ON_2dVector half{0.5 * plate.Diagonal()};
    const ON_BoundingBox drawn = screen_box_of(reader, canvas.device);
    const auto beside_ruler = [&](const Margin& margin) {
        const auto reach = [&plate](const ON_2dVector& direction) { return ON_PlaneEquation::CreateFromPointAndNormal(plate.Center(), direction).MaximumValueAt(plate); };
        const ON_2dVector along{margin.outward.y, -margin.outward.x};
        const ON_Interval room{margin.extent[0] + reach(along), margin.extent[1] - reach(along)};
        return margin.at + (along * clamped(room, 0.0, margin.extent.Mid())) + (margin.outward * (margin.reach + clearance + reach(margin.outward)));
    };
    const auto beyond_sector = [&](const rasm_rhino_sector& sector) {
        const ON_Plane plane = frame_at(reader, sector.plane, sector.origin);
        const ON_Xform placed = canvas.device * reader.placement().sized;
        const double middle = 0.5 * (evaluate(reader, sector.from) + evaluate(reader, sector.to));
        const double outer = evaluate(reader, sector.outer);
        const ON_2dPoint rim{placed * plane.PointAt(outer * std::cos(middle), outer * std::sin(middle))};
        const ON_2dVector outward = (rim - ON_2dPoint{placed * plane.origin}).UnitVector();
        return outward.IsZero() ? std::nullopt : std::optional{ON_2dPoint{rim.x + (outward.x * (clearance + half.x)), rim.y + (outward.y * (clearance + half.y))}};
    };
    const auto beside_box = [&] {
        const ON_2dPoint origin{canvas.device * reader.placement().origin};
        const ON_BoundingBox box = drawn.IsValid() ? drawn : ON_BoundingBox{origin, origin};
        const double right = box.m_max.x + clearance + half.x;
        return std::optional{ON_2dPoint{right + half.x <= std::max(port.left, port.right) ? right : box.m_min.x - clearance - half.x, box.Center().y}};
    };
    return (drawn.IsValid() || reader.row().primitives.count == 0U
                ? widest_margin_of(reader, canvas.view, now).transform(beside_ruler).or_else([&] { return first_of<rasm_rhino_sector>(reader).and_then(beyond_sector); }).or_else(beside_box)
                : std::nullopt)
        .and_then([&](const ON_2dPoint& placed) {
            const ON_Interval room{std::min(port.top, port.bottom) + half.y, std::max(port.top, port.bottom) - half.y};
            const ON_2dPoint center{placed.x, clamped(room, placed.y, placed.y)};
            return ranked(reader,
                canvas.view,
                {
                    .anchor = anchor_of(run, center - ON_2dVector{plate.Center()}, 0.0, style, dpi),
                    .priority = std::numeric_limits<decltype(Candidate::priority)>::max(),
                    .claim = Claim::readout,
                });
        });
}

auto collect(std::ranges::forward_range auto readers, CRhinoDisplayPipeline& pipeline, const View_canvas& canvas, const ON_4iRect& port, Clock::time_point now) -> void {
    const auto every = [&readers]<typename Shape>(std::type_identity<Shape>, const auto& add) {
        std::ranges::for_each(readers, [&add](const Reader& reader) { std::ranges::for_each(primitives_of<Shape>(reader), [&](std::uint32_t primitive) { add(reader, primitive); }); });
    };
    every(std::type_identity<rasm_rhino_label>{}, [&](const Reader& reader, std::uint32_t primitive) { add_labels(reader, canvas, primitive); });
    every(std::type_identity<rasm_rhino_ruler>{}, [&](const Reader& reader, std::uint32_t primitive) { add_ticks(reader, pipeline, canvas, primitive); });
    std::ranges::for_each(readers, [&](const Reader& reader) {
        reader.evaluation().candidates.append_range(reader.evaluation().readouts[reader.part()].and_then([&](const Run& run) { return readout_of(reader, run, canvas, port, now); }));
    });
    std::ranges::for_each(readers | std::views::filter(is_active), [&](const Reader& reader) { add_handles(reader, canvas, now); });
}

auto unlabeled_frame_of(const Evaluation& held) noexcept -> std::optional<const Frame&> {
    return held.frame && (held.labeled_frame != held.frame->serial || held.labeled_revision != held.revision) ? std::optional<const Frame&>{*held.frame} : std::nullopt;
}

auto refresh_candidates(const List& list, Evaluation& held, CRhinoDisplayPipeline& pipeline, const Frame& frame) -> void {
    const View_canvas canvas{.prefix = ON_Xform::IdentityTransformation, .device = frame.view.device, .view = frame.view};
    const auto readers = indices_of(list.rows->parts) | std::views::transform([&](std::uint32_t part) { return Reader{list, held, part}; });
    held.candidates.clear();
    collect(readers | std::views::filter(in_model), pipeline, canvas, frame.view.port, frame.at);
    held.labeled_frame = frame.serial;
    held.labeled_revision = held.revision;
}

}

// --- [BOUNDS]

auto screen_box_of(const Reader& reader, const ON_Xform& device) -> ON_BoundingBox {
    const Placement& placement = reader.placement();
    const std::vector<ON_Xform> copies =
        std::views::indices(placement.copies)
        | std::views::transform([&, flat = ON_Xform::DiagonalTransformation(1.0, 1.0, 0.0) * device * placement.sized](std::uint32_t copy) { return flat * copy_of(placement, copy); })
        | std::ranges::to<std::vector>();
    return std::ranges::fold_left(indices_of(reader.row().primitives), ON_BoundingBox::EmptyBoundingBox, [&](const ON_BoundingBox& box, std::uint32_t primitive) {
        const Primitive& row = reader.rows().primitives[primitive];
        const auto image = as<rasm_rhino_image>(row);
        const bool single = as<rasm_rhino_label>(row) || as<rasm_rhino_ruler>(row);
        const ON_BoundingBox local = image ? ON_BoundingBox::EmptyBoundingBox : bounds_of(reader, primitive);
        return std::ranges::fold_left(copies | std::views::take(single ? 1 : copies.size()), box, [&](ON_BoundingBox joined, const ON_Xform& transform) {
            ON_BoundingBox drawn = local;
            joined.Union(image ? image_box_of(reader, *image, transform) : drawn.IsValid() && drawn.Transform(transform) ? drawn : ON_BoundingBox::EmptyBoundingBox);
            return joined;
        });
    });
}

// --- [PLACEMENT]

auto add_candidates(const Reader& reader, CRhinoDisplayPipeline& pipeline, const View_canvas& canvas, const ON_4iRect& port, Clock::time_point now) -> void {
    std::erase_if(reader.evaluation().candidates, [part = reader.part()](const Candidate& candidate) { return candidate.part == part; });
    collect(std::views::single(reader), pipeline, canvas, port, now);
    std::ranges::stable_sort(reader.evaluation().candidates, {}, claim_of);
}

auto resolve_candidates(std::span<std::reference_wrapper<Candidate>> board) -> void {
    ON_RTree taken;
    const auto clear = [&taken](const ON_BoundingBox& box) {
        bool met = false;
        taken.Search2d(
            box.m_min,
            box.m_max,
            [](void* context, ON__INT_PTR) {
                *static_cast<bool*>(context) = true;
                return false;
            },
            &met);
        return !met;
    };
    const auto takes = [&taken, &clear](const Candidate& candidate) {
        const ON_BoundingBox& box = candidate.anchor.box;
        return candidate.verdict != Verdict::refused && (candidate.verdict == Verdict::accepted || clear(box)) && taken.Insert2d(box.m_min, box.m_max, 0);
    };
    std::ranges::stable_sort(board, {}, [](const Candidate& candidate) {
        return std::tuple{candidate.verdict != Verdict::accepted, -std::int64_t{candidate.priority}, candidate.depth, candidate.part, candidate.primitive, candidate.run};
    });
    std::ranges::for_each(board, [&takes](Candidate& candidate) { candidate.verdict = takes(candidate) ? Verdict::accepted : Verdict::refused; });
}

auto declutter(const State& state, List& drawing, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline) -> void {
    std::ranges::for_each(unlabeled_frame_of(evaluation).and_then([&pipeline](const Frame&) { return borrowed(pipeline.GetRhinoVP()); }), [&](const CRhinoViewport& view) {
        const auto shown = [&](const List& list) {
            return &list != &drawing && !magic_enum::enum_flags_test(list.rows->presence, rasm_rhino_presence_flags_hidden) && hosted(state, list.handle, view, &Host::shows);
        };
        std::vector<std::reference_wrapper<Candidate>> board;
        const auto insert = [&](const List& list, Evaluation& held) {
            std::ranges::for_each(unlabeled_frame_of(held), [&](const Frame& frame) { refresh_candidates(list, held, pipeline, frame); });
            board.append_range(held.candidates | std::views::filter([&](const Candidate& candidate) { return in_model(Reader{list, held, candidate.part}); }));
        };
        auto neighbors = state.lists.entries() | std::views::transform([](const auto entry) -> List& { return *entry.value.get(); }) | std::views::filter(shown);
        const auto at = evaluation.frame->at;
        insert(drawing, evaluation);
        std::ranges::for_each(neighbors, [&](List& list) { std::ranges::for_each(prepare_frame(list, pipeline, {}, at), std::bind_front(insert, std::cref(list))); });
        resolve_candidates(board);
    });
}

auto draw_labels(const List_snapshot& list, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) -> void {
    const auto drawn = [&, parts = parts_of(list, selection)](Claim claim) {
        return std::views::filter([&, parts, claim](const Candidate& candidate) {
            return candidate.claim == claim && candidate.verdict == Verdict::accepted && contains(parts, candidate.part) && is_selected(Reader{list, evaluation, candidate.part}, selection);
        });
    };
    const auto together = [](const Candidate& left, const Candidate& right) static { return left.part == right.part && left.primitive == right.primitive; };
    std::ranges::for_each(evaluation.candidates | drawn(Claim::tick) | std::views::chunk_by(together), [&](auto ticks) {
        const Candidate& first = ticks.front();
        const Reader reader{list, evaluation, first.part};
        const Marks& marks = reader.cache(first.primitive).marks;
        const Look look = look_with(reader, as<rasm_rhino_ruler>(reader.rows().primitives[first.primitive])->label_style, reader.placement().state, now);
        std::ranges::for_each(ticks | std::views::filter([&marks](const Candidate& tick) { return tick.run < marks.labels.size(); }), [&](const Candidate& tick) {
            const Mark& mark = marks.labels[tick.run];
            label(pipeline, marks.runs[mark.run], tick.anchor, fade(look, mark.fade), false);
        });
    });
    std::ranges::for_each(evaluation.candidates | drawn(Claim::readout), [&](const Candidate& candidate) {
        std::ranges::for_each(evaluation.readouts[candidate.part],
            [&](const Run& run) { label(pipeline, run, candidate.anchor, readout_look_of(Reader{list, evaluation, candidate.part}, now), list.interaction.focused == candidate.part); });
    });
}

}
