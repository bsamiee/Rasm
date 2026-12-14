#include "rhino/interactive/gestures/drags.hpp"

#import <AppKit/NSApplication.h>
#import <AppKit/NSEvent.h>
#import <AppKit/NSView.h>
#import <Foundation/NSGeometry.h>
#import <Foundation/NSProcessInfo.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/main_thread.hpp"
#include "rhino/core/runtime.h"
#include "rhino/core/status.hpp"
#include "rhino/interactive/input.h"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/screen.hpp"

namespace rasm::rhino::input {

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
        const auto following = borrowed(lowered.get()).and_then([](scene::List& held) {
            return borrowed(magic_enum::enum_flags_test(held.rows->presence, rasm_rhino_presence_flags_follows) && !held.pending ? &held : nullptr);
        });
        std::ranges::for_each(following, [this](scene::List& held) {
            const std::expected<void, Refusal> outcome = raise(held, {.kind = rasm_rhino_display_event_kind_moved});
            mark_fault(held, outcome.error_or(Refusal::declined) == Refusal::declined ? std::optional{!outcome} : std::nullopt, marked);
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
        contain([&loop] { loop->lower(); });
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

// --- [POINTERS]

namespace {

auto dpi_of(const CRhinoViewport& viewport) -> std::expected<double, Refusal> { return present(viewport.DisplayPipeline(), Refusal::missing).transform(scene::dpi_of); }

auto port_of(const CRhinoViewport& viewport, ON_2iPoint window) -> ON_2dPoint {
    viewport.ClientToScreenPort(window);
    return ON_2dPoint{static_cast<double>(window.x), static_cast<double>(window.y)};
}

auto modifiers_of(NSEvent* event) -> std::uint32_t { return static_cast<std::uint32_t>(event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask); }

auto pressure_of(NSEvent* event) -> std::optional<double> { return event.type == NSEventTypeLeftMouseDragged ? std::optional{static_cast<double>(event.pressure)} : std::nullopt; }

auto pointer_from(ON_2dPoint screen, const ON_3dPoint& point, const ON_Line& ray, std::optional<const CRhinoGetPoint&> getter, NSEvent* event, scene::Clock::time_point now) -> Pointer {
    double number = ON_UNSET_VALUE;
    return {
        .point = point,
        .ray = ray,
        .screen = screen,
        .snap = getter.and_then([](const CRhinoGetPoint& held) {
            const CRhinoSnapEvent& snap = held.SnapEvent();
            return snap.m_snap_mode == CRhinoAppSettings::os_none || !snap.m_snap___point.IsValid() ? std::nullopt : std::optional{Snap_mark{.point = snap.m_snap___point, .mode = snap.m_snap_mode}};
        }),
        .typed = getter && getter->NumberPreview(&number) ? std::optional{number} : std::nullopt,
        .pressure = pressure_of(event),
        .at = now,
        .modifiers = modifiers_of(event),
    };
}

auto pointer_through(const CRhinoViewport& viewport, ON_2dPoint screen, std::optional<ON_3dPoint> point, std::optional<const CRhinoGetPoint&> getter, NSEvent* event, scene::Clock::time_point now)
    -> std::expected<Pointer, Refusal> {
    ON_Line ray;
    return require(viewport.VP().GetFrustumLine(screen.x, screen.y, ray) && ray.IsValid(), Refusal::missing).and_then([&] {
        const ON_3dPoint world = point ? *point : ray.ClosestPointTo(viewport.VP().TargetPoint());
        return require(world.IsValid(), Refusal::invalid).transform([&] { return pointer_from(screen, world, ray, getter, event, now); });
    });
}

}

// --- [GETTERS]

Resolver::Resolver(const Settings& settings, std::uint32_t document)
    : exclusions_{settings} {
    getter_.SetDocument(document);
    configured_ = apply(settings, getter_).transform([&] {
        std::ranges::for_each(settings.previews, [this](const CRhinoObjRef& preview) { previews_.AddObject(preview); });
        previews_.EnableDisplayFeedback(true);
    });
}

Resolver::~Resolver() { previews_.EnableDisplayFeedback(false); }

auto Resolver::at(const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now) -> std::expected<Pointer, Refusal> {
    return configured_.and_then([&] { return present(mouse.View(), Refusal::missing); }).and_then([&](CRhinoView& view) {
        return require(view.DocumentRuntimeSerialNumber() == getter_.DocumentRuntimeSerialNumber() && mouse.Viewport() == &view.ActiveViewport(), Refusal::mismatched).and_then([&] {
            const ON_2dPoint screen{mouse.MousePositionDP()};
            const ON_3dPoint device{screen.x, screen.y, 0.0};
            const ON_Line ray = mouse.MouseFrustumLine();
            NSEvent* const event = NSApp.currentEvent;
            ON_3dPoint world;
            return require(
                screen.IsValid() && ray.IsValid() && getter_.GetView3dPoint(1U, view, modifiers_of(event), device, ray, world) && world.IsValid() && exclusions_.allows(getter_), Refusal::declined)
                .transform([&] { return pointer_from(screen, world, ray, getter_, event, now); });
        });
    });
}

auto Resolver::preview(const ON_Xform& xform) -> void { previews_.UpdateDisplayFeedbackXform(xform); }

Subject::~Subject() = default;

namespace {

auto tip_of(const Pane& pane) -> std::optional<Pane> { return pane.drawn || !RhinoApp().AppSettings().CursorToolTipSettings().m_bEnableCursorToolTips ? std::nullopt : std::optional{pane}; }

}

auto Defined_drag::run(Subject& subject, std::uint32_t document, std::optional<const Settings&> pressed) -> std::expected<Drag_result, Refusal> {
    Defined_drag getter{subject};
    getter.SetDocument(document);
    getter.AcceptNothing(pressed ? FALSE : TRUE);
    return pressed.transform([&getter](const Settings& settings) { return getter.configure(settings); }).value_or(std::expected<void, Refusal>{}).and_then([&getter] {
        return getter.get(scene::Clock::now);
    });
}

auto Defined_drag::get(decltype(scene::Clock::now)& clock) -> std::expected<Drag_result, Refusal> {
    const Protected_region region;
    const bool feedback = ObjectList().DisplayFeedbackEnabled();
    show_feedback(true);
    const boost::scope::scope_exit stopped{[this, feedback] noexcept {
        contain([&] { show_feedback(feedback); });
        contain([&] { ResetGrips(false); });
    }};
    const CRhinoGet::result result = GetPoint(nullptr, true);
    const Drag_result ended{
        .result = result,
        .command = CommandResult(),
        .number = result == CRhinoGet::number ? std::optional{Number()} : std::nullopt,
        .view = borrowed(View()),
    };
    const auto complete = [&](CRhinoViewport& viewport) {
        const ON_2iPoint window = Point2d();
        return sample(viewport, Point(), borrowed(window == ON_2iPoint::Unset ? nullptr : &window), clock()).and_then([&](const Sampled& final) {
            const auto settled = [&](const Sampled& prior) {
                Pointer held = prior.pointer;
                held.at = final.pointer.at;
                return prior.viewport == final.viewport && held == final.pointer ? prior.motion : std::nullopt;
            };
            const auto known = sampled_.transform(settled).value_or(std::nullopt);
            return known ? *known : subject_.on_move(viewport, final.pointer);
        });
    };
    const auto finish = [&] {
        CRhinoViewport* const viewport = ended.view ? &ended.view->ActiveViewport() : sampled_ ? CRhinoViewport::FromRuntimeSerialNumber(sampled_->viewport) : nullptr;
        return present(viewport, Refusal::missing).and_then(complete).transform([&ended](const std::optional<ON_Xform>& motion) {
            Drag_result placed = ended;
            placed.transform = motion;
            return placed;
        });
    };
    return result == CRhinoGet::point ? contain(std::unexpected{Refusal::failed}, finish) : std::expected<Drag_result, Refusal>{ended};
}

auto Defined_drag::sample(const CRhinoViewport& viewport, const ON_3dPoint& point, std::optional<const ON_2iPoint&> window, scene::Clock::time_point now) const -> std::expected<Sampled, Refusal> {
    return require(exclusions_.allows(*this), Refusal::declined)
        .and_then([&] { return window ? pointer_through(viewport, port_of(viewport, *window), point, *this, NSApp.currentEvent, now) : pointer_at(viewport, point, *this, now); })
        .transform([&](Pointer taken) { return Sampled{.pointer = std::move(taken), .viewport = viewport.RuntimeSerialNumber()}; });
}

auto Defined_drag::CalculateTransform(CRhinoViewport& viewport, const ON_3dPoint&, ON_Xform& xform) -> BOOL32 {
    const auto calculate = [&] -> BOOL32 {
        sampled_->motion = sampled_->motion.or_else([&] { return std::optional{contain(std::unexpected{Refusal::failed}, [&] { return subject_.on_move(viewport, sampled_->pointer); })}; });
        const auto moved = sampled_->motion->value_or(std::nullopt);
        xform = moved.value_or(xform);
        return moved ? TRUE : FALSE;
    };
    return sampled_ && sampled_->viewport == viewport.RuntimeSerialNumber() ? calculate() : FALSE;
}

auto Defined_drag::OnMouseDown(CRhinoViewport& viewport, UINT, const ON_3dPoint& point, const ON_2iPoint* window) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    contain([&] {
        sampled_ = sample(viewport, point, borrowed(window), now);
        return sampled_.transform([&](const Sampled& pressed) {
            subject_.on_press(*this, viewport, pressed.pointer);
            show_feedback(true);
        });
    });
}

auto Defined_drag::OnMouseMove(CRhinoViewport& viewport, UINT flags, const ON_3dPoint& point, const ON_2iPoint* window) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    contain([&] {
        sampled_ = sample(viewport, point, borrowed(window), now);
        CRhinoGetXform::OnMouseMove(viewport, flags, point, window);
        const auto pane = subject_.pane();
        std::ranges::for_each(pane, [](const Pane& shown) {
            const auto write = shown.distance ? +[](double value) static { RhinoApp().SetStatusBarDistancePane(value); } : +[](double value) static { RhinoApp().SetStatusBarNumberPane(value); };
            write(shown.value);
        });
        std::ranges::for_each(pane.and_then(tip_of), [](const Pane& tip) { RhinoApp().SetCursorToolTipNumberPane(tip.value, tip.distance); });
    });
}

auto Defined_drag::DynamicDraw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& point) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    contain([&] {
        subject_.on_draw(pipeline, point, now);
        CRhinoGetXform::DynamicDraw(pipeline, point);
    });
}

// --- [SUBJECTS]

namespace {

auto format_of(const scene::List& list [[clang::lifetimebound]], std::uint32_t component) -> const rasm_rhino_format& { return list.rows->formats[list.rows->components[component].format]; }

auto input_at(const scene::List& list [[clang::lifetimebound]], std::uint32_t part, rasm_rhino_input_kind kind) -> std::optional<const rasm_rhino_input&> {
    const std::vector<rasm_rhino_part>& parts = list.rows->parts;
    return borrowed(!list.pending && part < parts.size() && parts[part].input.kind == kind ? &parts[part].input : nullptr);
}

auto step_of(const scene::List& list, std::uint32_t part) -> std::optional<std::uint32_t> {
    const rasm_rhino_range step = list.rows->parts[part].step;
    return step.count == 0U ? std::nullopt : std::optional{step.first};
}

auto fallback_of(const scene::List& list) -> std::optional<std::uint32_t> {
    auto holds = scene::indices_of(list.rows->parts) | std::views::filter([&list](std::uint32_t part) { return list.rows->parts[part].input.kind == rasm_rhino_input_kind_hold; });
    return list.interaction.focused.or_else([&holds] -> std::optional<std::uint32_t> {
        const auto first = std::ranges::begin(holds);
        return first != std::ranges::end(holds) && std::ranges::next(first) == std::ranges::end(holds) ? std::optional{*first} : std::nullopt;
    });
}

auto guide(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& from, const ON_3dPoint& to) -> void {
    const ON_Color prior = pipeline.SetObjectColor(RhinoApp().AppSettings().TrackingColor());
    const boost::scope::scope_exit restored{[&] noexcept { pipeline.SetObjectColor(prior); }};
    pipeline.DrawDottedLine(from, to);
}

}

// --- [MODELS] --------------------------------------------------------------------------

namespace {

struct Active_drag {
    Hold held;
    std::optional<ON_2dPoint> origin;
};

}

// --- [SERVICES] ------------------------------------------------------------------------

namespace {

auto moved_past_threshold(const ON_2dPoint& origin, const CRhinoViewport& viewport, const Pointer& pointer) -> bool {
    const double tolerance = RhinoApp().AppSettings().MouseSettings().m_mouse_move_grip_tol;
    return pointer.typed.has_value() || dpi_of(viewport).transform([&](double dpi) { return origin.DistanceTo(pointer.screen) > tolerance * dpi; }).value_or(false);
}

class Drag_subject final : public Subject {
public:
    Drag_subject(std::shared_ptr<scene::List> list, std::optional<scene::State&> drawing, std::uint32_t document, scene::Clock::time_point now)
        : list_{std::move(list)}, drawing_{drawing}, last_at_{now}, document_{document} {}

    auto last_at() const noexcept -> scene::Clock::time_point { return last_at_; }

    // --- [PRESSING]

    auto on_press(Defined_drag& getter, CRhinoViewport& viewport, const Pointer& pointer) -> void override {
        last_at_ = pointer.at;
        const auto pick = [&] {
            return scene::pick(*list_, viewport, pointer.screen, scene::Selection{.inputs = hold_inputs}).transform([](const scene::Hit& hit) { return hit.part; }).or_else([this] {
                return fallback_of(*list_);
            });
        };
        const auto configure = [&](Hold active) {
            boost::scope::scope_exit cleared{[&getter] noexcept { contain([&getter] { getter.ClearConstraints(); }); }};
            return getter.configure(active->drag->settings).transform([&] {
                cleared.set_active(false);
                return std::move(active);
            });
        };
        const auto part = state_ ? std::nullopt : pick();
        std::ranges::for_each(part,
            [&](std::uint32_t chosen) { return press(list_, chosen, viewport, pointer, document_).and_then(configure).transform([&](Hold active) { take(std::move(active), pointer.screen); }); });
    }

    auto take(Hold held, ON_2dPoint origin) -> void { state_ = Active_drag{.held = std::move(held), .origin = origin}; }

    auto release() -> Hold {
        return std::exchange(state_, std::nullopt).transform([](Active_drag active) { return std::move(active.held); }).value_or(Hold{});
    }

    auto accept_number(double number) -> std::expected<void, Refusal> {
        return present(state_ ? &*state_ : nullptr, Refusal::declined).and_then([&](Active_drag& active) {
            return number_component()
                .transform([&](std::uint32_t component) {
                    return valid(number / scene::scale_of(format_of(*list_, component))).and_then([&](double value) { return apply_move(*active.held, component, value, last_at_); });
                })
                .value_or(std::unexpected{Refusal::declined});
        });
    }

    // --- [MOVING]

    auto on_move(CRhinoViewport& viewport, const Pointer& pointer) -> std::expected<std::optional<ON_Xform>, Refusal> override {
        last_at_ = pointer.at;
        const auto update = [&](Active_drag& active) {
            active.origin.reset();
            Pointer typed = pointer;
            typed.typed = pointer.typed.and_then([this](double number) {
                return number_component().and_then([&](std::uint32_t component) {
                    const double normalized = number / scene::scale_of(format_of(*list_, component));
                    return ON_IsValid(normalized) ? std::optional{normalized} : std::nullopt;
                });
            });
            return apply_move(*active.held, viewport, typed).transform([](ON_Xform xform) { return std::optional{xform}; });
        };
        return state_
            .transform([&](Active_drag& active) -> std::expected<std::optional<ON_Xform>, Refusal> {
                const bool waiting = active.origin && !moved_past_threshold(*active.origin, viewport, pointer);
                return waiting ? std::optional{ON_Xform::IdentityTransformation} : update(active);
            })
            .value_or(std::optional<ON_Xform>{});
    }

    // --- [SHOWING]

    auto on_draw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint&, scene::Clock::time_point now) -> void override {
        last_at_ = now;
        const bool drawn = drawing_.transform([&](scene::State& drawing) { return scene::draw(*list_, drawing, pipeline, scene::Selection{}, now).has_value(); }).value_or(true);
        const auto shown = [&] { return drawn ? drag() : std::nullopt; };
        std::ranges::for_each(shown(), [&](const Drag& active) {
            scene::Evaluation& evaluation = scene::evaluation_of(*list_, pipeline, now);
            std::ranges::for_each(active.capture, [&](const Capture& capture) { show(pipeline, evaluation, active, capture, now); });
            const auto stopped = [&] { return active.clamped ? std::optional{evaluation.placements[active.part].frame.origin} : std::nullopt; };
            std::ranges::for_each(stopped(), [&](const ON_3dPoint& origin) { guide(pipeline, origin, active.sampled); });
        });
    }

    auto pane() const -> std::optional<Pane> override {
        return component().transform([this](std::uint32_t component) {
            const rasm_rhino_format& format = format_of(*list_, component);
            return Pane{
                .value = list_->values[component].current * scene::scale_of(format),
                .distance = format.kind == rasm_rhino_format_kind_length,
                .drawn = drag().transform([this](const Drag& held) { return list_->rows->parts[held.part].readout.count != 0U; }).value_or(false),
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
        guide(pipeline, active.sampled, capture.at);
        pipeline.DrawActivePoint(capture.at);
        const auto named = [&] {
            ON_Xform screen;
            return !capture.name.IsEmpty() && pipeline.VP().GetXform(ON::world_cs, ON::screen_cs, screen) ? std::optional{screen * capture.at} : std::nullopt;
        };
        std::ranges::for_each(named(), [&](const ON_3dPoint& pixel) {
            const scene::Look look = scene::look_of(scene::Reader{*list_, evaluation, active.part}, now);
            const double dpi = scene::dpi_of(pipeline);
            const scene::Run& run = measured(caption_, {.text = capture.name, .rows = list_->rows, .style = &look.row.get(), .measures = {look.font_size, dpi}});
            scene::label(pipeline, run, scene::anchor_of(run, ON_2dPoint{pixel.x + (look.extent * dpi), pixel.y}, 0.0, look.row, dpi), look, false);
        });
    }

    auto drag() const [[clang::lifetimebound]] -> std::optional<const Drag&> {
        return state_.and_then([](const Active_drag& active) { return std::optional<const Drag&>{active.held->drag}; });
    }

    auto component() const -> std::optional<std::uint32_t> {
        return drag().transform([](const Drag& active) { return active.primary; });
    }

    auto number_component() const -> std::optional<std::uint32_t> {
        const auto active = drag();
        return component().and_then([&](std::uint32_t component) {
            const bool frame = active && std::ranges::any_of(active->frames, [component](rasm_rhino_range range) { return scene::contains(range, component); });
            return frame || scene::is_locked(*list_->rows, component) ? std::nullopt : std::optional{component};
        });
    }

    std::shared_ptr<scene::List> list_;
    std::optional<scene::State&> drawing_;
    std::optional<Active_drag> state_;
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

auto receiver_of(const CRhinoObjRefArray& picked, rasm_rhino_object_type onto) -> std::optional<CRhinoObjRef> {
    auto suitable = picked | std::views::filter([onto](const CRhinoObjRef& reference) {
        const CRhinoObject* const object = reference.Object();
        return object != nullptr && (static_cast<std::uint32_t>(object->ObjectType()) & onto) != 0U;
    });
    const auto taken = std::ranges::min_element(suitable, {}, [](const CRhinoObjRef& reference) static { return std::pair{reference.SelectionDistance(), -reference.SelectionDepth()}; });
    return taken == suitable.end() ? std::nullopt : std::optional{*taken};
}

class Carry_getter final : public CRhinoGetPoint {
public:
    Carry_getter(scene::State& state, std::shared_ptr<scene::List> list, const CRhinoDoc& document, std::uint32_t part, scene::Clock::time_point now)
        : state_{state}, list_{std::move(list)}, document_{document}, last_at_{now}, part_{part} {}

    auto last_at() const noexcept -> scene::Clock::time_point { return last_at_; }

    auto OnMouseMove(CRhinoViewport& viewport, UINT flags, const ON_3dPoint& point, const ON_2iPoint* window) -> void override {
        const scene::Clock::time_point now = scene::Clock::now();
        contain([&] {
            last_at_ = now;
            viewport_ = viewport.RuntimeSerialNumber();
            receiver_ = receiver(viewport, point, borrowed(window), now);
            CRhinoGetPoint::OnMouseMove(viewport, flags, point, window);
        });
    }

    auto DynamicDraw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& point) -> void override {
        const scene::Clock::time_point now = scene::Clock::now();
        contain([&] {
            last_at_ = now;
            CRhinoGetPoint::DynamicDraw(pipeline, point);
            std::ranges::for_each(input(), [&](const rasm_rhino_input& held) {
                scene::Evaluation& evaluation = scene::evaluation_of(*list_, pipeline, now);
                std::ranges::for_each(receiver_.and_then([](const CRhinoObjRef& reference) { return borrowed(reference.Object()); }),
                    [&](const CRhinoObject& object) { pipeline.DrawObject(&object, nullptr, scene::style_look_of(*list_, evaluation, held.candidate_style, rasm_rhino_style_state_hover).stroke); });
                pipeline.PushModelTransform(pipeline.ModelTransform() * ON_Xform::TranslationTransformation(point - evaluation.placements[part_].frame.origin));
                const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopModelTransform(); }};
                return scene::draw(*list_, state_, pipeline, scene::Selection{.parts = rasm_rhino_range{.first = part_, .count = 1U}}, now);
            });
        });
    }

    auto received() -> std::optional<CRhinoObjRef> {
        const CRhinoView* const view = View();
        const CRhinoViewport* const last = CRhinoViewport::FromRuntimeSerialNumber(viewport_);
        const auto viewport = borrowed<const CRhinoViewport>(view == nullptr ? nullptr : last != nullptr && last->ParentView() == view ? last : &view->ActiveViewport());
        const ON_2iPoint window = Point2d();
        return viewport.and_then([&](const CRhinoViewport& shown) { return receiver(shown, Point(), borrowed(window != ON_2iPoint::Unset ? &window : nullptr), last_at_); });
    }

private:
    auto input() const [[clang::lifetimebound]] -> std::optional<const rasm_rhino_input&> { return input_at(*list_, part_, rasm_rhino_input_kind_carry); }

    auto receiver(const CRhinoViewport& viewport, const ON_3dPoint& point, std::optional<const ON_2iPoint&> window, scene::Clock::time_point now) -> std::optional<CRhinoObjRef> {
        const auto screen =
            window ? std::expected<ON_2dPoint, Refusal>{port_of(viewport, *window)} : pointer_at(viewport, point, *this, now).transform([](const Pointer& pointer) { return pointer.screen; });
        const CRhinoObjRefArray picked = screen.transform([&](ON_2dPoint at) { return picks_of(document_, viewport, at); }).value_or(CRhinoObjRefArray{});
        auto receiver = input().and_then([&](const rasm_rhino_input& held) { return receiver_of(picked, held.onto); });
        mark_fault(*list_, picked.Count() > 0 && !receiver, now);
        return receiver;
    }

    scene::State& state_;
    std::shared_ptr<scene::List> list_;
    const CRhinoDoc& document_;
    std::optional<CRhinoObjRef> receiver_;
    scene::Clock::time_point last_at_;
    std::uint32_t part_;
    unsigned int viewport_{};
};

}

// --- [GESTURES]

struct Gesture {
    std::weak_ptr<scene::List> list;
    std::function<bool(std::uint32_t part, CRhinoDoc& document, scene::Clock::time_point now)> entered;
    std::function<void(Hold held, scene::Clock::time_point now)> ended;
    Hold held{};
    std::uint32_t document;
};

namespace {

auto view_under(std::uint32_t document, NSEvent* event) -> std::optional<CRhinoView&> {
    ON_SimpleArray<unsigned int> serials;
    CRhinoView::GetViewList(document, serials);
    auto views = serials | std::views::transform([](unsigned int serial) { return borrowed(CRhinoView::FromRuntimeSerialNumber(serial)); }) | std::views::join;
    const auto under = std::ranges::find_if(views, [event](const CRhinoView& view) {
        NSView* const shown = view.OSXView();
        return shown.window == event.window && [shown mouse:[shown convertPoint:event.locationInWindow fromView:nil] inRect:shown.bounds];
    });
    return under == std::ranges::end(views) ? std::nullopt : std::optional<CRhinoView&>{*under};
}

struct Change {
    double factor;
    double offset;
};

auto motion_for(const scene::List& list, std::uint32_t part, NSEvent* event) -> std::optional<const rasm_rhino_motion&> {
    const bool turns = event.type == NSEventTypeRotate;
    const auto kind = turns ? rasm_rhino_motion_kind_rotate : rasm_rhino_motion_kind_scale;
    const auto held = scene::drag_slice(*list.rows, part, list.rows->motions, &rasm_rhino_drag::motions);
    const auto found = std::ranges::find_if(
        held, [turns, kind](const rasm_rhino_motion& motion) { return motion.kind == kind && motion.axes != 0U && motion.components.count != 0U && (!turns || motion.components.count == 1U); });
    return found == held.end() ? std::nullopt : std::optional<const rasm_rhino_motion&>{*found};
}

auto change_of(const rasm_rhino_motion& motion, std::optional<const CRhinoView&> view, NSEvent* event) -> Change {
    const auto away = [&] {
        return view
               && plane_of(motion.plane)
                      .transform([&](const ON_Plane& plane) {
                          const std::array directions{plane.xaxis, plane.yaxis, plane.zaxis};
                          return directions[static_cast<std::size_t>(std::countr_zero(motion.axes))] * view->ActiveViewport().VP().CameraZ() < 0.0;
                      })
                      .value_or(false);
    };
    return event.type == NSEventTypeRotate ? Change{.factor = 1.0, .offset = ON_RadiansFromDegrees(static_cast<double>(away() ? -event.rotation : event.rotation))}
                                           : Change{.factor = 1.0 + event.magnification, .offset = 0.0};
}

auto pointer_over(const CRhinoView& view, NSEvent* event, scene::Clock::time_point now) -> std::expected<Pointer, Refusal> {
    NSView* const shown = view.OSXView();
    const NSPoint local = [shown convertPoint:event.locationInWindow fromView:nil];
    const CRhinoViewport& viewport = view.ActiveViewport();
    return dpi_of(viewport).and_then([&](double dpi) {
        const ON_2iPoint window{static_cast<int>(std::lround(local.x * dpi)), static_cast<int>(std::lround((shown.flipped ? local.y : NSHeight(shown.bounds) - local.y) * dpi))};
        return pointer_through(viewport, port_of(viewport, window), std::nullopt, std::nullopt, event, now);
    });
}

auto track_gesture(Gesture& gesture, const std::shared_ptr<scene::List>& list, std::uint32_t part, NSEvent* event, scene::Clock::time_point now) -> bool {
    const bool ended = (event.phase & NSEventPhaseEnded) != 0U;
    const bool over = ended || (event.phase & NSEventPhaseCancelled) != 0U;
    const auto view = view_under(gesture.document, event);
    const auto begin = [&](CRhinoView& shown) -> std::optional<Holding&> {
        gesture.held =
            pointer_over(shown, event, now).and_then([&](const Pointer& pointer) { return press(list, part, shown.ActiveViewport(), pointer, shown.DocumentRuntimeSerialNumber()); }).value_or(Hold{});
        return borrowed(gesture.held.get());
    };
    const auto steer = [&](Holding& held) {
        return motion_for(*list, part, event)
            .transform([&](const rasm_rhino_motion& motion) {
                const Change change = change_of(motion, view, event);
                return std::ranges::fold_left(scene::indices_of(motion.components), false, [&](bool moved, std::uint32_t component) {
                    return apply_move(held, component, std::fma(list->values[component].current, change.factor, change.offset), now).has_value() || moved;
                });
            })
            .value_or(false);
    };
    const auto finish = [&](Hold held) {
        const auto landing = [&] { return borrowed(ended ? &held : nullptr); };
        std::ranges::for_each(landing(), [&steer](Hold& landed) { return steer(*landed); });
        std::ranges::for_each(landing(), [&](Hold& landed) { std::invoke(gesture.ended, std::move(landed), now); });
        return true;
    };
    return over ? gesture.held && finish(std::exchange(gesture.held, Hold{})) : borrowed(gesture.held.get()).or_else([&] { return view.and_then(begin); }).transform(steer).value_or(false);
}

auto enter_pressed(const Gesture& gesture, std::uint32_t part, NSEvent* event, scene::Clock::time_point now) -> bool {
    return view_under(gesture.document, event)
        .and_then([](CRhinoView& view) { return borrowed(view.GetDocument()); })
        .transform([&](CRhinoDoc& document) { return std::invoke(gesture.entered, part, document, now); })
        .value_or(false);
}

auto handle_event(Gesture& gesture, NSEvent* event, scene::Clock::time_point now) -> bool {
    const std::shared_ptr<scene::List> list = gesture.list.lock();
    const bool presses = event.type == NSEventTypePressure;
    const auto deep = [&](std::uint32_t part) {
        const auto numeric = [&](std::uint32_t component) { return format_of(*list, component).kind != rasm_rhino_format_kind_item; };
        return !gesture.held && event.stage == 2 && std::isgreater(event.stageTransition, 0.0) && step_of(*list, part).transform(numeric).value_or(false);
    };
    const auto handle = [&](std::uint32_t part) {
        const Protected_region region;
        return presses ? enter_pressed(gesture, part, event, now) : track_gesture(gesture, list, part, event, now);
    };
    return borrowed(list.get())
        .and_then([&](const scene::List& shown) { return gesture.held                 ? gesture.held->part()
                                                         : !shown.interaction.pressed ? shown.interaction.hovered
                                                                                      : std::nullopt; })
        .and_then([&](std::uint32_t part) { return (presses ? deep(part) : gesture.held || motion_for(*list, part, event)) ? std::optional{part} : std::nullopt; })
        .transform(handle)
        .value_or(false);
}

}

Gestures::Gestures(std::weak_ptr<scene::List> list,
    std::uint32_t document,
    std::function<bool(std::uint32_t part, CRhinoDoc& document, scene::Clock::time_point now)> entered,
    std::function<void(Hold held, scene::Clock::time_point now)> ended)
    : gesture_(std::make_shared<Gesture>(Gesture{
          .list = std::move(list),
          .entered = std::move(entered),
          .ended = std::move(ended),
          .document = document,
      })) {
    const std::shared_ptr<Gesture> gesture = gesture_;
    monitor_ = monitor_of(NSEventMaskRotate | NSEventMaskMagnify | NSEventMaskPressure, [gesture](NSEvent* event, scene::Clock::time_point now) { return handle_event(*gesture, event, now); });
}

Gestures::~Gestures() {
    monitor_.reset();
    gesture_->held.reset();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [POINTERS]

auto monitor_of(NSEventMask mask, std::function<bool(NSEvent* _Nonnull, scene::Clock::time_point)> consumes) -> boost::scope::unique_resource<id, Remove_monitor> {
    const auto held = std::make_shared<const std::function<bool(NSEvent* _Nonnull, scene::Clock::time_point)>>(std::move(consumes));
    const id monitor = [NSEvent addLocalMonitorForEventsMatchingMask:mask
                                                             handler:^NSEvent* _Nullable(NSEvent* _Nonnull event) {
                                                                 const auto now = scene::Clock::after(scene::Clock::now(), event.timestamp - NSProcessInfo.processInfo.systemUptime);
                                                                 return contain(false, [held, event, now] { return std::invoke(*held, event, now); }) ? nil : event;
                                                             }];
    return boost::scope::make_unique_resource_checked(monitor, static_cast<id>(nil), Remove_monitor{});
}

auto measured(std::optional<Caption>& held, const Caption_key& caption) -> const scene::Run& {
    return scene::current(held, caption, [](const Caption_key& key) { return scene::measure(key.text, *key.rows, *key.style, key.measures[0], key.measures[1]); }).run;
}

auto modifiers() -> std::uint32_t { return modifiers_of(NSApp.currentEvent); }

auto pointer_of(const CRhinoMouseEventArgs& mouse, const ON_3dPoint& point, scene::Clock::time_point now) -> Pointer {
    return pointer_from(ON_2dPoint{mouse.MousePositionDP()}, point, mouse.MouseFrustumLine(), std::nullopt, NSApp.currentEvent, now);
}

auto pointer_at(const CRhinoViewport& viewport, const ON_3dPoint& point, std::optional<const CRhinoGetPoint&> getter, scene::Clock::time_point now) -> std::expected<Pointer, Refusal> {
    ON_Xform screen;
    return require(viewport.VP().GetXform(ON::world_cs, ON::screen_cs, screen), Refusal::missing).and_then([&] {
        return pointer_through(viewport, ON_2dPoint{screen * point}, point, getter, NSApp.currentEvent, now);
    });
}

auto context_at(const CRhinoViewport& viewport, ON_2dPoint screen) -> std::optional<CRhinoPickContext> {
    CRhinoPickContext context;
    context.m_view = viewport.ParentView();
    return viewport.VP().GetFrustumLine(screen.x, screen.y, context.m_pick_line) && viewport.SetClippingRegionTransformation(ON_Round(screen.x), ON_Round(screen.y), context.m_pick_region)
               ? std::optional{context}
               : std::nullopt;
}

// --- [EVENTS]

namespace {

auto encode(const Event& event, std::span<const double> values) -> rasm_rhino_display_event {
    return {
        .values = values.data(),
        .text = event.text.data(),
        .replacement = event.replacement ? &*event.replacement : nullptr,
        .value_count = values.size(),
        .text_count = event.text.size(),
        .xform = std::bit_cast<rasm_rhino_xform>(event.xform),
        .point = std::bit_cast<rasm_rhino_point>(event.point),
        .object = event.object,
        .edit = event.edit,
        .kind = event.kind,
        .reserved = 0U,
        .parts = nullptr,
        .part_count = 0U,
    };
}

auto values_for(const scene::List& list, rasm_rhino_display_event_kind kind) -> std::vector<double> {
    return kind == rasm_rhino_display_event_kind_moved || kind == rasm_rhino_display_event_kind_dropped ? scene::values_of(list, &scene::Value::current) : std::vector<double>{};
}

auto release(Holding& held, scene::Clock::time_point now) -> void {
    held.lowering.stop();
    interact(*held.list, now, [&held](scene::Interaction& next) { next.pressed = next.pressed.and_then([&held](scene::Press pressed) { return held.drag ? std::nullopt : std::optional{pressed}; }); });
    scene::settle(*held.list);
}

auto abandon(scene::List& list, std::uint32_t document) -> void {
    scene::restore(list);
    notify(list, {.object = {.document = document, .id = {}}, .kind = rasm_rhino_display_event_kind_canceled});
    scene::redraw(list);
}

}

auto raise(const scene::List& list, const Event& event) -> std::expected<void, Refusal> { return list.registration.ask(encode(event, values_for(list, event.kind))); }

auto notify(const scene::List& list, const Event& event) -> void { list.registration.notify(encode(event, values_for(list, event.kind))); }

auto result_of(const std::expected<void, Refusal>& outcome) noexcept -> CRhinoCommand::result {
    return outcome ? CRhinoCommand::success : outcome.error() == Refusal::declined ? CRhinoCommand::cancel : CRhinoCommand::failure;
}

auto Cancel_hold::operator()(Holding* held) const noexcept -> void {
    const std::unique_ptr<Holding> owned{held};
    const auto now = scene::Clock::now();
    contain([&owned, now] {
        release(*owned, now);
        abandon(*owned->list, owned->document);
    });
}

auto drop(Hold held, scene::Clock::time_point now, std::optional<void*&> replacement) -> std::expected<void, Refusal> {
    const std::unique_ptr<Holding> owned{held.release()};
    scene::List& list = *owned->list;
    release(*owned, now);
    const auto outcome = raise(list, {.replacement = replacement, .object = {.document = owned->document, .id = {}}, .kind = rasm_rhino_display_event_kind_dropped})
                             .or_else([&](Refusal refusal) -> std::expected<void, Refusal> {
                                 abandon(list, owned->document);
                                 return std::unexpected{refusal};
                             });
    scene::hold(list);
    return outcome;
}

auto dismiss(Hold held, scene::Clock::time_point now) -> void {
    const std::unique_ptr<Holding> owned{held.release()};
    std::ranges::for_each(borrowed(owned.get()), [now](Holding& ended) { release(ended, now); });
}

// --- [ROUTES]

namespace {

auto accepts(CRhinoGet::result result) noexcept -> bool { return result == CRhinoGet::point || result == CRhinoGet::number || result == CRhinoGet::nothing; }

auto hold(scene::State&, const std::shared_ptr<scene::List>& list, std::uint32_t part, const CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now)
    -> CRhinoCommand::result {
    const std::uint32_t serial = document.RuntimeSerialNumber();
    const Pointer pointer = pointer_of(mouse, mouse.MousePosition3d(), now);
    const auto run = [&](Hold held) {
        const Settings& settings = held->drag->settings;
        Drag_subject subject{list, std::nullopt, serial, now};
        subject.take(std::move(held), pointer.screen);
        const auto answer = Defined_drag::run(subject, serial, settings).and_then([&subject](const Drag_result& ended) {
            return ended.number.transform([&subject](double number) { return subject.accept_number(number); }).value_or(std::expected<void, Refusal>{}).transform([&ended] { return ended; });
        });
        Hold moved = subject.release();
        const auto close = [&](const Drag_result& ended) { return accepts(ended.result) ? result_of(drop(std::move(moved), subject.last_at())) : ended.command; };
        return answer ? close(*answer) : result_of(std::unexpected{answer.error()});
    };
    const auto outcome = present(mouse.Viewport(), Refusal::missing).and_then([&](const CRhinoViewport& viewport) { return press(list, part, viewport, pointer, serial); }).transform(run);
    return outcome ? *outcome : outcome.error() == Refusal::declined ? CRhinoCommand::nothing : CRhinoCommand::failure;
}

auto carry(scene::State& state, const std::shared_ptr<scene::List>& list, std::uint32_t part, const CRhinoDoc& document, const CRhinoMouseEventArgs&, scene::Clock::time_point now)
    -> CRhinoCommand::result {
    const rasm_rhino_range tooltip = list->rows->parts[part].tooltip;
    Carry_getter getter{state, list, document, part, now};
    getter.SetDocument(document.RuntimeSerialNumber());
    const auto prompt = tooltip.count == 0U ? std::nullopt : std::optional{scene::text_of(*list->rows, tooltip)};
    std::ranges::for_each(prompt, [&](const ON_wString& caption) { getter.SetCommandPrompt(caption); });
    getter.PermitObjectSnap(FALSE);
    interact(*list, now, [part](scene::Interaction& next) { next.pressed = scene::Press{.part = part, .faulted = false}; });
    const bool pointed = getter.GetPoint(nullptr, true) == CRhinoGet::point;
    const std::optional<CRhinoObjRef> receiver = pointed ? getter.received() : std::nullopt;
    const auto ran = receiver.and_then([](const CRhinoObjRef& reference) { return borrowed(reference.Object()); }).and_then([&](const CRhinoObject& object) {
        return input_at(*list, part, rasm_rhino_input_kind_carry).transform([&](const rasm_rhino_input& held) {
            return result_of(raise(*list, {.point = getter.Point(), .object = identity_of(object), .edit = held.edit, .kind = rasm_rhino_display_event_kind_ran}));
        });
    });
    interact(*list, getter.last_at(), [](scene::Interaction& next) { next.pressed.reset(); });
    return ran.value_or(pointed ? CRhinoCommand::nothing : getter.CommandResult());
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

auto finish_move(Hold held, const std::expected<void, Refusal>& applied, scene::Clock::time_point now) -> std::expected<void, Refusal> {
    return applied.and_then([&] { return drop(std::move(held), now); });
}

auto enclose(scene::State&, const std::shared_ptr<scene::List>& list, std::uint32_t part, const CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now)
    -> CRhinoCommand::result {
    const std::uint32_t keys = modifiers();
    const auto chooses = [keys](
                             bool selected, bool inside) { return (keys & NSEventModifierFlagCommand) != 0U ? selected && !inside : inside || (selected && (keys & NSEventModifierFlagShift) != 0U); };
    const ON_2fPoint client = mouse.MousePositionDP();
    const POINT corner{.x = static_cast<decltype(POINT::x)>(std::lround(client.x)), .y = static_cast<decltype(POINT::y)>(std::lround(client.y))};
    CRhinoGetPoint getter;
    getter.SetDocument(document.RuntimeSerialNumber());
    const bool drawn = getter.Get2dRectangle(mouse.View(), &corner) == CRhinoGet::rect2d;
    const auto enclosed = [&](const rasm_rhino_input& input, const CRhinoPickContext& context, const CRhinoDisplayPipeline& pipeline) {
        const std::span<const rasm_rhino_join> members = scene::slice(list->rows->joins, input.joins);
        const std::vector<std::uint32_t> flags = members | std::views::transform(&rasm_rhino_join::component) | std::ranges::to<std::vector>();
        return press(list, flags, document.RuntimeSerialNumber()).transform([&](Hold held) {
            const scene::Reader reader{*list, scene::evaluation_of(*list, pipeline, now), part};
            const auto places = places_of(reader, input.places) | std::ranges::to<std::vector>();
            const auto writable = [&](const auto& entry) { return !scene::is_locked(*list->rows, std::get<1>(entry).component); };
            const auto applied = try_for_each(std::views::zip(places, members) | std::views::filter(writable), [&](const auto& entry) {
                const auto& [place, join] = entry;
                double depth = 0.0;
                double distance = 0.0;
                const bool inside = context.PickPoint(reader.placement().frame.sized * place, &depth, &distance);
                return apply_move(*held, join.component, chooses(scene::equal(list->values[join.component].current, 1.0), inside) ? 1.0 : 0.0, now);
            });
            return result_of(finish_move(std::move(held), applied, now));
        });
    };
    const auto selected = [&](const rasm_rhino_input& input) {
        return borrowed(drawn ? getter.View() : nullptr)
            .and_then([&](CRhinoView& view) {
                return window_pick_of(view, getter.Rectangle2d()).and_then([&](const CRhinoPickContext& context) {
                    return borrowed(view.ActiveViewport().DisplayPipeline()).transform([&](const CRhinoDisplayPipeline& pipeline) {
                        return enclosed(input, context, pipeline).value_or(getter.CommandResult());
                    });
                });
            })
            .value_or(getter.CommandResult());
    };
    return input_at(*list, part, rasm_rhino_input_kind_enclose).transform(selected).value_or(CRhinoCommand::nothing);
}

auto ignore(scene::State&, const std::shared_ptr<scene::List>&, std::uint32_t, const CRhinoDoc&, const CRhinoMouseEventArgs&, scene::Clock::time_point) -> CRhinoCommand::result {
    return CRhinoCommand::nothing;
}

struct Route {
    rasm_rhino_input_kind kind;
    decltype(&ignore) run;
};

constexpr std::array routes{
    Route{.kind = rasm_rhino_input_kind_passive, .run = ignore},
    Route{.kind = rasm_rhino_input_kind_press, .run = ignore},
    Route{.kind = rasm_rhino_input_kind_choose, .run = ignore},
    Route{.kind = rasm_rhino_input_kind_hold, .run = hold},
    Route{.kind = rasm_rhino_input_kind_enclose, .run = enclose},
    Route{.kind = rasm_rhino_input_kind_carry, .run = carry},
};

static_assert(scene::indexed(routes, &Route::kind));

auto enter_number(const std::shared_ptr<scene::List>& list, double number, std::uint32_t document, scene::Clock::time_point now) -> std::expected<void, Refusal> {
    const std::optional<std::uint32_t> component = fallback_of(*list).and_then([&list](std::uint32_t part) { return step_of(*list, part); });
    return component
        .transform([&](std::uint32_t selected) {
            return press(list, std::array{selected}, document).and_then([&](Hold held) {
                const auto applied = apply_move(*held, selected, number / scene::scale_of(format_of(*list, selected)), now);
                return finish_move(std::move(held), applied, now);
            });
        })
        .value_or(std::expected<void, Refusal>{});
}

auto revert(scene::List& list, std::span<const double> start, std::uint32_t document) -> void {
    const auto values = start.size() == list.values.size() ? start : std::span<const double>{};
    std::ranges::for_each(std::views::zip(std::views::iota(0U), values), [&](const auto& entry) {
        const auto [component, value] = entry;
        scene::track(list, component, value, value);
    });
    scene::hold(list);
    notify(list, {.object = {.document = document, .id = {}}, .kind = rasm_rhino_display_event_kind_canceled});
    scene::redraw(list);
}

auto step_gizmo(scene::State& state, const std::shared_ptr<scene::List>& list, std::span<const double> start, std::uint32_t serial, scene::Clock::time_point& cursor)
    -> std::optional<std::expected<void, Refusal>> {
    Drag_subject subject{list, state, serial, cursor};
    const auto answer = Defined_drag::run(subject, serial);
    cursor = subject.last_at();
    const auto number = answer ? answer->number : std::nullopt;
    const auto typed = number.transform([&](double value) { return subject.accept_number(value); }).value_or(std::expected<void, Refusal>{});
    Hold held = subject.release();
    const auto interrupted = [&](Refusal refusal) {
        dismiss(std::move(held), cursor);
        revert(*list, start, serial);
        return std::optional{std::expected<void, Refusal>{std::unexpected{refusal}}};
    };
    const auto advanced = [&](CRhinoGet::result result) -> std::optional<std::expected<void, Refusal>> {
        const std::expected<void, Refusal> placed =
            held ? finish_move(std::move(held), typed, cursor) : number.transform([&](double value) { return enter_number(list, value, serial, cursor); }).value_or(std::expected<void, Refusal>{});
        return result == CRhinoGet::nothing || placed.error_or(Refusal::declined) != Refusal::declined ? std::optional{placed} : std::nullopt;
    };
    const auto proceed = [&](const Drag_result& ended) {
        return accepts(ended.result) ? advanced(ended.result) : interrupted(ended.command == CRhinoCommand::failure ? Refusal::failed : Refusal::declined);
    };
    return answer ? proceed(*answer) : interrupted(answer.error());
}

}

auto gizmo(scene::State& state, std::shared_ptr<scene::List> list, const CRhinoDoc& document, scene::Clock::time_point now) -> std::expected<void, Refusal> {
    const std::uint32_t serial = document.RuntimeSerialNumber();
    const std::vector<double> start = scene::values_of(*list, &scene::Value::current);
    return require(std::ranges::any_of(list->rows->parts, [](const rasm_rhino_part& part) { return part.input.kind == rasm_rhino_input_kind_hold; }), Refusal::declined).and_then([&] {
        scene::Clock::time_point cursor = now;
        const auto step = [&] { return step_gizmo(state, list, start, serial, cursor); };
        return settle(step);
    });
}

auto drag(scene::State& state, const std::shared_ptr<scene::List>& list, std::uint32_t part, const CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now)
    -> CRhinoCommand::result {
    const std::vector<rasm_rhino_part>& parts = list->rows->parts;
    return borrowed(part < parts.size() ? &parts[part].input : nullptr)
        .transform([&](const rasm_rhino_input& input) { return std::invoke(routes[std::to_underlying(input.kind)].run, state, list, part, document, mouse, now); })
        .value_or(CRhinoCommand::nothing);
}

// --- [POINT_GUIDES]

namespace {

auto snap_reference(const CRhinoObjRef& reference) -> rasm_rhino_point_reference {
    const ON_COMPONENT_INDEX component = reference.GeometryComponentIndex();
    return {
        .target = {.document = reference.DocumentRuntimeSerialNumber(), .id = std::bit_cast<rasm_rhino_uuid>(reference.ObjectUuid())},
        .component_kind = static_cast<std::int32_t>(component.m_type),
        .component_index = component.m_index,
    };
}

auto snap_of(CRhinoGetPoint& getter) -> std::expected<rasm_rhino_snap, Refusal> {
    const CRhinoSnapEvent& event = getter.SnapEvent();
    ON_Line locked;
    int tab_mode{};
    const bool tab_locked = getter.GetTabModeSettings(&tab_mode, &locked) && tab_mode != 0 && locked.IsValid();
    return require(event.m_snap_mode != CRhinoAppSettings::os_none || event.m_bInferred || tab_locked, Refusal::declined).transform([&] {
        return rasm_rhino_snap{
            .point = std::bit_cast<rasm_rhino_point>(event.m_snap___point),
            .near_point = std::bit_cast<rasm_rhino_point>(event.m_near_point),
            .on = snap_reference(event.m_objref),
            .across = snap_reference(event.m_second_objref),
            .locked = tab_locked ? rasm_rhino_line{.from = std::bit_cast<rasm_rhino_point>(locked.from), .to = std::bit_cast<rasm_rhino_point>(locked.to)} : rasm_rhino_line{},
            .parameter = event.m_snap_t,
            .near_parameter = event.m_near_t,
            .mode = static_cast<std::uint32_t>(event.m_snap_mode),
            .secondary = event.SecondarySnapModes(),
            .added_point = event.m_snap_point_index,
            .smart_point = event.m_smart_point_index,
            .smart_kind = event.m_type,
            .construction = event.m_bConstructionPointSnap,
            .inferred = event.m_bInferred,
            .tab_locked = tab_locked,
            .reserved = 0U,
        };
    });
}

}

extern "C" rasm_rhino_status rasm_rhino_input_snap_read(void* getter, rasm_rhino_snap* snap) noexcept { return boundary(borrowed(snap), snap_of, borrowed(static_cast<CRhinoGetPoint*>(getter))); }

extern "C" rasm_rhino_status rasm_rhino_input_option_number(void* getter,
    const uint16_t* english,
    size_t english_count,
    const uint16_t* localized,
    size_t localized_count,
    double* value,
    double lower,
    double upper,
    rasm_rhino_number_format format,
    int32_t* index) noexcept {
    return boundary(
        borrowed(index),
        [&](CRhinoGetPoint& point, double& held) {
            return build_from(
                [&](std::span<const std::uint16_t> en, std::span<const std::uint16_t> local, rasm_rhino_number_format mode) {
                    const auto name = [](std::span<const std::uint16_t> units) {
                        const std::vector<wchar_t> wide = transcoded<1U>(ON_ConvertUTF16ToWideChar, units);
                        return ON_wString{wide.data(), static_cast<int>(wide.size())};
                    };
                    const ON_wString english_name = name(en);
                    const ON_wString localized_name = name(local);
                    const int option = point.AddCommandOptionNumber(CRhinoCommandOptionName{english_name.Array(), localized_name.Array()}, &held, nullptr, false, lower, upper, static_cast<int>(mode));
                    return require(option > 0, Refusal::declined).transform([option] { return option; });
                },
                elements_of(english, english_count),
                elements_of(localized, localized_count),
                require(magic_enum::enum_contains(format), Refusal::invalid).transform([format] { return format; }));
        },
        borrowed(static_cast<CRhinoGetPoint*>(getter)),
        borrowed(value));
}

}
