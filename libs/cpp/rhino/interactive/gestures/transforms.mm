#include "rhino/interactive/gestures/transforms.hpp"

#import <AppKit/NSEvent.h>
#include <boost/scope/scope_exit.hpp>
#include <dispatch/dispatch.h>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <iterator>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/interactive/gestures/constraints.hpp"
#include "rhino/interactive/gestures/solvers.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/screens.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"

namespace rhino::interactive::gestures {

// --- [SERVICES] ------------------------------------------------------------------------

// --- [LOWERING]

namespace {

auto mark_fault(scene::List& list, std::optional<bool> refused, scene::Clock::time_point now) -> void {
    interact(list, now, [refused](scene::Interaction& next) {
        next.pressed = next.pressed.transform([refused](const scene::Press& held) { return scene::Press{.part = held.part, .faulted = refused.value_or(held.faulted)}; });
    });
}

auto edit_of(scene::List& list) -> std::shared_ptr<scene::Active_edit> {
    const auto opened = [&list] {
        auto edit = std::make_shared<scene::Active_edit>();
        list.editing = edit;
        scene::hold(list);
        return edit;
    };
    auto shared = list.editing.lock();
    return shared ? std::move(shared) : opened();
}

}

struct Lowering::Loop final {
    auto lower() const -> void {
        const std::shared_ptr<scene::List> lowered = list.lock();
        const auto following = values::borrowed(lowered.get()).and_then([](scene::List& held) {
            return values::borrowed(magic_enum::enum_flags_test(held.rows->presence, rhino_presence_flags_follows) && !held.pending ? &held : nullptr);
        });
        std::ranges::for_each(following, [this](scene::List& held) {
            const std::expected<void, values::Rhino_error> outcome = raise(held, {.kind = rhino_display_event_kind_moved});
            mark_fault(held, outcome.error_or(values::Rhino_error::declined) == values::Rhino_error::declined ? std::optional{!outcome} : std::nullopt, marked);
            scene::redraw(held);
        });
    }

    std::weak_ptr<scene::List> list;
    scene::Clock::time_point marked{};
};

Lowering::Lowering(const std::shared_ptr<scene::List>& list, std::span<const std::uint32_t> components, std::optional<std::uint32_t> part)
    : loop_{std::make_shared<Loop>(list)}, source_{dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_OR, 0U, 0U, dispatch_get_main_queue())}, edit_{edit_of(*list)} {
    edit_->parts.insert_range(part);
    edit_->components.insert_range(components);
    const std::shared_ptr<Loop> loop = loop_;
    dispatch_source_set_event_handler(source_.get(), ^{
        values::contain([&loop] { loop->lower(); });
    });
    dispatch_activate(source_.get());
}

auto Lowering::mark(scene::Clock::time_point at) -> void {
    loop_->marked = at;
    dispatch_source_merge_data(source_.get(), 1U);
}

auto Lowering::stop() -> void {
    edit_.reset();
    source_.reset();
}

// --- [SUBJECTS]

auto format_of(const scene::List& list, std::uint32_t component) -> const rhino_format& { return list.rows->formats[list.rows->components[component].format]; }

auto step_of(const scene::List& list, std::uint32_t part) -> std::optional<std::uint32_t> {
    const rhino_range step = list.rows->parts[part].step;
    return step.count == 0U ? std::nullopt : std::optional{step.first};
}

namespace {

auto input_at(const scene::List& list [[clang::lifetimebound]], std::uint32_t part, rhino_input_kind kind) -> std::optional<const rhino_input&> {
    const std::vector<rhino_part>& parts = list.rows->parts;
    return values::borrowed(!list.pending && part < parts.size() && parts[part].input.kind == kind ? &parts[part].input : nullptr);
}

auto fallback_of(const scene::List& list) -> std::optional<std::uint32_t> {
    auto holds = scene::indices_of(list.rows->parts) | std::views::filter([&list](std::uint32_t part) { return list.rows->parts[part].input.kind == rhino_input_kind_hold; });
    return list.interaction.focused.or_else([&holds] -> std::optional<std::uint32_t> {
        const auto first = std::ranges::begin(holds);
        return first != std::ranges::end(holds) && std::ranges::next(first) == std::ranges::end(holds) ? std::optional{*first} : std::nullopt;
    });
}

auto guide(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& from, const ON_3dPoint& to, const ON_Color& color) -> void {
    const ON_Color prior = pipeline.SetObjectColor(color);
    const boost::scope::scope_exit restored{[&] noexcept { pipeline.SetObjectColor(prior); }};
    pipeline.DrawDottedLine(from, to);
}

class Drag_subject final : public Subject {
public:
    Drag_subject(std::shared_ptr<scene::List> list, std::optional<scene::Scene&> drawing, std::uint32_t document, scene::Clock::time_point now)
        : list_{std::move(list)}, drawing_{drawing}, last_at_{now}, document_{document} {}

    auto last_at() const noexcept -> scene::Clock::time_point { return last_at_; }

    // --- [PRESSING]

    auto on_press(Defined_drag& getter, CRhinoViewport& viewport, const Pointer& pointer) -> void override {
        last_at_ = pointer.at;
        const auto pick = [&] {
            return scene::pick(*list_, viewport, pointer.screen, scene::Selection{.inputs = hold_inputs}, pointer.at).transform([](const scene::Hit& hit) { return hit.part; }).or_else([this] {
                return fallback_of(*list_);
            });
        };
        const auto configure = [&](Hold active) {
            boost::scope::scope_exit cleared{[&getter] noexcept { values::contain([&getter] { getter.ClearConstraints(); }); }};
            return getter.configure(active->drag->settings).transform([&] {
                cleared.set_active(false);
                return std::move(active);
            });
        };
        const auto part = state_ ? std::nullopt : pick();
        std::ranges::for_each(part, [&](std::uint32_t chosen) { state_ = press(list_, chosen, pointer, document_, viewport).and_then(configure).value_or(Hold{}); });
    }

    auto take(Hold held) -> void { state_ = std::move(held); }

    auto travelled() const -> bool { return !state_ || travelled_; }

    auto release() -> Hold { return std::move(state_); }

    auto accept_number(std::optional<double> number) -> std::expected<void, values::Rhino_error> {
        return number && state_ ? normalized(*number).and_then([this](double value) { return apply_move(*state_, state_->drag->primary, value, last_at_); })
                                : std::expected<void, values::Rhino_error>{};
    }

    // --- [MOVING]

    auto on_move(CRhinoViewport& viewport, const Pointer& pointer) -> std::expected<std::optional<Movement>, values::Rhino_error> override {
        last_at_ = pointer.at;
        return values::borrowed(state_.get())
            .transform([&](Holding& held) -> std::expected<std::optional<Movement>, values::Rhino_error> {
                Drag& active = *held.drag;
                travelled_ = travelled_ || past_grip_threshold(active.screen, viewport, pointer);
                const auto movement = [&](const ON_Xform& xform) { return std::optional{Movement{.xform = xform, .grip_scales = grip_scales(active)}}; };
                const auto update = [&] {
                    Pointer typed = pointer;
                    typed.typed = pointer.typed.and_then([this](double number) {
                        const auto value = normalized(number);
                        return value ? std::optional{*value} : std::nullopt;
                    });
                    return apply_move(held, viewport, typed).transform(movement);
                };
                return travelled_ ? update() : std::expected<std::optional<Movement>, values::Rhino_error>{movement(ON_Xform::IdentityTransformation)};
            })
            .value_or(std::optional<Movement>{});
    }

    auto grip_scales(Drag& active) const -> std::optional<std::array<double, scene::coordinates>> {
        const scene::Rows& rows = *list_->rows;
        const auto motions = scene::drag_motions(rows, active.part);
        const auto scaled = std::ranges::find_if(
            motions, [](const rhino_motion& motion) static { return motion.kind == rhino_motion_kind_scale && magic_enum::enum_flags_test(motion.flags, rhino_motion_flags_grip_frame); });
        const auto solved = [&](const rhino_motion& motion, const Motion_start& start) {
            const scene::Reader base{active.base.snapshot, active.base.evaluation, active.part};
            const auto currents = travelled_ ? std::span{active.workspace}.first(active.initials.size()) : std::span{active.initials};
            const ON_Xform factors = motion_of(base, motion, scene::slice(currents, motion.components)) * start.inverse;
            const auto& [x_axis, y_axis, z_axis] = start.frame.directions;
            return std::array{(factors * x_axis) * x_axis, (factors * y_axis) * y_axis, (factors * z_axis) * z_axis};
        };
        return scaled == motions.end() ? std::nullopt : std::optional{solved(*scaled, active.motions[static_cast<std::size_t>(scaled - motions.begin())])};
    }

    // --- [SHOWING]

    auto on_draw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint&, scene::Clock::time_point now) -> void override {
        last_at_ = now;
        const bool drawn = drawing_.transform([&](scene::Scene& drawing) { return scene::draw(*list_, drawing, pipeline, scene::Selection{}, now).has_value(); }).value_or(true);
        const auto active = drawn ? drag() : std::nullopt;
        std::ranges::for_each(active, [&](const Drag& held) {
            scene::Evaluation& evaluation = scene::evaluation_of(*list_, pipeline, now);
            auto visible = std::ranges::ref_view{held.capture} | std::views::filter([](const Capture& capture) { return !capture.magnet || !capture.magnet->landmark; });
            std::ranges::for_each(visible, [&](const Capture& capture) { show(pipeline, evaluation, held, capture, now); });
            const scene::Reader reader{*list_, evaluation, held.part};
            const auto fault = held.clamped ? std::optional{scene::look_with(reader, reader.row().style, rhino_style_state_faulted, now).stroke} : std::nullopt;
            std::ranges::for_each(fault, [&](const ON_Color& color) { guide(pipeline, evaluation.placements[held.part].frame.origin, held.sampled, color); });
        });
    }

    auto pane() const -> std::optional<Pane> override {
        return drag().transform([this](const Drag& held) {
            const rhino_format& format = format_of(*list_, held.primary);
            return Pane{
                .value = list_->values[held.primary].current * scene::scale_of(format), .distance = format.kind == rhino_format_kind_length, .drawn = list_->rows->parts[held.part].readout.count != 0U
            };
        });
    }

    auto prompt() const -> ON_wString override {
        return drag()
            .transform([](const Drag& active) { return active.part; })
            .or_else([this] { return fallback_of(*list_); })
            .transform([this](std::uint32_t part) { return scene::text_of(*list_->rows, list_->rows->parts[part].tooltip); })
            .value_or(ON_wString::EmptyString);
    }

private:
    auto show(CRhinoDisplayPipeline& pipeline, scene::Evaluation& evaluation, const Drag& active, const Capture& capture, scene::Clock::time_point now) -> void {
        guide(pipeline, active.sampled, capture.at, RhinoApp().AppSettings().TrackingColor());
        pipeline.DrawActivePoint(capture.at);
        const auto named = [&] {
            ON_Xform screen;
            return !capture.name.IsEmpty() && pipeline.VP().GetXform(ON::world_cs, ON::screen_cs, screen) ? std::optional{screen * capture.at} : std::nullopt;
        };
        std::ranges::for_each(named(), [&](const ON_3dPoint& pixel) {
            const scene::Look look = scene::look_of(scene::Reader{*list_, evaluation, active.part}, now);
            const double dpi = scene::dpi_of(pipeline);
            const scene::Run& run = measured(caption_, {.text = capture.name, .rows = list_->rows, .style = &look.row.get(), .measures = {look.font_size, dpi}});
            scene::label(pipeline, run, scene::anchor_of(run, ON_2dPoint{pixel.x + (look.extent * dpi), pixel.y}, 0.0, look.row, dpi), look, false, *list_->rows);
        });
    }

    auto drag() const [[clang::lifetimebound]] -> std::optional<const Drag&> { return state_ ? std::optional<const Drag&>{state_->drag} : std::nullopt; }

    auto normalized(double number) const -> std::expected<double, values::Rhino_error> {
        const auto active = drag();
        const auto allowed = [&] {
            return !scene::is_locked(*list_->rows, active->primary) && std::ranges::none_of(active->frames, [&](rhino_range range) { return scene::contains(range, active->primary); });
        };
        return values::require(active && allowed(), values::Rhino_error::declined).and_then([&] { return values::valid(number / scene::scale_of(format_of(*list_, active->primary))); });
    }

    std::shared_ptr<scene::List> list_;
    std::optional<scene::Scene&> drawing_;
    Hold state_{};
    bool travelled_{};
    std::optional<Caption> caption_{};
    scene::Clock::time_point last_at_;
    std::uint32_t document_;
};

}

// --- [CARRYING]

namespace {

auto picks_of(const CRhinoDoc& document, const CRhinoViewport& viewport, ON_2dPoint screen) -> CRhinoObjRefArray {
    CRhinoObjRefArray picked;
    std::ranges::for_each(context_at(viewport, screen), [&](CRhinoPickContext& context) {
        context.m_pick_mode = viewport.DisplayModeIsShaded() ? CRhinoPickContext::shaded_pick : CRhinoPickContext::wireframe_pick;
        context.m_bSkipSelected = false;
        context.UpdateClippingPlanes();
        document.PickObjects(context, picked, true);
    });
    return picked;
}

auto receiver_of(const CRhinoObjRefArray& picked, rhino_object_type onto) -> std::optional<CRhinoObjRef> {
    auto suitable = picked | std::views::filter([onto](const CRhinoObjRef& reference) {
        const CRhinoObject* const object = reference.Object();
        return object != nullptr && (static_cast<std::uint32_t>(object->ObjectType()) & onto) != 0U;
    });
    const auto taken = std::ranges::min_element(suitable, {}, [](const CRhinoObjRef& reference) static { return std::pair{reference.SelectionDistance(), -reference.SelectionDepth()}; });
    return taken == suitable.end() ? std::nullopt : std::optional{*taken};
}

class Carry_getter final : public CRhinoGetPoint {
public:
    Carry_getter(scene::Scene& state, std::shared_ptr<scene::List> list, const CRhinoDoc& document, std::uint32_t part, scene::Clock::time_point now)
        : state_{state}, list_{std::move(list)}, document_{document}, last_at_{now}, part_{part} {}

    auto last_at() const noexcept -> scene::Clock::time_point { return last_at_; }

    auto OnMouseMove(CRhinoViewport& viewport, UINT flags, const ON_3dPoint& point, const ON_2iPoint* window) -> void override {
        const scene::Clock::time_point now = scene::Clock::now();
        values::contain([&] {
            last_at_ = now;
            viewport_ = viewport.RuntimeSerialNumber();
            receiver_ = receiver(viewport, point, values::borrowed(window), now);
            CRhinoGetPoint::OnMouseMove(viewport, flags, point, window);
        });
    }

    auto DynamicDraw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& point) -> void override {
        const scene::Clock::time_point now = scene::Clock::now();
        values::contain([&] {
            last_at_ = now;
            std::ranges::for_each(input(), [&](const rhino_input& held) {
                scene::Evaluation& evaluation = scene::evaluation_of(*list_, pipeline, now);
                std::ranges::for_each(receiver_.and_then([](const CRhinoObjRef& reference) { return values::borrowed(reference.Object()); }),
                    [&](const CRhinoObject& object) { pipeline.DrawObject(&object, nullptr, scene::style_look_of(*list_, evaluation, held.candidate_style, rhino_style_state_hover).stroke); });
                pipeline.PushModelTransform(pipeline.ModelTransform() * ON_Xform::TranslationTransformation(point - evaluation.placements[part_].frame.origin));
                const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopModelTransform(); }};
                return scene::draw(*list_, state_, pipeline, scene::Selection{.parts = rhino_range{.first = part_, .count = 1U}}, now);
            });
            CRhinoGetPoint::DynamicDraw(pipeline, point);
        });
    }

    auto received() -> std::optional<CRhinoObjRef> {
        const CRhinoView* const view = View();
        const CRhinoViewport* const last = CRhinoViewport::FromRuntimeSerialNumber(viewport_);
        const auto viewport = values::borrowed<const CRhinoViewport>(view == nullptr ? nullptr : last != nullptr && last->ParentView() == view ? last : &view->ActiveViewport());
        const ON_2iPoint window = Point2d();
        return viewport.and_then([&](const CRhinoViewport& shown) { return receiver(shown, Point(), values::borrowed(window != ON_2iPoint::Unset ? &window : nullptr), last_at_); });
    }

private:
    auto input() const [[clang::lifetimebound]] -> std::optional<const rhino_input&> { return input_at(*list_, part_, rhino_input_kind_carry); }

    auto receiver(const CRhinoViewport& viewport, const ON_3dPoint& point, std::optional<const ON_2iPoint&> window, scene::Clock::time_point now) -> std::optional<CRhinoObjRef> {
        const auto picked = pointer_at(viewport, point, *this, now, window).transform([&](const Pointer& pointer) { return picks_of(document_, viewport, pointer.screen); });
        auto receiver = picked ? input().and_then([&](const rhino_input& held) { return receiver_of(*picked, held.onto); }) : std::nullopt;
        mark_fault(*list_, picked && picked->Count() > 0 && !receiver, now);
        return receiver;
    }

    scene::Scene& state_;
    std::shared_ptr<scene::List> list_;
    const CRhinoDoc& document_;
    std::optional<CRhinoObjRef> receiver_;
    scene::Clock::time_point last_at_;
    std::uint32_t part_;
    unsigned int viewport_{};
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROUTES]

namespace {

auto accepts(CRhinoGet::result result) noexcept -> bool { return result == CRhinoGet::point || result == CRhinoGet::number || result == CRhinoGet::nothing; }

auto hold(const std::shared_ptr<scene::List>& list, std::uint32_t part, const CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now)
    -> std::optional<CRhinoCommand::result> {
    const std::uint32_t serial = document.RuntimeSerialNumber();
    const Pointer pointer = pointer_of(mouse, mouse.MousePosition3d(), now);
    const auto run = [&](Hold held) {
        const Settings& settings = held->drag->settings;
        Drag_subject subject{list, std::nullopt, serial, now};
        subject.take(std::move(held));
        const auto answer =
            Defined_drag::run(subject, serial, settings).and_then([&subject](const Drag_result& ended) { return subject.accept_number(ended.number).transform([&ended] { return ended; }); });
        const bool travelled = subject.travelled();
        Hold moved = subject.release();
        const auto close = [&](const Drag_result& ended) -> std::optional<CRhinoCommand::result> {
            const auto kept = [&] { return accepts(ended.result) ? result_of(drop(std::move(moved), subject.last_at())) : ended.command; };
            return ended.result == CRhinoGet::point && !travelled ? std::nullopt : std::optional{kept()};
        };
        return answer.transform(close).or_else(
            [](values::Rhino_error refusal) { return std::expected<std::optional<CRhinoCommand::result>, values::Rhino_error>{result_of(std::unexpected{refusal})}; });
    };
    const auto outcome =
        values::present(mouse.Viewport(), values::Rhino_error::missing).and_then([&](const CRhinoViewport& viewport) { return press(list, part, pointer, serial, viewport); }).and_then(run);
    return outcome ? *outcome : std::optional{outcome.error() == values::Rhino_error::declined ? CRhinoCommand::nothing : CRhinoCommand::failure};
}

auto carry(scene::Scene& state, const std::shared_ptr<scene::List>& list, std::uint32_t part, const CRhinoDoc& document, scene::Clock::time_point now) -> std::optional<CRhinoCommand::result> {
    const rhino_range tooltip = list->rows->parts[part].tooltip;
    Carry_getter getter{state, list, document, part, now};
    getter.SetDocument(document.RuntimeSerialNumber());
    const auto prompt = tooltip.count == 0U ? std::nullopt : std::optional<const ON_wString&>{scene::text_of(*list->rows, tooltip)};
    std::ranges::for_each(prompt, [&](const ON_wString& text) { getter.SetCommandPrompt(text); });
    getter.PermitObjectSnap(FALSE);
    interact(*list, now, [part](scene::Interaction& next) { next.pressed = scene::Press{.part = part, .faulted = false}; });
    const bool pointed = getter.GetPoint(nullptr, true) == CRhinoGet::point;
    const std::optional<CRhinoObjRef> receiver = pointed ? getter.received() : std::nullopt;
    const auto ran = receiver.and_then([](const CRhinoObjRef& reference) { return values::borrowed(reference.Object()); }).and_then([&](const CRhinoObject& object) {
        return input_at(*list, part, rhino_input_kind_carry).transform([&](const rhino_input& held) {
            return result_of(raise(*list, {.point = getter.Point(), .object = values::identity_of(object), .edit = held.edit, .kind = rhino_display_event_kind_ran}));
        });
    });
    interact(*list, getter.last_at(), [](scene::Interaction& next) { next.pressed.reset(); });
    return ran.or_else([&] { return std::optional{pointed ? CRhinoCommand::nothing : getter.CommandResult()}; });
}

auto window_pick_of(CRhinoView& view, const ON_4iRect& rectangle) -> std::optional<CRhinoPickContext> {
    const CRhinoViewport& viewport = view.ActiveViewport();
    ON_2iPoint low{rectangle.left, rectangle.top};
    ON_2iPoint high{rectangle.right, rectangle.bottom};
    viewport.ClientToScreenPort(low);
    viewport.ClientToScreenPort(high);
    CRhinoPickContext context;
    return (viewport.SetClippingRegionTransformation(ON_4iRect{low.x, low.y, high.x, high.y}, context.m_pick_region) ? std::optional{context} : std::nullopt).transform([&](CRhinoPickContext held) {
        held.m_view = &view;
        held.m_pick_style = CRhinoPickContext::window_pick;
        held.UpdateClippingPlanes();
        return held;
    });
}

auto enclose(const std::shared_ptr<scene::List>& list, std::uint32_t part, const CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now)
    -> std::optional<CRhinoCommand::result> {
    const std::uint32_t keys = modifiers();
    const auto chooses = [keys](
                             bool selected, bool inside) { return (keys & NSEventModifierFlagCommand) != 0U ? selected && !inside : inside || (selected && (keys & NSEventModifierFlagShift) != 0U); };
    const ON_2fPoint client = mouse.MousePositionDP();
    const POINT corner{.x = static_cast<decltype(POINT::x)>(std::lround(client.x)), .y = static_cast<decltype(POINT::y)>(std::lround(client.y))};
    CRhinoGetPoint getter;
    getter.SetDocument(document.RuntimeSerialNumber());
    const bool drawn = getter.Get2dRectangle(mouse.View(), &corner) == CRhinoGet::rect2d;
    const auto picked = [&](const rhino_input& input, const CRhinoPickContext& context, const CRhinoDisplayPipeline& pipeline) {
        const scene::Reader reader{*list, scene::evaluation_of(*list, pipeline, now), part};
        const std::span<const rhino_join> members = scene::slice(list->rows->joins, input.joins);
        const std::vector<std::uint32_t> flags = members | std::views::transform(&rhino_join::component) | std::ranges::to<std::vector>();
        const std::vector<ON_COMPONENT_INDEX> components = scene::enclosed(reader, context);
        const std::uint64_t defined = list->defined;
        const std::uint32_t edit = input.edit;
        const auto writable = [&](const auto& entry) { return !scene::is_locked(*list->rows, std::get<1>(entry).component); };
        const auto flagged = press(list, flags, document.RuntimeSerialNumber())
                                 .transform([&](Hold held) {
                                     const auto places = places_of(reader, input.places) | std::ranges::to<std::vector>();
                                     return values::each(std::views::zip(places, members) | std::views::filter(writable), [&](const auto& entry) {
                                         const auto& [place, join] = entry;
                                         double depth = 0.0;
                                         double distance = 0.0;
                                         const bool inside = context.PickPoint(reader.placement().frame.sized * place, &depth, &distance);
                                         return apply_move(*held, join.component, chooses(scene::equal(list->values[join.component].current, 1.0), inside) ? 1.0 : 0.0, now);
                                     }).and_then([&] { return drop(std::move(held), now); });
                                 })
                                 .value_or(std::expected<void, values::Rhino_error>{});
        return result_of(flagged.and_then([&] {
            return values::each(components, [&](const ON_COMPONENT_INDEX& component) {
                return list->current(defined) ? raise(*list, {.component = std::bit_cast<rhino_component_index>(component), .edit = edit, .kind = rhino_display_event_kind_ran})
                                              : std::expected<void, values::Rhino_error>{};
            });
        }));
    };
    const auto selected = [&](const rhino_input& input) {
        return values::borrowed(drawn ? getter.View() : nullptr)
            .and_then([&](CRhinoView& view) {
                return window_pick_of(view, getter.Rectangle2d()).and_then([&](const CRhinoPickContext& context) {
                    return values::borrowed(view.ActiveViewport().DisplayPipeline()).transform([&](const CRhinoDisplayPipeline& pipeline) { return picked(input, context, pipeline); });
                });
            })
            .value_or(getter.CommandResult());
    };
    return input_at(*list, part, rhino_input_kind_enclose).transform(selected).value_or(CRhinoCommand::nothing);
}

auto enter_number(const std::shared_ptr<scene::List>& list, double number, std::uint32_t document, scene::Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    const std::optional<std::uint32_t> component = fallback_of(*list).and_then([&list](std::uint32_t part) { return step_of(*list, part); });
    return component
        .transform([&](std::uint32_t selected) {
            return press(list, std::array{selected}, document).and_then([&](Hold held) {
                return apply_move(*held, selected, number / scene::scale_of(format_of(*list, selected)), now).and_then([&] { return drop(std::move(held), now); });
            });
        })
        .value_or(std::expected<void, values::Rhino_error>{});
}

auto revert(scene::List& list, std::span<const double> start, std::uint32_t document) -> void {
    const auto values = start.size() == list.values.size() ? start : std::span<const double>{};
    std::ranges::for_each(scene::indices_of(values), [&](std::uint32_t component) { scene::track(list, component, values[component], values[component]); });
    scene::hold(list);
    notify(list, {.object = {.document = document, .id = {}}, .kind = rhino_display_event_kind_canceled});
    scene::redraw(list);
}

auto step_gizmo(scene::Scene& state, const std::shared_ptr<scene::List>& list, std::span<const double> start, std::uint32_t serial, scene::Clock::time_point& cursor)
    -> std::optional<std::expected<void, values::Rhino_error>> {
    Drag_subject subject{list, state, serial, cursor};
    const auto answer = Defined_drag::run(subject, serial);
    cursor = subject.last_at();
    const auto number = answer ? answer->number : std::nullopt;
    const auto typed = subject.accept_number(number);
    Hold held = subject.release();
    const auto interrupted = [&](values::Rhino_error refusal) {
        dismiss(std::move(held), cursor);
        revert(*list, start, serial);
        return std::optional{std::expected<void, values::Rhino_error>{std::unexpected{refusal}}};
    };
    const auto advanced = [&](CRhinoGet::result result) -> std::optional<std::expected<void, values::Rhino_error>> {
        const std::expected<void, values::Rhino_error> placed =
            held ? typed.and_then([&] { return drop(std::move(held), cursor); })
                 : number.transform([&](double value) { return enter_number(list, value, serial, cursor); }).value_or(std::expected<void, values::Rhino_error>{});
        return result == CRhinoGet::nothing || placed.error_or(values::Rhino_error::declined) != values::Rhino_error::declined ? std::optional{placed} : std::nullopt;
    };
    const auto proceed = [&](const Drag_result& ended) { return accepts(ended.result) ? advanced(ended.result) : interrupted(refusal_of(ended.command)); };
    return answer ? proceed(*answer) : interrupted(answer.error());
}

}

auto gizmo(scene::Scene& state, std::shared_ptr<scene::List> list, const CRhinoDoc& document, scene::Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    const std::uint32_t serial = document.RuntimeSerialNumber();
    const std::vector<double> start = scene::values_of(*list, &scene::Value::current);
    return values::require(std::ranges::any_of(list->rows->parts, [](const rhino_part& part) { return part.input.kind == rhino_input_kind_hold; }), values::Rhino_error::declined).and_then([&] {
        scene::Clock::time_point cursor = now;
        return settle([&] { return step_gizmo(state, list, start, serial, cursor); });
    });
}

auto drag(scene::Scene& state, const std::shared_ptr<scene::List>& list, std::uint32_t part, const CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now)
    -> std::optional<CRhinoCommand::result> {
    const std::vector<rhino_part>& parts = list->rows->parts;
    switch (part < parts.size() ? parts[part].input.kind : rhino_input_kind_passive) {
    case rhino_input_kind_hold:
        return hold(list, part, document, mouse, now);
    case rhino_input_kind_enclose:
        return enclose(list, part, document, mouse, now);
    case rhino_input_kind_carry:
        return carry(state, list, part, document, now);
    case rhino_input_kind_passive:
    case rhino_input_kind_press:
    case rhino_input_kind_choose:
        return CRhinoCommand::nothing;
    }
    __builtin_verbose_trap("gestures", "input kind outside rhino_input_kind");
}

}
