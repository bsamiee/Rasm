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
#include "rhino/core/handles.hpp"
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

    Drawing(Drawing&&) = delete("drawing holds the points of one pass");
    auto operator=(Drawing&&) -> Drawing& = delete("drawing holds the points of one pass");

    ~Drawing() { flush(); }

private:
    List& list_;
    State& state_;
    Evaluation& evaluation_;
    CRhinoDisplayPipeline& pipeline_;
    const View& view_;
    const Selection& selection_;
    Clock::time_point now_;
    Pass pass_;

public:
    // --- [PARTS]

    auto draw(const Reader& reader) -> void {
        const rasm_rhino_part& part = reader.row();
        if (part.frame_kind != rasm_rhino_frame_kind_screen || !selection_.port) {
            draw_at(reader, View_canvas{.prefix = ON_Xform::IdentityTransformation, .device = view_.device, .view = view_});
            return;
        }
        flush();
        const ON_Viewport cell = projection_of(reader, view_.port, *selection_.port);
        const std::expected<viewport::Pushed, Refusal> pushed = viewport::push(pipeline_, cell, std::nullopt, part.projection.count != 0U);
        const boost::scope::scope_exit projected{[this, &pushed] noexcept { viewport::restore(pipeline_, *pushed); }, pushed.has_value()};
        const ON_Xform prefix = prefix_of(part, *selection_.port, evaluation_.dpi);
        const std::optional<ON_Xform> device = device_of(cell, prefix);
        const std::optional<View> seen = view_of(pipeline_);
        if (pushed && device && seen) {
            draw_at(reader, View_canvas{.prefix = prefix, .device = *device, .view = *seen});
        }
        flush();
    }

private:
    auto draw_at(const Reader& reader, const View_canvas& canvas) -> void {
        const rasm_rhino_part& part = reader.row();
        const rasm_rhino_style& row = style_of(reader, part.style);
        const ON_Xform placed = canvas.prefix * reader.placement().sized;
        Look look = look_of(reader, now_);
        if (pass_ == Pass::occluded) {
            const auto dotted = static_cast<std::uint16_t>(CRhWidgetThickerDottedDrawAttr{}.m_pattern);
            look = fade(look, row.occluded_opacity);
            look.dash_on = std::countl_one(dotted);
            look.dash_off = std::countr_zero(dotted);
            draw_primitives(reader, canvas, placed, look);
            return;
        }
        if (list_.interaction.held() == reader.part() && row.ghosted_opacity > 0.0) {
            const Reader ghost = reader.at(Source::initial);
            draw_primitives(ghost, canvas, canvas.prefix * part_frame_of(ghost, canvas.view), fade(look, row.ghosted_opacity));
        }
        if (list_.interaction.focused == reader.part()) {
            draw_primitives(reader, canvas, placed, look_with(reader, part.style, rasm_rhino_style_state_focused, now_));
        }
        if (part.frame_kind == rasm_rhino_frame_kind_screen) {
            add_candidates(reader, pipeline_, canvas, look, 0.0, Verdict::accepted);
        }
        draw_primitives(reader, canvas, placed, look);
    }

    auto draw_primitives(const Reader& reader, const View_canvas& canvas, const ON_Xform& placed, const Look& look) -> void {
        const std::span<const Primitive> rows = list_.rows->primitives;
        const auto drawn = [&reader, rows](std::uint32_t copy, std::uint32_t primitive) {
            return rows[primitive].shape.visit(Overloaded{
                [copy, &reader](const rasm_rhino_label&) { return copy == 0U && reader.source() == Source::current; },
                [copy](const rasm_rhino_ruler&) { return copy == 0U; },
                [](const rasm_rhino_place&) { return false; },
                [](const auto&) { return true; },
            });
        };
        for (const std::uint32_t copy : std::views::iota(0U, reader.placement().copies)) {
            const ON_Xform transform = placed * copy_of(reader.placement(), copy);
            for (const std::uint32_t primitive : indices_of(reader.row().primitives)) {
                if (const std::optional<const rasm_rhino_place&> point = as<rasm_rhino_place>(rows[primitive])) {
                    gather(look, transform * place_of(reader, *point));
                }
            }
            pipeline_.PushModelTransform(pipeline_.ModelTransform() * transform);
            const boost::scope::scope_exit popped{[this] noexcept { pipeline_.PopModelTransform(); }};
            for (const std::uint32_t primitive : indices_of(reader.row().primitives) | std::views::filter(std::bind_front(drawn, copy))) {
                scene::draw(list_, state_, reader, primitive, look, canvas.view, pipeline_);
            }
        }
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
        if (batch_ && bits(*batch_) != bits(look)) {
            flush();
        }
        batch_ = look;
        evaluation_.points.push_back(point);
    }

    auto flush() -> void {
        if (batch_ && !evaluation_.points.empty()) {
            scene::draw(pipeline_, std::span<const ON_3dPoint>{evaluation_.points}, *batch_);
        }
        evaluation_.points.clear();
        batch_.reset();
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

auto takes(Pass pass, bool front, double occluded_opacity) noexcept -> bool {
    switch (pass) {
    case Pass::occluded:
        return !front && occluded_opacity > 0.0 && occluded_opacity < 1.0;
    case Pass::tested:
        return !front && occluded_opacity < 1.0;
    case Pass::front:
        return front || occluded_opacity >= 1.0;
    }
    unreachable_enumerator();
}

auto in_front(CRhinoDisplayPipeline& pipeline, bool covers, std::invocable auto drawn) -> void {
    const EDepthMode mode = pipeline.DepthMode();
    const bool clipping = pipeline.EnableClippingPlanes(false);
    pipeline.PushDepthTesting(false);
    pipeline.PushDepthWriting(covers);
    pipeline.SetDepthMode(DM_ALWAYS_IN_FRONT);
    const boost::scope::scope_exit restored{
        [&pipeline, mode, clipping] noexcept {
            pipeline.SetDepthMode(mode);
            pipeline.PopDepthWriting();
            pipeline.PopDepthTesting();
            pipeline.EnableClippingPlanes(clipping);
        },
    };
    std::invoke(drawn);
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
    return hosted && taken && answered && placement.visible && placement.opacity > 0.0 && selects(selection.depth, style_of(reader, part.style).occluded_opacity);
}

auto draw(List& list, State& state, CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) -> std::expected<void, Refusal> {
    const std::optional<View> view = view_of(pipeline);
    const CRhinoViewport* const viewport = pipeline.GetRhinoVP();
    if (!view || viewport == nullptr || magic_enum::enum_flags_test(list.rows->presence, rasm_rhino_presence_flags_hidden)) {
        return {};
    }
    const unsigned int frame = CRhinoDisplayPipeline::DrawFrameBufferSerialNumber();
    Evaluation& evaluation = evaluation_for(list, view->serial);
    fit_to_port(list, evaluation, selection, view->dpi * list.rows->scale);
    refresh(list, evaluation, *view, now);
    if (const auto ready = evaluation.frame != frame ? declutter(state, list, pipeline, *viewport, *view, now, frame) : std::expected<void, Refusal>{}; !ready) {
        return ready;
    }
    const bool front = pipeline.DepthMode() == DM_ALWAYS_IN_FRONT;
    for (const Pass pass : magic_enum::enum_values<Pass>()) {
        auto members = indices_of(parts_of(list, selection))
                       | std::views::transform([&list, &evaluation](std::uint32_t index) { return Reader{list, evaluation, index}; })
                       | std::views::filter([&selection, pass, front](const Reader& reader) {
                             return is_selected(reader, selection) && takes(pass, front || is_flat(reader.row()), style_of(reader, reader.row().style).occluded_opacity);
                         });
        const auto drawn = [&] {
            Drawing drawing{list, state, evaluation, pipeline, *view, selection, pass, now};
            std::ranges::for_each(members, std::bind_front(&Drawing::draw, &drawing));
        };
        if (std::ranges::empty(members)) {
            continue;
        }
        if (pass == Pass::tested) {
            pipeline.PushDepthTesting(true);
            const boost::scope::scope_exit tested{[&pipeline] noexcept { pipeline.PopDepthTesting(); }};
            drawn();
        } else {
            in_front(pipeline, pass == Pass::front, drawn);
        }
    }
    in_front(pipeline, true, [&] { draw_labels(list, evaluation, pipeline, *view, selection, now); });
    if (CRhinoView* const window = pipeline.GetRhinoView(); window != nullptr && is_animating(list, evaluation, now)) {
        window->Redraw();
    }
    return {};
}

auto draw_list(State& state, rasm_rhino_handle handle, CRhinoDisplayPipeline& target, Clock::time_point now) -> std::expected<void, Refusal> {
    return state.lists.find(handle).and_then([&](const std::shared_ptr<List>& held_list) { return draw(*held_list, state, target, Selection{}, now); });
}

}
