#include "rhino/interactive/gestures/transforms.hpp"

#import <AppKit/NSApplication.h>
#import <AppKit/NSEvent.h>
#import <AppKit/NSView.h>
#import <Foundation/NSGeometry.h>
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
#include <functional>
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
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/screens.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"
#include "rhino/values/retirement.hpp"

namespace rhino::interactive::gestures {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Active_drag {
    Hold held;
    std::optional<ON_2dPoint> origin;
};

}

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
            return values::borrowed(magic_enum::enum_flags_test(held.rows->presence, rasm_rhino_presence_flags_follows) && !held.pending ? &held : nullptr);
        });
        std::ranges::for_each(following, [this](scene::List& held) {
            const std::expected<void, values::Rhino_error> outcome = raise(held, {.kind = rasm_rhino_display_event_kind_moved});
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

auto Resolver::at(const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now) -> std::expected<Pointer, values::Rhino_error> {
    return configured_.and_then([&] { return values::present(mouse.View(), values::Rhino_error::missing); }).and_then([&](CRhinoView& view) {
        return values::require(view.DocumentRuntimeSerialNumber() == getter_.DocumentRuntimeSerialNumber() && mouse.Viewport() == &view.ActiveViewport(), values::Rhino_error::mismatched)
            .and_then([&] {
                const ON_2dPoint screen{mouse.MousePositionDP()};
                const ON_3dPoint device{screen.x, screen.y, 0.0};
                const ON_Line ray = mouse.MouseFrustumLine();
                return values::filled(ON_3dPoint{}, values::Rhino_error::declined, [&](ON_3dPoint& world) {
                    return screen.IsValid() && ray.IsValid() && getter_.GetView3dPoint(1U, view, modifiers(), device, ray, world) && world.IsValid() && exclusions_.allows(getter_);
                }).transform([&](const ON_3dPoint& world) { return pointer_of(mouse, world, now, getter_); });
            });
    });
}

auto Resolver::preview(const ON_Xform& xform) -> void { previews_.UpdateDisplayFeedbackXform(xform); }

Subject::~Subject() = default;

namespace {

auto tip_of(const Pane& pane) -> std::optional<Pane> { return pane.drawn || !RhinoApp().AppSettings().CursorToolTipSettings().m_bEnableCursorToolTips ? std::nullopt : std::optional{pane}; }

}

auto Defined_drag::run(Subject& subject, std::uint32_t document, std::optional<const Settings&> pressed) -> std::expected<Drag_result, values::Rhino_error> {
    Defined_drag getter{subject};
    getter.SetDocument(document);
    getter.AcceptNothing(pressed ? FALSE : TRUE);
    return pressed.transform([&getter](const Settings& settings) { return getter.configure(settings); }).value_or(std::expected<void, values::Rhino_error>{}).and_then([&getter] {
        return getter.get();
    });
}

auto Defined_drag::get() -> std::expected<Drag_result, values::Rhino_error> {
    const values::Protected_region region;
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
        return sample(viewport, Point(), values::borrowed(window == ON_2iPoint::Unset ? nullptr : &window), scene::Clock::now()).and_then([&](const Sampled& final) {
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
    return values::require(exclusions_.allows(*this), values::Rhino_error::declined).and_then([&] { return pointer_at(viewport, point, *this, now, window); }).transform([&](Pointer taken) {
        return Sampled{.pointer = std::move(taken), .viewport = viewport.RuntimeSerialNumber()};
    });
}

auto Defined_drag::CalculateTransform(CRhinoViewport& viewport, const ON_3dPoint&, ON_Xform& xform) -> BOOL32 {
    const auto calculate = [&] -> BOOL32 {
        sampled_->motion =
            sampled_->motion.or_else([&] { return std::optional{values::contain(std::unexpected{values::Rhino_error::failed}, [&] { return subject_.on_move(viewport, sampled_->pointer); })}; });
        const auto moved = sampled_->motion->value_or(std::nullopt);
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
    values::contain([&] {
        subject_.on_draw(pipeline, point, now);
        CRhinoGetXform::DynamicDraw(pipeline, point);
    });
}

// --- [SUBJECTS]

auto format_of(const scene::List& list, std::uint32_t component) -> const rasm_rhino_format& { return list.rows->formats[list.rows->components[component].format]; }

auto step_of(const scene::List& list, std::uint32_t part) -> std::optional<std::uint32_t> {
    const rasm_rhino_range step = list.rows->parts[part].step;
    return step.count == 0U ? std::nullopt : std::optional{step.first};
}

namespace {

auto input_at(const scene::List& list [[clang::lifetimebound]], std::uint32_t part, rasm_rhino_input_kind kind) -> std::optional<const rasm_rhino_input&> {
    const std::vector<rasm_rhino_part>& parts = list.rows->parts;
    return values::borrowed(!list.pending && part < parts.size() && parts[part].input.kind == kind ? &parts[part].input : nullptr);
}

auto fallback_of(const scene::List& list) -> std::optional<std::uint32_t> {
    auto holds = scene::indices_of(list.rows->parts) | std::views::filter([&list](std::uint32_t part) { return list.rows->parts[part].input.kind == rasm_rhino_input_kind_hold; });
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

auto moved_past_threshold(const ON_2dPoint& origin, const CRhinoViewport& viewport, const Pointer& pointer) -> bool {
    const double tolerance = RhinoApp().AppSettings().MouseSettings().m_mouse_move_grip_tol;
    return pointer.typed.has_value()
           || values::borrowed(viewport.DisplayPipeline())
                  .transform([&](const CRhinoDisplayPipeline& pipeline) { return origin.DistanceTo(pointer.screen) > tolerance * scene::dpi_of(pipeline); })
                  .value_or(false);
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
            return scene::pick(*list_, viewport, pointer.screen, scene::Selection{.inputs = hold_inputs}).transform([](const scene::Hit& hit) { return hit.part; }).or_else([this] {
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
        std::ranges::for_each(part,
            [&](std::uint32_t chosen) { return press(list_, chosen, viewport, pointer, document_).and_then(configure).transform([&](Hold active) { take(std::move(active), pointer.screen); }); });
    }

    auto take(Hold held, ON_2dPoint origin) -> void { state_ = Active_drag{.held = std::move(held), .origin = origin}; }

    auto travelled() const -> bool { return !state_ || !state_->origin; }

    auto release() -> Hold {
        return std::exchange(state_, std::nullopt).transform([](Active_drag active) { return std::move(active.held); }).value_or(Hold{});
    }

    auto accept_number(double number) -> std::expected<void, values::Rhino_error> {
        return values::present(state_ ? &*state_ : nullptr, values::Rhino_error::declined).and_then([&](Active_drag& active) {
            return number_component()
                .transform([&](std::uint32_t component) {
                    return values::valid(number / scene::scale_of(format_of(*list_, component))).and_then([&](double value) { return apply_move(*active.held, component, value, last_at_); });
                })
                .value_or(std::unexpected{values::Rhino_error::declined});
        });
    }

    // --- [MOVING]

    auto on_move(CRhinoViewport& viewport, const Pointer& pointer) -> std::expected<std::optional<Movement>, values::Rhino_error> override {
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
            return apply_move(*active.held, viewport, typed).transform([&](ON_Xform xform) { return std::optional{Movement{.xform = xform, .grip_scales = grip_scales(active)}}; });
        };
        return state_
            .transform([&](Active_drag& active) -> std::expected<std::optional<Movement>, values::Rhino_error> {
                const bool waiting = active.origin && !moved_past_threshold(*active.origin, viewport, pointer);
                return waiting ? std::optional{Movement{.xform = ON_Xform::IdentityTransformation, .grip_scales = grip_scales(active)}} : update(active);
            })
            .value_or(std::optional<Movement>{});
    }

    auto grip_scales(const Active_drag& dragging) const -> std::optional<std::array<double, scene::coordinates>> {
        return std::optional<Drag&>{dragging.held->drag}.and_then([this](Drag& active) -> std::optional<std::array<double, scene::coordinates>> {
            const scene::Rows& rows = *list_->rows;
            const std::span<const rasm_rhino_motion> motions = scene::drag_slice(rows, active.part, rows.motions, &rasm_rhino_drag::motions);
            const auto scaled = std::ranges::find_if(motions,
                [](const rasm_rhino_motion& motion) static { return motion.kind == rasm_rhino_motion_kind_scale && magic_enum::enum_flags_test(motion.flags, rasm_rhino_motion_flags_grip_frame); });
            const auto solved = [&](const rasm_rhino_motion& motion, const Motion_start& start) {
                const scene::Reader base{active.base.snapshot, active.base.evaluation, active.part};
                const std::vector<double> currents = scene::values_of(*list_, &scene::Value::current);
                const ON_Xform factors = motion_of(base, motion, scene::slice(currents, motion.components)) * start.inverse;
                const auto& [x_axis, y_axis, z_axis] = start.frame.directions;
                return std::array{(factors * x_axis) * x_axis, (factors * y_axis) * y_axis, (factors * z_axis) * z_axis};
            };
            return scaled == motions.end() ? std::nullopt : std::optional{solved(*scaled, active.motions[static_cast<std::size_t>(std::ranges::distance(motions.begin(), scaled))])};
        });
    }

    // --- [SHOWING]

    auto on_draw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint&, scene::Clock::time_point now) -> void override {
        last_at_ = now;
        const bool drawn = drawing_.transform([&](scene::Scene& drawing) { return scene::draw(*list_, drawing, pipeline, scene::Selection{}, now).has_value(); }).value_or(true);
        const auto shown = [&] { return drawn ? drag() : std::nullopt; };
        std::ranges::for_each(shown(), [&](const Drag& active) {
            scene::Evaluation& evaluation = scene::evaluation_of(*list_, pipeline, now);
            const auto marked = [&] { return active.capture && (!active.capture->magnet || !active.capture->magnet->landmark) ? active.capture : std::nullopt; };
            std::ranges::for_each(marked(), [&](const Capture& capture) { show(pipeline, evaluation, active, capture, now); });
            const auto stopped = [&] { return active.clamped ? std::optional{evaluation.placements[active.part].frame.origin} : std::nullopt; };
            std::ranges::for_each(stopped(), [&](const ON_3dPoint& origin) {
                const scene::Reader reader{*list_, evaluation, active.part};
                guide(pipeline, origin, active.sampled, scene::look_with(reader, reader.row().style, rasm_rhino_style_state_faulted, now).stroke);
            });
        });
    }

    auto pane() const -> std::optional<Pane> override {
        return component().transform([this](std::uint32_t component) {
            const rasm_rhino_format& format = format_of(*list_, component);
            return Pane{
                .value = list_->values[component].current * scene::scale_of(format),
                .distance = format.kind == rasm_rhino_format_kind_length,
                .drawn = drag().transform([this](const Drag& held) { return list_->rows->parts[held.part].readout.count != 0U; }).value_or(false)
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
            scene::label(pipeline, run, scene::anchor_of(run, ON_2dPoint{pixel.x + (look.extent * dpi), pixel.y}, 0.0, look.row, dpi), look, false, drawing_.transform([](scene::Scene& held) -> viewport::State& { return *held.viewport; }));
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
    std::optional<scene::Scene&> drawing_;
    std::optional<Active_drag> state_;
    std::optional<Caption> caption_{};
    scene::Clock::time_point last_at_;
    std::uint32_t document_;
};

}

// --- [CARRYING]

Elevated::~Elevated() = default;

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

class Carry_getter final : public CRhinoGetPoint, public Elevated {
public:
    Carry_getter(scene::Scene& state, std::shared_ptr<scene::List> list, const CRhinoDoc& document, std::uint32_t part, scene::Clock::time_point now)
        : state_{state}, list_{std::move(list)}, document_{document}, last_at_{now}, part_{part} {}

    auto last_at() const noexcept -> scene::Clock::time_point { return last_at_; }

    auto elevator() const -> std::optional<ON_Line> override {
        ON_Line held;
        return InElevatorMode(held) && held.IsValid() ? std::optional{held} : std::nullopt;
    }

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
            CRhinoGetPoint::DynamicDraw(pipeline, point);
            std::ranges::for_each(input(), [&](const rasm_rhino_input& held) {
                scene::Evaluation& evaluation = scene::evaluation_of(*list_, pipeline, now);
                std::ranges::for_each(receiver_.and_then([](const CRhinoObjRef& reference) { return values::borrowed(reference.Object()); }),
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
        const auto viewport = values::borrowed<const CRhinoViewport>(view == nullptr ? nullptr : last != nullptr && last->ParentView() == view ? last : &view->ActiveViewport());
        const ON_2iPoint window = Point2d();
        return viewport.and_then([&](const CRhinoViewport& shown) { return receiver(shown, Point(), values::borrowed(window != ON_2iPoint::Unset ? &window : nullptr), last_at_); });
    }

private:
    auto input() const [[clang::lifetimebound]] -> std::optional<const rasm_rhino_input&> { return input_at(*list_, part_, rasm_rhino_input_kind_carry); }

    auto receiver(const CRhinoViewport& viewport, const ON_3dPoint& point, std::optional<const ON_2iPoint&> window, scene::Clock::time_point now) -> std::optional<CRhinoObjRef> {
        const auto screen = pointer_at(viewport, point, *this, now, window).transform([](const Pointer& pointer) { return pointer.screen; });
        const CRhinoObjRefArray picked = screen.transform([&](ON_2dPoint at) { return picks_of(document_, viewport, at); }).value_or(CRhinoObjRefArray{});
        auto receiver = input().and_then([&](const rasm_rhino_input& held) { return receiver_of(picked, held.onto); });
        mark_fault(*list_, picked.Count() > 0 && !receiver, now);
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

// --- [POINTERS]

namespace {

auto port_of(const CRhinoViewport& viewport, ON_2iPoint window) -> ON_2dPoint {
    viewport.ClientToScreenPort(window);
    return ON_2dPoint{static_cast<double>(window.x), static_cast<double>(window.y)};
}

auto modifiers_of(NSEvent* event) -> std::uint32_t { return static_cast<std::uint32_t>(event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask); }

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
        .pressure = event.type == NSEventTypeLeftMouseDragged ? std::optional{static_cast<double>(event.pressure)} : std::nullopt,
        .at = now,
        .modifiers = modifiers_of(event)
    };
}

auto pointer_through(const CRhinoViewport& viewport, ON_2dPoint screen, std::optional<ON_3dPoint> point, std::optional<const CRhinoGetPoint&> getter, NSEvent* event, scene::Clock::time_point now)
    -> std::expected<Pointer, values::Rhino_error> {
    return values::filled(ON_Line{}, values::Rhino_error::missing, [&](ON_Line& ray) {
        return viewport.VP().GetFrustumLine(screen.x, screen.y, ray) && ray.IsValid();
    }).and_then([&](const ON_Line& ray) {
        const ON_3dPoint world = point ? *point : ray.ClosestPointTo(viewport.VP().TargetPoint());
        return values::require(world.IsValid(), values::Rhino_error::invalid).transform([&] { return pointer_from(screen, world, ray, getter, event, now); });
    });
}

}

auto modifiers() -> std::uint32_t { return modifiers_of(NSApp.currentEvent); }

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
    return (window ? std::expected<ON_2dPoint, values::Rhino_error>{port_of(viewport, *window)} : projected()).and_then([&](ON_2dPoint at) {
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

auto context_at(const CRhinoViewport& viewport, ON_2dPoint screen) -> std::optional<CRhinoPickContext> {
    CRhinoPickContext context;
    context.m_view = viewport.ParentView();
    return viewport.VP().GetFrustumLine(screen.x, screen.y, context.m_pick_line) && viewport.SetClippingRegionTransformation(ON_Round(screen.x), ON_Round(screen.y), context.m_pick_region)
               ? std::optional{context}
               : std::nullopt;
}

// --- [ROUTES]

namespace {

auto accepts(CRhinoGet::result result) noexcept -> bool { return result == CRhinoGet::point || result == CRhinoGet::number || result == CRhinoGet::nothing; }

auto hold(scene::Scene&, const std::shared_ptr<scene::List>& list, std::uint32_t part, const CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now)
    -> std::optional<CRhinoCommand::result> {
    const std::uint32_t serial = document.RuntimeSerialNumber();
    const Pointer pointer = pointer_of(mouse, mouse.MousePosition3d(), now);
    const auto run = [&](Hold held) {
        const Settings& settings = held->drag->settings;
        Drag_subject subject{list, std::nullopt, serial, now};
        subject.take(std::move(held), pointer.screen);
        const auto answer = Defined_drag::run(subject, serial, settings).and_then([&subject](const Drag_result& ended) {
            return ended.number.transform([&subject](double number) { return subject.accept_number(number); }).value_or(std::expected<void, values::Rhino_error>{}).transform([&ended] {
                return ended;
            });
        });
        const bool travelled = subject.travelled();
        Hold moved = subject.release();
        const auto close = [&](const Drag_result& ended) -> std::optional<CRhinoCommand::result> {
            const auto kept = [&] { return accepts(ended.result) ? result_of(drop(std::move(moved), subject.last_at())) : ended.command; };
            return ended.result == CRhinoGet::point && !travelled ? std::nullopt : std::optional{kept()};
        };
        return answer.transform(close).or_else([](values::Rhino_error refusal) {
            return std::expected<std::optional<CRhinoCommand::result>, values::Rhino_error>{result_of(std::unexpected{refusal})};
        });
    };
    const auto outcome =
        values::present(mouse.Viewport(), values::Rhino_error::missing).and_then([&](const CRhinoViewport& viewport) { return press(list, part, viewport, pointer, serial); }).and_then(run);
    return outcome ? *outcome : std::optional{outcome.error() == values::Rhino_error::declined ? CRhinoCommand::nothing : CRhinoCommand::failure};
}

auto carry(scene::Scene& state, const std::shared_ptr<scene::List>& list, std::uint32_t part, const CRhinoDoc& document, const CRhinoMouseEventArgs&, scene::Clock::time_point now)
    -> std::optional<CRhinoCommand::result> {
    const rasm_rhino_range tooltip = list->rows->parts[part].tooltip;
    Carry_getter getter{state, list, document, part, now};
    getter.SetDocument(document.RuntimeSerialNumber());
    const auto prompt = tooltip.count == 0U ? std::nullopt : std::optional{scene::text_of(*list->rows, tooltip)};
    std::ranges::for_each(prompt, [&](const ON_wString& caption) { getter.SetCommandPrompt(caption); });
    getter.PermitObjectSnap(FALSE);
    interact(*list, now, [part](scene::Interaction& next) { next.pressed = scene::Press{.part = part, .faulted = false}; });
    const bool pointed = getter.GetPoint(nullptr, true) == CRhinoGet::point;
    const std::optional<CRhinoObjRef> receiver = pointed ? getter.received() : std::nullopt;
    const auto ran = receiver.and_then([](const CRhinoObjRef& reference) { return values::borrowed(reference.Object()); }).and_then([&](const CRhinoObject& object) {
        return input_at(*list, part, rasm_rhino_input_kind_carry).transform([&](const rasm_rhino_input& held) {
            return result_of(raise(*list, {.point = getter.Point(), .object = values::identity_of(object), .edit = held.edit, .kind = rasm_rhino_display_event_kind_ran}));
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

auto finish_move(Hold held, const std::expected<void, values::Rhino_error>& applied, scene::Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return applied.and_then([&] { return drop(std::move(held), now); });
}

auto enclose(scene::Scene&, const std::shared_ptr<scene::List>& list, std::uint32_t part, const CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now)
    -> std::optional<CRhinoCommand::result> {
    const std::uint32_t keys = modifiers();
    const auto chooses = [keys](
                             bool selected, bool inside) { return (keys & NSEventModifierFlagCommand) != 0U ? selected && !inside : inside || (selected && (keys & NSEventModifierFlagShift) != 0U); };
    const ON_2fPoint client = mouse.MousePositionDP();
    const POINT corner{.x = static_cast<decltype(POINT::x)>(std::lround(client.x)), .y = static_cast<decltype(POINT::y)>(std::lround(client.y))};
    CRhinoGetPoint getter;
    getter.SetDocument(document.RuntimeSerialNumber());
    const bool drawn = getter.Get2dRectangle(mouse.View(), &corner) == CRhinoGet::rect2d;
    const auto picked = [&](const rasm_rhino_input& input, const CRhinoPickContext& context, const CRhinoDisplayPipeline& pipeline) {
        const scene::Reader reader{*list, scene::evaluation_of(*list, pipeline, now), part};
        const std::span<const rasm_rhino_join> members = scene::slice(list->rows->joins, input.joins);
        const std::vector<std::uint32_t> flags = members | std::views::transform(&rasm_rhino_join::component) | std::ranges::to<std::vector>();
        const std::vector<ON_COMPONENT_INDEX> components = scene::enclosed(reader, context);
        const std::uint64_t defined = list->defined;
        const std::uint32_t edit = input.edit;
        const auto writable = [&](const auto& entry) { return !scene::is_locked(*list->rows, std::get<1>(entry).component); };
        const auto flagged = press(list, flags, document.RuntimeSerialNumber())
                                 .transform([&](Hold held) {
                                     const auto places = places_of(reader, input.places) | std::ranges::to<std::vector>();
                                     const auto applied = values::each(std::views::zip(places, members) | std::views::filter(writable), [&](const auto& entry) {
                                         const auto& [place, join] = entry;
                                         double depth = 0.0;
                                         double distance = 0.0;
                                         const bool inside = context.PickPoint(reader.placement().frame.sized * place, &depth, &distance);
                                         return apply_move(*held, join.component, chooses(scene::equal(list->values[join.component].current, 1.0), inside) ? 1.0 : 0.0, now);
                                     });
                                     return finish_move(std::move(held), applied, now);
                                 })
                                 .value_or(std::expected<void, values::Rhino_error>{});
        return result_of(flagged.and_then([&] {
            return values::each(components, [&](const ON_COMPONENT_INDEX& component) {
                return list->current(defined) ? raise(*list, {.component = std::bit_cast<rasm_rhino_component_index>(component), .edit = edit, .kind = rasm_rhino_display_event_kind_ran})
                                              : std::expected<void, values::Rhino_error>{};
            });
        }));
    };
    const auto selected = [&](const rasm_rhino_input& input) {
        return values::borrowed(drawn ? getter.View() : nullptr)
            .and_then([&](CRhinoView& view) {
                return window_pick_of(view, getter.Rectangle2d()).and_then([&](const CRhinoPickContext& context) {
                    return values::borrowed(view.ActiveViewport().DisplayPipeline()).transform([&](const CRhinoDisplayPipeline& pipeline) { return picked(input, context, pipeline); });
                });
            })
            .value_or(getter.CommandResult());
    };
    return input_at(*list, part, rasm_rhino_input_kind_enclose).transform(selected).value_or(CRhinoCommand::nothing);
}

auto ignore(scene::Scene&, const std::shared_ptr<scene::List>&, std::uint32_t, const CRhinoDoc&, const CRhinoMouseEventArgs&, scene::Clock::time_point) -> std::optional<CRhinoCommand::result> {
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
    Route{.kind = rasm_rhino_input_kind_carry, .run = carry}
};

static_assert(scene::indexed(routes, &Route::kind));

auto enter_number(const std::shared_ptr<scene::List>& list, double number, std::uint32_t document, scene::Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    const std::optional<std::uint32_t> component = fallback_of(*list).and_then([&list](std::uint32_t part) { return step_of(*list, part); });
    return component
        .transform([&](std::uint32_t selected) {
            return press(list, std::array{selected}, document).and_then([&](Hold held) {
                const auto applied = apply_move(*held, selected, number / scene::scale_of(format_of(*list, selected)), now);
                return finish_move(std::move(held), applied, now);
            });
        })
        .value_or(std::expected<void, values::Rhino_error>{});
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

auto step_gizmo(scene::Scene& state, const std::shared_ptr<scene::List>& list, std::span<const double> start, std::uint32_t serial, scene::Clock::time_point& cursor)
    -> std::optional<std::expected<void, values::Rhino_error>> {
    Drag_subject subject{list, state, serial, cursor};
    const auto answer = Defined_drag::run(subject, serial);
    cursor = subject.last_at();
    const auto number = answer ? answer->number : std::nullopt;
    const auto typed = number.transform([&](double value) { return subject.accept_number(value); }).value_or(std::expected<void, values::Rhino_error>{});
    Hold held = subject.release();
    const auto interrupted = [&](values::Rhino_error refusal) {
        dismiss(std::move(held), cursor);
        revert(*list, start, serial);
        return std::optional{std::expected<void, values::Rhino_error>{std::unexpected{refusal}}};
    };
    const auto advanced = [&](CRhinoGet::result result) -> std::optional<std::expected<void, values::Rhino_error>> {
        const std::expected<void, values::Rhino_error> placed =
            held ? finish_move(std::move(held), typed, cursor)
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
    return values::require(std::ranges::any_of(list->rows->parts, [](const rasm_rhino_part& part) { return part.input.kind == rasm_rhino_input_kind_hold; }), values::Rhino_error::declined)
        .and_then([&] {
            scene::Clock::time_point cursor = now;
            const auto step = [&] { return step_gizmo(state, list, start, serial, cursor); };
            return settle(step);
        });
}

auto drag(scene::Scene& state, const std::shared_ptr<scene::List>& list, std::uint32_t part, const CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now)
    -> std::optional<CRhinoCommand::result> {
    const std::vector<rasm_rhino_part>& parts = list->rows->parts;
    return values::borrowed(part < parts.size() ? &parts[part].input : nullptr)
        .transform([&](const rasm_rhino_input& input) { return std::invoke(routes[std::to_underlying(input.kind)].run, state, list, part, document, mouse, now); })
        .value_or(CRhinoCommand::nothing);
}

}
