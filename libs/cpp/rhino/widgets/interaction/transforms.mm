#include "transforms.hpp"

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
#include <flat_map>
#include <flat_set>
#include <iterator>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "constraints.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.hpp"
#include "rhino/values/identities.h"
#include "rhino/viewport/captures.hpp"
#include "rhino/viewport/displays.hpp"
#include "rhino/viewport/picks.hpp"
#include "rhino/widgets/drawing/evaluations.hpp"
#include "rhino/widgets/drawing/formats.hpp"
#include "rhino/widgets/drawing/model.hpp"
#include "rhino/widgets/drawing/screens.hpp"
#include "rhino/widgets/lists.h"
#include "solvers.hpp"

namespace rhino::widgets::interaction {

// --- [TYPES] ---------------------------------------------------------------------------

struct Lowering::Loop final {
    struct Feedback {
        Edit_sample sample;
        std::weak_ptr<Authority> capture;
        std::uint64_t version;
        drawing::Clock::time_point at;

        auto target() const -> std::shared_ptr<drawing::List> {
            const auto held = capture.lock();
            return held && held->active() && held->sample_version == version ? held->list.lock() : nullptr;
        }
    };

    std::flat_set<std::uint32_t> components;
    std::shared_ptr<drawing::Active_edit> edit;
    std::optional<std::uint32_t> part;
    std::optional<Feedback> pending{};

    auto lower() -> void {
        const auto marked = std::exchange(pending, std::nullopt);
        std::ranges::for_each(marked, [](const Feedback& feedback) static {
            const auto capture = feedback.capture.lock();
            const auto source = feedback.target();
            const auto delivery = source && magic_enum::enum_flags_test(source->rows->presence, rhino_presence_flags_follows) ? values::borrowed(source.get()) : std::nullopt;
            std::ranges::for_each(delivery, [&](drawing::List& held) {
                const Event event{.object = {.document = capture->document, .id = {}}, .kind = rhino_display_event_kind_moved};
                const auto outcome = raise(held, event, feedback.sample);
                const auto disposition = outcome ? std::optional{false} : outcome.error() == values::Rhino_error::declined ? std::optional{true} : std::nullopt;
                const auto settled = disposition.and_then([&](bool faulted) -> std::optional<drawing::Press> {
                    const auto& contact = feedback.sample.contact;
                    const auto current = feedback.target() && !capture->superseded_press && contact ? held.interaction.held(contact->hold) : std::nullopt;
                    const bool same = current && (held.current(contact->definition) ? *current == contact->part : held.rows->part_index(contact->editing_part) == current);
                    return same
                               ? held.interaction.pressed.transform([faulted](const drawing::Press& pressed) { return drawing::Press{.part = pressed.part, .faulted = faulted, .hold = pressed.hold}; })
                               : std::nullopt;
                });
                std::ranges::for_each(settled, [&](const drawing::Press& pressed) { interact(held, feedback.at, [&pressed](drawing::Interaction& next) { next.pressed = pressed; }); });
                const auto shown = feedback.target();
                std::ranges::for_each(values::borrowed(shown.get()), [](const drawing::List& live) static { drawing::redraw(live); });
            });
        });
    }
};

namespace {

auto fallback_of(const drawing::List& list) -> std::optional<std::uint32_t> {
    auto holds = drawing::indices_of(list.rows->parts) | std::views::filter([&list](std::uint32_t part) { return list.rows->parts[part].input.kind == rhino_input_kind_hold; });
    return list.interaction.focused.or_else([&holds] -> std::optional<std::uint32_t> {
        const auto first = std::ranges::begin(holds);
        return first != std::ranges::end(holds) && std::ranges::next(first) == std::ranges::end(holds) ? std::optional{*first} : std::nullopt;
    });
}

auto tooltip_of(const drawing::Rows& rows [[clang::lifetimebound]], std::uint32_t part) -> std::optional<const ON_wString&> {
    const rhino_range tooltip = rows.parts[part].tooltip;
    return tooltip.count == 0U ? std::nullopt : std::optional<const ON_wString&>{drawing::text_of(rows, tooltip)};
}

auto guide(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& from, const ON_3dPoint& to, const ON_Color& color) -> void {
    const ON_Color prior = pipeline.SetObjectColor(color);
    const boost::scope::scope_exit restored{[&] noexcept { pipeline.SetObjectColor(prior); }};
    pipeline.DrawDottedLine(from, to);
}

class Drag_subject final : public Subject {
public:
    Drag_subject(std::shared_ptr<drawing::List> list, std::optional<drawing::Scene&> drawing, std::uint32_t document, drawing::Clock::time_point now)
        : list_{std::move(list)}, drawing_{drawing}, last_at_{now}, document_{document} {}

    auto last_at() const noexcept -> drawing::Clock::time_point { return last_at_; }

    auto authority() const -> std::shared_ptr<Authority> override { return state_ ? state_->authority : nullptr; }

    // --- [PRESSING]

    auto on_press(Defined_drag& getter, CRhinoViewport& viewport, const Pointer& pointer) -> void override {
        last_at_ = pointer.at;
        const auto pick = [&] {
            const drawing::Selection selection{.inputs = hold_inputs};
            return drawing::pick_published(*list_, viewport, pointer.screen, selection, pointer.at).or_else([&] { return drawing::pick(*list_, viewport, pointer.screen, selection, pointer.at); });
        };
        const auto configure = [&](Hold active) {
            boost::scope::scope_exit cleared{[&getter] noexcept { values::contain([&getter] { getter.ClearConstraints(); }); }};
            return getter.configure(active->drag->settings).transform([&] {
                cleared.set_active(false);
                return std::move(active);
            });
        };
        list_->read(pointer.at, [&] {
            const auto hit = state_ || list_->pending ? std::nullopt : pick();
            std::ranges::for_each(hit, [&](const drawing::Hit& chosen) {
                Pointer sampled = pointer;
                sampled.point = chosen.source ? chosen.contact_world.value_or(ON_3dPoint::UnsetPoint) : pointer.point;
                const auto origin = pointer_contact(viewport, sampled, sampled.device, sampled.dpi, chosen.source);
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
                const auto shown =
                    viewport::viewport_of(serial).and_then([&](const CRhinoViewport& port) { return values::borrowed(port.DocumentRuntimeSerialNumber() == document_ ? &port : nullptr); });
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
        return values::borrowed(owns() ? state_.get() : nullptr)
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

    auto grip_scales(Drag& active) const -> std::optional<std::array<double, drawing::coordinates>> {
        const auto motions = drawing::drag_motions(*active.base.snapshot.rows, active.part);
        const auto scaled = std::ranges::find_if(
            motions, [](const rhino_motion& motion) static { return motion.kind == rhino_motion_kind_scale && magic_enum::enum_flags_test(motion.flags, rhino_motion_flags_grip_frame); });
        const auto solved = [&](const rhino_motion& motion, const Motion_start& start) {
            const drawing::Reader base{active.base.snapshot, active.base.evaluation, active.part};
            const auto currents = travelled_ ? std::span{active.workspace}.first(active.initials.size()) : std::span{active.initials};
            const ON_Xform factors = motion_of(base, motion, drawing::slice(currents, motion.components)) * start.inverse;
            const auto& [x_axis, y_axis, z_axis] = start.frame.directions;
            return std::array{(factors * x_axis) * x_axis, (factors * y_axis) * y_axis, (factors * z_axis) * z_axis};
        };
        return scaled == motions.end() ? std::nullopt : std::optional{solved(*scaled, active.motions[static_cast<std::size_t>(scaled - motions.begin())])};
    }

    // --- [SHOWING]

    auto on_draw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint&, drawing::Clock::time_point now) -> void override {
        const bool drawn =
            owns() && drawing_.transform([&](drawing::Scene& drawing) { return drawing::draw(*list_, drawing, pipeline, drawing::Selection{.preview = true}, now).has_value(); }).value_or(true);
        const auto shown = viewport::active_viewport_of(pipeline);
        const bool sampled = drawn && state_ && shown && shown->ViewportId() == state_->viewport;
        const auto active = sampled ? state_->part() : std::nullopt;
        std::ranges::for_each(active, [&](std::uint32_t part) {
            const Drag& held = *state_->drag;
            drawing::Evaluation& evaluation = drawing::evaluation_of(*list_, pipeline, now);
            const drawing::Reader reader{*list_, evaluation, part};
            auto visible = std::ranges::ref_view{held.capture} | std::views::filter([](const Capture& capture) { return !capture.magnet || !capture.magnet->landmark; });
            std::ranges::for_each(visible, [&](const Capture& capture) { show(pipeline, reader, held.sampled, capture, now); });
            const auto fault = held.clamped ? std::optional{drawing::look_with(reader, reader.row().style, rhino_style_state_faulted, now).stroke} : std::nullopt;
            std::ranges::for_each(fault, [&](const ON_Color& color) { guide(pipeline, reader.placement().frame.origin, held.sampled, color); });
        });
    }

    auto pane() const -> std::optional<Pane> override {
        const auto part = state_ && owns() ? state_->part() : std::nullopt;
        return part.transform([this](std::uint32_t active) {
            const auto primary = state_->drag->primary;
            const rhino_format& format = format_of(*list_, primary);
            return Pane{
                .value = list_->values[primary].current * drawing::scale_of(format), .distance = format.kind == rhino_format_kind_length, .drawn = list_->rows->parts[active].readout.count != 0U
            };
        });
    }

    auto prompt() const -> ON_wString override {
        const auto part = state_ && owns() ? state_->part() : std::nullopt;
        return part.or_else([this] { return fallback_of(*list_); }).and_then([this](std::uint32_t active) { return tooltip_of(*list_->rows, active); }).value_or(ON_wString::EmptyString);
    }

private:
    auto show(CRhinoDisplayPipeline& pipeline, const drawing::Reader& reader, const ON_3dPoint& sampled, const Capture& capture, drawing::Clock::time_point now) -> void {
        guide(pipeline, sampled, capture.at, RhinoApp().AppSettings().TrackingColor());
        pipeline.DrawActivePoint(capture.at);
        const auto named = [&] {
            ON_Xform screen;
            return !capture.name.IsEmpty() && pipeline.VP().GetXform(ON::world_cs, ON::screen_cs, screen) ? std::optional{screen * capture.at} : std::nullopt;
        };
        std::ranges::for_each(named(), [&](const ON_3dPoint& pixel) {
            const drawing::Look look = drawing::look_of(reader, now);
            const double dpi = drawing::dpi_of(pipeline);
            const drawing::Run& run = measured(caption_, {.text = capture.name, .rows = list_->rows, .style = &look.row.get(), .measures = {look.font_size, dpi}});
            drawing::label(pipeline, run, drawing::anchor_of(run, ON_2dPoint{pixel.x + (look.extent * dpi), pixel.y}, 0.0, look.row, dpi), look, false, *list_->rows);
        });
    }

    auto drag() const [[clang::lifetimebound]] -> std::optional<const Drag&> { return state_ ? std::optional<const Drag&>{state_->drag} : std::nullopt; }

    auto normalized(double number) const -> std::expected<double, values::Rhino_error> {
        const auto active = drag();
        const auto allowed = [&] {
            return !drawing::is_locked(*list_->rows, active->primary) && std::ranges::none_of(active->frames, [&](rhino_range range) { return drawing::contains(range, active->primary); });
        };
        return values::require(active && allowed(), values::Rhino_error::declined).and_then([&] { return values::valid(number / drawing::scale_of(format_of(*list_, active->primary))); });
    }

    std::shared_ptr<drawing::List> list_;
    std::optional<drawing::Scene&> drawing_;
    Hold state_{};
    bool travelled_{};
    std::optional<Caption> caption_{};
    drawing::Clock::time_point last_at_;
    std::uint32_t document_;
};

auto input_at(const drawing::List& list [[clang::lifetimebound]], std::uint32_t part, rhino_input_kind kind) -> std::optional<const rhino_input&> {
    const std::vector<rhino_part>& parts = list.rows->parts;
    return values::borrowed(part < parts.size() && parts[part].input.kind == kind ? &parts[part].input : nullptr);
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
    Carry_getter(drawing::Scene& state, std::shared_ptr<drawing::List> list, const CRhinoDoc& document, std::uint32_t part, unsigned int viewport, Authority& authority)
        : state_{state}, list_{std::move(list)}, document_{document}, authority_{authority}, origin_{.rows = list_->rows, .part = part}, viewport_{viewport} {}

    auto part() const -> std::optional<std::uint32_t> { return list_->part_from(*origin_.rows, origin_.part); }

    auto viewport() const -> std::optional<const CRhinoViewport&> {
        return values::borrowed<const CRhinoViewport>(CRhinoViewport::FromRuntimeSerialNumber(viewport_)).and_then([&](const CRhinoViewport& shown) {
            return values::borrowed(shown.ParentView() == View() && shown.DocumentRuntimeSerialNumber() == authority_.document ? &shown : nullptr);
        });
    }

    auto OnMouseDown(CRhinoViewport& viewport, UINT flags, const ON_3dPoint& point, const ON_2iPoint* window) -> void override {
        viewport_ = viewport.RuntimeSerialNumber();
        CRhinoGetPoint::OnMouseDown(viewport, flags, point, window);
    }

    auto OnMouseMove(CRhinoViewport& viewport, UINT flags, const ON_3dPoint& point, const ON_2iPoint* window) -> void override {
        const drawing::Clock::time_point now = drawing::Clock::now();
        values::contain([&] {
            viewport_ = viewport.RuntimeSerialNumber();
            receiver_ = receiver(viewport, point, values::borrowed(window), now);
            CRhinoGetPoint::OnMouseMove(viewport, flags, point, window);
        });
    }

    auto DynamicDraw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& point) -> void override {
        const drawing::Clock::time_point now = drawing::Clock::now();
        values::contain([&] {
            const auto shown = viewport::active_viewport_of(pipeline);
            const auto drawn = authority_.active() && shown && shown->RuntimeSerialNumber() == viewport_ ? part() : std::nullopt;
            std::ranges::for_each(drawn, [&](std::uint32_t active) {
                std::ranges::for_each(input_at(*list_, active, rhino_input_kind_carry), [&](const rhino_input& held) {
                    drawing::Evaluation& evaluation = drawing::evaluation_of(*list_, pipeline, now);
                    std::ranges::for_each(receiver_.and_then([](const CRhinoObjRef& reference) { return values::borrowed(reference.Object()); }),
                        [&](const CRhinoObject& object) { pipeline.DrawObject(&object, nullptr, drawing::style_look_of(*list_, evaluation, held.candidate_style, rhino_style_state_hover).stroke); });
                    pipeline.PushModelTransform(pipeline.ModelTransform() * ON_Xform::TranslationTransformation(point - evaluation.placements[active].frame.origin));
                    const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopModelTransform(); }};
                    return drawing::draw(*list_, state_, pipeline, drawing::Selection{.parts = rhino_range{.first = active, .count = 1U}}, now);
                });
            });
            CRhinoGetPoint::DynamicDraw(pipeline, point);
        });
    }

    auto received(drawing::Clock::time_point at) -> std::optional<CRhinoObjRef> {
        const ON_2iPoint window = Point2d();
        return viewport().and_then([&](const CRhinoViewport& shown) { return receiver(shown, Point(), values::borrowed(window != ON_2iPoint::Unset ? &window : nullptr), at); });
    }

private:
    auto receiver(const CRhinoViewport& viewport, const ON_3dPoint& point, std::optional<const ON_2iPoint&> window, drawing::Clock::time_point now) -> std::optional<CRhinoObjRef> {
        const bool admitted = authority_.active() && viewport.DocumentRuntimeSerialNumber() == authority_.document && drawing::hosted(state_, list_->handle, viewport, &drawing::Host::shows);
        const auto grabbed = admitted ? part() : std::nullopt;
        return grabbed.and_then([&](std::uint32_t active) {
            return input_at(*list_, active, rhino_input_kind_carry).and_then([&](const rhino_input& input) {
                const auto pointer = pointer_at(viewport, point, *this, now, window);
                const auto valid = authority_.active() ? values::borrowed(pointer ? &*pointer : nullptr) : std::nullopt;
                return valid.and_then([&](const Pointer& sampled) {
                    authority_.at = now;
                    authority_.retarget(active);
                    authority_.contact.sampled = pointer_contact(viewport, sampled, sampled.device, sampled.dpi);
                    return receiver_of(picks_of(document_, viewport, sampled.screen), input.onto);
                });
            });
        });
    }

    drawing::Scene& state_;
    std::shared_ptr<drawing::List> list_;
    const CRhinoDoc& document_;
    Authority& authority_;
    std::optional<CRhinoObjRef> receiver_;
    Part_origin origin_;
    unsigned int viewport_{};
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto format_of(const drawing::List& list, std::uint32_t component) -> const rhino_format& { return list.rows->formats[list.rows->components[component].format]; }

auto step_of(const drawing::List& list, std::uint32_t part) -> std::optional<std::uint32_t> {
    const rhino_range step = list.rows->parts[part].step;
    return step.count == 0U ? std::nullopt : std::optional{step.first};
}

// --- [LOWERING]

namespace {

auto edit_of(drawing::List& list) -> std::shared_ptr<drawing::Active_edit> {
    const auto opened = [&list] {
        auto edit = std::make_shared<drawing::Active_edit>();
        list.editing = edit;
        return edit;
    };
    auto shared = list.editing.lock();
    return shared ? std::move(shared) : opened();
}

}

Lowering::Lowering(const std::shared_ptr<drawing::List>& list, std::span<const std::uint32_t> components, std::optional<std::uint32_t> part)
    : loop_{std::make_shared<Loop>(Loop{.components = components | std::ranges::to<std::flat_set<std::uint32_t>>(), .edit = edit_of(*list), .part = part})},
      source_{dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_OR, 0U, 0U, dispatch_get_main_queue())} {
    auto active = *loop_->edit;
    active.parts.insert_range(part);
    active.components.insert_range(components);
    *loop_->edit = std::move(active);
    drawing::hold(*list, components);
    const std::weak_ptr<Loop> loop = loop_;
    dispatch_source_set_event_handler(source_.get(), ^{
        values::contain([&loop] {
            const auto held = loop.lock();
            std::ranges::for_each(values::borrowed(held.get()), &Loop::lower);
        });
    });
    dispatch_activate(source_.get());
}

Lowering::~Lowering() { stop(); }

auto Lowering::components() const noexcept -> const std::flat_set<std::uint32_t>& { return loop_->components; }

auto Lowering::mark(drawing::Clock::time_point at, const Edit_sample& sample, const std::shared_ptr<Authority>& authority) -> void {
    std::ranges::for_each(values::borrowed(authority.get()), [&](const Authority& held) {
        loop_->pending = Loop::Feedback{.sample = sample, .capture = authority, .version = held.sample_version, .at = at};
        dispatch_source_merge_data(source_.get(), 1U);
    });
}

auto Lowering::stop() noexcept -> void {
    const auto stopped = std::exchange(loop_, nullptr);
    std::ranges::for_each(values::borrowed(stopped.get()), [](Loop& loop) {
        loop.pending.reset();
        const auto remove = [](auto& entries, std::uint32_t index) {
            const auto found = entries.find(index);
            entries.erase(found, std::ranges::next(found, 1, entries.end()));
        };
        std::ranges::for_each(loop.components, [&](std::uint32_t component) { remove(loop.edit->components, component); });
        std::ranges::for_each(loop.part, [&](std::uint32_t part) { remove(loop.edit->parts, part); });
        loop.edit.reset();
    });
    source_.reset();
}

// --- [GETTERS]

auto Unbind_getter::operator()() const noexcept -> void {
    std::ranges::for_each(values::borrowed(authority.get()),
        [&](Authority& held) { held.getter = held.getter.and_then([&](CRhinoGet& current) { return values::borrowed(&current == &getter.get() ? nullptr : &current); }); });
}

namespace {

auto accepts(CRhinoGet::result result) noexcept -> bool { return std::ranges::contains(std::array{CRhinoGet::point, CRhinoGet::number, CRhinoGet::nothing}, result); }

auto retire(drawing::List& list, Authority& authority, drawing::Clock::time_point at) -> bool {
    const bool finished = authority.finish();
    const auto released = [&] {
        auto next = list.interaction;
        next.pressed.reset();
        return finished && !authority.superseded_press && list.interaction.held(authority.contact.hold) ? std::optional{next} : std::nullopt;
    };
    std::ranges::for_each(released(), [&](const drawing::Interaction& next) { interact(list, at, [&next](drawing::Interaction& current) { current = next; }); });
    return finished;
}

auto cancellation(drawing::List& list, Authority& authority, drawing::Clock::time_point at) -> std::optional<Event> {
    const bool retired = authority.list.lock().get() == &list && retire(list, authority, at);
    return retired && authority.announced ? std::optional{Event{.object = {.document = authority.document, .id = {}}, .kind = rhino_display_event_kind_canceled, .contact = authority.contact}}
                                          : std::nullopt;
}

auto cancel_modal(drawing::List& list, Authority& authority, drawing::Clock::time_point at) -> void {
    std::ranges::for_each(cancellation(list, authority, at), [&list](const Event& canceled) { notify(list, canceled); });
}

auto hold(const std::shared_ptr<drawing::List>& list,
    std::uint32_t part,
    const CRhinoDoc& document,
    const CRhinoMouseEventArgs& mouse,
    drawing::Clock::time_point now,
    const std::shared_ptr<Authority>& authority) -> std::optional<CRhinoCommand::result> {
    const std::uint32_t serial = document.RuntimeSerialNumber();
    const Pointer pointer = pointer_of(mouse, mouse.MousePosition3d(), now);
    const auto run = [&](Hold held) {
        const Settings& settings = held->drag->settings;
        Drag_subject subject{list, std::nullopt, serial, now};
        subject.take(std::move(held));
        const auto answer = Defined_drag::run(subject, serial, settings).and_then([&subject](const Drag_result& ended) {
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
        std::ranges::for_each(values::borrowed(authority.get()), [&](Authority& opened) { cancel_modal(*list, opened, now); });
        return error == values::Rhino_error::declined ? CRhinoCommand::nothing : CRhinoCommand::failure;
    });
}

auto carry(drawing::Scene& state,
    const std::shared_ptr<drawing::List>& list,
    std::uint32_t part,
    const CRhinoDoc& document,
    const CRhinoViewport& viewport,
    drawing::Clock::time_point now,
    const std::shared_ptr<Authority>& authority,
    std::invocable auto time) -> std::optional<CRhinoCommand::result> {
    const auto rows = list->rows;
    Carry_getter getter{state, list, document, part, viewport.RuntimeSerialNumber(), *authority};
    getter.SetDocument(document.RuntimeSerialNumber());
    std::ranges::for_each(tooltip_of(*rows, part), [&getter](const ON_wString& text) { getter.SetCommandPrompt(text); });
    getter.PermitObjectSnap(FALSE);
    authority->claim({});
    interact(*list, now, [part, hold = authority->contact.hold](drawing::Interaction& next) { next.pressed = drawing::Press{.part = part, .faulted = false, .hold = hold}; });
    authority->announce();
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
        drawing::settle(*list, ended);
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

auto enclose(const std::shared_ptr<drawing::List>& list,
    std::uint32_t part,
    const CRhinoDoc& document,
    const CRhinoMouseEventArgs& mouse,
    const CRhinoViewport& viewport,
    drawing::Clock::time_point now,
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
    const auto parent = values::borrowed(viewport.ParentView()).transform([](const CRhinoView& view) { return view.RuntimeSerialNumber(); });
    authority->claim({});
    interact(*list, now, [part, hold = authority->contact.hold](drawing::Interaction& next) { next.pressed = drawing::Press{.part = part, .faulted = false, .hold = hold}; });
    authority->announce();
    const auto parent_view = authority->active() ? parent.and_then([](unsigned int serial) { return values::borrowed(CRhinoView::FromRuntimeSerialNumber(serial)); }) : std::nullopt;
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
            drawing::settle(*list, at);
        });
    }};
    const bool drawn = result == CRhinoGet::rect2d && authority->active();
    const auto picked = [&](std::uint32_t active, const rhino_input& input, const CRhinoPickContext& context, const CRhinoViewport& port, const CRhinoDisplayPipeline& pipeline) {
        const drawing::Reader reader{*list, drawing::evaluation_of(*list, pipeline, at), active};
        const std::span<const rhino_join> members = drawing::slice(list->rows->joins, input.joins);
        const std::vector<ON_COMPONENT_INDEX> components = drawing::enclosed(reader, context);
        const std::uint64_t defined = list->defined;
        const std::uint32_t edit = input.edit;
        authority->at = at;
        authority->retarget(active);
        authority->contact.sampled = pointer_contact(port);
        const auto contact = authority->contact;
        const auto places = places_of(reader, input.places);
        std::flat_map<std::uint32_t, double> selected;
        const auto writable = [&](const auto& entry) { return !drawing::is_locked(reader.rows(), std::get<1>(entry).component); };
        std::ranges::for_each(std::views::zip(places, members) | std::views::filter(writable), [&](const auto& entry) {
            const auto& [place, join] = entry;
            double depth{};
            double distance{};
            const bool inside = context.PickPoint(reader.placement().frame.sized * place, &depth, &distance);
            const bool before = drawing::equal(list->values[join.component].current, 1.0);
            selected.insert_or_assign(join.component, chooses(before, inside) ? 1.0 : 0.0);
        });
        const auto apply = [&] {
            return press(list, selected.keys(), document.RuntimeSerialNumber(), at, active, authority).and_then([&](Hold held) {
                auto accepted = std::views::zip_transform(
                                    [&](std::uint32_t column, double value) {
                                        const auto limit = drawing::scale_of(reader.rows().components[column]).side_of(value);
                                        return std::clamp(value, limit.Min(), limit.Max());
                                    },
                                    selected.keys(),
                                    selected.values())
                                | std::ranges::to<std::vector>();
                return resolve(*held, selected.keys(), selected.values(), accepted).and_then([&] {
                    std::ranges::for_each(std::views::zip(selected.keys(), selected.values(), accepted), [&](const auto& sample) {
                        const auto& [column, requested, value] = sample;
                        drawing::track(*list, column, value, requested);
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
            return values::each(components, [&](const ON_COMPONENT_INDEX& component) {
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
        return values::borrowed(port != nullptr && port->ParentView() == getter.View() && port->DocumentRuntimeSerialNumber() == authority->document ? port : nullptr)
            .and_then([&](const CRhinoViewport& shown) {
                return input_at(*list, active, rhino_input_kind_enclose).and_then([&](const rhino_input& input) {
                    return window_pick_of(shown, getter.Rectangle2d()).and_then([&](const CRhinoPickContext& context) {
                        return values::borrowed(shown.DisplayPipeline()).transform([&](const CRhinoDisplayPipeline& pipeline) { return picked(active, input, context, shown, pipeline); });
                    });
                });
            })
            .value_or(authority->active() ? getter.CommandResult() : CRhinoCommand::cancel);
    };
    return list->read(at, [&] { return list->part_from(*origin, part).transform(selected).value_or(drawn ? CRhinoCommand::nothing : CRhinoCommand::cancel); });
}

auto enter_number(
    const std::shared_ptr<drawing::List>& list, double number, std::uint32_t document, unsigned int viewport, drawing::Clock::time_point now, std::flat_map<std::uint64_t, double>& adjusted)
    -> std::expected<void, values::Rhino_error> {
    return fallback_of(*list)
        .and_then([&](std::uint32_t part) {
            return step_of(*list, part).transform([&](std::uint32_t selected) {
                const auto* const shown = CRhinoViewport::FromRuntimeSerialNumber(viewport);
                const auto view = values::borrowed(shown != nullptr && shown->DocumentRuntimeSerialNumber() == document ? shown : nullptr);
                const auto authority = acquire(list, part, document, now, pointer_contact(view));
                return press(list, std::array{selected}, document, now, part, authority).and_then([&](Hold held) {
                    const auto id = list->rows->components[selected].id;
                    authority->announce();
                    return apply_move(*held, selected, number / drawing::scale_of(format_of(*list, selected)), now).and_then([&] {
                        adjusted.insert_or_assign(id, list->values[selected].current);
                        return drop(std::move(held), now);
                    });
                });
            });
        })
        .value_or(std::expected<void, values::Rhino_error>{});
}

auto revert(drawing::List& list, const drawing::List_snapshot& start, const std::flat_map<std::uint64_t, double>& adjusted, std::uint32_t document, ON_UUID viewport) -> void {
    const auto active = list.editing.lock();
    auto columns = adjusted | std::views::transform([&](const auto& entry) {
        const auto& [id, written] = entry;
        return start.rows->component_index(id).and_then([&](std::uint32_t before) {
            return list.rows->component_index(id).and_then([&](std::uint32_t live) {
                const bool retained = (!active || !active->components.contains(live)) && drawing::identical(list.values[live].current, written);
                return retained ? std::optional{std::pair{live, start.values[before].current}} : std::nullopt;
            });
        });
    }) | std::views::join;
    std::vector<std::uint32_t> restored;
    restored.reserve(adjusted.size());
    std::ranges::for_each(columns, [&](const auto& entry) {
        const auto& [column, value] = entry;
        drawing::track(list, column, value, value);
        restored.push_back(column);
    });
    drawing::hold(list, restored);
    notify(list, {.object = {.document = document, .id = {}}, .kind = rhino_display_event_kind_canceled, .viewport = viewport});
    drawing::redraw(list);
}

auto step_gizmo(drawing::Scene& state,
    const std::shared_ptr<drawing::List>& list,
    const drawing::List_snapshot& start,
    std::uint32_t serial,
    drawing::Clock::time_point& cursor,
    ON_UUID& viewport,
    std::flat_map<std::uint64_t, double>& adjusted) -> std::optional<std::expected<void, values::Rhino_error>> {
    Drag_subject subject{list, state, serial, cursor};
    const auto answer = Defined_drag::run(subject, serial);
    cursor = subject.last_at();
    const auto number = answer ? answer->number : std::nullopt;
    const auto typed = subject.accept_number(number, answer ? answer->viewport : 0U);
    Hold held = subject.release();
    std::ranges::for_each(values::borrowed(held.get()), [&](const Holding& active) {
        std::ranges::for_each(active.lowering.components(), [&](std::uint32_t column) {
            const auto id = list->rows->components[column].id;
            const auto forget = [&] { adjusted.erase(id); };
            const auto remember = [&] { adjusted.insert_or_assign(id, list->values[column].current); };
            active.authority->superseded_columns.contains(column) ? forget() : remember();
        });
    });
    const auto* const shown = answer ? CRhinoViewport::FromRuntimeSerialNumber(answer->viewport) : nullptr;
    const auto observed = held && !ON_UuidIsNil(held->viewport)
                              ? std::optional{held->viewport}
                              : values::borrowed(shown != nullptr && shown->DocumentRuntimeSerialNumber() == serial ? shown : nullptr).transform(&CRhinoViewport::ViewportId);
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

auto gizmo(drawing::Scene& state, std::shared_ptr<drawing::List> list, const CRhinoDoc& document, drawing::Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    const std::uint32_t serial = document.RuntimeSerialNumber();
    const drawing::List_snapshot start{.rows = list->rows, .values = list->values};
    return values::require(std::ranges::any_of(list->rows->parts, [](const rhino_part& part) { return part.input.kind == rhino_input_kind_hold; }), values::Rhino_error::declined).and_then([&] {
        drawing::Clock::time_point cursor = now;
        ON_UUID viewport{};
        std::flat_map<std::uint64_t, double> adjusted;
        return settle([&] { return step_gizmo(state, list, start, serial, cursor, viewport, adjusted); });
    });
}

auto drag(drawing::Scene& state,
    const std::shared_ptr<drawing::List>& list,
    std::uint32_t part,
    const CRhinoDoc& document,
    const CRhinoMouseEventArgs& mouse,
    drawing::Clock::time_point now,
    const std::shared_ptr<Authority>& authority) -> std::optional<CRhinoCommand::result> {
    const auto& parts = list->rows->parts;
    const auto* const viewport = mouse.Viewport();
    const auto serial = document.RuntimeSerialNumber();
    const bool admitted = !list->pending && part < parts.size() && viewport != nullptr && viewport->DocumentRuntimeSerialNumber() == serial
                          && (!authority || (authority->active() && authority->list.lock() == list && authority->document == serial));
    const auto capture = [&] {
        const auto pointer = pointer_of(mouse, mouse.MousePosition3d(), now);
        return authority ? authority : acquire(list, part, serial, now, pointer_contact(*viewport, pointer, pointer.device, pointer.dpi));
    };
    const auto kind = admitted ? parts[part].input.kind : rhino_input_kind_passive;
    switch (kind) {
    case rhino_input_kind_hold:
        return hold(list, part, document, mouse, now, authority);
    case rhino_input_kind_enclose:
        return enclose(list, part, document, mouse, *viewport, now, capture(), drawing::Clock::now);
    case rhino_input_kind_carry:
        return carry(state, list, part, document, *viewport, now, capture(), drawing::Clock::now);
    case rhino_input_kind_passive:
    case rhino_input_kind_press:
    case rhino_input_kind_choose:
        std::ranges::for_each(values::borrowed(authority.get()), [&](Authority& opened) { cancel_modal(*list, opened, now); });
        return CRhinoCommand::nothing;
    }
    __builtin_verbose_trap("interaction", "input kind outside rhino_input_kind");
}

}
