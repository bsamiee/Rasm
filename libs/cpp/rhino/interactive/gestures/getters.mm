#import <AppKit/NSApplication.h>
#import <AppKit/NSEvent.h>
#import <AppKit/NSView.h>
#import <Foundation/NSGeometry.h>
#include <boost/scope/scope_exit.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <expected>
#include <optional>
#include <utility>

#include "rhino/interactive/gestures/constraints.hpp"
#include "rhino/interactive/gestures/transforms.hpp"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/screens.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/errors.hpp"

namespace rhino::interactive::gestures {

// --- [POINTERS]

namespace {

auto port_of(const CRhinoViewport& viewport, ON_2iPoint window) -> ON_2dPoint {
    viewport.ClientToScreenPort(window);
    return ON_2dPoint{static_cast<double>(window.x), static_cast<double>(window.y)};
}

auto modifiers_of(NSEventModifierFlags flags) -> std::uint32_t { return static_cast<std::uint32_t>(flags & NSEventModifierFlagDeviceIndependentFlagsMask); }

auto ray_at(const CRhinoViewport& viewport, ON_2dPoint screen) -> std::optional<ON_Line> {
    ON_Line ray;
    return screen.IsValid() && viewport.VP().GetFrustumLine(screen.x, screen.y, ray) && ray.IsValid() ? std::optional{ray} : std::nullopt;
}

auto pointer_from(ON_2dPoint screen, const ON_3dPoint& point, const ON_Line& ray, std::optional<const CRhinoGetPoint&> getter, NSEvent* event, scene::Clock::time_point now) -> Pointer {
    double number = ON_UNSET_VALUE;
    return {
        .point = point,
        .ray = ray,
        .screen = screen,
        .snap = getter.and_then([](const CRhinoGetPoint& held) static {
            const auto& snap = held.SnapEvent();
            return Snap_mark::observed(snap) && snap.m_snap___point.IsValid() ? std::optional{Snap_mark{.point = snap.m_snap___point, .mode = snap.m_snap_mode}} : std::nullopt;
        }),
        .typed = getter && getter->NumberPreview(&number) ? std::optional{number} : std::nullopt,
        .pressure = event.type == NSEventTypeLeftMouseDragged ? std::optional{static_cast<double>(event.pressure)} : std::nullopt,
        .at = now,
        .modifiers = event == nil ? modifiers() : modifiers_of(event.modifierFlags)
    };
}

auto pointer_through(const CRhinoViewport& viewport, ON_2dPoint screen, std::optional<ON_3dPoint> point, std::optional<const CRhinoGetPoint&> getter, NSEvent* event, scene::Clock::time_point now)
    -> std::expected<Pointer, values::Rhino_error> {
    return values::present(ray_at(viewport, screen), values::Rhino_error::missing).and_then([&](const ON_Line& ray) {
        const ON_3dPoint world = point ? *point : ray.ClosestPointTo(viewport.VP().TargetPoint());
        return values::require(world.IsValid(), values::Rhino_error::invalid).transform([&] { return pointer_from(screen, world, ray, getter, event, now); });
    });
}

}

auto modifiers() -> std::uint32_t { return modifiers_of(NSEvent.modifierFlags); }

auto pointer_of(const CRhinoMouseEventArgs& mouse, const ON_3dPoint& point, scene::Clock::time_point now, std::optional<const CRhinoGetPoint&> getter) -> Pointer {
    return pointer_from(ON_2dPoint{mouse.MousePositionDP()}, point, mouse.MouseFrustumLine(), getter, NSApp.currentEvent, now);
}

auto pointer_at(const CRhinoViewport& viewport, const ON_3dPoint& point, std::optional<const CRhinoGetPoint&> getter, scene::Clock::time_point now, std::optional<const ON_2iPoint&> window)
    -> std::expected<Pointer, values::Rhino_error> {
    const auto projected = [&] {
        return values::filled(ON_Xform{}, values::Rhino_error::missing, [&viewport](ON_Xform& screen) {
            return viewport.VP().GetXform(ON::world_cs, ON::screen_cs, screen);
        }).transform([&point](const ON_Xform& screen) { return ON_2dPoint{screen * point}; });
    };
    return (window && *window != ON_2iPoint::Unset ? std::expected<ON_2dPoint, values::Rhino_error>{port_of(viewport, *window)} : projected()).and_then([&](ON_2dPoint at) {
        return pointer_through(viewport, at, point, getter, NSApp.currentEvent, now);
    });
}

auto pointer_over(const CRhinoView& view, NSEvent* event, scene::Clock::time_point now) -> std::expected<Pointer, values::Rhino_error> {
    NSView* const shown = view.OSXView();
    const NSPoint local = [shown convertPoint:event.locationInWindow fromView:nil];
    const CRhinoViewport& viewport = view.ActiveViewport();
    return values::present(viewport.DisplayPipeline(), values::Rhino_error::missing).transform(scene::dpi_of).and_then([&](double dpi) {
        const ON_2iPoint window{static_cast<int>(std::lround(local.x * dpi)), static_cast<int>(std::lround((shown.flipped ? local.y : NSHeight(shown.bounds) - local.y) * dpi))};
        return pointer_through(viewport, port_of(viewport, window), std::nullopt, std::nullopt, event, now);
    });
}

auto context_at(const CRhinoViewport& viewport, ON_2dPoint screen, std::optional<ON_Line> ray) -> std::optional<CRhinoPickContext> {
    return std::move(ray).or_else([&] { return ray_at(viewport, screen); }).and_then([&](const ON_Line& line) {
        CRhinoPickContext context;
        context.m_view = viewport.ParentView();
        context.m_pick_line = line;
        return viewport.SetClippingRegionTransformation(ON_Round(screen.x), ON_Round(screen.y), context.m_pick_region) ? std::optional{context} : std::nullopt;
    });
}

auto past_grip_threshold(const ON_2dPoint& origin, const CRhinoViewport& viewport, const Pointer& pointer) -> bool {
    const double tolerance = RhinoApp().AppSettings().MouseSettings().m_mouse_move_grip_tol;
    const double dpi = values::borrowed(viewport.DisplayPipeline()).transform(scene::dpi_of).value_or(1.0);
    return pointer.typed.has_value() || origin.DistanceTo(pointer.screen) > tolerance * dpi;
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

auto Resolver::at(const CRhinoMouseEventArgs& mouse, ON_2dVector offset, scene::Clock::time_point now) -> std::expected<Pointer, values::Rhino_error> {
    return configured_.and_then([&] { return values::present(mouse.View(), values::Rhino_error::missing); }).and_then([&](CRhinoView& view) {
        return values::require(view.DocumentRuntimeSerialNumber() == getter_.DocumentRuntimeSerialNumber() && mouse.Viewport() == &view.ActiveViewport(), values::Rhino_error::mismatched)
            .and_then([&] {
                const ON_2dPoint screen = ON_2dPoint{mouse.MousePositionDP()} + offset;
                const ON_3dPoint device{screen.x, screen.y, 0.0};
                const auto ray = ray_at(view.ActiveViewport(), screen);
                return values::filled(ON_3dPoint{}, values::Rhino_error::declined, [&](ON_3dPoint& world) {
                    return ray && getter_.GetView3dPoint(1U, view, modifiers(), device, *ray, world) && world.IsValid() && exclusions_.allows(getter_);
                }).transform([&](const ON_3dPoint& world) { return pointer_from(screen, world, *ray, getter_, NSApp.currentEvent, now); });
            });
    });
}

auto Resolver::preview(const ON_Xform& xform) -> void { previews_.UpdateDisplayFeedbackXform(xform); }

Subject::~Subject() = default;

auto Pane::show() const -> void {
    distance ? RhinoApp().SetStatusBarDistancePane(value) : RhinoApp().SetStatusBarNumberPane(value);
    const bool tooltip = !drawn && RhinoApp().AppSettings().CursorToolTipSettings().m_bEnableCursorToolTips;
    std::ranges::for_each(tooltip ? std::optional{value} : std::nullopt, [this](double tip) { RhinoApp().SetCursorToolTipNumberPane(tip, distance); });
}

auto Defined_drag::run(Subject& subject, std::uint32_t document, std::optional<const Settings&> pressed) -> std::expected<Drag_result, values::Rhino_error> {
    Defined_drag getter{subject};
    getter.SetDocument(document);
    getter.AcceptNothing(pressed ? FALSE : TRUE);
    return pressed.transform([&getter](const Settings& settings) { return getter.configure(settings); }).value_or(std::expected<void, values::Rhino_error>{}).and_then([&getter] {
        return getter.get();
    });
}

constinit thread_local const Defined_drag* Defined_drag::active{};

auto Defined_drag::elevator_of(const CRhinoGetPoint& getter) -> std::optional<ON_Line> {
    ON_Line line;
    return active == &getter && active->InElevatorMode(line) && line.IsValid() ? std::optional{line} : std::nullopt;
}

auto Defined_drag::get() -> std::expected<Drag_result, values::Rhino_error> {
    const values::Protected_region region;
    const boost::scope::scope_exit restore{[prior = std::exchange(active, this)] noexcept { active = prior; }};
    const bool feedback = ObjectList().DisplayFeedbackEnabled();
    show_feedback(true);
    const boost::scope::scope_exit stopped{[this, feedback] noexcept {
        values::contain([&] { show_feedback(feedback); });
        values::contain([&] { ResetGrips(false); });
    }};
    const CRhinoGet::result result = GetPoint(nullptr, true);
    const Drag_result ended{.result = result, .command = CommandResult(), .number = result == CRhinoGet::number ? std::optional{Number()} : std::nullopt, .view = values::borrowed(View())};
    const auto complete = [&](CRhinoViewport& viewport) {
        const ON_2iPoint window = Point2d();
        return sample(viewport, Point(), window, scene::Clock::now()).and_then([&](const Sampled& final) {
            const bool cached = sampled_ && sampled_->motion && sampled_->viewport == final.viewport && sampled_->pointer.same_input(final.pointer);
            return cached ? *sampled_->motion : subject_.on_move(viewport, final.pointer);
        });
    };
    const auto finish = [&] {
        CRhinoViewport* const sampled = sampled_ ? CRhinoViewport::FromRuntimeSerialNumber(sampled_->viewport) : nullptr;
        CRhinoViewport* const viewport = sampled != nullptr && (!ended.view || sampled->ParentView() == &*ended.view) ? sampled : ended.view ? &ended.view->ActiveViewport() : nullptr;
        return values::present(viewport, values::Rhino_error::missing).and_then(complete).transform([&ended](const std::optional<Movement>& motion) {
            Drag_result placed = ended;
            placed.transform = motion.transform([](const Movement& moved) { return moved.xform; });
            return placed;
        });
    };
    return result == CRhinoGet::point ? values::contain(std::unexpected{values::Rhino_error::failed}, finish) : std::expected<Drag_result, values::Rhino_error>{ended};
}

auto Defined_drag::sample(const CRhinoViewport& viewport, const ON_3dPoint& point, std::optional<const ON_2iPoint&> window, scene::Clock::time_point now) const
    -> std::expected<Sampled, values::Rhino_error> {
    const unsigned int serial = viewport.RuntimeSerialNumber();
    return values::require(exclusions_.allows(*this), values::Rhino_error::declined)
        .and_then([&] -> std::expected<Pointer, values::Rhino_error> {
            const bool reuse = window && *window == ON_2iPoint::Unset && sampled_ && sampled_->viewport == serial && sampled_->pointer.point == point;
            return reuse ? pointer_from(sampled_->pointer.screen, point, sampled_->pointer.ray, *this, NSApp.currentEvent, now) : pointer_at(viewport, point, *this, now, window);
        })
        .transform([serial](Pointer taken) { return Sampled{.pointer = std::move(taken), .viewport = serial}; });
}

auto Defined_drag::CalculateTransform(CRhinoViewport& viewport, const ON_3dPoint&, ON_Xform& xform) -> BOOL32 {
    const auto calculate = [&] -> BOOL32 {
        auto& cached = sampled_->motion;
        const auto& motion = cached ? *cached : cached.emplace(values::contain(std::unexpected{values::Rhino_error::failed}, [&] { return subject_.on_move(viewport, sampled_->pointer); }));
        const auto moved = motion ? std::optional<const Movement&>{*motion} : std::nullopt;
        std::ranges::for_each(moved, [&](const Movement& movement) {
            xform = movement.xform;
            std::ranges::for_each(movement.grip_scales, [this](const std::array<double, scene::coordinates>& along) { SetGripFrameTransform(along[0], along[1], along[2]); });
        });
        return moved ? TRUE : FALSE;
    };
    return sampled_ && sampled_->viewport == viewport.RuntimeSerialNumber() ? calculate() : FALSE;
}

auto Defined_drag::OnMouseDown(CRhinoViewport& viewport, UINT, const ON_3dPoint& point, const ON_2iPoint* window) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    values::contain([&] {
        sampled_ = sample(viewport, point, values::borrowed(window), now);
        return sampled_.transform([&](const Sampled& pressed) {
            subject_.on_press(*this, viewport, pressed.pointer);
            show_feedback(true);
        });
    });
}

auto Defined_drag::OnMouseMove(CRhinoViewport& viewport, UINT flags, const ON_3dPoint& point, const ON_2iPoint* window) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    values::contain([&] {
        sampled_ = sample(viewport, point, values::borrowed(window), now);
        CRhinoGetXform::OnMouseMove(viewport, flags, point, window);
        std::ranges::for_each(subject_.pane(), &Pane::show);
    });
}

auto Defined_drag::DynamicDraw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& point) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    values::contain([&] {
        subject_.on_draw(pipeline, point, now);
        CRhinoGetXform::DynamicDraw(pipeline, point);
    });
}

}
