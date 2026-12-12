#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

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

#include "rhino/core/decoding.hpp"
#include "rhino/core/runtime.h"
#include "rhino/core/status.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/screen.hpp"

namespace rasm::rhino::scene {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Pass : std::uint8_t {
    occluded,
    tested,
    front,
    cell,
};

// --- [PASSES]

auto takes(Pass pass, const rasm_rhino_part& part, bool always_in_front, double occluded_opacity) noexcept -> bool {
    const bool projected = part.frame_kind == rasm_rhino_frame_kind_screen && part.projection.count != 0U;
    const bool front = always_in_front || is_flat(part);
    switch (pass) {
    case Pass::occluded:
        return !projected && !front && occluded_opacity > 0.0 && occluded_opacity < 1.0;
    case Pass::tested:
        return !projected && !front && occluded_opacity < 1.0;
    case Pass::front:
        return !projected && (front || occluded_opacity >= 1.0);
    case Pass::cell:
        return projected;
    }
    unreachable_enumerator();
}

auto with_depth(CRhinoDisplayPipeline& pipeline, Pass pass, std::invocable auto drawn) -> decltype(std::invoke(drawn)) {
    if (pass == Pass::tested) {
        pipeline.PushDepthTesting(true);
        const boost::scope::scope_exit restored{[&pipeline] noexcept { pipeline.PopDepthTesting(); }};
        return std::invoke(drawn);
    }
    const EDepthMode mode = pipeline.DepthMode();
    const bool projected = pass == Pass::cell;
    const bool clipping = pipeline.EnableClippingPlanes(false);
    pipeline.PushDepthTesting(projected);
    pipeline.PushDepthWriting(projected || pass == Pass::front);
    pipeline.SetDepthMode(projected ? DM_NEUTRAL : DM_ALWAYS_IN_FRONT);
    const boost::scope::scope_exit restored{
        [&pipeline, mode, clipping] noexcept {
            pipeline.SetDepthMode(mode);
            pipeline.PopDepthWriting();
            pipeline.PopDepthTesting();
            pipeline.EnableClippingPlanes(clipping);
        },
    };
    return std::invoke(drawn);
}

// --- [SERVICES] ------------------------------------------------------------------------

class Drawing final {
public:
    // --- [LIFETIME]

    Drawing(List& list [[clang::lifetimebound]],
        State& state [[clang::lifetimebound]],
        Evaluation& evaluation [[clang::lifetimebound]],
        CRhinoDisplayPipeline& pipeline [[clang::lifetimebound]],
        const Selection& selection [[clang::lifetimebound]],
        Pass pass)
        : list_{list}, state_{state}, evaluation_{evaluation}, pipeline_{pipeline}, selection_{selection}, pass_{pass} {}

private:
    std::reference_wrapper<List> list_;
    std::reference_wrapper<State> state_;
    std::reference_wrapper<Evaluation> evaluation_;
    std::reference_wrapper<CRhinoDisplayPipeline> pipeline_;
    std::reference_wrapper<const Selection> selection_;
    Pass pass_;

public:
    // --- [PARTS]

    auto draw() -> std::expected<void, Refusal> {
        const auto& selection = selection_.get();
        auto& pipeline = pipeline_.get();
        const bool front = pipeline.DepthMode() == DM_ALWAYS_IN_FRONT;
        auto members = indices_of(parts_of(list_, selection)) | std::views::transform([this](std::uint32_t index) {
            return Reader{list_, evaluation_, index};
        }) | std::views::filter([&](const Reader& reader) { return is_selected(reader, selection) && takes(pass_, reader.row(), front, style_of(reader, reader.row().style).occluded_opacity); });
        const auto render = [&] {
            evaluation_.get().points.clear();
            return try_for_each(members, [this](const Reader& reader) { return draw_part(reader); }).transform([this] { flush(); });
        };
        return std::ranges::empty(members) ? std::expected<void, Refusal>{} : with_depth(pipeline, pass_, render);
    }

private:
    auto draw_part(const Reader& reader) -> std::expected<void, Refusal> {
        const Evaluation& evaluation = evaluation_.get();
        const View& view = evaluation.frame->view;
        const auto port = reader.row().frame_kind == rasm_rhino_frame_kind_screen ? selection_.get().port : std::nullopt;
        const auto draw_cell = [&] -> std::expected<void, Refusal> {
            flush();
            const ON_Viewport cell = projection_of(reader, view.port, *port);
            const ON_Xform prefix = prefix_of(reader.row(), *port, evaluation.dpi);
            const auto device = device_of(cell, prefix);
            const auto depth = pass_ == Pass::cell ? viewport::Depth_buffer::clear_in_place : viewport::Depth_buffer::unchanged;
            CRhinoDisplayPipeline& pipeline = pipeline_.get();
            return require(device.has_value(), Refusal::invalid).and_then([&] { return viewport::push(pipeline, cell, std::nullopt, depth); }).and_then([&](const auto& pushed) {
                boost::scope::scope_exit projected{std::bind_front(viewport::restore, std::ref(pipeline), std::cref(pushed))};
                const auto seen = view_of(pipeline);
                const auto drawn = seen ? draw_at(reader, View_canvas{.prefix = prefix, .device = *device, .view = *seen}).transform([this] { flush(); })
                                        : std::expected<void, Refusal>{std::unexpect, Refusal::invalid};
                projected.set_active(false);
                const auto restored = viewport::restore(pipeline, pushed);
                return drawn ? restored : drawn;
            });
        };
        return port ? draw_cell() : draw_at(reader, View_canvas{.prefix = ON_Xform::IdentityTransformation, .device = view.device, .view = view});
    }

    auto flush() -> void {
        const std::optional<Look> batch = std::exchange(batch_, std::nullopt);
        std::ranges::for_each(
            evaluation_.get().points.empty() ? std::nullopt : batch, [&](const Look& look) { scene::draw(pipeline_.get(), std::span<const ON_3dPoint>{evaluation_.get().points}, look); });
        evaluation_.get().points.clear();
    }

    auto draw_at(const Reader& reader, const View_canvas& canvas) -> std::expected<void, Refusal> {
        const rasm_rhino_part& part = reader.row();
        const rasm_rhino_style& row = style_of(reader, part.style);
        const ON_Xform placed = canvas.prefix * reader.placement().sized;
        const auto now = evaluation_.get().frame->at;
        const Look look = look_of(reader, now);
        if (pass_ == Pass::occluded) {
            const auto dotted = static_cast<std::uint16_t>(CRhWidgetThickerDottedDrawAttr{}.m_pattern);
            Look occluded = fade(look, row.occluded_opacity);
            occluded.dash_on = std::countl_one(dotted);
            occluded.dash_off = std::countr_zero(dotted);
            return draw_primitives(reader, canvas, placed, occluded);
        }
        std::ranges::for_each(
            part.frame_kind == rasm_rhino_frame_kind_screen ? selection_.get().port : std::nullopt, [&](const ON_4iRect& port) { add_candidates(reader, pipeline_.get(), canvas, port, now); });
        const auto ghost = list_.get().interaction.held() == reader.part() && row.ghosted_opacity > 0.0 ? std::optional{reader.at(Source::initial)} : std::nullopt;
        const auto ghosted = ghost ? draw_primitives(*ghost, canvas, canvas.prefix * part_frame_of(*ghost, canvas.view), fade(look, row.ghosted_opacity)) : std::expected<void, Refusal>{};
        return ghosted
            .and_then([&] {
                const auto focus = list_.get().interaction.focused == reader.part() ? std::optional{look_with(reader, part.style, rasm_rhino_style_state_focused, now)} : std::nullopt;
                return focus ? draw_primitives(reader, canvas, placed, *focus) : std::expected<void, Refusal>{};
            })
            .and_then([&] { return draw_primitives(reader, canvas, placed, look); });
    }

    auto draw_primitives(const Reader& reader, const View_canvas& canvas, const ON_Xform& placed, const Look& look) -> std::expected<void, Refusal> {
        const std::span<const Primitive> rows = list_.get().rows->primitives;
        const auto drawn = [&reader, rows](std::uint32_t copy, std::uint32_t primitive) {
            return rows[primitive].shape.visit(Overloaded{
                [copy, &reader](const rasm_rhino_label&) { return copy == 0U && reader.source() == Source::current; },
                [copy](const rasm_rhino_ruler&) { return copy == 0U; },
                [](const rasm_rhino_place&) { return false; },
                [](const auto&) { return true; },
            });
        };
        const auto draw_copy = [&](std::uint32_t copy) -> std::expected<void, Refusal> {
            const ON_Xform transform = placed * copy_of(reader.placement(), copy);
            const auto primitives = indices_of(reader.row().primitives);
            std::ranges::for_each(primitives, [&](std::uint32_t primitive) {
                std::ranges::for_each(as<rasm_rhino_place>(rows[primitive]), [&](const rasm_rhino_place& point) { gather(look, transform * place_of(reader, point)); });
            });
            auto strokes = primitives | std::views::filter(std::bind_front(drawn, copy));
            if (std::ranges::empty(strokes)) {
                return {};
            }
            pipeline_.get().PushModelTransform(pipeline_.get().ModelTransform() * transform);
            const boost::scope::scope_exit popped{[this] noexcept { pipeline_.get().PopModelTransform(); }};
            const auto draw_stroke = [&](std::uint32_t primitive) { return scene::draw(list_.get(), state_.get(), reader, primitive, look, canvas.view, pipeline_.get()); };
            return try_for_each(strokes, draw_stroke);
        };
        return try_for_each(std::views::indices(reader.placement().copies), draw_copy);
    }

    // --- [POINTS]

    auto gather(const Look& look, const ON_3dPoint& point) -> void {
        const auto colors = [](const Look& held) static { return std::array{held.fill, held.stroke, held.halo}; };
        const auto sizes = [](const Look& held) static { return std::array{held.width, held.halo_width, held.opacity, held.extent, held.inner, held.dpi}; };
        const auto same = [&](const Look& batched) { return batched.row.get().point_style == look.row.get().point_style && colors(batched) == colors(look) && identical(sizes(batched), sizes(look)); };
        if (batch_ && !same(*batch_)) {
            flush();
        }
        batch_ = look;
        evaluation_.get().points.push_back(point);
    }

    std::optional<Look> batch_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SELECTION]

auto selects(Depth depth, double occluded_opacity) noexcept -> bool {
    switch (depth) {
    case Depth::every:
        return true;
    case Depth::tested:
        return occluded_opacity <= 0.0;
    case Depth::front:
        return occluded_opacity > 0.0;
    }
    unreachable_enumerator();
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto parts_of(const List_snapshot& list, const Selection& selection) noexcept -> rasm_rhino_range {
    return selection.parts.value_or(rasm_rhino_range{.first = 0U, .count = static_cast<std::uint32_t>(list.rows->parts.size())});
}

auto is_selected(const Reader& reader, const Selection& selection) -> bool {
    const rasm_rhino_part& part = reader.row();
    const Part_facts& facts = reader.rows().facts[reader.part()];
    const Placement& placement = reader.placement();
    const bool hosted = selection.port.has_value() || (part.frame_kind != rasm_rhino_frame_kind_screen && !facts.in_cell);
    const bool taken = !selection.inputs || ((*selection.inputs >> std::to_underlying(part.input.kind)) & 1U) != 0U;
    const bool answered = !selection.responsive || facts.responsive;
    return !magic_enum::enum_flags_test(reader.rows().presence, rasm_rhino_presence_flags_hidden) && hosted && taken && answered && placement.visible && !reader.list().marked[reader.part()].hidden
           && placement.opacity > 0.0 && selects(selection.depth, style_of(reader, part.style).occluded_opacity);
}

auto draw(List& list, State& state, CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) -> std::expected<void, Refusal> {
    const bool hidden = magic_enum::enum_flags_test(list.rows->presence, rasm_rhino_presence_flags_hidden);
    const auto prepared = hidden ? std::nullopt : prepare_frame(list, pipeline, selection, now);
    return prepared
        .transform([&](Evaluation& evaluation) {
            const Frame& frame = *evaluation.frame;
            declutter(state, list, evaluation, pipeline);
            const auto drawn = [&](Pass pass) { return Drawing{list, state, evaluation, pipeline, selection, pass}.draw(); };
            return try_for_each(magic_enum::enum_values<Pass>(), drawn).transform([&] {
                with_depth(pipeline, Pass::front, [&] { draw_labels(list, evaluation, pipeline, selection, frame.at); });
                const bool animating = !evaluation.complete && evaluation.redraw_frame != frame.serial && is_animating(list, evaluation, frame.at);
                std::ranges::for_each(animating ? borrowed(pipeline.GetRhinoView()) : std::nullopt, [&](CRhinoView& window) {
                    evaluation.redraw_frame = frame.serial;
                    window.Redraw();
                });
            });
        })
        .value_or(std::expected<void, Refusal>{});
}

auto List_access::draw(CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) const -> void {
    const auto result = scene::draw(*list, *state, pipeline, selection, now);
    if (result) {
        return;
    }
    os_log_error(OS_LOG_DEFAULT, "Rhino display list declined a draw (%u)", static_cast<unsigned int>(result.error()));
}

auto draw_list(State& state, rasm_rhino_handle handle, CRhinoDisplayPipeline& target, Clock::time_point now) -> std::expected<void, Refusal> {
    return state.lists.find(handle).and_then([&](const std::shared_ptr<List>& held_list) { return draw(*held_list, state, target, Selection{}, now); });
}

}
