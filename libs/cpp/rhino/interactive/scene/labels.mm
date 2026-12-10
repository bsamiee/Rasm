#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <boost/scope/scope_exit.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "rhino/core/decoding.hpp"
#include "rhino/core/status.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/rulers.hpp"
#include "rhino/interactive/scene/screen.hpp"

namespace rasm::rhino::scene {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto foremost = std::numeric_limits<decltype(Candidate::priority)>::max();

constexpr std::uint32_t no_node = std::numeric_limits<std::uint32_t>::max();

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LABELS]

auto alignment_of(const Run& run, const rasm_rhino_label& label) -> ON_2dVector {
    const double across = [&] {
        switch (ON::TextHorizontalAlignmentFromUnsigned(label.horizontal)) {
        case ON::TextHorizontalAlignment::Left:
        case ON::TextHorizontalAlignment::Auto:
        case ON::TextHorizontalAlignment::Justify:
            return 0.0;
        case ON::TextHorizontalAlignment::Center:
            return -0.5 * (run.min.x + run.max.x);
        case ON::TextHorizontalAlignment::Right:
            return -run.max.x;
        }
        unreachable_enumerator();
    }();
    const double up = [&] {
        switch (ON::TextVerticalAlignmentFromUnsigned(label.vertical)) {
        case ON::TextVerticalAlignment::Top:
            return -run.max.y;
        case ON::TextVerticalAlignment::MiddleOfTop:
        case ON::TextVerticalAlignment::Middle:
        case ON::TextVerticalAlignment::MiddleOfBottom:
            return -0.5 * (run.min.y + run.max.y);
        case ON::TextVerticalAlignment::BottomOfTop:
        case ON::TextVerticalAlignment::Bottom:
            return 0.0;
        case ON::TextVerticalAlignment::BottomOfBoundingBox:
            return -run.min.y;
        }
        unreachable_enumerator();
    }();
    return ON_2dVector{across, up};
}

auto verdict_of(const Anchor& anchor, Verdict verdict) noexcept -> Verdict { return anchor.box.IsValid() ? verdict : Verdict::refused; }

auto label_of(const Reader& reader, std::uint32_t primitive, const rasm_rhino_label& label, const View_canvas& canvas, double depth, Verdict verdict) -> void {
    const rasm_rhino_style& row = style_of(reader, reader.row().style);
    const ON_3dPoint origin = canvas.device * reader.placement().sized * place_of(reader, label.at);
    const double dpi = reader.evaluation().dpi;
    const double angle = label.along.count == coordinates ? [&] {
        const std::span<const rasm_rhino_scalar> scalars = slice(reader.rows().scalars, label.along);
        const ON_3dPoint tip =
            canvas.device * reader.placement().sized * (place_of(reader, label.at) + ON_3dVector{evaluate(reader, scalars[0]), evaluate(reader, scalars[1]), evaluate(reader, scalars[2])});
        const ON_2dVector direction{tip.x - origin.x, tip.y - origin.y};
        return direction.Length() > ON_ZERO_TOLERANCE ? std::remainder(std::atan2(-direction.y, direction.x), std::numbers::pi) : 0.0;
    }()
                                                          : 0.0;
    for (const auto [run, lettered] : std::views::zip(std::views::iota(0U), reader.cache(primitive).runs)) {
        const ON_2dVector aligned = alignment_of(lettered, label);
        const ON_2dPoint at{origin.x + (label.offset.x * dpi) + aligned.x, origin.y - (label.offset.y * dpi) - aligned.y};
        const Anchor anchor = anchor_of(lettered, at, angle, row, dpi);
        reader.evaluation().candidates.push_back(Candidate{
            .anchor = anchor,
            .depth = depth,
            .part = reader.part(),
            .primitive = primitive,
            .run = run,
            .priority = label.priority,
            .claim = Claim::label,
            .verdict = verdict_of(anchor, verdict),
        });
    }
}

auto ruler_of(const Reader& reader, const CRhinoDisplayPipeline& pipeline, const View& view, std::uint32_t primitive, const Look& look, double depth, Verdict verdict) -> void {
    for (const auto [label, mark] : std::views::zip(std::views::iota(0U), marks_of(reader, primitive, look, view, pipeline, {}).labels)) {
        reader.evaluation().candidates.push_back(Candidate{
            .anchor = mark.anchor,
            .depth = depth,
            .part = reader.part(),
            .primitive = primitive,
            .run = label,
            .claim = Claim::tick,
            .verdict = verdict_of(mark.anchor, verdict),
        });
    }
}

auto bisector_of(const Reader& reader, const ON_Xform& device) -> std::optional<ON_Line> {
    const std::span<const Primitive> primitives = slice(reader.rows().primitives, reader.row().primitives);
    const auto sector = std::ranges::find_if(primitives, [](const Primitive& primitive) { return as<rasm_rhino_sector>(primitive).has_value(); });
    if (sector == primitives.end()) {
        return std::nullopt;
    }
    const std::optional<const rasm_rhino_sector&> maybe_sector = as<rasm_rhino_sector>(*sector);
    const rasm_rhino_sector& held = *maybe_sector;
    const ON_Plane plane = frame_at(reader, held.plane, held.origin);
    const double middle = 0.5 * (evaluate(reader, held.from) + evaluate(reader, held.to));
    const double outer = evaluate(reader, held.outer);
    const ON_Xform placed = device * reader.placement().sized;
    const ON_3dPoint center = placed * plane.origin;
    const ON_3dPoint rim = placed * plane.PointAt(outer * std::cos(middle), outer * std::sin(middle));
    return ON_Line{ON_3dPoint{rim.x, rim.y, 0.0}, ON_3dPoint{(2.0 * rim.x) - center.x, (2.0 * rim.y) - center.y, 0.0}};
}

auto in_model(const Reader& reader) noexcept -> bool {
    const Placement& placement = reader.placement();
    return placement.visible && placement.opacity > 0.0 && reader.row().frame_kind != rasm_rhino_frame_kind_screen;
}

auto widest_margin_of(const Reader& reader, const View& view, double radius) -> std::optional<Margin> {
    const std::span<const Primitive> rows = reader.rows().primitives;
    const auto own = indices_of(reader.row().primitives);
    const bool ruled = std::ranges::any_of(own, [&rows](std::uint32_t primitive) { return as<rasm_rhino_ruler>(rows[primitive]).has_value(); });
    const auto point = std::ranges::find_if(own, [&rows](std::uint32_t primitive) { return as<rasm_rhino_place>(rows[primitive]).has_value(); });
    if (!ruled && point == own.end()) {
        return std::nullopt;
    }
    const std::optional<const rasm_rhino_place&> point_place = ruled ? std::nullopt : as<rasm_rhino_place>(rows[*point]);
    const std::optional<ON_3dPoint> handle = point_place ? std::optional{reader.placement().sized * place_of(reader, *point_place)} : std::nullopt;
    return std::ranges::fold_left(std::views::zip(std::views::iota(0U), reader.rows().owners) | std::views::filter([&](const auto& owned) {
                                      const auto [primitive, part] = owned;
                                      return as<rasm_rhino_ruler>(rows[primitive]).has_value() && (!ruled || part == reader.part()) && in_model(reader.at(part));
                                  }),
                                  std::optional<Margin>{},
                                  [&](const std::optional<Margin>& widest, const auto& owned) {
                                      const auto [primitive, part] = owned;
                                      const std::optional<Margin> margin = margin_of(reader.at(part), primitive, view, handle, radius);
                                      return !widest || (margin && margin->reach > widest->reach) ? margin : widest;
                                  });
}

auto readout_candidate(const Reader& reader, const Run& run, const ON_Xform& device, const ON_4iRect& port, const std::optional<Margin>& margin, double depth, Verdict verdict) -> Candidate {
    const rasm_rhino_style& row = style_of(reader, reader.row().readout_style);
    const double dpi = reader.evaluation().dpi;
    const ON_BoundingBox reach = anchor_of(run, ON_2dPoint::Origin, 0.0, row, dpi).box;
    const double clearance = row.gap * dpi;
    const ON_3dVector size = reach.Diagonal();
    const ON_BoundingBox drawn = screen_box_of(reader, device);
    const ON_2dPoint origin{device * reader.placement().origin};
    const ON_BoundingBox box = drawn.IsValid() ? drawn : ON_BoundingBox{origin, origin};
    const ON_2dPoint placed = margin
                                  .transform([&](const Margin& held) {
                                      const auto half = [&reach](const ON_2dVector& direction) { return ON_PlaneEquation::CreateFromPointAndNormal(reach.Center(), direction).MaximumValueAt(reach); };
                                      const ON_2dVector along{held.outward.y, -held.outward.x};
                                      const double low = held.extent[0] + half(along);
                                      const double high = held.extent[1] - half(along);
                                      const double shift = low <= high ? std::clamp(0.0, low, high) : held.extent.Mid();
                                      return held.at + (along * shift) + (held.outward * (held.reach + clearance + half(held.outward)));
                                  })
                                  .or_else([&] {
                                      return bisector_of(reader, device).and_then([&](const ON_Line& ray) {
                                          const ON_3dVector direction = ray.Tangent();
                                          return direction.IsUnitVector()
                                                     ? std::optional{ON_2dPoint{ray.from.x + (direction.x * (clearance + (0.5 * size.x))), ray.from.y + (direction.y * (clearance + (0.5 * size.y)))}}
                                                     : std::nullopt;
                                      });
                                  })
                                  .value_or([&] {
                                      const double left = box.m_max.x + clearance + size.x <= std::max(port.left, port.right) ? box.m_max.x + clearance : box.m_min.x - clearance - size.x;
                                      return ON_2dPoint{left + (0.5 * size.x), box.Center().y};
                                  }());
    const double top = std::min(port.top, port.bottom) + (0.5 * size.y);
    const double bottom = std::max(port.top, port.bottom) - (0.5 * size.y);
    const ON_2dPoint center{placed.x, top <= bottom ? std::clamp(placed.y, top, bottom) : placed.y};
    const Anchor anchor = anchor_of(run, center - ON_2dVector{reach.Center()}, 0.0, row, dpi);
    return {
        .anchor = anchor,
        .depth = depth,
        .part = reader.part(),
        .priority = foremost,
        .claim = Claim::readout,
        .verdict = drawn.IsValid() || reader.row().primitives.count == 0U ? verdict_of(anchor, verdict) : Verdict::refused,
    };
}

auto collect(List& list, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline, const View& view, Clock::time_point now) -> void {
    evaluation.candidates.clear();
    const auto readers = [&] {
        return indices_of(list.rows->parts) | std::views::transform([&list, &evaluation](std::uint32_t part) { return Reader{list, evaluation, part}; }) | std::views::filter(in_model);
    };
    const auto depth_of = [&view](const Reader& reader) { return -(view.camera * reader.placement().origin).z; };
    const auto radius_of = [&evaluation, now](const Reader& reader) { return 0.5 * look_of(reader, now).extent * evaluation.dpi; };
    const auto active = [&list](const Reader& reader) {
        const rasm_rhino_style_state state = reader.placement().state;
        return state == rasm_rhino_style_state_pressed || state == rasm_rhino_style_state_hover || list.interaction.focused == reader.part();
    };
    for (const Reader reader : readers()) {
        const double radius = radius_of(reader);
        const auto handle = [&](std::uint32_t primitive) { return active(reader) && as<rasm_rhino_place>(list.rows->primitives[primitive]).has_value(); };
        for (const std::uint32_t primitive : indices_of(reader.row().primitives) | std::views::filter(handle)) {
            if (const std::optional<const rasm_rhino_place&> point = as<rasm_rhino_place>(list.rows->primitives[primitive])) {
                const ON_3dPoint at = view.device * reader.placement().sized * place_of(reader, *point);
                evaluation.candidates.push_back(Candidate{
                    .anchor = {.at = at, .box = ON_BoundingBox{ON_3dPoint{at.x - radius, at.y - radius, 0.0}, ON_3dPoint{at.x + radius, at.y + radius, 0.0}}},
                    .depth = depth_of(reader),
                    .part = reader.part(),
                    .primitive = primitive,
                    .priority = foremost,
                    .claim = Claim::handle,
                    .verdict = Verdict::accepted,
                });
            }
        }
        add_candidates(reader, pipeline, View_canvas{.prefix = ON_Xform::IdentityTransformation, .device = view.device, .view = view}, look_of(reader, now), depth_of(reader), Verdict::pending);
    }
    for (const Reader reader : readers()) {
        if (const std::optional<Run>& run = evaluation.readouts[reader.part()]) {
            evaluation.candidates.push_back(
                readout_candidate(reader, *run, view.device, view.port, widest_margin_of(reader, view, radius_of(reader)), depth_of(reader), active(reader) ? Verdict::accepted : Verdict::pending));
        }
    }
}

}

// --- [PARTS]

auto screen_box_of(const Reader& reader, const ON_Xform& device) -> ON_BoundingBox {
    const ON_Xform flat = ON_Xform::DiagonalTransformation(1.0, 1.0, 0.0) * device * reader.placement().sized;
    return std::ranges::fold_left(indices_of(reader.row().primitives), ON_BoundingBox::EmptyBoundingBox, [&reader, &flat](ON_BoundingBox box, std::uint32_t primitive) {
        ON_BoundingBox drawn = bounds_of(reader, primitive);
        if (drawn.IsValid() && drawn.Transform(flat)) {
            box.Union(drawn);
        }
        return box;
    });
}

auto add_candidates(const Reader& reader, CRhinoDisplayPipeline& pipeline, const View_canvas& canvas, const Look& look, double depth, Verdict verdict) -> void {
    for (const std::uint32_t primitive : indices_of(reader.row().primitives)) {
        reader.rows().primitives[primitive].shape.visit(Overloaded{
            [&](const rasm_rhino_label& label) { label_of(reader, primitive, label, canvas, depth, verdict); },
            [&](const rasm_rhino_ruler&) {
                pipeline.PushModelTransform(pipeline.ModelTransform() * canvas.prefix * reader.placement().sized);
                const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopModelTransform(); }};
                ruler_of(reader, pipeline, canvas.view, primitive, look, depth, verdict);
            },
            [](const auto&) {},
        });
    }
}

namespace {

constexpr auto cell_key(std::int32_t cx, std::int32_t cy) noexcept -> std::uint64_t { return (std::uint64_t{static_cast<std::uint32_t>(cx)} << 32U) | std::uint64_t{static_cast<std::uint32_t>(cy)}; }

auto bounds_cells(const ON_BoundingBox& box) -> std::optional<std::array<std::int32_t, 4>> {
    constexpr double cell_size = 128.0;
    const std::array raw{std::floor(box.m_min.x / cell_size), std::floor(box.m_max.x / cell_size), std::floor(box.m_min.y / cell_size), std::floor(box.m_max.y / cell_size)};
    if (!box.IsValid() || !std::ranges::all_of(raw, [](double value) { return value >= std::numeric_limits<std::int32_t>::min() && value <= std::numeric_limits<std::int32_t>::max(); })) {
        return std::nullopt;
    }
    const std::array<std::int32_t, 4> cells{static_cast<std::int32_t>(raw[0]), static_cast<std::int32_t>(raw[1]), static_cast<std::int32_t>(raw[2]), static_cast<std::int32_t>(raw[3])};
    const auto nx = static_cast<std::int64_t>(cells[1]) - cells[0] + 1;
    const auto ny = static_cast<std::int64_t>(cells[3]) - cells[2] + 1;
    return nx <= 64 && ny <= 64 && nx * ny <= 64 ? std::optional{cells} : std::nullopt;
}

class Spatial_grid {
public:
    explicit Spatial_grid(Declutter_scratch& scratch [[clang::lifetimebound]])
        : scratch_{scratch} {
        Declutter_scratch& held = scratch_.get();
        held.nodes.clear();
        held.oversized.clear();
        held.heads.clear();
        if (held.checked_epoch.size() < held.board.size()) {
            held.checked_epoch.resize(held.board.size(), 0U);
        }
        for (const std::uint32_t index : std::views::indices(static_cast<std::uint32_t>(held.board.size()))) {
            if (held.board[index].get().verdict == Verdict::accepted) {
                insert(index, held.board[index].get().anchor.box);
            }
        }
    }

    auto resolve(std::uint32_t index) -> void {
        Candidate& candidate = scratch_.get().board[index];
        if (candidate.verdict != Verdict::pending) {
            return;
        }
        const ON_BoundingBox& box = candidate.anchor.box;
        const bool covered = is_covered(box);
        candidate.verdict = covered ? Verdict::refused : Verdict::accepted;
        if (!covered) {
            insert(index, box);
        }
    }

private:
    auto next_checked_epoch() noexcept -> std::uint32_t {
        Declutter_scratch& held = scratch_.get();
        if (held.epoch == std::numeric_limits<std::uint32_t>::max()) {
            std::ranges::fill(held.checked_epoch, 0U);
            held.epoch = 0U;
        }
        return ++held.epoch;
    }

    auto insert_cell(std::uint64_t key, std::uint32_t candidate) -> void {
        Declutter_scratch& held = scratch_.get();
        const auto [entry, _] = held.heads.try_emplace(key, no_node);
        const auto node_index = static_cast<std::uint32_t>(held.nodes.size());
        held.nodes.push_back(Cell_node{.candidate = candidate, .next = entry->second});
        entry->second = node_index;
    }

    auto find_head(std::uint64_t key) const noexcept -> std::uint32_t {
        const Declutter_scratch& held = scratch_.get();
        const auto found = held.heads.find(key);
        return found == held.heads.end() ? no_node : found->second;
    }

    auto insert(std::uint32_t candidate, const ON_BoundingBox& box) -> void {
        if (const auto span = bounds_cells(box); span && scratch_.get().nodes.size() <= no_node - 64U) {
            for (const std::int64_t cx : std::views::iota(std::int64_t{(*span)[0]}, std::int64_t{(*span)[1]} + 1)) {
                for (const std::int64_t cy : std::views::iota(std::int64_t{(*span)[2]}, std::int64_t{(*span)[3]} + 1)) {
                    insert_cell(cell_key(static_cast<std::int32_t>(cx), static_cast<std::int32_t>(cy)), candidate);
                }
            }
        } else if (box.IsValid()) {
            scratch_.get().oversized.push_back(candidate);
        }
    }

    auto cell_overlaps(std::uint64_t key, const ON_BoundingBox& box, std::uint32_t epoch) -> bool {
        Declutter_scratch& held = scratch_.get();
        for (std::uint32_t node = find_head(key); node != no_node; node = held.nodes[node].next) {
            const std::uint32_t candidate = held.nodes[node].candidate;
            if (std::exchange(held.checked_epoch[candidate], epoch) != epoch && !held.board[candidate].get().anchor.box.IsDisjoint(box)) {
                return true;
            }
        }
        return false;
    }

    auto is_covered(const ON_BoundingBox& box) -> bool {
        Declutter_scratch& held = scratch_.get();
        const std::uint32_t epoch = next_checked_epoch();
        if (std::ranges::any_of(held.oversized, [&](std::uint32_t candidate) { return !held.board[candidate].get().anchor.box.IsDisjoint(box); })) {
            return true;
        }
        const std::optional<std::array<std::int32_t, 4>> span = bounds_cells(box);
        return span ? std::ranges::any_of(std::views::iota(std::int64_t{(*span)[0]}, std::int64_t{(*span)[1]} + 1),
                                          [&](std::int64_t cx) {
                                              return std::ranges::any_of(std::views::iota(std::int64_t{(*span)[2]}, std::int64_t{(*span)[3]} + 1), [&](std::int64_t cy) {
                                                  return cell_overlaps(cell_key(static_cast<std::int32_t>(cx), static_cast<std::int32_t>(cy)), box, epoch);
                                              });
                                          })
                    : std::ranges::any_of(held.board, [&](const Candidate& candidate) { return candidate.verdict == Verdict::accepted && !candidate.anchor.box.IsDisjoint(box); });
    }

    std::reference_wrapper<Declutter_scratch> scratch_;
};

}

auto resolve_candidates(Declutter_scratch& scratch) -> std::expected<void, Refusal> {
    return require(scratch.board.size() < no_node, Refusal::out_of_memory).transform([&] {
        const auto count = static_cast<std::uint32_t>(scratch.board.size());
        scratch.order.assign_range(std::views::indices(count));
        std::ranges::sort(scratch.order, {}, [&](std::uint32_t index) {
            const Candidate& candidate = scratch.board[index];
            return std::tuple{-static_cast<std::int64_t>(candidate.priority), candidate.depth, candidate.part, candidate.primitive, candidate.run, index};
        });
        Spatial_grid spatial{scratch};
        for (const std::uint32_t index : scratch.order) {
            spatial.resolve(index);
        }
    });
}

auto declutter(State& state, const List& drawing, CRhinoDisplayPipeline& pipeline, const CRhinoViewport& viewport, const View& view, Clock::time_point now, unsigned int frame)
    -> std::expected<void, Refusal> {
    Declutter_scratch& scratch = state.declutter_scratch;
    scratch.listed.clear();
    scratch.board.clear();
    const boost::scope::scope_exit cleared{[&] noexcept {
        scratch.listed.clear();
        scratch.board.clear();
    }};
    for (const auto entry : state.lists.entries()) {
        List& list = *entry.value.get();
        if (&list == &drawing || hosted(state, list.handle, viewport, &Host::shows)) {
            scratch.listed.emplace_back(list);
        }
    }
    for (List& list : scratch.listed) {
        Evaluation& evaluation = prepare(list, view, now);
        collect(list, evaluation, pipeline, view, now);
        scratch.board.append_range(evaluation.candidates);
    }
    return resolve_candidates(scratch).transform([&] {
        for (List& list : scratch.listed) {
            if (const auto evaluation = list.evaluation(view.serial)) {
                evaluation->frame = frame;
            }
        }
    });
}

namespace {

auto draw_candidate(const List_snapshot& list, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline, const Candidate& candidate, Clock::time_point now) -> void {
    const Reader reader{list, evaluation, candidate.part};
    switch (candidate.claim) {
    case Claim::readout:
        if (const std::optional<Run>& run = evaluation.readouts[candidate.part]) {
            label(pipeline, *run, candidate.anchor, readout_look_of(reader, now), list.interaction.focused == reader.part());
        }
        break;
    case Claim::tick: {
        const Marks& marks = reader.cache(candidate.primitive).marks;
        if (candidate.run >= marks.labels.size()) {
            break;
        }
        const Mark& mark = marks.labels[candidate.run];
        if (mark.run >= marks.runs.size()) {
            break;
        }
        if (const std::optional<const rasm_rhino_ruler&> ruler = as<rasm_rhino_ruler>(list.rows->primitives[candidate.primitive])) {
            const Look look = look_with(reader, ruler->label_style, reader.placement().state, now);
            label(pipeline, marks.runs[mark.run], candidate.anchor, fade(look, mark.fade), false);
        }
        break;
    }
    case Claim::label:
    case Claim::handle:
        break;
    }
}

}

auto draw_labels(const List_snapshot& list, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline, const View& view, const Selection& selection, Clock::time_point now) -> void {
    const auto drawn = [&](const Reader& reader) { return contains(parts_of(list, selection), reader.part()) && is_selected(reader, selection); };
    const auto accepted = [&](const Candidate& candidate) { return candidate.verdict == Verdict::accepted && drawn(Reader{list, evaluation, candidate.part}); };
    for (const Candidate& candidate : evaluation.candidates | std::views::filter(accepted)) {
        draw_candidate(list, evaluation, pipeline, candidate, now);
    }
    const auto screen_readout = [&](const auto& entry) {
        const auto& [index, run] = entry;
        const Reader reader{list, evaluation, index};
        return run && selection.port && reader.row().frame_kind == rasm_rhino_frame_kind_screen && drawn(reader);
    };
    for (const auto [index, run] : std::views::zip(std::views::iota(0U), evaluation.readouts) | std::views::filter(screen_readout)) {
        const Reader reader{list, evaluation, index};
        if (const std::optional<ON_Xform> device = device_of(projection_of(reader, view.port, *selection.port), prefix_of(reader.row(), *selection.port, evaluation.dpi))) {
            label(pipeline,
                  *run,
                  readout_candidate(reader, *run, *device, *selection.port, std::nullopt, 0.0, Verdict::accepted).anchor,
                  readout_look_of(reader, now),
                  list.interaction.focused == reader.part());
        }
    }
}

}
