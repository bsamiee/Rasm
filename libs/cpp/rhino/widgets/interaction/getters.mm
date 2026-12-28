#include "getters.hpp"

#import <AppKit/NSApplication.h>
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

#include "captures.hpp"
#include "constraints.hpp"
#include "data/outcomes/borrowed.hpp"
#include "pointers.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/callbacks.hpp"
#include "rhino/errors.hpp"
#include "rhino/widgets/drawing/views.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/motion/rails.hpp"
#include "rhino/widgets/styles/transitions.hpp"

using data::outcomes::borrowed;

namespace rhino::widgets {

// --- [OPERATIONS] ----------------------------------------------------------------------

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

// --- [DRAGGING]

auto Defined_drag::run(Subject& subject, std::uint32_t document, std::optional<const Guide&> pressed) -> std::expected<Drag_result, values::Rhino_error> {
    Defined_drag getter{subject};
    getter.SetDocument(document);
    getter.AcceptNothing(pressed ? FALSE : TRUE);
    getter.event_viewport_ = pressed.transform(&Guide::viewport).value_or(0U);
    return pressed.transform([&getter](const Guide& guide) { return getter.configure(guide); }).value_or(std::expected<void, values::Rhino_error>{}).and_then([&getter] { return getter.get(); });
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
                .view = borrowed(View()),
                .last_transform = accepted_.transform(pose),
                .viewport = event_viewport_
            };
            const auto finish = [&] {
                const ON_2iPoint window = Point2d();
                const auto view = borrowed(CRhinoViewport::FromRuntimeSerialNumber(event_viewport_)).and_then([&](CRhinoViewport& sampled) {
                    const bool serves = ended.view.transform([&sampled](CRhinoView& parent) { return sampled.ParentView() == &parent; }).value_or(window == ON_2iPoint::Unset);
                    return serves ? std::optional<CRhinoViewport&>{sampled} : std::nullopt;
                });
                return values::present(view, values::Rhino_error::declined).and_then([&](CRhinoViewport& receiving) {
                    return sample(receiving, Point(), window, Clock::now()).and_then([&](Sampled final) {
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

auto Defined_drag::sample(const CRhinoViewport& viewport, const ON_3dPoint& point, std::optional<const ON_2iPoint&> window, Clock::time_point now) const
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
    const auto moved = borrowed(matches ? &*sampled_ : nullptr)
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
        sampled_ = sample(viewport, point, borrowed(window), Clock::now());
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
        sampled_ = sample(viewport, point, borrowed(window), Clock::now()).transform([this](const Sampled& next) {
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
    const Clock::time_point now = Clock::now();
    values::contain([&] {
        return values::require(owns_input(subject_), values::Rhino_error::declined)
            .and_then([&] {
                subject_.on_draw(pipeline, point, now);
                return values::require(owns_input(subject_), values::Rhino_error::declined);
            })
            .transform([&] { CRhinoGetXform::DynamicDraw(pipeline, point); });
    });
}

// --- [RESOLVING]

namespace {

auto snap_near(const Guide& guide, const Snap_exclusions& exclusions, CRhinoViewport& viewport, const ON_Line& sight, ON_2dPoint screen) -> std::optional<Snap_mark> {
    const auto& aids = RhinoApp().AppSettings();
    const bool objects = guide.sets(rhino_drag_flags_object_snap) && aids.EnableOsnaps();
    const auto native = [&] -> std::optional<Snap_mark> {
        CRhinoView* const view = viewport.ParentView();
        const ON_3dPoint probe = sight.ClosestPointTo(guide.anchor.value_or(viewport.VP().TargetPoint()));
        ON_3dPoint resolved;
        CRhinoSnapEvent snap;
        return view != nullptr && &view->ActiveViewport() == &viewport && probe.IsValid() && RhinoGetSnapPoint(*view, probe, resolved, &snap) && exclusions.allows(snap) ? Snap_mark::of(snap)
                                                                                                                                                                         : std::nullopt;
    };
    const auto authored = [&] -> std::optional<Snap_mark> {
        ON_Xform projection;
        const auto marks = [](std::span<const ON_3dPoint> points, Snap_source source) {
            return points | std::views::transform([source](const ON_3dPoint& point) { return Snap_mark{.point = point, .mode = CRhinoAppSettings::os_point, .source = source}; });
        };
        const auto added = objects && aids.OsnapMode(CRhinoAppSettings::os_point) ? std::span{guide.snap_points} : std::span<const ON_3dPoint>{};
        const auto candidates = std::views::concat(marks(guide.construction_points, Snap_source::construction_point), marks(added, Snap_source::added_point));
        const double dpi = borrowed(viewport.DisplayPipeline()).transform(dpi_of).value_or(1.0);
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

Resolver::Resolver(const Guide& guide, std::uint32_t document)
    : exclusions_{guide}, guide_{guide}, document_{document} {
    configured_ = (guide.sets(rhino_drag_flags_scrub) ? std::expected<void, values::Rhino_error>{} : direct_constraint(guide)).transform([&] {
        add_previews(guide, previews_);
        previews_.EnableDisplayFeedback(true);
    });
}

Resolver::~Resolver() { previews_.EnableDisplayFeedback(false); }

auto Resolver::at(const CRhinoMouseEventArgs& mouse, ON_2dVector offset, Clock::time_point now) -> std::expected<Pointer, values::Rhino_error> {
    return configured_.and_then([&] { return values::present(mouse.Viewport(), values::Rhino_error::missing); }).and_then([&](CRhinoViewport& viewport) {
        return values::require(viewport.DocumentRuntimeSerialNumber() == document_, values::Rhino_error::mismatched).and_then([&] {
            const ON_2dPoint screen = ON_2dPoint{mouse.MousePositionDP()} + offset;
            const ON_Line event_ray = mouse.MouseFrustumLine();
            const auto ray = offset.IsZero() && event_ray.IsValid() ? std::optional{event_ray} : ray_at(viewport, screen);
            return values::present(ray, values::Rhino_error::declined).and_then([&](const ON_Line& sight) {
                const auto snap = snap_near(guide_, exclusions_, viewport, sight, screen);
                return projected_point(guide_, viewport, sight, snap.transform(&Snap_mark::point)).transform([&](const ON_3dPoint& world) {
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
