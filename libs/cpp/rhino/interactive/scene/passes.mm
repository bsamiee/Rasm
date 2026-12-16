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

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/screens.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/records.h"

namespace rhino::interactive::scene {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Pass : std::uint8_t { occluded, tested, front };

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

auto passes_of(bool always_in_front, double occluded_opacity) noexcept -> std::span<const Pass> {
    static constexpr std::array order{Pass::occluded, Pass::tested, Pass::front};
    const auto from = [](Pass first, std::size_t count) static { return std::span<const Pass>{order}.subspan(std::to_underlying(first), count); };
    return always_in_front || occluded_opacity >= 1.0 ? from(Pass::front, 1U) : occluded_opacity > 0.0 ? from(Pass::occluded, 2U) : from(Pass::tested, 1U);
}

auto with_depth(CRhinoDisplayPipeline& pipeline, Pass pass, std::invocable auto drawn) -> decltype(std::invoke(drawn)) {
    pipeline.PushDepthTesting(pass == Pass::tested);
    const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopDepthTesting(); }};
    const auto overridden = [&] {
        const EDepthMode mode = pipeline.DepthMode();
        const bool clipping = pipeline.EnableClippingPlanes(false);
        pipeline.PushDepthWriting(pass == Pass::front);
        pipeline.SetDepthMode(DM_ALWAYS_IN_FRONT);
        const boost::scope::scope_exit restored{[&pipeline, mode, clipping] noexcept {
            pipeline.SetDepthMode(mode);
            pipeline.PopDepthWriting();
            pipeline.EnableClippingPlanes(clipping);
        }};
        return std::invoke(drawn);
    };
    return pass == Pass::tested ? std::invoke(drawn) : overridden();
}

auto animated_window(const List& list, const Evaluation& evaluation, const CRhinoDisplayPipeline& pipeline) -> std::optional<CRhinoView&> {
    const Frame& frame = *evaluation.frame;
    const bool continues = !evaluation.complete && evaluation.redraw_frame != frame.serial && (is_animating(list, evaluation, frame.at) || !list.departures.empty());
    return continues ? values::borrowed(pipeline.GetRhinoView()) : std::nullopt;
}

// --- [SERVICES] ------------------------------------------------------------------------

class Drawing final {
public:
    // --- [LIFETIME]

    Drawing(const List_snapshot& list [[clang::lifetimebound]],
        Scene& state [[clang::lifetimebound]],
        Evaluation& evaluation [[clang::lifetimebound]],
        const Frame& frame [[clang::lifetimebound]],
        CRhinoDisplayPipeline& pipeline [[clang::lifetimebound]],
        Pass pass)
        : list_{list}, state_{state}, evaluation_{evaluation}, frame_{frame}, pipeline_{pipeline}, pass_{pass} {}

private:
    std::reference_wrapper<const List_snapshot> list_;
    std::reference_wrapper<Scene> state_;
    std::reference_wrapper<Evaluation> evaluation_;
    std::reference_wrapper<const Frame> frame_;
    std::reference_wrapper<CRhinoDisplayPipeline> pipeline_;
    Pass pass_;

public:
    // --- [PARTS]

    auto draw(std::span<const Reader> members) -> std::expected<void, values::Rhino_error> {
        const auto draw_on_host = [&] {
            const auto result = paint_all(members, [this](const Reader& reader) { return draw_part(reader); });
            flush();
            return result;
        };
        evaluation_.get().points.clear();
        return members.empty() ? std::expected<void, values::Rhino_error>{} : with_depth(pipeline_, pass_, draw_on_host);
    }

private:
    auto flush() -> void { std::ranges::for_each(std::exchange(batch_, std::nullopt), std::bind_front(&Drawing::paint_points, this)); }

    auto draw_part(const Reader& reader) -> std::expected<void, values::Rhino_error> {
        const View& view = frame_.get().view;
        const rhino_part& part = reader.row();
        const rhino_style& row = style_of(reader, part.style);
        const ON_Xform& placed = reader.placement().frame.sized;
        const auto now = frame_.get().at;
        const Look look = look_of(reader, now);
        const auto obscured = [&] {
            const auto dotted = static_cast<std::uint16_t>(CRhWidgetThickerDottedDrawAttr{}.m_pattern);
            Look occluded = fade(look, row.occluded_opacity);
            occluded.dash_on = std::countl_one(dotted);
            occluded.dash_off = std::countr_zero(dotted);
            return std::array{std::optional{Layer{.reader = reader, .placed = placed, .look = occluded}}, std::optional<Layer>{}, std::optional<Layer>{}};
        };
        const auto stacked = [&] {
            const Reader initial = reader.at(Source::initial);
            const auto ghost = [&] { return Layer{.reader = initial, .placed = part_frame_of(initial, view).sized, .look = fade(look, row.ghosted_opacity)}; };
            const auto focus = [&] { return Layer{.reader = reader, .placed = placed, .look = look_with(reader, part.style, rhino_style_state_focused, now)}; };
            return std::array{
                list_.get().interaction.held() == reader.part() && row.ghosted_opacity > 0.0 ? std::optional{ghost()} : std::nullopt,
                list_.get().interaction.focused == reader.part() ? std::optional{focus()} : std::nullopt,
                std::optional{Layer{.reader = reader, .placed = placed, .look = look}}
            };
        };
        const auto layers = pass_ == Pass::occluded ? obscured() : stacked();
        std::ranges::for_each(layers | std::views::join, [&](const Layer& layer) { draw_primitives(layer, view); });
        return {};
    }

    auto draw_primitives(const Layer& layer, const View& view) -> void {
        const auto& [reader, placed, look] = layer;
        const Part_facts& facts = reader.rows().facts[reader.part()];
        const auto draw_strokes = [&](std::span<const std::uint32_t> strokes, const ON_Xform& transform) {
            CRhinoDisplayPipeline& pipeline = pipeline_;
            pipeline.PushModelTransform(pipeline.ModelTransform() * transform);
            const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopModelTransform(); }};
            const auto visible = [&](std::uint32_t index) {
                return pass_ != Pass::occluded || reader.rows().primitives[index].shape.visit(values::Overloaded{
                    [](const values::One_of<rhino_field, rhino_burst, rhino_inset> auto&) static { return false; },
                    [](const auto&) static { return true; }
                });
            };
            std::ranges::for_each(strokes | std::views::filter(visible), [&](std::uint32_t primitive) {
                values::contain([&] { scene::draw(list_.get(), state_.get(), reader, primitive, look, view, pipeline); });
            });
        };
        const auto copies = std::views::indices(reader.placement().copies);
        const auto pupil = [&] {
            Look center = look;
            center.fill = look.stroke;
            center.extent = 0.4 * look.extent;
            center.halo_width = 0.0;
            return facts.points.empty() || !faces_eye(reader) ? std::nullopt : std::optional{center};
        }();
        std::ranges::for_each(copies, [&](std::uint32_t copy) {
            const ON_Xform transform = placed * copy_of(reader.placement(), copy);
            std::ranges::for_each(facts.points, [&](std::uint32_t primitive) {
                const ON_3dPoint point = transform * place_of(reader, *as<rhino_place>(reader.rows().primitives[primitive]));
                gather(look, point);
                std::ranges::for_each(pupil, [&](const Look& center) { gather(center, point); });
            });
        });
        std::ranges::for_each(copies | std::views::filter([&facts](std::uint32_t copy) { return !facts.strokes_on(copy).empty(); }),
            [&](std::uint32_t copy) { draw_strokes(facts.strokes_on(copy), placed * copy_of(reader.placement(), copy)); });
    }

    // --- [POINTS]

    auto paint_points(const Look& look) -> void {
        std::vector<ON_3dPoint>& points = evaluation_.get().points;
        scene::draw(pipeline_.get(), std::span<const ON_3dPoint>{points}, look);
        points.clear();
    }

    auto gather(const Look& look, const ON_3dPoint& point) -> void {
        const auto colors = [](const Look& held) static { return std::array{held.fill, held.stroke, held.halo}; };
        const auto sizes = [](const Look& held) static { return std::array{held.width, held.halo_width, held.opacity, held.extent, held.inner, held.dpi}; };
        const auto same = [&](const Look& batched) { return batched.row.get().point_style == look.row.get().point_style && colors(batched) == colors(look) && identical(sizes(batched), sizes(look)); };
        const auto ended = batch_.and_then([&](const Look& batched) { return same(batched) ? std::nullopt : std::optional{batched}; });
        std::ranges::for_each(ended, std::bind_front(&Drawing::paint_points, this));
        batch_ = look;
        evaluation_.get().points.push_back(point);
    }

    std::optional<Look> batch_;
};

auto paint_parts(const List_snapshot& list, Scene& state, Evaluation& evaluation, const Frame& frame, CRhinoDisplayPipeline& pipeline, std::ranges::input_range auto&& readers)
    -> std::expected<void, values::Rhino_error> {
    const bool in_front = pipeline.DepthMode() == DM_ALWAYS_IN_FRONT;
    std::array<std::vector<Reader>, magic_enum::enum_count<Pass>()> members{};
    std::ranges::for_each(readers, [&](const Reader& reader) {
        std::ranges::for_each(passes_of(in_front, style_of(reader, reader.row().style).occluded_opacity), [&](Pass pass) { members[std::to_underlying(pass)].push_back(reader); });
    });
    return paint_all(magic_enum::enum_values<Pass>(), [&](Pass pass) { return Drawing{list, state, evaluation, frame, pipeline, pass}.draw(members[std::to_underlying(pass)]); });
}

auto paint_departures(List& list, Scene& state, CRhinoDisplayPipeline& pipeline, const Selection& selection, const Frame& frame) -> std::expected<void, values::Rhino_error> {
    const Selection whole{.inputs = selection.inputs, .depth = selection.depth, .responsive = selection.responsive};
    const auto departing = [&](Departure& departure) {
        const auto drawn = [&](Evaluation& evaluation) {
            return paint_parts(departure.snapshot,
                state,
                evaluation,
                frame,
                pipeline,
                departure.parts
                    | std::views::transform([&](std::uint32_t part) { return Reader{departure.snapshot, evaluation, part}; })
                    | std::views::filter([&whole](const Reader& reader) { return is_selected(reader, whole); }));
        };
        const auto held = std::ranges::find_if(departure.evaluations, [&frame](const Evaluation& evaluation) { return evaluation.viewport == frame.view.serial; });
        return held == departure.evaluations.end() ? std::expected<void, values::Rhino_error>{} : drawn(*held);
    };
    std::erase_if(list.departures, [&frame](const Departure& held) { return held.until <= frame.at; });
    return paint_all(selection.parts ? std::span<Departure>{} : std::span{list.departures}, departing);
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto frame_serial() -> unsigned int { return CRhinoDisplayPipeline::DrawFrameBufferSerialNumber(); }

auto parts_of(const List_snapshot& list, const Selection& selection) noexcept -> rhino_range {
    return selection.parts.value_or(rhino_range{.first = 0U, .count = static_cast<std::uint32_t>(list.rows->parts.size())});
}

auto is_selected(const Reader& reader, const Selection& selection) -> bool {
    const rhino_part& part = reader.row();
    const Part_facts& facts = reader.rows().facts[reader.part()];
    const Placement& placement = reader.placement();
    const bool taken = !selection.inputs || ((*selection.inputs >> std::to_underlying(part.input.kind)) & 1U) != 0U;
    const bool answered = !selection.responsive || facts.responsive;
    return !magic_enum::enum_flags_test(reader.rows().presence, rhino_presence_flags_hidden) && taken && answered && placement.visible && !reader.list().marked[reader.part()].hidden
           && placement.opacity > 0.0 && (selection.depth == Depth::every || (selection.depth == Depth::front) == (!facts.field && style_of(reader, part.style).occluded_opacity > 0.0));
}

auto draw(List& list, Scene& state, CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    const bool hidden = magic_enum::enum_flags_test(list.rows->presence, rhino_presence_flags_hidden);
    const bool withheld = (pipeline.RequiresCompleteDraw() || pipeline.IsPrinting() || pipeline.InViewCapture()) && !magic_enum::enum_flags_test(list.rows->presence, rhino_presence_flags_output);
    const auto prepared = hidden || withheld ? std::nullopt : prepare_frame(list, pipeline, now);
    return prepared
        .transform([&](Evaluation& evaluation) {
            sight(list, evaluation, pipeline);
            const Frame& frame = *evaluation.frame;
            declutter(state, list, evaluation, pipeline);
            auto selected = indices_of(parts_of(list, selection))
                            | std::views::transform([&](std::uint32_t part) { return Reader{list, evaluation, part}; })
                            | std::views::filter([&selection](const Reader& reader) { return is_selected(reader, selection); });
            const auto departed = evaluation.complete ? std::expected<void, values::Rhino_error>{} : paint_departures(list, state, pipeline, selection, frame);
            const auto painted = paint_parts(list, state, evaluation, frame, pipeline, selected);
            const auto result = departed ? painted : departed;
            with_depth(pipeline, Pass::front, [&] { draw_labels(list, evaluation, pipeline, *state.viewport, selection, frame.at); });
            std::ranges::for_each(animated_window(list, evaluation, pipeline), [&](CRhinoView& window) {
                evaluation.redraw_frame = frame.serial;
                window.Redraw();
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
