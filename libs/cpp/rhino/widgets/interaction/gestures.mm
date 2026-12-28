#include "gestures.hpp"

#import <AppKit/NSEvent.h>
#import <Foundation/NSProcessInfo.h>
#include <boost/scope/scope_exit.hpp>
#include <boost/scope/unique_resource.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <functional>
#include <iterator>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "drags.hpp"
#include "events.hpp"
#include "guides.hpp"
#include "holds.hpp"
#include "pointers.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/callbacks.hpp"
#include "rhino/errors.hpp"
#include "rhino/geometry.hpp"
#include "rhino/identities.h"
#include "rhino/viewport/captures.hpp"
#include "rhino/viewport/displays.hpp"
#include "rhino/viewport/picks.hpp"
#include "rhino/widgets/drawing/views.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/evaluations.hpp"
#include "rhino/widgets/lists/lists.hpp"
#include "rhino/widgets/lists/readers.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/lists/scenes.hpp"
#include "rhino/widgets/lists/states.hpp"
#include "rhino/widgets/lists/values.hpp"
#include "rhino/widgets/motion/motions.hpp"
#include "rhino/widgets/motion/scalars.hpp"
#include "rhino/widgets/primitives/picking.hpp"
#include "rhino/widgets/styles/styles.hpp"
#include "rhino/widgets/styles/transitions.hpp"
#include "rhino/widgets/text/formats.hpp"
#include "rhino/widgets/text/labels.hpp"
#include "rhino/widgets/text/lettering.hpp"

using data::outcomes::borrowed;
using data::outcomes::each;

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

auto fallback_of(const List& list) -> std::optional<std::uint32_t> {
    auto holds = indices_of(list.rows->parts) | std::views::filter([&list](std::uint32_t part) { return list.rows->parts[part].input.kind == rhino_input_kind_hold; });
    return list.interaction.focused.or_else([&holds] -> std::optional<std::uint32_t> {
        const auto first = std::ranges::begin(holds);
        return first != std::ranges::end(holds) && std::ranges::next(first) == std::ranges::end(holds) ? std::optional{*first} : std::nullopt;
    });
}

auto tooltip_of(const Rows& rows [[clang::lifetimebound]], std::uint32_t part) -> std::optional<const ON_wString&> {
    const rhino_range tooltip = rows.parts[part].tooltip;
    return tooltip.count == 0U ? std::nullopt : std::optional<const ON_wString&>{text_of(rows, tooltip)};
}

auto draw_tracking_line(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& from, const ON_3dPoint& to, const ON_Color& color) -> void {
    const ON_Color prior = pipeline.SetObjectColor(color);
    const boost::scope::scope_exit restored{[&] noexcept { pipeline.SetObjectColor(prior); }};
    pipeline.DrawDottedLine(from, to);
}

class Drag_subject final : public Subject {
public:
    Drag_subject(std::shared_ptr<List> list, std::optional<Scene&> drawing, std::uint32_t document, Clock::time_point now)
        : list_{std::move(list)}, drawing_{drawing}, last_at_{now}, document_{document} {}

    auto last_at() const noexcept -> Clock::time_point { return last_at_; }

    auto authority() const -> std::shared_ptr<Authority> override { return state_ ? state_->authority : nullptr; }

    // --- [PRESSING]

    auto on_press(Defined_drag& getter, CRhinoViewport& viewport, const Pointer& pointer) -> void override {
        last_at_ = pointer.at;
        const auto pick = [&] {
            const Selection selection{.inputs = hold_inputs};
            return pick_published(*list_, viewport, pointer.screen, selection, pointer.at).or_else([&] { return widgets::pick(*list_, viewport, pointer.screen, selection, pointer.at); });
        };
        const auto configure = [&](Hold active) {
            boost::scope::scope_exit cleared{[&getter] noexcept { values::contain([&getter] { getter.ClearConstraints(); }); }};
            return getter.configure(active->drag->guide).transform([&] {
                cleared.set_active(false);
                return std::move(active);
            });
        };
        list_->read(pointer.at, [&] {
            const auto hit = state_ || list_->pending ? std::nullopt : pick();
            std::ranges::for_each(hit, [&](const Hit& chosen) {
                Pointer sampled = pointer;
                sampled.point = chosen.source ? chosen.contact_world.value_or(ON_3dPoint::UnsetPoint) : pointer.point;
                const auto origin = pointer_contact(viewport, sampled, chosen.source);
                const auto capture = acquire(list_, chosen.part, document_, pointer.at, origin);
                state_ = press(list_, chosen.part, pointer, document_, viewport, capture).and_then(configure).value_or(Hold{});
            });
        });
    }

    auto take(Hold held) -> void { state_ = std::move(held); }

    auto travelled() const -> bool { return !state_ || travelled_; }

    auto owns() const -> bool { return !state_ || state_->authority->active(); }

    auto release() -> Hold { return std::move(state_); }

    auto accept_number(std::optional<double> number, unsigned int serial) -> std::expected<void, values::Rhino_error> {
        const auto apply = [&](double entered) {
            return normalized(entered).and_then([&](double value) {
                const auto shown = viewport::viewport_of(serial).and_then([&](const CRhinoViewport& port) { return borrowed(port.DocumentRuntimeSerialNumber() == document_ ? &port : nullptr); });
                state_->authority->contact.sampled = pointer_contact(shown);
                state_->viewport = shown.transform(&CRhinoViewport::ViewportId).value_or(ON_nil_uuid);
                return apply_move(*state_, state_->drag->primary, value, last_at_);
            });
        };
        return state_ && owns() ? number.transform(apply).value_or(std::expected<void, values::Rhino_error>{}) : std::expected<void, values::Rhino_error>{};
    }

    // --- [MOVING]

    auto on_move(CRhinoViewport& viewport, const Pointer& pointer) -> std::expected<std::optional<Movement>, values::Rhino_error> override {
        last_at_ = pointer.at;
        return borrowed(owns() ? state_.get() : nullptr)
            .transform([&](Holding& held) -> std::expected<std::optional<Movement>, values::Rhino_error> {
                Drag& active = *held.drag;
                travelled_ = travelled_ || pointer.typed.has_value() || past_grip_threshold(active.screen, viewport, pointer);
                const auto movement = [&](const ON_Xform& xform) { return std::optional{Movement{.xform = xform, .grip_scales = grip_scales(active)}}; };
                const auto update = [&] {
                    return pointer.typed.transform([this](double number) { return normalized(number).transform([](double value) { return std::optional{value}; }); })
                        .value_or(std::expected<std::optional<double>, values::Rhino_error>{})
                        .and_then([&](std::optional<double> number) {
                            Pointer typed = pointer;
                            typed.typed = number;
                            return apply_move(held, viewport, typed).transform(movement);
                        });
                };
                return travelled_ ? update() : std::expected<std::optional<Movement>, values::Rhino_error>{movement(ON_Xform::IdentityTransformation)};
            })
            .value_or(std::optional<Movement>{});
    }

    auto grip_scales(Drag& active) const -> std::optional<std::array<double, coordinates>> {
        const auto motions = drag_motions(*active.base.snapshot.rows, active.part);
        const auto scaled = std::ranges::find_if(
            motions, [](const rhino_motion& motion) static { return motion.kind == rhino_motion_kind_scale && magic_enum::enum_flags_test(motion.flags, rhino_motion_flags_grip_frame); });
        const auto solved = [&](const rhino_motion& motion, const Motion_start& start) {
            const Reader base{active.base.snapshot, active.base.evaluation, active.part};
            const auto currents = travelled_ ? std::span{active.workspace}.first(active.initials.size()) : std::span{active.initials};
            const ON_Xform factors = motion_of(base, motion, slice(currents, motion.components)) * start.inverse;
            const auto& [x_axis, y_axis, z_axis] = start.frame.directions;
            return std::array{(factors * x_axis) * x_axis, (factors * y_axis) * y_axis, (factors * z_axis) * z_axis};
        };
        return scaled == motions.end() ? std::nullopt : std::optional{solved(*scaled, active.motions[static_cast<std::size_t>(scaled - motions.begin())])};
    }

    // --- [SHOWING]

    auto on_draw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint&, Clock::time_point now) -> void override {
        const bool drawn = owns() && drawing_.transform([&](Scene& drawing) { return draw(*list_, drawing, pipeline, Selection{.preview = true}, now).has_value(); }).value_or(true);
        const auto shown = viewport::active_viewport_of(pipeline);
        const bool sampled = drawn && state_ && shown && shown->ViewportId() == state_->viewport;
        const auto active = sampled ? state_->part() : std::nullopt;
        std::ranges::for_each(active, [&](std::uint32_t part) {
            const Drag& held = *state_->drag;
            Evaluation& evaluation = evaluation_of(*list_, pipeline, now);
            const Reader reader{*list_, evaluation, part};
            auto visible = std::ranges::ref_view{held.snap} | std::views::filter([](const Held_snap& snap) { return !snap.magnet || !snap.magnet->landmark; });
            std::ranges::for_each(visible, [&](const Held_snap& snap) { show(pipeline, reader, held.sampled, snap, now); });
            const auto fault = held.clamped ? std::optional{resolved_style_of(reader, reader.row().style, rhino_style_state_faulted, now).stroke} : std::nullopt;
            std::ranges::for_each(fault, [&](const ON_Color& color) { draw_tracking_line(pipeline, reader.placement().frame.origin, held.sampled, color); });
        });
    }

    auto pane() const -> std::optional<Pane> override {
        const auto part = state_ && owns() ? state_->part() : std::nullopt;
        return part.transform([this](std::uint32_t active) {
            const auto primary = state_->drag->primary;
            const rhino_format& format = format_of(*list_, primary);
            return Pane{.value = list_->values[primary].current * scale_of(format), .distance = format.kind == rhino_format_kind_length, .drawn = list_->rows->parts[active].readout.count != 0U};
        });
    }

    auto prompt() const -> ON_wString override {
        const auto part = state_ && owns() ? state_->part() : std::nullopt;
        return part.or_else([this] { return fallback_of(*list_); }).and_then([this](std::uint32_t active) { return tooltip_of(*list_->rows, active); }).value_or(ON_wString::EmptyString);
    }

private:
    auto show(CRhinoDisplayPipeline& pipeline, const Reader& reader, const ON_3dPoint& sampled, const Held_snap& snap, Clock::time_point now) -> void {
        draw_tracking_line(pipeline, sampled, snap.at, RhinoApp().AppSettings().TrackingColor());
        pipeline.DrawActivePoint(snap.at);
        const auto named = [&] {
            ON_Xform screen;
            return !snap.name.IsEmpty() && pipeline.VP().GetXform(ON::world_cs, ON::screen_cs, screen) ? std::optional{screen * snap.at} : std::nullopt;
        };
        std::ranges::for_each(named(), [&](const ON_3dPoint& pixel) {
            const Resolved_style style = resolved_style_of(reader, now);
            const double dpi = dpi_of(pipeline);
            const Run& run = measured(caption_, {.text = snap.name, .rows = list_->rows, .style = &style.row.get(), .measures = {style.font_size, dpi}});
            label(pipeline, run, anchor_of(run, ON_2dPoint{pixel.x + (style.extent * dpi), pixel.y}, 0.0, style.row, dpi), style, false, *list_->rows);
        });
    }

    auto drag() const [[clang::lifetimebound]] -> std::optional<const Drag&> { return state_ ? std::optional<const Drag&>{state_->drag} : std::nullopt; }

    auto normalized(double number) const -> std::expected<double, values::Rhino_error> {
        const auto active = drag();
        const auto allowed = [&] { return !is_locked(*list_->rows, active->primary) && std::ranges::none_of(active->frames, [&](rhino_range range) { return contains(range, active->primary); }); };
        return values::require(active && allowed(), values::Rhino_error::declined).and_then([&] { return values::valid(number / scale_of(format_of(*list_, active->primary))); });
    }

    std::shared_ptr<List> list_;
    std::optional<Scene&> drawing_;
    Hold state_{};
    bool travelled_{};
    std::optional<Caption> caption_{};
    Clock::time_point last_at_;
    std::uint32_t document_;
};

auto input_at(const List& list [[clang::lifetimebound]], std::uint32_t part, rhino_input_kind kind) -> std::optional<const rhino_input&> {
    const std::vector<rhino_part>& parts = list.rows->parts;
    return borrowed(part < parts.size() && parts[part].input.kind == kind ? &parts[part].input : nullptr);
}

auto picks_of(const CRhinoDoc& document, const CRhinoViewport& viewport, ON_2dPoint screen) -> CRhinoObjRefArray {
    CRhinoObjRefArray picked;
    std::ranges::for_each(context_at(viewport, screen), [&](CRhinoPickContext& context) {
        context.m_pick_mode = viewport.DisplayModeIsShaded() ? CRhinoPickContext::shaded_pick : CRhinoPickContext::wireframe_pick;
        context.m_bSkipSelected = false;
        viewport::set_clipping(context, viewport);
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
    Carry_getter(Scene& state, std::shared_ptr<List> list, const CRhinoDoc& document, std::uint32_t part, unsigned int viewport, Authority& authority)
        : state_{state}, list_{std::move(list)}, document_{document}, authority_{authority}, origin_{.rows = list_->rows, .part = part}, viewport_{viewport} {}

    auto part() const -> std::optional<std::uint32_t> { return list_->part_from(*origin_.rows, origin_.part); }

    auto viewport() const -> std::optional<const CRhinoViewport&> {
        return borrowed<const CRhinoViewport>(CRhinoViewport::FromRuntimeSerialNumber(viewport_)).and_then([&](const CRhinoViewport& shown) {
            return borrowed(shown.ParentView() == View() && shown.DocumentRuntimeSerialNumber() == authority_.document ? &shown : nullptr);
        });
    }

    auto OnMouseDown(CRhinoViewport& viewport, UINT flags, const ON_3dPoint& point, const ON_2iPoint* window) -> void override {
        viewport_ = viewport.RuntimeSerialNumber();
        CRhinoGetPoint::OnMouseDown(viewport, flags, point, window);
    }

    auto OnMouseMove(CRhinoViewport& viewport, UINT flags, const ON_3dPoint& point, const ON_2iPoint* window) -> void override {
        const Clock::time_point now = Clock::now();
        values::contain([&] {
            viewport_ = viewport.RuntimeSerialNumber();
            receiver_ = receiver(viewport, point, borrowed(window), now);
            CRhinoGetPoint::OnMouseMove(viewport, flags, point, window);
        });
    }

    auto DynamicDraw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& point) -> void override {
        const Clock::time_point now = Clock::now();
        values::contain([&] {
            const auto shown = viewport::active_viewport_of(pipeline);
            const auto drawn = authority_.active() && shown && shown->RuntimeSerialNumber() == viewport_ ? part() : std::nullopt;
            std::ranges::for_each(drawn, [&](std::uint32_t active) {
                std::ranges::for_each(input_at(*list_, active, rhino_input_kind_carry), [&](const rhino_input& held) {
                    Evaluation& evaluation = evaluation_of(*list_, pipeline, now);
                    std::ranges::for_each(receiver_.and_then([](const CRhinoObjRef& reference) { return borrowed(reference.Object()); }),
                        [&](const CRhinoObject& object) { pipeline.DrawObject(&object, nullptr, resolved_style_of(*list_, evaluation, held.candidate_style, rhino_style_state_hover).stroke); });
                    pipeline.PushModelTransform(pipeline.ModelTransform() * ON_Xform::TranslationTransformation(point - evaluation.placements[active].frame.origin));
                    const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopModelTransform(); }};
                    return draw(*list_, state_, pipeline, Selection{.parts = rhino_range{.first = active, .count = 1U}}, now);
                });
            });
            CRhinoGetPoint::DynamicDraw(pipeline, point);
        });
    }

    auto received(Clock::time_point at) -> std::optional<CRhinoObjRef> {
        const ON_2iPoint window = Point2d();
        return viewport().and_then([&](const CRhinoViewport& shown) { return receiver(shown, Point(), borrowed(window != ON_2iPoint::Unset ? &window : nullptr), at); });
    }

private:
    auto receiver(const CRhinoViewport& viewport, const ON_3dPoint& point, std::optional<const ON_2iPoint&> window, Clock::time_point now) -> std::optional<CRhinoObjRef> {
        const bool admitted = authority_.active() && viewport.DocumentRuntimeSerialNumber() == authority_.document && hosted(state_, list_->handle, viewport, &Host::shows);
        const auto grabbed = admitted ? part() : std::nullopt;
        return grabbed.and_then([&](std::uint32_t active) {
            return input_at(*list_, active, rhino_input_kind_carry).and_then([&](const rhino_input& input) {
                const auto pointer = pointer_at(viewport, point, *this, now, window);
                const auto valid = authority_.active() ? borrowed(pointer ? &*pointer : nullptr) : std::nullopt;
                return valid.and_then([&](const Pointer& sampled) {
                    authority_.at = now;
                    authority_.retarget(active);
                    authority_.contact.sampled = pointer_contact(viewport, sampled);
                    return receiver_of(picks_of(document_, viewport, sampled.screen), input.onto);
                });
            });
        });
    }

    Scene& state_;
    std::shared_ptr<List> list_;
    const CRhinoDoc& document_;
    Authority& authority_;
    std::optional<CRhinoObjRef> receiver_;
    Part_origin origin_;
    unsigned int viewport_{};
};

}

struct Trackpad {
    struct Tracking {
        Hold held;
        NSEventMask phases{};
        bool sampling{};
    };

    std::weak_ptr<List> list;
    std::function<bool(const CRhinoViewport&)> shows;
    std::function<bool(std::uint32_t part, const CRhinoMouseEventArgs& mouse, Clock::time_point now)> entered;
    std::function<void(Hold held, Clock::time_point now)> ended;
    std::shared_ptr<Tracking> tracking{};
    bool attached{true};

    auto take(std::uint64_t hold) -> std::shared_ptr<Tracking> { return tracking && tracking->held->authority->contact.hold == hold ? std::exchange(tracking, nullptr) : nullptr; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RUNS]

namespace {

auto accepts(CRhinoGet::result result) noexcept -> bool { return std::ranges::contains(std::array{CRhinoGet::point, CRhinoGet::number, CRhinoGet::nothing}, result); }

auto retire(List& list, Authority& authority, Clock::time_point at) -> bool {
    const bool finished = authority.finish();
    const auto released = [&] {
        auto next = list.interaction;
        next.pressed.reset();
        return finished && !authority.superseded_press && list.interaction.held(authority.contact.hold) ? std::optional{next} : std::nullopt;
    };
    std::ranges::for_each(released(), [&](const Interaction& next) { interact(list, at, [&next](Interaction& current) { current = next; }); });
    return finished;
}

auto cancel_modal(List& list, Authority& authority, Clock::time_point at) -> void {
    const bool retired = authority.list.lock().get() == &list && retire(list, authority, at);
    const auto canceled = retired && authority.announced
                              ? std::optional{Event{.object = {.document = authority.document, .id = {}}, .kind = rhino_display_event_kind_canceled, .contact = authority.contact}}
                              : std::nullopt;
    std::ranges::for_each(canceled, [&list](const Event& event) { notify(list, event); });
}

auto take_pointer(List& list, Authority& authority, std::uint32_t part, Clock::time_point now) -> void {
    authority.claim({});
    interact(list, now, [&](Interaction& next) { next.pressed = Press{.part = part, .faulted = false, .hold = authority.contact.hold}; });
    authority.announce();
}

auto hold(const std::shared_ptr<List>& list, std::uint32_t part, const CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, Clock::time_point now, const std::shared_ptr<Authority>& authority)
    -> std::optional<CRhinoCommand::result> {
    const std::uint32_t serial = document.RuntimeSerialNumber();
    const Pointer pointer = pointer_of(mouse, mouse.MousePosition3d(), now);
    const auto run = [&](Hold held) {
        const Guide& guide = held->drag->guide;
        Drag_subject subject{list, std::nullopt, serial, now};
        subject.take(std::move(held));
        const auto answer = Defined_drag::run(subject, serial, guide).and_then([&subject](const Drag_result& ended) {
            return subject.accept_number(ended.number, ended.viewport).transform([&ended] { return ended; });
        });
        const bool travelled = subject.travelled();
        const bool owned = subject.owns();
        Hold moved = subject.release();
        const auto clicked = [&] -> std::optional<CRhinoCommand::result> {
            dismiss(std::move(moved), subject.last_at());
            return std::nullopt;
        };
        const auto dragged = [&](const Drag_result& ended) { return std::optional{accepts(ended.result) ? result_of(drop(std::move(moved), subject.last_at())) : ended.command}; };
        const auto close = [&](const Drag_result& ended) { return !owned ? std::optional{CRhinoCommand::cancel} : ended.result == CRhinoGet::point && !travelled ? clicked() : dragged(ended); };
        return answer.transform(close).or_else(
            [](values::Rhino_error refusal) { return std::expected<std::optional<CRhinoCommand::result>, values::Rhino_error>{result_of(std::unexpected{refusal})}; });
    };
    const auto outcome =
        values::present(mouse.Viewport(), values::Rhino_error::missing).and_then([&](const CRhinoViewport& viewport) { return press(list, part, pointer, serial, viewport, authority); }).and_then(run);
    return *outcome.or_else([&](values::Rhino_error error) -> std::expected<std::optional<CRhinoCommand::result>, values::Rhino_error> {
        std::ranges::for_each(borrowed(authority.get()), [&](Authority& opened) { cancel_modal(*list, opened, now); });
        return error == values::Rhino_error::declined ? CRhinoCommand::nothing : CRhinoCommand::failure;
    });
}

auto carry(Scene& state,
    const std::shared_ptr<List>& list,
    std::uint32_t part,
    const CRhinoDoc& document,
    const CRhinoViewport& viewport,
    Clock::time_point now,
    const std::shared_ptr<Authority>& authority,
    std::invocable auto time) -> std::optional<CRhinoCommand::result> {
    const auto rows = list->rows;
    Carry_getter getter{state, list, document, part, viewport.RuntimeSerialNumber(), *authority};
    getter.SetDocument(document.RuntimeSerialNumber());
    std::ranges::for_each(tooltip_of(*rows, part), [&getter](const ON_wString& text) { getter.SetCommandPrompt(text); });
    getter.PermitObjectSnap(FALSE);
    take_pointer(*list, *authority, part, now);
    const auto acquire = [&] {
        const auto binding = bind_getter(authority, getter);
        return getter.GetPoint(nullptr, true);
    };
    const auto result = authority->active() ? acquire() : CRhinoGet::cancel;
    const auto ended = std::invoke(time);
    const auto registered = result == CRhinoGet::point && authority->active() ? getter.received(ended) : std::nullopt;
    const auto event = registered.and_then([&](const CRhinoObjRef& reference) {
        return getter.part().and_then([&](std::uint32_t active) {
            return input_at(*list, active, rhino_input_kind_carry).transform([&](const rhino_input& held) {
                return Event{
                    .point = getter.Point(),
                    .object = {.document = authority->document, .id = std::bit_cast<rhino_uuid>(reference.ObjectUuid())},
                    .component = std::bit_cast<rhino_component_index>(reference.GeometryComponentIndex()),
                    .edit = held.edit,
                    .kind = rhino_display_event_kind_ran,
                    .viewport = std::bit_cast<ON_UUID>(authority->contact.sampled.viewport),
                    .part = active,
                    .contact = authority->contact
                };
            });
        });
    });
    const auto empty = !authority->active() ? CRhinoCommand::cancel : result == CRhinoGet::point ? CRhinoCommand::nothing : getter.CommandResult();
    return list->read(ended, [&] {
        const auto accept = [&](const Event& ran) { return retire(*list, *authority, ended) ? result_of(raise(*list, ran)) : empty; };
        const auto refuse = [&] {
            cancel_modal(*list, *authority, ended);
            return empty;
        };
        const auto finished = event ? accept(*event) : refuse();
        settle(*list, ended);
        return finished;
    });
}

auto window_pick_of(const CRhinoViewport& viewport, const ON_4iRect& rectangle) -> std::optional<CRhinoPickContext> {
    ON_2iPoint low{rectangle.left, rectangle.top};
    ON_2iPoint high{rectangle.right, rectangle.bottom};
    CRhinoPickContext context;
    viewport.ClientToScreenPort(low);
    viewport.ClientToScreenPort(high);
    int left{};
    int right{};
    int bottom{};
    int top{};
    const bool bounded = viewport.VP().GetScreenPort(&left, &right, &bottom, &top);
    const ON_4iRect area{std::max(low.x, std::min(left, right)), std::max(low.y, std::min(top, bottom)), std::min(high.x, std::max(left, right)), std::min(high.y, std::max(top, bottom))};
    const bool positioned = bounded && area.left < area.right && area.top < area.bottom && viewport.SetClippingRegionTransformation(area, context.m_pick_region);
    return (positioned ? std::optional{context} : std::nullopt).transform([&](CRhinoPickContext held) {
        held.m_view = viewport.ParentView();
        held.m_pick_style = CRhinoPickContext::window_pick;
        viewport::set_clipping(held, viewport);
        return held;
    });
}

auto enclose(const std::shared_ptr<List>& list,
    std::uint32_t part,
    const CRhinoDoc& document,
    const CRhinoMouseEventArgs& mouse,
    const CRhinoViewport& viewport,
    Clock::time_point now,
    const std::shared_ptr<Authority>& authority,
    std::invocable auto time) -> std::optional<CRhinoCommand::result> {
    const auto origin = list->rows;
    const auto keys = pointer_of(mouse, mouse.MousePosition3d(), now).modifiers;
    const auto chooses = [keys](
                             bool selected, bool inside) { return (keys & NSEventModifierFlagCommand) != 0U ? selected && !inside : inside || (selected && (keys & NSEventModifierFlagShift) != 0U); };
    const ON_2fPoint client = mouse.MousePositionDP();
    const POINT corner{.x = static_cast<decltype(POINT::x)>(std::lround(client.x)), .y = static_cast<decltype(POINT::y)>(std::lround(client.y))};
    CRhinoGetPoint getter;
    getter.SetDocument(document.RuntimeSerialNumber());
    const auto captured = viewport.RuntimeSerialNumber();
    const auto parent = borrowed(viewport.ParentView()).transform([](const CRhinoView& view) { return view.RuntimeSerialNumber(); });
    take_pointer(*list, *authority, part, now);
    const auto parent_view = authority->active() ? parent.and_then([](unsigned int serial) { return borrowed(CRhinoView::FromRuntimeSerialNumber(serial)); }) : std::nullopt;
    const auto result = parent_view
                            .transform([&](CRhinoView& view) {
                                const auto binding = bind_getter(authority, getter);
                                return getter.Get2dRectangle(&view, &corner);
                            })
                            .value_or(CRhinoGet::cancel);
    const auto at = std::invoke(time);
    const auto released = boost::scope::scope_exit{[&] noexcept {
        values::contain([&] {
            cancel_modal(*list, *authority, at);
            settle(*list, at);
        });
    }};
    const bool drawn = result == CRhinoGet::rect2d && authority->active();
    const auto picked = [&](std::uint32_t active, const rhino_input& input, const CRhinoPickContext& context, const CRhinoViewport& port, const CRhinoDisplayPipeline& pipeline) {
        const Reader reader{*list, evaluation_of(*list, pipeline, at), active};
        const std::span<const rhino_join> members = slice(list->rows->joins, input.joins);
        const std::vector<ON_COMPONENT_INDEX> components = enclosed(reader, context);
        const std::uint64_t defined = list->defined;
        const std::uint32_t edit = input.edit;
        authority->at = at;
        authority->retarget(active);
        authority->contact.sampled = pointer_contact(port);
        const auto contact = authority->contact;
        const auto places = places_of(reader, input.places);
        std::flat_map<std::uint32_t, double> selected;
        const auto writable = [&](const auto& entry) { return !is_locked(reader.rows(), std::get<1>(entry).component); };
        std::ranges::for_each(std::views::zip(places, members) | std::views::filter(writable), [&](const auto& entry) {
            const auto& [place, join] = entry;
            double depth{};
            double distance{};
            const bool inside = context.PickPoint(reader.placement().frame.sized * place, &depth, &distance);
            const bool before = equal(list->values[join.component].current, 1.0);
            selected.insert_or_assign(join.component, chooses(before, inside) ? 1.0 : 0.0);
        });
        const auto apply = [&] {
            return press(list, selected.keys(), document.RuntimeSerialNumber(), at, active, authority).and_then([&](Hold held) {
                auto accepted = std::views::zip_transform(
                                    [&](std::uint32_t column, double value) {
                                        const auto limit = scale_of(reader.rows().components[column]).side_of(value);
                                        return std::clamp(value, limit.Min(), limit.Max());
                                    },
                                    selected.keys(),
                                    selected.values())
                                | std::ranges::to<std::vector>();
                return resolve(*held, selected.keys(), selected.values(), accepted).and_then([&] {
                    std::ranges::for_each(std::views::zip(selected.keys(), selected.values(), accepted), [&](const auto& sample) {
                        const auto& [column, requested, value] = sample;
                        track(*list, column, value, requested);
                    });
                    return drop(std::move(held), at);
                });
            });
        };
        const auto finish = [&] { return values::require(retire(*list, *authority, at), values::Rhino_error::declined); };
        const auto cancel = [&] {
            return finish().transform([&] { notify(*list, Event{.object = {.document = authority->document, .id = {}}, .kind = rhino_display_event_kind_canceled, .contact = contact}); });
        };
        const auto publish = [&] {
            auto event = Event::in(rhino_display_event_kind_ran, port, ON_3dPoint::Origin, edit, active);
            event.contact = contact;
            return each(components, [&](const ON_COMPONENT_INDEX& component) {
                event.component = std::bit_cast<rhino_component_index>(component);
                return list->current(defined) ? raise(*list, event) : std::expected<void, values::Rhino_error>{};
            });
        };
        const bool publishes = edit != std::numeric_limits<std::uint32_t>::max();
        const auto finished = !selected.empty() ? apply() : publishes ? finish() : cancel();
        return result_of(finished.and_then([&] { return publishes ? publish() : std::expected<void, values::Rhino_error>{}; }));
    };
    const auto selected = [&](std::uint32_t active) {
        const auto* const port = drawn ? CRhinoViewport::FromRuntimeSerialNumber(captured) : nullptr;
        return borrowed(port != nullptr && port->ParentView() == getter.View() && port->DocumentRuntimeSerialNumber() == authority->document ? port : nullptr)
            .and_then([&](const CRhinoViewport& shown) {
                return input_at(*list, active, rhino_input_kind_enclose).and_then([&](const rhino_input& input) {
                    return window_pick_of(shown, getter.Rectangle2d()).and_then([&](const CRhinoPickContext& context) {
                        return borrowed(shown.DisplayPipeline()).transform([&](const CRhinoDisplayPipeline& pipeline) { return picked(active, input, context, shown, pipeline); });
                    });
                });
            })
            .value_or(authority->active() ? getter.CommandResult() : CRhinoCommand::cancel);
    };
    return list->read(at, [&] { return list->part_from(*origin, part).transform(selected).value_or(drawn ? CRhinoCommand::nothing : CRhinoCommand::cancel); });
}

auto enter_number(const std::shared_ptr<List>& list, double number, std::uint32_t document, unsigned int viewport, Clock::time_point now, std::flat_map<std::uint64_t, double>& adjusted)
    -> std::expected<void, values::Rhino_error> {
    return fallback_of(*list)
        .and_then([&](std::uint32_t part) {
            return stepped_component(*list, part).transform([&](std::uint32_t selected) {
                const auto* const shown = CRhinoViewport::FromRuntimeSerialNumber(viewport);
                const auto view = borrowed(shown != nullptr && shown->DocumentRuntimeSerialNumber() == document ? shown : nullptr);
                const auto authority = acquire(list, part, document, now, pointer_contact(view));
                return press(list, std::array{selected}, document, now, part, authority).and_then([&](Hold held) {
                    const auto id = list->rows->components[selected].id;
                    authority->announce();
                    return apply_move(*held, selected, number / scale_of(format_of(*list, selected)), now).and_then([&] {
                        adjusted.insert_or_assign(id, list->values[selected].current);
                        return drop(std::move(held), now);
                    });
                });
            });
        })
        .value_or(std::expected<void, values::Rhino_error>{});
}

auto revert(List& list, const List_snapshot& start, const std::flat_map<std::uint64_t, double>& adjusted, std::uint32_t document, ON_UUID viewport) -> void {
    const auto active = list.editing.lock();
    auto columns = adjusted | std::views::transform([&](const auto& entry) {
        const auto& [id, written] = entry;
        return start.rows->component_index(id).and_then([&](std::uint32_t before) {
            return list.rows->component_index(id).and_then([&](std::uint32_t live) {
                const bool retained = (!active || !active->components.contains(live)) && identical(list.values[live].current, written);
                return retained ? std::optional{std::pair{live, start.values[before].current}} : std::nullopt;
            });
        });
    }) | std::views::join;
    std::vector<std::uint32_t> restored;
    restored.reserve(adjusted.size());
    std::ranges::for_each(columns, [&](const auto& entry) {
        const auto& [column, value] = entry;
        track(list, column, value, value);
        restored.push_back(column);
    });
    freeze(list, restored);
    notify(list, {.object = {.document = document, .id = {}}, .kind = rhino_display_event_kind_canceled, .viewport = viewport});
    redraw(list);
}

auto step_gizmo(
    Scene& state, const std::shared_ptr<List>& list, const List_snapshot& start, std::uint32_t serial, Clock::time_point& cursor, ON_UUID& viewport, std::flat_map<std::uint64_t, double>& adjusted)
    -> std::optional<std::expected<void, values::Rhino_error>> {
    Drag_subject subject{list, state, serial, cursor};
    const auto answer = Defined_drag::run(subject, serial);
    cursor = subject.last_at();
    const auto number = answer ? answer->number : std::nullopt;
    const auto typed = subject.accept_number(number, answer ? answer->viewport : 0U);
    Hold held = subject.release();
    std::ranges::for_each(borrowed(held.get()), [&](const Holding& active) {
        std::ranges::for_each(active.lowering.components(), [&](std::uint32_t column) {
            const auto id = list->rows->components[column].id;
            const auto forget = [&] { adjusted.erase(id); };
            const auto remember = [&] { adjusted.insert_or_assign(id, list->values[column].current); };
            active.authority->superseded_columns.contains(column) ? forget() : remember();
        });
    });
    const auto* const shown = answer ? CRhinoViewport::FromRuntimeSerialNumber(answer->viewport) : nullptr;
    const auto observed = held && !ON_UuidIsNil(held->viewport) ? std::optional{held->viewport}
                                                                : borrowed(shown != nullptr && shown->DocumentRuntimeSerialNumber() == serial ? shown : nullptr).transform(&CRhinoViewport::ViewportId);
    std::ranges::for_each(observed, [&](ON_UUID id) { viewport = id; });
    const auto interrupted = [&](values::Rhino_error refusal) {
        dismiss(std::move(held), cursor);
        revert(*list, start, adjusted, serial, viewport);
        return std::optional{std::expected<void, values::Rhino_error>{std::unexpected{refusal}}};
    };
    const auto advanced = [&](const Drag_result& ended) -> std::optional<std::expected<void, values::Rhino_error>> {
        const std::expected<void, values::Rhino_error> placed =
            held ? typed.and_then([&] { return drop(std::move(held), cursor); })
                 : number.transform([&](double value) { return enter_number(list, value, serial, ended.viewport, cursor, adjusted); }).value_or(std::expected<void, values::Rhino_error>{});
        return ended.result == CRhinoGet::nothing || placed.error_or(values::Rhino_error::declined) != values::Rhino_error::declined ? std::optional{placed} : std::nullopt;
    };
    const auto proceed = [&](const Drag_result& ended) { return accepts(ended.result) ? advanced(ended) : interrupted(refusal_of(ended.command)); };
    return answer ? proceed(*answer) : interrupted(answer.error());
}

}

auto gizmo(Scene& state, std::shared_ptr<List> list, const CRhinoDoc& document, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    const std::uint32_t serial = document.RuntimeSerialNumber();
    const List_snapshot start{.rows = list->rows, .values = list->values};
    return values::require(std::ranges::any_of(list->rows->parts, [](const rhino_part& part) { return part.input.kind == rhino_input_kind_hold; }), values::Rhino_error::declined).and_then([&] {
        Clock::time_point cursor = now;
        ON_UUID viewport{};
        std::flat_map<std::uint64_t, double> adjusted;
        return first_answer([&] { return step_gizmo(state, list, start, serial, cursor, viewport, adjusted); });
    });
}

auto drag(Scene& state,
    const std::shared_ptr<List>& list,
    std::uint32_t part,
    const CRhinoDoc& document,
    const CRhinoMouseEventArgs& mouse,
    Clock::time_point now,
    const std::shared_ptr<Authority>& authority) -> std::optional<CRhinoCommand::result> {
    const auto& parts = list->rows->parts;
    const auto* const viewport = mouse.Viewport();
    const auto serial = document.RuntimeSerialNumber();
    const bool admitted = !list->pending && part < parts.size() && viewport != nullptr && viewport->DocumentRuntimeSerialNumber() == serial
                          && (!authority || (authority->active() && authority->list.lock() == list && authority->document == serial));
    const auto capture = [&] {
        const auto pointer = pointer_of(mouse, mouse.MousePosition3d(), now);
        return authority ? authority : acquire(list, part, serial, now, pointer_contact(*viewport, pointer));
    };
    const auto kind = admitted ? parts[part].input.kind : rhino_input_kind_passive;
    switch (kind) {
    case rhino_input_kind_hold:
        return hold(list, part, document, mouse, now, authority);
    case rhino_input_kind_enclose:
        return enclose(list, part, document, mouse, *viewport, now, capture(), Clock::now);
    case rhino_input_kind_carry:
        return carry(state, list, part, document, *viewport, now, capture(), Clock::now);
    case rhino_input_kind_passive:
    case rhino_input_kind_press:
    case rhino_input_kind_choose:
        std::ranges::for_each(borrowed(authority.get()), [&](Authority& opened) { cancel_modal(*list, opened, now); });
        return CRhinoCommand::nothing;
    }
    __builtin_verbose_trap("interaction", "input kind outside rhino_input_kind");
}

// --- [TRACKPAD]

namespace {

auto motion_for(const Rows& rows [[clang::lifetimebound]], std::uint32_t part, NSEvent* event) -> std::optional<const rhino_motion&> {
    const bool turns = event.type == NSEventTypeRotate;
    const auto kind = turns ? rhino_motion_kind_rotate : rhino_motion_kind_scale;
    const auto held = drag_motions(rows, part);
    const auto steers = [turns](const rhino_motion& motion) { return !turns || motion.components.count == 1U || (moves_plane(motion) && std::has_single_bit(motion.axes)); };
    const auto found = std::ranges::find_if(held, [kind, steers](const rhino_motion& motion) { return motion.kind == kind && motion.axes != 0U && motion.components.count != 0U && steers(motion); });
    return found == held.end() ? std::nullopt : std::optional<const rhino_motion&>{*found};
}

auto steer(Holding& held, const rhino_motion& motion, const CRhinoViewport& viewport, NSEvent* event, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    const auto current = [&](std::size_t index) { return held.list->values[motion.components.first + index].current; };
    const bool framed = moves_plane(motion);
    const ON_Plane frame = framed ? plane_at(current) : frame_of(motion.plane);
    const ON_3dVector axis = axes_of(frame)[static_cast<std::size_t>(std::countr_zero(motion.axes))];
    const bool rotate = event.type == NSEventTypeRotate;
    const bool away = axis * viewport.VP().CameraZ() < 0.0;
    const double radians = rotate ? ON_RadiansFromDegrees(static_cast<double>(away ? -event.rotation : event.rotation)) : 0.0;
    const double factor = rotate ? 1.0 : 1.0 + event.magnification;
    const auto apply = [&](std::span<const double> requested) {
        const bool moved = std::ranges::any_of(std::views::indices(requested.size()), [&](std::size_t index) { return std::islessgreater(current(index), requested[index]); });
        return moved ? apply_move(held, motion.components, requested, now) : std::expected<void, values::Rhino_error>{};
    };
    const auto steer_plane = [&] {
        const Reader pressed{held.drag->base.snapshot, held.drag->base.evaluation, held.drag->part};
        const auto scale = [&](std::uint32_t slot) { return (motion.axes & (1U << slot)) != 0U ? factor : 1.0; };
        ON_Plane plane = frame;
        const bool placed = rotate ? plane.Rotate(radians, axis, turns_about_origin(motion) ? place_of(pressed, motion.origin) : frame.origin)
                                   : plane.Transform(ON_Xform::ScaleTransformation(frame_at(pressed, motion.plane, motion.origin), scale(0U), scale(1U), scale(2U)));
        return values::require(placed, values::Rhino_error::declined).and_then([&] {
            return apply(std::array{plane.origin.x, plane.origin.y, plane.origin.z, plane.xaxis.x, plane.xaxis.y, plane.xaxis.z, plane.yaxis.x, plane.yaxis.y, plane.yaxis.z});
        });
    };
    const auto steer_values = [&] {
        std::array<double, coordinates> requested{};
        const auto active = std::span{requested}.first(motion.components.count);
        std::ranges::transform(std::views::indices(active.size()), active.begin(), [&](std::size_t index) { return std::fma(current(index), factor, radians); });
        return apply(active);
    };
    return framed ? steer_plane() : steer_values();
}

auto advance_gesture(Trackpad& gesture, const std::shared_ptr<Trackpad::Tracking>& tracking, NSEvent* event, Clock::time_point now) -> bool {
    const auto restore = boost::scope::make_scope_exit([&tracking] noexcept { tracking->sampling = false; });
    Holding& held = *tracking->held;
    const Drag& captured = *held.drag;
    const auto viewport = borrowed(CRhinoViewport::FromRuntimeSerialNumber(captured.guide.viewport));
    const bool scoped = held.authority->active() && viewport && std::invoke(gesture.shows, *viewport)
                        && held.part().transform([&](std::uint32_t part) { return belongs_to(held.list->rows->parts[part], viewport->ViewportId()); }).value_or(false);
    const NSEventPhase phase = event.phase;
    const NSEventMask kind = NSEventMaskFromType(event.type);
    const bool ended = (phase & NSEventPhaseEnded) != 0U;
    const std::uint64_t hold = held.authority->contact.hold;
    const auto abandon = [&] {
        gesture.take(hold).reset();
        return true;
    };
    const auto follow = [&](const rhino_motion& motion) -> std::optional<Hold> {
        const auto outcome = pointer_over(*viewport, event, now).and_then([&](const Pointer& pointer) {
            record(held, *viewport, pointer);
            return steer(held, motion, *viewport, event, now);
        });
        const bool live = gesture.tracking == tracking && held.authority->active();
        const NSEventMask open = ended ? tracking->phases & ~kind : tracking->phases | (phase == NSEventPhaseNone ? NSEventMask{} : kind);
        tracking->phases = live ? open : NSEventMask{};
        const auto released = tracking->phases == 0U ? gesture.take(hold) : nullptr;
        const auto changed = [&] {
            return std::ranges::any_of(held.increments.keys(), [&](std::uint32_t column) { return !identical(captured.initials[column], held.list->values[column].current); });
        };
        return live && released && outcome && changed() ? std::optional{std::move(released->held)} : std::nullopt;
    };
    const auto advance = [&] {
        const auto motion = !ended || (tracking->phases & kind) != 0U ? motion_for(*captured.base.snapshot.rows, captured.part, event) : std::nullopt;
        auto completed = motion.and_then(follow);
        std::ranges::for_each(completed, [&](Hold& edit) { std::invoke(gesture.ended, std::move(edit), now); });
        return motion.has_value();
    };
    return !scoped || (phase & NSEventPhaseCancelled) != 0U ? abandon() : advance();
}

auto continue_gesture(Trackpad& gesture, NSEvent* event, Clock::time_point now) -> bool {
    const auto tracking = gesture.tracking;
    return std::exchange(tracking->sampling, true) || advance_gesture(gesture, tracking, event, now);
}

auto handle_event(Trackpad& gesture, NSEvent* event, Clock::time_point now) -> bool {
    const values::Protected_region region;
    const std::shared_ptr<List> list = gesture.list.lock();
    const bool presses = event.type == NSEventTypePressure;
    const auto begin = [&](std::uint32_t part, CRhinoViewport& viewport, const Pointer& pointer) {
        const auto enter = [&] {
            const CRhinoMouseEventArgs mouse{ON_Round(pointer.screen.x), ON_Round(pointer.screen.y), CRhinoMouseCallback::mouse_button::no_mouse_button, &viewport};
            return std::invoke(gesture.entered, part, mouse, now);
        };
        const auto track = [&](Hold accepted) {
            const auto tracking = std::make_shared<Trackpad::Tracking>(Trackpad::Tracking{.held = std::move(accepted)});
            gesture.tracking = tracking;
            tracking->held->authority->announce();
            return gesture.tracking != tracking || continue_gesture(gesture, event, now);
        };
        const auto take = [&] {
            return press(list, part, pointer, viewport.DocumentRuntimeSerialNumber(), viewport)
                .transform([&](Hold accepted) { return gesture.attached && !gesture.tracking && accepted->authority->active() && track(std::move(accepted)); })
                .value_or(false);
        };
        return presses ? enter() : take();
    };
    const auto admit = [&] {
        const auto part = list && !list->interaction.pressed ? list->interaction.hovered : std::nullopt;
        const auto selected = [&](std::uint32_t index) {
            const auto viewport = borrowed(CRhinoViewport::FromRuntimeSerialNumber(list->interaction.hover_viewport));
            const bool scoped = viewport && std::invoke(gesture.shows, *viewport) && belongs_to(list->rows->parts[index], viewport->ViewportId());
            const auto numeric = [&](std::uint32_t component) { return format_of(*list, component).kind != rhino_format_kind_item; };
            const bool offered = presses ? event.stage == 2 && std::isgreater(event.stageTransition, 0.0) && stepped_component(*list, index).transform(numeric).value_or(false)
                                         : (event.phase & (NSEventPhaseEnded | NSEventPhaseCancelled)) == 0U && motion_for(*list->rows, index, event).has_value();
            return scoped && offered && pointer_over(*viewport, event, now).transform([&](const Pointer& pointer) { return begin(index, *viewport, pointer); }).value_or(false);
        };
        return part.transform(selected).value_or(false);
    };
    return gesture.attached && (gesture.tracking ? !presses && continue_gesture(gesture, event, now) : admit());
}

}

Gestures::Gestures(std::weak_ptr<List> list,
    std::function<bool(const CRhinoViewport&)> shows,
    std::function<bool(std::uint32_t part, const CRhinoMouseEventArgs& mouse, Clock::time_point now)> entered,
    std::function<void(Hold held, Clock::time_point now)> ended)
    : gesture_(std::make_shared<Trackpad>(Trackpad{.list = std::move(list), .shows = std::move(shows), .entered = std::move(entered), .ended = std::move(ended)})) {
    const std::shared_ptr<Trackpad> gesture = gesture_;
    monitor_ = monitor_of(NSEventMaskRotate | NSEventMaskMagnify | NSEventMaskPressure, [gesture](NSEvent* event, Clock::time_point now) { return handle_event(*gesture, event, now); });
}

Gestures::~Gestures() {
    gesture_->attached = false;
    monitor_.reset();
    gesture_->tracking.reset();
}

auto Gestures::interrupt(std::uint64_t hold) -> void { gesture_->take(hold).reset(); }

auto monitor_of(NSEventMask mask, std::function<bool(NSEvent* _Nonnull, Clock::time_point)> consumes) -> boost::scope::unique_resource<id, Remove_monitor> {
    const id monitor = [NSEvent addLocalMonitorForEventsMatchingMask:mask
                                                             handler:^NSEvent* _Nullable(NSEvent* _Nonnull event) {
                                                                 const auto now = Clock::after(Clock::now(), event.timestamp - NSProcessInfo.processInfo.systemUptime);
                                                                 return values::contain(false, [&] { return consumes(event, now); }) ? nil : event;
                                                             }];
    return boost::scope::make_unique_resource_checked(monitor, static_cast<id>(nil), Remove_monitor{});
}

}
