#import <AppKit/NSApplication.h>
#import <AppKit/NSEvent.h>
#import <AppKit/NSView.h>
#import <Foundation/NSGeometry.h>
#include <boost/scope/scope_exit.hpp>

#include <algorithm>
#include <array>
#include <cstdint>
#include <expected>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>

#include "rhino/interactive/gestures/constraints.hpp"
#include "rhino/interactive/gestures/solvers.hpp"
#include "rhino/interactive/gestures/transforms.hpp"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/screens.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/errors.hpp"

namespace rhino::interactive::gestures {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [POINTERS]

namespace {

auto port_of(const CRhinoViewport& viewport, ON_2iPoint window) -> std::optional<ON_2dPoint> {
    return window != ON_2iPoint::Unset && viewport.ClientToScreenPort(window) ? std::optional{ON_2dPoint{static_cast<double>(window.x), static_cast<double>(window.y)}} : std::nullopt;
}

auto modifiers_of(NSEventModifierFlags flags) -> std::uint32_t { return static_cast<std::uint32_t>(flags & NSEventModifierFlagDeviceIndependentFlagsMask); }

auto ray_at(const CRhinoViewport& viewport, ON_2dPoint screen) -> std::optional<ON_Line> {
    ON_Line ray;
    return screen.IsValid() && viewport.VP().GetFrustumLine(screen.x, screen.y, ray) && ray.IsValid() ? std::optional{ray} : std::nullopt;
}

auto mark_of(const CRhinoSnapEvent& event) -> std::optional<Snap_mark> {
    const auto source = event.m_bConstructionPointSnap  ? Snap_source::construction_point
                        : event.m_snap_point_index >= 0 ? Snap_source::added_point
                        : event.m_bInferred             ? Snap_source::inference
                                                        : Snap_source::geometry;
    return Snap_mark::observed(event) && event.m_snap___point.IsValid() ? std::optional{Snap_mark{.point = event.m_snap___point, .mode = event.m_snap_mode, .source = source}} : std::nullopt;
}

auto pointer_from(ON_2dPoint screen,
    const ON_3dPoint& point,
    const ON_Line& ray,
    std::optional<const CRhinoGetPoint&> getter,
    NSEvent* event,
    scene::Clock::time_point now,
    std::optional<ON_2dPoint> device,
    std::optional<double> dpi) -> Pointer {
    double number = ON_UNSET_VALUE;
    const bool typed = getter && getter->NumberPreview(&number) && ON_IsValid(number);
    const NSEventType type = event.type;
    return {
        .point = point,
        .ray = ray,
        .screen = screen,
        .snap = getter.and_then([](const CRhinoGetPoint& held) static { return mark_of(held.SnapEvent()); }),
        .typed = typed ? std::optional{number} : std::nullopt,
        .pressure = type == NSEventTypeLeftMouseDragged || type == NSEventTypePressure ? std::optional{static_cast<double>(event.pressure)} : std::nullopt,
        .device = typed ? std::nullopt : device,
        .dpi = dpi,
        .at = now,
        .modifiers = event == nil ? modifiers() : modifiers_of(event.modifierFlags)
    };
}

auto dpi_at(const CRhinoViewport& viewport) -> std::optional<double> { return values::borrowed(viewport.DisplayPipeline()).transform(scene::dpi_of); }

}

auto modifiers() -> std::uint32_t { return modifiers_of(NSEvent.modifierFlags); }

auto pointer_of(const CRhinoMouseEventArgs& mouse, const ON_3dPoint& point, scene::Clock::time_point now, std::optional<const CRhinoGetPoint&> getter) -> Pointer {
    const ON_2dPoint device{mouse.MousePositionDP()};
    return pointer_from(device, point, mouse.MouseFrustumLine(), getter, NSApp.currentEvent, now, device, mouse.DpiScale());
}

auto pointer_at(const CRhinoViewport& viewport, const ON_3dPoint& point, std::optional<const CRhinoGetPoint&> getter, scene::Clock::time_point now, std::optional<const ON_2iPoint&> window)
    -> std::expected<Pointer, values::Rhino_error> {
    const bool has_window = window && *window != ON_2iPoint::Unset;
    const auto device = has_window ? port_of(viewport, *window) : std::nullopt;
    const auto projected = [&] {
        ON_Xform screen;
        return point.IsValid() && viewport.VP().GetXform(ON::world_cs, ON::screen_cs, screen) ? std::optional{ON_2dPoint{screen * point}} : std::nullopt;
    };
    const ON_2dPoint screen = device.or_else(projected).value_or(ON_2dPoint::UnsetPoint);
    const ON_Line ray = device.and_then([&](ON_2dPoint at) { return ray_at(viewport, at); }).value_or(ON_Line{});
    Pointer pointer = pointer_from(screen, point, ray, getter, NSApp.currentEvent, now, device, dpi_at(viewport));
    return values::require((!has_window || device.has_value()) && (point.IsValid() || pointer.typed.has_value()), values::Rhino_error::declined).transform([&] { return pointer; });
}

auto pointer_over(const CRhinoViewport& viewport, NSEvent* event, scene::Clock::time_point now) -> std::expected<Pointer, values::Rhino_error> {
    const CRhinoView* const view = viewport.ParentView();
    NSView* const shown = view != nullptr ? view->OSXView() : nil;
    const NSPoint local = [shown convertPoint:event.locationInWindow fromView:nil];
    return values::require(shown != nil && shown.window == event.window && [shown mouse:local inRect:shown.bounds], values::Rhino_error::declined)
        .and_then([&] { return values::present(dpi_at(viewport), values::Rhino_error::missing); })
        .and_then([&](double dpi) {
            const ON_2iPoint window{ON_Round(local.x * dpi), ON_Round((shown.flipped ? local.y : NSHeight(shown.bounds) - local.y) * dpi)};
            return values::present(port_of(viewport, window), values::Rhino_error::declined).and_then([&](ON_2dPoint at) {
                return values::present(ray_at(viewport, at), values::Rhino_error::declined).transform([&](const ON_Line& ray) {
                    return pointer_from(at, ray.ClosestPointTo(viewport.VP().TargetPoint()), ray, std::nullopt, event, now, at, dpi);
                });
            });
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

namespace {

auto owns_input(const std::shared_ptr<Authority>& authority) -> bool { return authority == nullptr || authority->active(); }

auto owns_input(const Subject& subject) -> bool { return owns_input(subject.authority()); }

auto attach(std::optional<boost::scope::scope_exit<Unbind_getter>>& binding, const std::shared_ptr<Authority>& authority, CRhinoGet& getter) -> void {
    const auto bind = [&] {
        binding.emplace(bind_getter(authority, getter));
        return std::optional<Authority&>{*authority};
    };
    const auto bound = authority && !binding ? bind() : std::nullopt;
    std::ranges::for_each(bound, &Authority::announce);
}

auto valid_movement(const std::optional<Movement>& moved) -> bool {
    return !moved || (moved->xform.IsValid() && (!moved->grip_scales || std::ranges::all_of(*moved->grip_scales, [](double scale) static { return ON_IsValid(scale); })));
}

}

auto Pane::show() const -> void {
    distance ? RhinoApp().SetStatusBarDistancePane(value) : RhinoApp().SetStatusBarNumberPane(value);
    drawn ? RhinoApp().SetCursorToolTipPane(CRhinoApp::number_pane, ON_wString::EmptyString) : RhinoApp().SetCursorToolTipNumberPane(value, distance);
}

Subject::~Subject() = default;

auto Defined_drag::run(Subject& subject, std::uint32_t document, std::optional<const Settings&> pressed) -> std::expected<Drag_result, values::Rhino_error> {
    Defined_drag getter{subject};
    getter.SetDocument(document);
    getter.AcceptNothing(pressed ? FALSE : TRUE);
    getter.event_viewport_ = pressed.transform(&Settings::viewport).value_or(0U);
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
    const boost::scope::scope_exit restore{[prior = std::exchange(active, this), this] noexcept {
        binding_.reset();
        active = prior;
    }};
    const auto authority = subject_.authority();
    const auto owned = [&authority] { return values::require(owns_input(authority), values::Rhino_error::declined); };
    const auto ask = [&] {
        const bool feedback = ObjectList().DisplayFeedbackEnabled();
        show_feedback(true);
        const boost::scope::scope_exit stopped{[this, feedback] noexcept {
            values::contain([&] { show_feedback(feedback); });
            values::contain([&] { ResetGrips(false); });
        }};
        const CRhinoGet::result result = GetPoint(nullptr, true);
        const auto capture = subject_.authority();
        const bool retained = capture == nullptr || (capture->active() && result != CRhinoGet::timeout);
        return values::require(retained, values::Rhino_error::declined).and_then([&] {
            const auto pose = [](const Movement& movement) static { return movement.xform; };
            Drag_result ended{
                .result = result,
                .command = CommandResult(),
                .number = result == CRhinoGet::number ? std::optional{Number()} : std::nullopt,
                .view = values::borrowed(View()),
                .last_transform = accepted_.transform(pose),
                .viewport = event_viewport_
            };
            const auto finish = [&] {
                const ON_2iPoint window = Point2d();
                const auto view = values::borrowed(CRhinoViewport::FromRuntimeSerialNumber(event_viewport_)).and_then([&](CRhinoViewport& sampled) {
                    const bool serves = ended.view.transform([&sampled](CRhinoView& parent) { return sampled.ParentView() == &parent; }).value_or(window == ON_2iPoint::Unset);
                    return serves ? std::optional<CRhinoViewport&>{sampled} : std::nullopt;
                });
                return values::present(view, values::Rhino_error::declined).and_then([&](CRhinoViewport& receiving) {
                    return sample(receiving, Point(), window, scene::Clock::now()).and_then([&](Sampled final) {
                        const auto equivalent = [&] {
                            Pointer input = final.pointer;
                            input.pressure = input.pressure.or_else([&] { return sampled_->pointer.pressure; });
                            return sampled_->pointer.same_input(input);
                        };
                        const bool cached = sampled_ && sampled_->viewport == final.viewport && equivalent();
                        return resolve(receiving, cached ? *sampled_ : final).transform([&](const std::optional<Movement>& motion) {
                            ended.transform = motion.transform(pose);
                            ended.last_transform = accepted_.transform(pose);
                            return ended;
                        });
                    });
                });
            };
            return result == CRhinoGet::point ? values::contain(std::unexpected{values::Rhino_error::failed}, finish) : std::expected<Drag_result, values::Rhino_error>{ended};
        });
    };
    return owned()
        .and_then([&] {
            attach(binding_, authority, *this);
            return owned();
        })
        .and_then(ask);
}

auto Defined_drag::sample(const CRhinoViewport& viewport, const ON_3dPoint& point, std::optional<const ON_2iPoint&> window, scene::Clock::time_point now) const
    -> std::expected<Sampled, values::Rhino_error> {
    const unsigned int serial = viewport.RuntimeSerialNumber();
    return values::require(exclusions_.allows(SnapEvent()), values::Rhino_error::declined)
        .and_then([&] -> std::expected<Pointer, values::Rhino_error> {
            const bool unmoved = window && *window == ON_2iPoint::Unset && sampled_ && sampled_->viewport == serial && sampled_->pointer.point == point;
            const auto resampled = [&](const Pointer& prior) -> std::expected<Pointer, values::Rhino_error> {
                return pointer_from(prior.screen, point, prior.ray, *this, NSApp.currentEvent, now, prior.device, prior.dpi);
            };
            return unmoved ? resampled(sampled_->pointer) : pointer_at(viewport, point, *this, now, window);
        })
        .transform([serial](Pointer taken) { return Sampled{.pointer = std::move(taken), .viewport = serial}; });
}

auto Defined_drag::resolve(CRhinoViewport& viewport, Sampled& sample) -> const std::expected<std::optional<Movement>, values::Rhino_error>& {
    const auto solve = [&] {
        resolving_ = true;
        const auto restore = boost::scope::make_scope_exit([this] noexcept { resolving_ = false; });
        return values::require(owns_input(subject_), values::Rhino_error::declined)
            .and_then([&] { return values::contain(std::unexpected{values::Rhino_error::failed}, [&] { return subject_.on_move(viewport, sample.pointer); }); })
            .and_then([&](std::optional<Movement> moved) {
                const bool valid = owns_input(subject_) && valid_movement(moved);
                return values::require(valid, values::Rhino_error::declined).transform([&] {
                    accepted_ = moved.or_else([this] { return accepted_; });
                    return moved;
                });
            });
    };
    return sample.motion ? *sample.motion : sample.motion.emplace(solve());
}

auto Defined_drag::CalculateTransform(CRhinoViewport& viewport, const ON_3dPoint& point, ON_Xform& xform) -> BOOL32 {
    const bool matches = !resolving_ && sampled_ && sampled_->viewport == viewport.RuntimeSerialNumber() && sampled_->pointer.point == point;
    const auto moved = values::borrowed(matches ? &*sampled_ : nullptr)
                           .transform([&](Sampled& sample) {
                               const auto& motion = resolve(viewport, sample);
                               return motion ? std::optional<const Movement&>{*motion} : std::optional<const Movement&>{accepted_};
                           })
                           .value_or(std::optional<const Movement&>{accepted_});
    const std::optional<const Movement&> applied = owns_input(subject_) ? moved : std::nullopt;
    std::ranges::for_each(applied, [&](const Movement& movement) {
        xform = movement.xform;
        const auto [x, y, z] = movement.grip_scales.value_or(std::array{ON_UNSET_VALUE, ON_UNSET_VALUE, ON_UNSET_VALUE});
        SetGripFrameTransform(x, y, z);
    });
    return applied ? TRUE : FALSE;
}

auto Defined_drag::OnMouseDown(CRhinoViewport& viewport, UINT, const ON_3dPoint& point, const ON_2iPoint* window) -> void {
    const auto press = [&] {
        resolving_ = true;
        const auto restore = boost::scope::make_scope_exit([this] noexcept { resolving_ = false; });
        event_viewport_ = viewport.RuntimeSerialNumber();
        accepted_.reset();
        sampled_ = sample(viewport, point, values::borrowed(window), scene::Clock::now());
        return sampled_.transform([&](const Sampled& pressed) {
            subject_.on_press(*this, viewport, pressed.pointer);
            attach(binding_, subject_.authority(), *this);
            show_feedback(owns_input(subject_));
        });
    };
    values::contain([&] { return values::require(!resolving_ && owns_input(subject_), values::Rhino_error::declined).and_then(press); });
}

auto Defined_drag::OnMouseMove(CRhinoViewport& viewport, UINT flags, const ON_3dPoint& point, const ON_2iPoint* window) -> void {
    const auto move = [&] {
        event_viewport_ = viewport.RuntimeSerialNumber();
        sampled_ = sample(viewport, point, values::borrowed(window), scene::Clock::now()).transform([this](const Sampled& next) {
            const bool repeated = sampled_ && sampled_->viewport == next.viewport && sampled_->pointer.same_input(next.pointer);
            return Sampled{.pointer = next.pointer, .viewport = next.viewport, .motion = repeated ? sampled_->motion : std::nullopt};
        });
        CRhinoGetXform::OnMouseMove(viewport, flags, point, window);
        return values::require(owns_input(subject_), values::Rhino_error::declined);
    };
    values::contain(
        [&] { return values::require(!resolving_ && owns_input(subject_), values::Rhino_error::declined).and_then(move).transform([this] { std::ranges::for_each(subject_.pane(), &Pane::show); }); });
}

auto Defined_drag::DynamicDraw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& point) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    values::contain([&] {
        return values::require(owns_input(subject_), values::Rhino_error::declined)
            .and_then([&] {
                subject_.on_draw(pipeline, point, now);
                return values::require(owns_input(subject_), values::Rhino_error::declined);
            })
            .transform([&] { CRhinoGetXform::DynamicDraw(pipeline, point); });
    });
}

namespace {

auto snap_near(const Settings& settings, const Snap_exclusions& exclusions, CRhinoViewport& viewport, const ON_Line& sight, ON_2dPoint screen) -> std::optional<Snap_mark> {
    const auto& aids = RhinoApp().AppSettings();
    const bool objects = settings.sets(rhino_drag_flags_object_snap) && aids.EnableOsnaps();
    const auto native = [&] -> std::optional<Snap_mark> {
        CRhinoView* const view = viewport.ParentView();
        const ON_3dPoint probe = sight.ClosestPointTo(settings.anchor.value_or(viewport.VP().TargetPoint()));
        ON_3dPoint resolved;
        CRhinoSnapEvent snap;
        return view != nullptr && &view->ActiveViewport() == &viewport && probe.IsValid() && RhinoGetSnapPoint(*view, probe, resolved, &snap) && exclusions.allows(snap) ? mark_of(snap) : std::nullopt;
    };
    const auto authored = [&] -> std::optional<Snap_mark> {
        ON_Xform projection;
        const auto marks = [](std::span<const ON_3dPoint> points, Snap_source source) {
            return points | std::views::transform([source](const ON_3dPoint& point) { return Snap_mark{.point = point, .mode = CRhinoAppSettings::os_point, .source = source}; });
        };
        const auto added = objects && aids.OsnapMode(CRhinoAppSettings::os_point) ? std::span{settings.snap_points} : std::span<const ON_3dPoint>{};
        const auto candidates = std::views::concat(marks(settings.construction_points, Snap_source::construction_point), marks(added, Snap_source::added_point));
        const double dpi = values::borrowed(viewport.DisplayPipeline()).transform(scene::dpi_of).value_or(1.0);
        const double aperture = RhinoOsnapPickboxRadius() * dpi;
        const auto distance = [&](const Snap_mark& candidate) {
            double along{};
            return sight.ClosestPointTo(candidate.point, &along) && along >= 0.0 ? screen.DistanceTo(ON_2dPoint{projection * candidate.point}) : std::numeric_limits<double>::infinity();
        };
        const auto nearest = [&] {
            const auto found = std::ranges::min_element(candidates, {}, distance);
            return found != candidates.end() && distance(*found) <= aperture ? std::optional{*found} : std::nullopt;
        };
        return !candidates.empty() && viewport.VP().GetXform(ON::world_cs, ON::screen_cs, projection) ? nearest() : std::nullopt;
    };
    return authored().or_else([&] { return objects ? native() : std::nullopt; });
}

}

Resolver::Resolver(const Settings& settings, std::uint32_t document)
    : exclusions_{settings}, settings_{settings}, document_{document} {
    configured_ = (settings.sets(rhino_drag_flags_scrub) ? std::expected<void, values::Rhino_error>{} : direct_constraint(settings)).transform([&] {
        add_previews(settings, previews_);
        previews_.EnableDisplayFeedback(true);
    });
}

Resolver::~Resolver() { previews_.EnableDisplayFeedback(false); }

auto Resolver::at(const CRhinoMouseEventArgs& mouse, ON_2dVector offset, scene::Clock::time_point now) -> std::expected<Pointer, values::Rhino_error> {
    return configured_.and_then([&] { return values::present(mouse.Viewport(), values::Rhino_error::missing); }).and_then([&](CRhinoViewport& viewport) {
        return values::require(viewport.DocumentRuntimeSerialNumber() == document_, values::Rhino_error::mismatched).and_then([&] {
            const ON_2dPoint screen = ON_2dPoint{mouse.MousePositionDP()} + offset;
            const ON_Line event_ray = mouse.MouseFrustumLine();
            const auto ray = offset.IsZero() && event_ray.IsValid() ? std::optional{event_ray} : ray_at(viewport, screen);
            return values::present(ray, values::Rhino_error::declined).and_then([&](const ON_Line& sight) {
                const auto snap = snap_near(settings_, exclusions_, viewport, sight, screen);
                return projected_point(settings_, viewport, sight, snap.transform(&Snap_mark::point)).transform([&](const ON_3dPoint& world) {
                    Pointer pointer = pointer_from(screen, world, sight, std::nullopt, NSApp.currentEvent, now, ON_2dPoint{mouse.MousePositionDP()}, mouse.DpiScale());
                    pointer.snap = snap;
                    return pointer;
                });
            });
        });
    });
}

auto Resolver::preview(const ON_Xform& xform) -> void { previews_.UpdateDisplayFeedbackXform(xform); }

}
