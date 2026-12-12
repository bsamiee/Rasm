#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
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
#include <tuple>
#include <utility>
#include <vector>

#include "rhino/core/boundary.hpp"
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

// --- [SERVICES] ------------------------------------------------------------------------

class Drawing final {
public:
    // --- [LIFETIME]

    Drawing(List& list [[clang::lifetimebound]],
        State& state [[clang::lifetimebound]],
        Evaluation& evaluation [[clang::lifetimebound]],
        CRhinoDisplayPipeline& pipeline [[clang::lifetimebound]],
        const View& view [[clang::lifetimebound]],
        const Selection& selection [[clang::lifetimebound]],
        Pass pass,
        Clock::time_point now)
        : list_{list}, state_{state}, evaluation_{evaluation}, pipeline_{pipeline}, view_{view}, selection_{selection}, now_{now}, pass_{pass} {}

private:
    std::reference_wrapper<List> list_;
    std::reference_wrapper<State> state_;
    std::reference_wrapper<Evaluation> evaluation_;
    std::reference_wrapper<CRhinoDisplayPipeline> pipeline_;
    std::reference_wrapper<const View> view_;
    std::reference_wrapper<const Selection> selection_;
    Clock::time_point now_;
    Pass pass_;

public:
    // --- [PARTS]

    auto draw(const Reader& reader) -> std::expected<void, Refusal> {
        const rasm_rhino_part& part = reader.row();
        if (part.frame_kind != rasm_rhino_frame_kind_screen || !selection_.get().port) {
            return draw_at(reader, View_canvas{.prefix = ON_Xform::IdentityTransformation, .device = view_.get().device, .view = view_.get()});
        }
        flush();
        const auto& port = *selection_.get().port;
        const ON_Viewport cell = projection_of(reader, view_.get().port, port);
        const ON_Xform prefix = prefix_of(part, port, evaluation_.get().dpi);
        const auto device = device_of(cell, prefix);
        if (!device) {
            return std::unexpected{Refusal::invalid};
        }
        const auto depth = pass_ == Pass::cell ? viewport::Depth_buffer::clear_in_place : viewport::Depth_buffer::unchanged;
        const auto pushed = viewport::push(pipeline_.get(), cell, std::nullopt, depth);
        if (!pushed) {
            return std::unexpected{pushed.error()};
        }
        boost::scope::scope_exit projected{[this, &pushed] noexcept { contain([&] { return viewport::restore(pipeline_.get(), *pushed); }); }};
        const auto seen = view_of(pipeline_.get());
        const auto drawn =
            seen ? draw_at(reader, View_canvas{.prefix = prefix, .device = *device, .view = *seen}).transform([this] { flush(); }) : std::expected<void, Refusal>{std::unexpect, Refusal::invalid};
        projected.set_active(false);
        const auto restored = viewport::restore(pipeline_.get(), *pushed);
        return drawn ? restored : drawn;
    }

    auto flush() -> void {
        const std::optional<Look> batch = std::exchange(batch_, std::nullopt);
        std::ranges::for_each(
            evaluation_.get().points.empty() ? std::nullopt : batch, [&](const Look& look) { scene::draw(pipeline_.get(), std::span<const ON_3dPoint>{evaluation_.get().points}, look); });
        evaluation_.get().points.clear();
    }

private:
    auto draw_at(const Reader& reader, const View_canvas& canvas) -> std::expected<void, Refusal> {
        const rasm_rhino_part& part = reader.row();
        const rasm_rhino_style& row = style_of(reader, part.style);
        const ON_Xform placed = canvas.prefix * reader.placement().sized;
        const Look look = look_of(reader, now_);
        if (pass_ == Pass::occluded) {
            const auto dotted = static_cast<std::uint16_t>(CRhWidgetThickerDottedDrawAttr{}.m_pattern);
            Look occluded = fade(look, row.occluded_opacity);
            occluded.dash_on = std::countl_one(dotted);
            occluded.dash_off = std::countr_zero(dotted);
            return draw_primitives(reader, canvas, placed, occluded);
        }
        std::ranges::for_each(
            part.frame_kind == rasm_rhino_frame_kind_screen ? selection_.get().port : std::nullopt, [&](const ON_4iRect& port) { add_candidates(reader, pipeline_.get(), canvas, port, now_); });
        const auto ghost = list_.get().interaction.held() == reader.part() && row.ghosted_opacity > 0.0 ? std::optional{reader.at(Source::initial)} : std::nullopt;
        const auto ghosted = ghost ? draw_primitives(*ghost, canvas, canvas.prefix * part_frame_of(*ghost, canvas.view), fade(look, row.ghosted_opacity)) : std::expected<void, Refusal>{};
        return ghosted
            .and_then([&] {
                const auto focus = list_.get().interaction.focused == reader.part() ? std::optional{look_with(reader, part.style, rasm_rhino_style_state_focused, now_)} : std::nullopt;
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
            return std::ranges::fold_left(
                strokes, std::expected<void, Refusal>{}, [&](std::expected<void, Refusal> prior, std::uint32_t primitive) { return prior.and_then(std::bind_front(draw_stroke, primitive)); });
        };
        return std::ranges::fold_left(std::views::iota(0U, reader.placement().copies), std::expected<void, Refusal>{}, [&](std::expected<void, Refusal> prior, std::uint32_t copy) {
            return prior.and_then(std::bind_front(draw_copy, copy));
        });
    }

    // --- [POINTS]

    auto gather(const Look& look, const ON_3dPoint& point) -> void {
        const auto bits = [](const Look& held) {
            return std::tuple{held.row.get().point_style,
                std::bit_cast<std::uint32_t>(held.fill),
                std::bit_cast<std::uint32_t>(held.stroke),
                std::bit_cast<std::uint32_t>(held.halo),
                std::bit_cast<std::uint64_t>(held.width),
                std::bit_cast<std::uint64_t>(held.halo_width),
                std::bit_cast<std::uint64_t>(held.opacity),
                std::bit_cast<std::uint64_t>(held.extent),
                std::bit_cast<std::uint64_t>(held.inner)};
        };
        const auto prior = batch_ && bits(*batch_) != bits(look) ? batch_ : std::nullopt;
        std::ranges::for_each(prior, [&](const Look&) { flush(); });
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
    if (!prepared) {
        return {};
    }
    Evaluation& evaluation = *prepared;
    const Frame& frame = *evaluation.frame;
    declutter(state, list, evaluation, pipeline);
    const bool front = pipeline.DepthMode() == DM_ALWAYS_IN_FRONT;
    const auto drawn = [&](Pass pass) -> std::expected<void, Refusal> {
        auto members = indices_of(parts_of(list, selection))
                       | std::views::transform([&list, &evaluation](std::uint32_t index) { return Reader{list, evaluation, index}; })
                       | std::views::filter([&selection, pass, front](const Reader& reader) {
                             return is_selected(reader, selection) && takes(pass, reader.row(), front, style_of(reader, reader.row().style).occluded_opacity);
                         });
        const auto pass_drawn = [&] {
            evaluation.points.clear();
            Drawing drawing{list, state, evaluation, pipeline, frame.view, selection, pass, frame.at};
            const auto draw_part = [&drawing](
                                       std::expected<void, Refusal> prior, const Reader& reader) { return prior.and_then(std::bind_front(&Drawing::draw, std::ref(drawing), std::cref(reader))); };
            return std::ranges::fold_left(members, std::expected<void, Refusal>{}, draw_part).transform([&] { drawing.flush(); });
        };
        return std::ranges::empty(members) ? std::expected<void, Refusal>{} : with_depth(pipeline, pass, pass_drawn);
    };
    return std::ranges::fold_left(magic_enum::enum_values<Pass>(), std::expected<void, Refusal>{}, [&](std::expected<void, Refusal> prior, Pass pass) {
        return prior.and_then(std::bind_front(drawn, pass));
    }).transform([&] {
        with_depth(pipeline, Pass::front, [&] { draw_labels(list, evaluation, pipeline, selection, frame.at); });
        const bool animating = !evaluation.complete && evaluation.redraw_frame != frame.serial && is_animating(list, evaluation, frame.at);
        std::ranges::for_each(animating ? borrowed(pipeline.GetRhinoView()) : std::nullopt, [&](CRhinoView& window) {
            evaluation.redraw_frame = frame.serial;
            window.Redraw();
        });
    });
}

auto draw_list(State& state, rasm_rhino_handle handle, CRhinoDisplayPipeline& target, Clock::time_point now) -> std::expected<void, Refusal> {
    return state.lists.find(handle).and_then([&](const std::shared_ptr<List>& held_list) { return draw(*held_list, state, target, Selection{}, now); });
}

}
