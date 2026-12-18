#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>
#include <os/log.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/screens.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/identities.h"

namespace rhino::interactive::scene {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Layer {
    Reader reader;
    ON_Xform placed;
    Look look;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto paint_all(std::ranges::input_range auto&& entries, auto paint) -> std::expected<void, values::Rhino_error> {
    return std::ranges::fold_left(entries, std::expected<void, values::Rhino_error>{}, [&](std::expected<void, values::Rhino_error> prior, auto&& entry) {
        const auto drawn = values::pooled_catch(values::outcome_of, [&] { return std::invoke(paint, entry); });
        return prior ? drawn : prior;
    });
}

auto passes_of(bool always_in_front, const rhino_style& row) noexcept -> std::span<const Occlusion> {
    static constexpr auto order = magic_enum::enum_values<Occlusion>();
    const auto from = [](Occlusion first, std::size_t count) static { return std::span<const Occlusion>{order}.subspan(std::to_underlying(first), count); };
    const bool overlay = magic_enum::enum_flags_test(row.flags, rhino_style_flags_overlay);
    const bool visible = magic_enum::enum_flags_test(row.flags, rhino_style_flags_visible);
    const bool xray = magic_enum::enum_flags_test(row.flags, rhino_style_flags_xray);
    const bool front = overlay || (!visible && !xray && (always_in_front || row.occluded_opacity >= 1.0));
    return front ? from(Occlusion::front, 1U) : !visible && row.occluded_opacity > 0.0 ? from(Occlusion::hidden, 2U) : from(Occlusion::tested, 1U);
}

auto with_depth(CRhinoDisplayPipeline& pipeline, Occlusion pass, std::invocable auto drawn) -> decltype(std::invoke(drawn)) {
    const EDepthMode mode = pipeline.DepthMode();
    pipeline.PushDepthTesting(pass == Occlusion::tested);
    pipeline.SetDepthMode(pass == Occlusion::tested ? DM_NEUTRAL : DM_ALWAYS_IN_FRONT);
    const boost::scope::scope_exit popped{[&pipeline, mode] noexcept {
        pipeline.SetDepthMode(mode);
        pipeline.PopDepthTesting();
    }};
    const auto above = [&] {
        const bool clipping = pass == Occlusion::front ? pipeline.EnableClippingPlanes(false) : false;
        pipeline.PushDepthWriting(false);
        const boost::scope::scope_exit restored{[&pipeline, pass, clipping] noexcept {
            pipeline.PopDepthWriting();
            pass == Occlusion::front ? static_cast<void>(pipeline.EnableClippingPlanes(clipping)) : static_cast<void>(0);
        }};
        return std::invoke(drawn);
    };
    return pass == Occlusion::tested ? std::invoke(drawn) : above();
}

auto animated_window(const List& list, const Evaluation& evaluation, const CRhinoDisplayPipeline& pipeline) -> std::optional<CRhinoView&> {
    const Frame& frame = *evaluation.frame;
    const bool continues = !evaluation.complete && (is_animating(list, evaluation, frame.at) || !list.departures.empty());
    return continues ? values::borrowed(pipeline.GetRhinoView()) : std::nullopt;
}

// --- [SERVICES] ------------------------------------------------------------------------

class Drawing final {
public:
    // --- [LIFETIME]

    Drawing(Scene& state [[clang::lifetimebound]],
        Evaluation& evaluation [[clang::lifetimebound]],
        const Frame& frame [[clang::lifetimebound]],
        CRhinoDisplayPipeline& pipeline [[clang::lifetimebound]],
        Occlusion pass)
        : state_{state}, evaluation_{evaluation}, frame_{frame}, pipeline_{pipeline}, pass_{pass} {}

private:
    std::reference_wrapper<Scene> state_;
    std::reference_wrapper<Evaluation> evaluation_;
    std::reference_wrapper<const Frame> frame_;
    std::reference_wrapper<CRhinoDisplayPipeline> pipeline_;
    Occlusion pass_;

public:
    // --- [PARTS]

    auto draw(std::ranges::forward_range auto&& members) -> std::expected<void, values::Rhino_error> {
        const auto draw_on_host = [&] {
            const boost::scope::scope_exit submit{[this] { flush(); }};
            return paint_all(members, [this](const Layer& part) { return draw_part(part); });
        };
        evaluation_.get().points.clear();
        return std::ranges::empty(members) ? std::expected<void, values::Rhino_error>{} : with_depth(pipeline_, pass_, draw_on_host);
    }

private:
    auto flush() -> void { std::ranges::for_each(std::exchange(batch_, std::nullopt), std::bind_front(&Drawing::paint_points, this)); }

    auto draw_part(const Layer& part) -> std::expected<void, values::Rhino_error> {
        const auto& [reader, placed, look] = part;
        const View& view = frame_.get().view;
        const std::uint32_t style = reader.row().style;
        const rhino_style& row = style_of(reader, style);
        const auto obscured = [&] {
            const auto dotted = static_cast<std::uint16_t>(CRhWidgetThickerDottedDrawAttr{}.m_pattern);
            Look occluded = fade(look, row.occluded_opacity);
            occluded.fill = magic_enum::enum_flags_test(row.flags, rhino_style_flags_xray) ? with_opacity(look.fill, 0.0) : look.fill;
            const bool authored = row.occluded_dash.t0 > 0.0 || row.occluded_dash.t1 > 0.0;
            occluded.dash_on = authored ? row.occluded_dash.t0 : std::countl_one(dotted);
            occluded.dash_off = authored ? row.occluded_dash.t1 : std::countr_zero(dotted);
            return std::array{std::optional{Layer{.reader = reader, .placed = placed, .look = occluded}}, std::optional<Layer>{}, std::optional<Layer>{}};
        };
        const auto stacked = [&] {
            const Reader initial = reader.at(Source::initial);
            const auto ghost = [&] { return Layer{.reader = initial, .placed = part_frame_of(initial, view).sized, .look = fade(look, row.ghosted_opacity)}; };
            const auto focus = [&] { return Layer{.reader = reader, .placed = placed, .look = look_with(reader, style, rhino_style_state_focused, frame_.get().at)}; };
            const Interaction& interaction = reader.list().interaction;
            return std::array{
                interaction.held() == reader.part() && row.ghosted_opacity > 0.0 ? std::optional{ghost()} : std::nullopt,
                interaction.focused == reader.part() ? std::optional{focus()} : std::nullopt,
                std::optional{part}
            };
        };
        const auto layers = pass_ == Occlusion::hidden ? obscured() : stacked();
        std::ranges::for_each(layers | std::views::join, [&](const Layer& layer) { draw_primitives(layer, view); });
        return {};
    }

    auto draw_primitives(const Layer& layer, const View& view) -> void {
        const auto& [reader, placed, look] = layer;
        const Part_facts& facts = reader.rows().facts[reader.part()];
        const auto draw_strokes = [&](std::uint32_t copy) {
            const ON_Xform transform = placed * copy_of(reader.placement(), copy);
            CRhinoDisplayPipeline& pipeline = pipeline_;
            pipeline.PushModelTransform(pipeline.ModelTransform() * transform);
            const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopModelTransform(); }};
            const auto visible = [&](std::uint32_t index) {
                return pass_ != Occlusion::hidden
                       || reader.rows().primitives[index].shape.visit(
                           values::Overloaded{[](const values::One_of<rhino_field, rhino_burst, rhino_inset> auto&) static { return false; }, [](const auto&) static { return true; }});
            };
            const auto paint = [&](std::uint32_t primitive) { values::contain([&] { scene::draw(state_.get(), reader, primitive, copy, look, pass_, view, pipeline); }); };
            const auto strokes = facts.strokes_on(copy);
            const auto face_only = [&](std::uint32_t index) {
                return as<rhino_geometry_primitive>(reader.rows().primitives[index])
                    .transform([](const rhino_geometry_primitive& geometry) static { return geometry.display == rhino_geometry_display_faces; })
                    .value_or(false);
            };
            const auto planes = [&] {
                const ON_Xform model = pipeline.ModelTransform();
                const ON_3dVector direction = pipeline.VP().CameraDirection();
                const auto distance = [&](std::uint32_t index) {
                    const ON_3dPoint point = model * reader.cache(index).bounds.Center();
                    const double depth = point.IsValid() ? ON_DotProduct(direction, ON_3dVector{point}) : 0.0;
                    return std::pair{std::isfinite(depth) ? -depth : 0.0, index};
                };
                auto& ordered = evaluation_.get().surface_order;
                ordered.clear();
                ordered.append_range(strokes | std::views::transform(distance));
                std::ranges::sort(ordered);
                std::ranges::for_each(ordered, [&](const auto& entry) { paint(entry.second); });
            };
            const double transparency = with_opacity(look.fill, look.opacity).FractionAlpha();
            strokes.size() > 1U && transparency > 0.0 && transparency < 1.0 && std::ranges::all_of(strokes, face_only)
                ? planes()
                : static_cast<void>(std::ranges::for_each(strokes | std::views::filter(visible), paint));
        };
        const auto copies = std::views::indices(reader.placement().copies);
        const auto pupil = [&] {
            Look center = look;
            center.fill = look.stroke;
            center.extent = 0.4 * look.extent;
            center.halo_width = 0.0;
            return facts.points.empty() || !faces_eye(reader) ? std::nullopt : std::optional{center};
        }();
        const auto gathered = [&](const Look& held) {
            std::ranges::for_each(copies, [&](std::uint32_t copy) {
                const ON_Xform transform = placed * copy_of(reader.placement(), copy);
                std::ranges::for_each(facts.points, [&](std::uint32_t primitive) { gather(held, transform * place_of(reader, *as<rhino_place>(reader.rows().primitives[primitive]))); });
            });
        };
        gathered(look);
        std::ranges::for_each(pupil, gathered);
        std::ranges::for_each(copies | std::views::filter([&facts](std::uint32_t copy) { return !facts.strokes_on(copy).empty(); }), draw_strokes);
    }

    // --- [POINTS]

    auto paint_points(const Look& look) -> void {
        std::vector<ON_3dPoint>& points = evaluation_.get().points;
        scene::draw(pipeline_.get(), std::span<const ON_3dPoint>{points}, look);
        points.clear();
    }

    auto gather(const Look& look, const ON_3dPoint& point) -> void {
        const auto colors = [](const Look& held) static { return std::array{held.fill, held.stroke, held.halo}; };
        const auto sizes = [](const Look& held) static {
            return std::array{held.width, held.halo_width, held.opacity, held.extent, held.inner, held.dpi, static_cast<double>(held.row.get().point_rotation)};
        };
        const auto same = [&](const Look& batched) { return batched.row.get().point_style == look.row.get().point_style && colors(batched) == colors(look) && identical(sizes(batched), sizes(look)); };
        const auto ended = batch_.and_then([&](const Look& batched) { return same(batched) ? std::nullopt : std::optional{batched}; });
        std::ranges::for_each(ended, std::bind_front(&Drawing::paint_points, this));
        batch_ = look;
        evaluation_.get().points.push_back(point);
    }

    std::optional<Look> batch_;
};

auto paint_parts(Scene& state, const List_snapshot& list, Evaluation& evaluation, const Frame& frame, CRhinoDisplayPipeline& pipeline, std::ranges::input_range auto&& readers)
    -> std::expected<void, values::Rhino_error> {
    const bool in_front = pipeline.DepthMode() == DM_ALWAYS_IN_FRONT;
    evaluation.staged.assign_range(readers | std::views::transform([&](const Reader& reader) {
        return Staged{
            .look = look_of(reader, frame.at),
            .placed = reader.placement().frame.sized,
            .passes = passes_of(in_front, style_of(reader, reader.row().style)),
            .part = reader.part(),
            .passive = reader.row().input.kind == rhino_input_kind_passive
        };
    }));
    const auto layer_of = [&](const Staged& staged) { return Layer{.reader = Reader{list, evaluation, staged.part}, .placed = staged.placed, .look = staged.look}; };
    const auto members_of = [&](Occlusion pass) {
        const auto in = [pass](bool passive) { return [pass, passive](const Staged& staged) { return staged.passive == passive && std::ranges::contains(staged.passes, pass); }; };
        return std::views::concat(evaluation.staged | std::views::filter(in(true)), evaluation.staged | std::views::filter(in(false))) | std::views::transform(layer_of);
    };
    return paint_all(magic_enum::enum_values<Occlusion>(), [&](Occlusion pass) { return Drawing{state, evaluation, frame, pipeline, pass}.draw(members_of(pass)); });
}

auto paint_departures(List& list, Scene& state, CRhinoDisplayPipeline& pipeline, const Selection& selection, const Frame& frame) -> std::expected<void, values::Rhino_error> {
    const Selection whole{.inputs = selection.inputs, .depth = selection.depth, .responsive = selection.responsive};
    const auto departing = [&](Departure& departure) {
        const auto drawn = [&](Evaluation& evaluation) {
            return paint_parts(state, departure.snapshot, evaluation, frame, pipeline, departure.parts | std::views::transform([&](std::uint32_t part) {
                return Reader{departure.snapshot, evaluation, part};
            }) | std::views::filter([&whole](const Reader& reader) { return is_selected(reader, whole); }));
        };
        const auto held = std::ranges::find_if(departure.evaluations, [&frame](const Evaluation& evaluation) { return evaluation.viewport == frame.view.serial; });
        return held == departure.evaluations.end() ? std::expected<void, values::Rhino_error>{} : drawn(*held);
    };
    return paint_all(selection.parts ? std::span<Departure>{} : std::span{list.departures}, departing);
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto parts_of(const List_snapshot& list, const Selection& selection) noexcept -> rhino_range {
    return selection.parts.value_or(rhino_range{.first = 0U, .count = static_cast<std::uint32_t>(list.rows->parts.size())});
}

auto is_selected(const Reader& reader, const Selection& selection) -> bool {
    const rhino_part& part = reader.row();
    const Part_facts& facts = reader.rows().facts[reader.part()];
    const Placement& placement = reader.placement();
    const bool taken = !selection.inputs || ((*selection.inputs >> std::to_underlying(part.input.kind)) & 1U) != 0U;
    const bool answered = !selection.responsive || facts.responsive;
    const rhino_style& row = style_of(reader, part.style);
    const bool explicit_depth = (row.flags & (rhino_style_flags_visible | rhino_style_flags_xray | rhino_style_flags_overlay)) != 0U;
    const bool foreground = !facts.field && (explicit_depth ? magic_enum::enum_flags_test(row.flags, rhino_style_flags_overlay) : row.occluded_opacity > 0.0);
    return !magic_enum::enum_flags_test(reader.rows().presence, rhino_presence_flags_hidden) && taken && answered && placement.visible && !reader.list().marked[reader.part()].hidden
           && placement.opacity > 0.0 && (selection.depth == Depth::every || (selection.depth == Depth::front) == foreground);
}

auto draw(List& list, Scene& state, CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    const bool hidden = magic_enum::enum_flags_test(list.rows->presence, rhino_presence_flags_hidden);
    const bool withheld = pipeline.RequiresCompleteDraw() && !magic_enum::enum_flags_test(list.rows->presence, rhino_presence_flags_output);
    const auto prepared = hidden || withheld ? std::nullopt : prepare_frame(list, pipeline, now);
    const auto at = prepared.transform([](const Evaluation& evaluation) static { return evaluation.frame->at; }).value_or(now);
    std::erase_if(list.departures, [at](const Departure& held) { return held.until <= at; });
    return prepared
        .transform([&](Evaluation& evaluation) {
            sight(list, evaluation, pipeline);
            const Frame& frame = *evaluation.frame;
            declutter(state, list, evaluation, pipeline);
            auto selected = indices_of(parts_of(list, selection))
                            | std::views::transform([&](std::uint32_t part) { return Reader{list, evaluation, part}; })
                            | std::views::filter([&selection](const Reader& reader) { return is_selected(reader, selection); });
            const auto departed = evaluation.complete ? std::expected<void, values::Rhino_error>{} : paint_departures(list, state, pipeline, selection, frame);
            const auto painted = paint_parts(state, list, evaluation, frame, pipeline, selected);
            const auto result = departed ? painted : departed;
            with_depth(pipeline, Occlusion::front, [&] { draw_labels(list, evaluation, pipeline, selection, frame.at); });
            std::ranges::for_each(animated_window(list, evaluation, pipeline), [&](CRhinoView& window) {
                const auto requested = values::borrowed(pipeline.GetRhinoVP()).and_then([&](const CRhinoViewport& port) { return redraw_hint(state, list, port); });
                const unsigned int parent = window.RuntimeSerialNumber();
                const unsigned int hint = requested.value_or(CRhinoView::regenerate_display_hint);
                const auto queue = [&] {
                    state.animated = Animation_request{.parent = parent, .frame = frame.serial, .hint = hint};
                    window.Redraw(hint);
                };
                const auto& prior = state.animated;
                (!prior || prior->parent != parent || prior->frame != frame.serial || (prior->hint != hint && hint == CRhinoView::regenerate_display_hint)) ? queue() : static_cast<void>(0);
            });
            return result;
        })
        .value_or(std::expected<void, values::Rhino_error>{});
}

auto List_access::draw(CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) const -> void {
    const auto result = scene::draw(*list, *state, pipeline, selection, now);
    const auto refused = [](values::Rhino_error reason) static { os_log_error(OS_LOG_DEFAULT, "display list draw refused: %u", static_cast<unsigned int>(reason)); };
    const auto refusal = result ? std::nullopt : std::optional{result.error()};
    std::ranges::for_each(refusal, refused);
}

auto draw_list(Scene& state, rhino_handle handle, CRhinoDisplayPipeline& target, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return state.lists.find(handle).and_then([&](const std::shared_ptr<List>& held_list) { return draw(*held_list, state, target, Selection{}, now); });
}

}
