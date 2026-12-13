#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <boost/scope/scope_exit.hpp>

#include <algorithm>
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
#include <variant>
#include <vector>

#include "rhino/core/status.hpp"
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

auto stands(const Reader& reader, Claim claim) noexcept -> bool {
    switch (claim) {
    case Claim::label:
    case Claim::tick:
        return !in_model(reader);
    case Claim::readout:
        return !in_model(reader) || is_active(reader);
    case Claim::handle:
        return true;
    }
    unreachable_enumerator();
}

auto ranked(const Reader& reader, const View& view, Candidate candidate) -> Candidate {
    candidate.part = reader.part();
    candidate.depth = -(view.camera * reader.placement().origin).z;
    candidate.verdict = !candidate.anchor.box.IsValid() ? Verdict::refused : stands(reader, candidate.claim) ? Verdict::accepted : Verdict::pending;
    return candidate;
}

auto alignment_of(const Run& run, const rasm_rhino_label& label) -> ON_2dVector {
    const ON_2dPoint middle = (run.min + run.max) * 0.5;
    const auto across = [&] {
        switch (ON::TextHorizontalAlignmentFromUnsigned(label.horizontal)) {
        case ON::TextHorizontalAlignment::Left:
        case ON::TextHorizontalAlignment::Auto:
        case ON::TextHorizontalAlignment::Justify:
            return 0.0;
        case ON::TextHorizontalAlignment::Center:
            return -middle.x;
        case ON::TextHorizontalAlignment::Right:
            return -run.max.x;
        }
        unreachable_enumerator();
    };
    const auto up = [&] {
        switch (ON::TextVerticalAlignmentFromUnsigned(label.vertical)) {
        case ON::TextVerticalAlignment::Top:
            return -run.max.y;
        case ON::TextVerticalAlignment::MiddleOfTop:
        case ON::TextVerticalAlignment::Middle:
        case ON::TextVerticalAlignment::MiddleOfBottom:
            return -middle.y;
        case ON::TextVerticalAlignment::BottomOfTop:
        case ON::TextVerticalAlignment::Bottom:
            return 0.0;
        case ON::TextVerticalAlignment::BottomOfBoundingBox:
            return -run.min.y;
        }
        unreachable_enumerator();
    };
    return ON_2dVector{across(), up()};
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
        runs));
}

auto add_ticks(const Reader& reader, CRhinoDisplayPipeline& pipeline, const View_canvas& canvas, std::uint32_t primitive) -> void {
    pipeline.PushModelTransform(pipeline.ModelTransform() * canvas.prefix * reader.placement().sized);
    const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopModelTransform(); }};
    const std::vector<Mark>& labels = marks_of(reader, primitive, canvas.view, pipeline).labels;
    reader.evaluation().candidates.append_range(std::views::zip_transform(
        [&](std::uint32_t index, const Mark& mark) { return ranked(reader, canvas.view, {.anchor = mark.anchor, .primitive = primitive, .run = index, .claim = Claim::tick}); },
        indices_of(labels),
        labels));
}

auto add_handles(const Reader& reader, const View_canvas& canvas, Clock::time_point now) -> void {
    const double radius = 0.5 * look_of(reader, now).extent * reader.evaluation().dpi;
    const ON_2dVector reach{radius, radius};
    const ON_Xform placed = canvas.device * reader.placement().sized;
    reader.evaluation().candidates.append_range(primitives_of<rasm_rhino_place>(reader) | std::views::transform([&](std::uint32_t primitive) {
        const ON_2dPoint at{placed * place_of(reader, *as<rasm_rhino_place>(reader.rows().primitives[primitive]))};
        return ranked(reader, canvas.view, {.anchor = {.at = at, .box = ON_BoundingBox{at - reach, at + reach}}, .primitive = primitive, .claim = Claim::handle});
    }));
}

// --- [READOUTS]

auto clamped(const ON_Interval& room, double value, double otherwise) -> double { return room[0] <= room[1] ? std::clamp(value, room[0], room[1]) : otherwise; }

auto widest_margin_of(const Reader& reader, const View& view, double radius) -> std::optional<Margin> {
    const std::vector<std::uint32_t>& owners = reader.rows().owners;
    const bool ruled = first_of<rasm_rhino_ruler>(reader).has_value();
    const std::optional<ON_3dPoint> handle = (ruled || !in_model(reader) ? std::nullopt : first_of<rasm_rhino_place>(reader)).transform([&reader](const rasm_rhino_place& point) {
        return reader.placement().sized * place_of(reader, point);
    });
    auto margins = reader.rows().rulers
                   | std::views::filter([&](std::uint32_t ruler) { return (ruled ? owners[ruler] == reader.part() : handle.has_value()) && in_model(reader.at(owners[ruler])); })
                   | std::views::transform([&](std::uint32_t ruler) { return margin_of(reader.at(owners[ruler]), ruler, view, handle, radius); })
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
    return (drawn.IsValid() || reader.row().primitives.count == 0U ? widest_margin_of(reader, canvas.view, 0.5 * look_of(reader, now).extent * dpi)
                                                                         .transform(beside_ruler)
                                                                         .or_else([&] { return first_of<rasm_rhino_sector>(reader).and_then(beyond_sector); })
                                                                         .or_else(beside_box)
                                                                   : std::nullopt)
        .transform([&](const ON_2dPoint& placed) {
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
    std::ranges::for_each(
        readers, [&](const Reader& reader) { std::ranges::for_each(primitives_of<rasm_rhino_ruler>(reader), [&](std::uint32_t primitive) { add_ticks(reader, pipeline, canvas, primitive); }); });
    std::ranges::for_each(readers, [&](const Reader& reader) {
        std::ranges::for_each(primitives_of<rasm_rhino_label>(reader), [&](std::uint32_t primitive) { add_labels(reader, canvas, primitive); });
        reader.evaluation().candidates.append_range(reader.evaluation().readouts[reader.part()].and_then([&](const Run& run) { return readout_of(reader, run, canvas, port, now); }));
    });
    std::ranges::for_each(readers | std::views::filter(is_active), [&](const Reader& reader) { add_handles(reader, canvas, now); });
}

// --- [LETTERING]

struct Lettering {
    std::reference_wrapper<const Run> run;
    Look look;
    bool focused;
};

auto lettering_of(const Reader& reader, const Candidate& candidate, Clock::time_point now) -> std::optional<Lettering> {
    switch (candidate.claim) {
    case Claim::readout:
        return reader.evaluation().readouts[candidate.part].transform(
            [&](const Run& run) { return Lettering{.run = run, .look = readout_look_of(reader, now), .focused = reader.list().interaction.focused == reader.part()}; });
    case Claim::tick: {
        const Marks& marks = reader.cache(candidate.primitive).marks;
        return (candidate.run < marks.labels.size() ? as<rasm_rhino_ruler>(reader.rows().primitives[candidate.primitive]) : std::nullopt).transform([&](const rasm_rhino_ruler& ruler) {
            const Mark& mark = marks.labels[candidate.run];
            return Lettering{.run = marks.runs[mark.run], .look = fade(look_with(reader, ruler.label_style, reader.placement().state, now), mark.fade), .focused = false};
        });
    }
    case Claim::label:
    case Claim::handle:
        return std::nullopt;
    }
    unreachable_enumerator();
}

auto refresh_candidates(const List& list, Evaluation& held, CRhinoDisplayPipeline& pipeline, unsigned int serial) -> void {
    const bool settled = held.labeled_frame == serial && held.labeled_revision == held.revision;
    const auto pending = held.frame && !settled ? std::optional<const Frame&>{*held.frame} : std::nullopt;
    std::ranges::for_each(pending, [&](const Frame& frame) {
        const View_canvas canvas{.prefix = ON_Xform::IdentityTransformation, .device = frame.view.device, .view = frame.view};
        held.candidates.clear();
        const auto readers = indices_of(list.rows->parts) | std::views::transform([&](std::uint32_t part) { return Reader{list, held, part}; });
        collect(readers | std::views::filter(in_model), pipeline, canvas, frame.view.port, frame.at);
        held.labeled_frame = serial;
        held.labeled_revision = held.revision;
    });
}

}

// --- [BOUNDS]

auto screen_box_of(const Reader& reader, const ON_Xform& device) -> ON_BoundingBox {
    const Placement& placement = reader.placement();
    const ON_Xform flat = ON_Xform::DiagonalTransformation(1.0, 1.0, 0.0) * device * placement.sized;
    return std::ranges::fold_left(indices_of(reader.row().primitives), ON_BoundingBox::EmptyBoundingBox, [&](ON_BoundingBox box, std::uint32_t primitive) {
        const Primitive& row = reader.rows().primitives[primitive];
        const auto image = as<rasm_rhino_image>(row);
        const ON_BoundingBox local = image ? ON_BoundingBox::EmptyBoundingBox : bounds_of(reader, primitive);
        const std::uint32_t copies = as<rasm_rhino_label>(row) || as<rasm_rhino_ruler>(row) ? std::min(placement.copies, 1U) : placement.copies;
        return std::ranges::fold_left(std::views::indices(copies), box, [&](ON_BoundingBox joined, std::uint32_t copy) {
            const ON_Xform transform = flat * copy_of(placement, copy);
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
        switch (candidate.verdict) {
        case Verdict::accepted:
            return taken.Insert2d(box.m_min, box.m_max, 0);
        case Verdict::pending:
            return clear(box) && taken.Insert2d(box.m_min, box.m_max, 0);
        case Verdict::refused:
            return false;
        }
        unreachable_enumerator();
    };
    std::ranges::stable_sort(board, {}, [](const Candidate& candidate) {
        return std::tuple{candidate.verdict != Verdict::accepted, -std::int64_t{candidate.priority}, candidate.depth, candidate.part, candidate.primitive, candidate.run};
    });
    std::ranges::for_each(board, [&takes](Candidate& candidate) { candidate.verdict = takes(candidate) ? Verdict::accepted : Verdict::refused; });
}

auto declutter(const State& state, List& drawing, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline) -> void {
    const auto viewport = borrowed(pipeline.GetRhinoVP());
    const bool stale = evaluation.frame && (evaluation.labeled_frame != evaluation.frame->serial || evaluation.labeled_revision != evaluation.revision);
    const auto pending = stale ? viewport : std::nullopt;
    std::ranges::for_each(pending, [&](const CRhinoViewport& view) {
        const unsigned int serial = evaluation.frame->serial;
        const auto at = evaluation.frame->at;
        const auto shown = [&](const List& list) {
            return &list != &drawing && !magic_enum::enum_flags_test(list.rows->presence, rasm_rhino_presence_flags_hidden) && hosted(state, list.handle, view, &Host::shows);
        };
        std::vector<std::reference_wrapper<Candidate>> board;
        const auto insert = [&](const List& list, Evaluation& held) {
            refresh_candidates(list, held, pipeline, serial);
            board.append_range(held.candidates | std::views::filter([&](const Candidate& candidate) { return in_model(Reader{list, held, candidate.part}); }));
        };
        auto neighbors = state.lists.entries() | std::views::transform([](const auto entry) -> List& { return *entry.value.get(); }) | std::views::filter(shown);
        insert(drawing, evaluation);
        std::ranges::for_each(neighbors, [&](List& list) { std::ranges::for_each(prepare_frame(list, pipeline, {}, at), std::bind_front(insert, std::cref(list))); });
        resolve_candidates(board);
    });
}

auto draw_labels(const List_snapshot& list, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) -> void {
    const auto drawn = [&](const Candidate& candidate) {
        return candidate.verdict == Verdict::accepted && contains(parts_of(list, selection), candidate.part) && is_selected(Reader{list, evaluation, candidate.part}, selection);
    };
    std::ranges::for_each(evaluation.candidates | std::views::filter(drawn), [&](const Candidate& candidate) {
        std::ranges::for_each(lettering_of(Reader{list, evaluation, candidate.part}, candidate, now), [&](const auto& lettering) {
            const auto& [run, look, focused] = lettering;
            label(pipeline, run, candidate.anchor, look, focused);
        });
    });
}

}
