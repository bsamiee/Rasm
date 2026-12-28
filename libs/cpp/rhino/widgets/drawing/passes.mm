#include "passes.hpp"

#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>
#include <os/log.h>

#include <algorithm>
#include <array>
#include <bit>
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

#include "model.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/errors.hpp"
#include "rhino/identities.h"
#include "rhino/viewport/captures.hpp"
#include "rhino/widgets/lists.h"
#include "screens.hpp"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

auto paint_all(std::ranges::input_range auto&& entries, auto paint) -> std::expected<void, values::Rhino_error> {
    return std::ranges::fold_left(entries, values::all(), [&](std::expected<void, values::Rhino_error> prior, auto&& entry) {
        const auto drawn = values::pooled_catch(values::outcome_of, [&] { return std::invoke(paint, entry); });
        return prior ? drawn : prior;
    });
}

auto with_depth(CRhinoDisplayPipeline& pipeline, Occlusion pass, std::invocable auto drawn) -> decltype(std::invoke(drawn)) {
    const EDepthMode mode = pipeline.DepthMode();
    pipeline.PushDepthTesting(pass == Occlusion::tested);
    const boost::scope::scope_exit popped{[&pipeline, mode] noexcept {
        pipeline.SetDepthMode(mode);
        pipeline.PopDepthTesting();
    }};
    pipeline.SetDepthMode(pass == Occlusion::front ? DM_ALWAYS_IN_FRONT : DM_NEUTRAL);
    const auto above = [&] {
        const auto engine = values::borrowed(pass == Occlusion::front ? pipeline.Engine() : nullptr);
        const auto enabled = engine
                                 .transform([split = viewport::drawn_viewport_of(pipeline)](const CRhinoDisplayEngine& target) {
                                     const auto& planes = target.ClippingPlanes();
                                     const auto on = [&](int index) { return planes[index].m_bEnabled && planes[index].m_plane_id != split; };
                                     return std::views::indices(planes.Count()) | std::views::filter(on) | std::ranges::to<std::vector>();
                                 })
                                 .value_or(std::vector<int>{});
        const boost::scope::scope_exit clipped{[&] noexcept { std::ranges::for_each(enabled, [&](int index) { engine->EnableClipPlanes(true, index); }); }};
        std::ranges::for_each(enabled, [&](int index) { engine->EnableClipPlanes(false, index); });
        pipeline.PushDepthWriting(false);
        const boost::scope::scope_exit written{[&pipeline] noexcept { pipeline.PopDepthWriting(); }};
        return std::invoke(drawn);
    };
    return pass == Occlusion::tested ? std::invoke(drawn) : above();
}

struct Drawing {
    std::reference_wrapper<Scene> state;
    std::reference_wrapper<Evaluation> evaluation;
    std::reference_wrapper<const View> view;
    std::reference_wrapper<CRhinoDisplayPipeline> pipeline;
    Occlusion pass;
    Clock::time_point at;
    std::span<const double> hidden_dash;
    std::optional<const List&> live{};
    std::optional<Resolved_style> batch{};

    auto draw(std::ranges::forward_range auto&& members, const List_snapshot& list) -> std::expected<void, values::Rhino_error> {
        const auto draw_on_host = [&] {
            const auto painted = paint_all(members, [&](const Staged& part) { return draw_part(Reader{list, evaluation, part.part}, part.look); });
            const auto points = values::pooled_catch(values::outcome_of, [this] {
                flush();
                return values::all();
            });
            return painted ? points : painted;
        };
        evaluation.get().points.clear();
        return std::ranges::empty(members) ? values::all() : with_depth(pipeline, pass, draw_on_host);
    }

private:
    auto flush() -> void { std::ranges::for_each(std::exchange(batch, std::nullopt), std::bind_front(&Drawing::paint_points, this)); }

    auto draw_part(const Reader& reader, const Resolved_style& look) -> std::expected<void, values::Rhino_error> {
        const std::uint32_t style = reader.row().style;
        const rhino_style& row = style_of(reader, style);
        const auto obscured = [&] {
            Resolved_style occluded = fade(look, row.occluded_opacity);
            occluded.fill = magic_enum::enum_flags_test(row.flags, rhino_style_flags_xray) ? with_opacity(look.fill, 0.0) : look.fill;
            occluded.halo_width = 0.0;
            occluded.dash = Dash{.lengths = reader.rows().dash_of(row.occluded_dash).value_or(hidden_dash)};
            return draw_primitives(reader, occluded);
        };
        const auto stacked = [&] {
            const Interaction& interaction = reader.list().interaction;
            const auto ghost = interaction.held() == reader.part() && row.ghosted_opacity > 0.0 ? std::optional{fade(look, row.ghosted_opacity)} : std::nullopt;
            const auto focused = interaction.focused == reader.part() ? std::optional{look_with(reader, style, rhino_style_state_focused, at)} : std::nullopt;
            const auto departed = ghost.transform([&](const Resolved_style& outline) { return draw_primitives(reader.at(Source::initial), outline); }).value_or(values::all());
            const auto outlined = focused.transform([&](const Resolved_style& ink) { return draw_primitives(reader, ink); }).value_or(values::all());
            const auto painted = draw_primitives(reader, look, live);
            return !departed ? departed : !outlined ? outlined : painted;
        };
        return pass == Occlusion::hidden ? obscured() : stacked();
    }

    auto draw_primitives(const Reader& reader, const Resolved_style& look, std::optional<const List&> patterned = std::nullopt) -> std::expected<void, values::Rhino_error> {
        const Part_facts& facts = reader.rows().facts[reader.part()];
        const Part_frame& frame = reader.source() == Source::initial ? evaluation.get().ghost : reader.placement().frame;
        CRhinoDisplayPipeline& target = pipeline;
        const auto draw_strokes = [&](std::uint32_t copy) {
            flush();
            target.PushModelTransform(target.ModelTransform() * frame.placed(copy));
            const boost::scope::scope_exit popped{[&target] noexcept { target.PopModelTransform(); }};
            const auto visible = [&](std::uint32_t index) { return pass != Occlusion::hidden || !is_shape<rhino_field, rhino_burst, rhino_inset>(reader.rows().primitives[index]); };
            const auto paint = [&](std::uint32_t primitive) {
                const bool submitted = widgets::draw(state, reader, primitive, copy, look, pass, view, target, patterned);
                const bool required = is_shape<rhino_inset>(reader.rows().primitives[primitive]);
                return values::require(submitted || !required, values::Rhino_error::declined);
            };
            const auto strokes = facts.strokes_on(copy);
            const auto face_only = [&](std::uint32_t index) {
                return as<rhino_geometry_primitive>(reader.rows().primitives[index])
                    .transform([](const rhino_geometry_primitive& geometry) static { return geometry.display == rhino_geometry_display_faces; })
                    .value_or(false);
            };
            const auto planes = [&] {
                const ON_Xform camera = view.get().projection.camera * target.ModelTransform();
                const auto distance = [&](std::uint32_t index) {
                    const ON_3dPoint point = camera * reader.cache(index).bounds.Center();
                    return Surface_depth{.distance = point.IsValid() ? point.z : 0.0, .primitive = index};
                };
                auto& ordered = evaluation.get().surface_order;
                ordered.clear();
                ordered.append_range(strokes | std::views::transform(distance));
                std::ranges::sort(ordered);
                return paint_all(ordered | std::views::transform(&Surface_depth::primitive), paint);
            };
            const double transparency = with_opacity(look.fill, look.opacity).FractionAlpha();
            return strokes.size() > 1U && transparency > 0.0 && transparency < 1.0 && std::ranges::all_of(strokes, face_only) ? planes() : paint_all(strokes | std::views::filter(visible), paint);
        };
        const auto copies = std::views::indices(reader.placement().copies);
        const auto pupil = [&] {
            Resolved_style center = look;
            center.fill = look.stroke;
            center.extent = 0.4 * look.extent;
            center.halo_width = 0.0;
            return center;
        };
        const auto gathered = [&](const Resolved_style& held) {
            std::ranges::for_each(copies, [&](std::uint32_t copy) {
                const ON_Xform transform = frame.placed(copy);
                std::ranges::for_each(facts.points, [&](std::uint32_t primitive) { gather(held, transform * reader.cache(primitive).anchor); });
            });
        };
        const auto center = !facts.points.empty() && faces_eye(reader) ? std::optional{pupil()} : std::nullopt;
        const auto laid = paint_all(copies | std::views::filter([&facts](std::uint32_t copy) { return !facts.strokes_on(copy).empty(); }), draw_strokes);
        gathered(look);
        std::ranges::for_each(center, gathered);
        return laid;
    }

    auto paint_points(const Resolved_style& look) const -> void {
        std::vector<ON_3dPoint>& points = evaluation.get().points;
        const boost::scope::scope_exit clear{[&points] noexcept { points.clear(); }};
        widgets::draw(pipeline, std::span<const ON_3dPoint>{points}, look);
    }

    auto gather(const Resolved_style& look, const ON_3dPoint& point) -> void {
        const auto colors = [](const Resolved_style& held) static { return std::array{held.fill, held.stroke, held.halo}; };
        const auto sizes = [](const Resolved_style& held) static {
            return std::array{held.width, held.halo_width, held.opacity, held.extent, held.inner, held.dpi, static_cast<double>(held.row.get().point_rotation)};
        };
        const auto same = [&](const Resolved_style& batched) {
            return batched.row.get().point_style == look.row.get().point_style && colors(batched) == colors(look) && identical(sizes(batched), sizes(look));
        };
        const auto ended = batch.and_then([&](const Resolved_style& batched) { return same(batched) ? std::nullopt : std::optional{batched}; });
        std::ranges::for_each(ended, std::bind_front(&Drawing::paint_points, this));
        batch = look;
        evaluation.get().points.push_back(point);
    }
};

struct Redraw {
    std::reference_wrapper<CRhinoView> window;
    Animation_request request;
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto passes_of(bool always_in_front, const rhino_style& row) noexcept -> std::span<const Occlusion> {
    static constexpr auto order = magic_enum::enum_values<Occlusion>();
    const auto from = [](Occlusion first, std::size_t count) static { return std::span<const Occlusion>{order}.subspan(std::to_underlying(first), count); };
    const bool overlay = magic_enum::enum_flags_test(row.flags, rhino_style_flags_overlay);
    const bool visible = magic_enum::enum_flags_test(row.flags, rhino_style_flags_visible);
    const bool xray = magic_enum::enum_flags_test(row.flags, rhino_style_flags_xray);
    const bool front = overlay || (!visible && !xray && (always_in_front || row.occluded_opacity >= 1.0));
    return front ? from(Occlusion::front, 1U) : !visible && row.occluded_opacity > 0.0 ? from(Occlusion::hidden, 2U) : from(Occlusion::tested, 1U);
}

auto parts_of(const List_snapshot& list, const Selection& selection) noexcept -> rhino_range {
    return selection.parts.value_or(rhino_range{.first = 0U, .count = static_cast<std::uint32_t>(list.rows->parts.size())});
}

auto is_selected(const Reader& reader, const Selection& selection) -> bool {
    const rhino_part& part = reader.row();
    const Part_facts& facts = reader.rows().facts[reader.part()];
    const Placement& placement = reader.placement();
    const bool taken = !selection.inputs || ((*selection.inputs >> std::to_underlying(part.input.kind)) & 1U) != 0U;
    const bool answered = !selection.responsive || facts.responsive;
    const bool culled = std::ranges::binary_search(selection.culled, reader.part());
    const rhino_style& row = style_of(reader, part.style);
    const bool explicit_depth = (row.flags & (rhino_style_flags_visible | rhino_style_flags_xray | rhino_style_flags_overlay)) != 0U;
    const bool foreground = !facts.field && (explicit_depth ? magic_enum::enum_flags_test(row.flags, rhino_style_flags_overlay) : row.occluded_opacity > 0.0);
    return !magic_enum::enum_flags_test(reader.rows().presence, rhino_presence_flags_hidden) && taken && answered && !culled && placement.visible && !reader.list().marked[reader.part()].hidden
           && placement.opacity > 0.0 && (selection.depth == Depth::every || (selection.depth == Depth::front) == foreground);
}

namespace {

auto paint_parts(Scene& state,
    const List_snapshot& list,
    Evaluation& evaluation,
    const View& view,
    Clock::time_point at,
    CRhinoDisplayPipeline& pipeline,
    std::ranges::input_range auto&& parts,
    const Selection& selection,
    std::optional<const List&> live = std::nullopt) -> std::expected<void, values::Rhino_error> {
    const bool in_front = pipeline.DepthMode() == DM_ALWAYS_IN_FRONT;
    const auto reader_of = [&](std::uint32_t part) { return Reader{list, evaluation, part}; };
    const auto selected = [&](const Reader& reader) { return is_selected(reader, selection); };
    evaluation.staged.assign_range(parts | std::views::transform(reader_of) | std::views::filter(selected) | std::views::transform([&](const Reader& reader) {
        return Staged{
            .look = resolved_style_of(reader, at),
            .passes = passes_of(in_front, style_of(reader, reader.row().style)),
            .part = reader.part(),
            .passive = reader.row().input.kind == rhino_input_kind_passive
        };
    }));
    const auto members_of = [&](Occlusion pass) {
        const auto in = [pass](bool passive) { return [pass, passive](const Staged& staged) { return staged.passive == passive && std::ranges::contains(staged.passes, pass); }; };
        return std::views::concat(evaluation.staged | std::views::filter(in(true)), evaluation.staged | std::views::filter(in(false)));
    };
    const auto stipple = static_cast<std::uint16_t>(CRhWidgetThickerDottedDrawAttr{}.m_pattern);
    const std::array hidden_dash{static_cast<double>(std::countl_one(stipple)), static_cast<double>(std::countr_zero(stipple))};
    return paint_all(magic_enum::enum_values<Occlusion>(), [&](Occlusion pass) {
        return Drawing{.state = state, .evaluation = evaluation, .view = view, .pipeline = pipeline, .pass = pass, .at = at, .hidden_dash = hidden_dash, .live = live}.draw(members_of(pass), list);
    });
}

auto paint_departures(List& list, Scene& state, CRhinoDisplayPipeline& pipeline, const Selection& selection, const View& view, Clock::time_point at) -> std::expected<void, values::Rhino_error> {
    const Selection whole{.inputs = selection.inputs, .depth = selection.depth, .responsive = selection.responsive};
    const auto departing = [&](Departure& departure) {
        const auto held = std::ranges::find_if(departure.evaluations,
            [&](const Evaluation& evaluation) { return evaluation.published && evaluation.viewport == view.serial && evaluation.view.id == view.id && evaluation.view.document == view.document; });
        return held == departure.evaluations.end() ? values::all() : paint_parts(state, *held->published, *held, view, at, pipeline, departure.parts, whole);
    };
    return paint_all(list.departures, departing);
}

auto next_redraw(const Scene& state, const List& list, const Evaluation& evaluation, const CRhinoDisplayPipeline& pipeline) -> std::optional<Redraw> {
    const Frame& frame = *evaluation.frame;
    const bool continues = !evaluation.complete && (is_animating(list, evaluation, frame.at) || !list.departures.empty());
    const auto animated = continues ? values::borrowed(pipeline.GetRhinoView()) : std::nullopt;
    return animated.and_then([&](CRhinoView& window) {
        const auto hint = viewport::active_viewport_of(pipeline).and_then([&](const CRhinoViewport& port) { return redraw_hint(state, list, port); });
        const Animation_request next{.parent = window.RuntimeSerialNumber(), .frame = frame.serial, .hint = hint.value_or(CRhinoView::regenerate_display_hint)};
        const auto covers = [&next](const Animation_request& prior) {
            return prior.parent == next.parent && prior.frame == next.frame && (prior.hint == next.hint || next.hint != CRhinoView::regenerate_display_hint);
        };
        return state.animated.transform(covers).value_or(false) ? std::nullopt : std::optional{Redraw{.window = window, .request = next}};
    });
}

}

auto draw(List& list, Scene& state, CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return list.read(now, [&] {
        const bool output = output_pass(pipeline);
        const bool transient = selection.parts || selection.preview || pipeline.InQuickDrawSurface() || pipeline.IsCloned() || (output && !pipeline.RequiresCompleteDraw());
        const auto scratch = transient ? std::optional{list.reading(now)} : std::nullopt;
        const bool hidden = magic_enum::enum_flags_test(list.rows->presence, rhino_presence_flags_hidden);
        const bool withheld = output && !magic_enum::enum_flags_test(list.rows->presence, rhino_presence_flags_output);
        const auto prepared = hidden || withheld ? std::nullopt : prepare_frame(list, pipeline, now);
        return prepared
            .transform([&](Evaluation& evaluation) {
                sight(list, evaluation, pipeline);
                const Frame& frame = *evaluation.frame;
                declutter(state, list, evaluation, pipeline);
                const bool interactive = !output && !transient && list.read_depth() == 1U;
                const auto departures = [&] {
                    std::erase_if(list.departures, [at = frame.at](const Departure& held) { return held.until <= at; });
                    return paint_departures(list, state, pipeline, selection, evaluation.view, frame.at);
                };
                const auto departed = interactive ? departures() : values::all();
                const auto painted = paint_parts(
                    state, list, evaluation, evaluation.view, frame.at, pipeline, indices_of(parts_of(list, selection)), selection, values::borrowed(interactive || output ? &list : nullptr));
                const auto result = departed ? painted : departed;
                with_depth(pipeline, Occlusion::front, [&] { draw_labels(list, evaluation, pipeline, selection, frame.at); });
                const bool current = interactive && list.registration.active();
                const auto shown = current ? result.transform([&] { publish(list, evaluation); }) : result;
                const auto animation = current ? next_redraw(state, list, evaluation, pipeline) : std::nullopt;
                std::ranges::for_each(animation, [&state](const Redraw& next) {
                    state.animated = next.request;
                    next.window.get().Redraw(next.request.hint);
                });
                return shown;
            })
            .value_or(values::all());
    });
}

auto List_access::draw(CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) const -> void {
    const auto result = widgets::draw(*list, *state, pipeline, selection, now);
    const auto refused = [](values::Rhino_error reason) static { os_log_error(OS_LOG_DEFAULT, "display list draw refused: %u", static_cast<unsigned int>(reason)); };
    const auto refusal = result ? std::nullopt : std::optional{result.error()};
    std::ranges::for_each(refusal, refused);
}

auto draw_list(Scene& state, rhino_handle handle, CRhinoDisplayPipeline& target, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return state.lists.copy(handle).and_then([&](const std::shared_ptr<List>& held_list) { return draw(*held_list, state, target, Selection{}, now); });
}

}
