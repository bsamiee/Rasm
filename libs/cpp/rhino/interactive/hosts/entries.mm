#import <AppKit/NSApplication.h>
#import <AppKit/NSEvent.h>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <boost/scope/scope_exit.hpp>
#include <cmath>
#include <cstdint>
#include <expected>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "rhino/interactive/gestures/solvers.hpp"
#include "rhino/interactive/gestures/transforms.hpp"
#include "rhino/interactive/hosts/attachments.hpp"
#include "rhino/interactive/hosts/interactions.hpp"
#include "rhino/interactive/hosts/overlay.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/screens.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/host.hpp"
#include "rhino/viewport/captures.hpp"
#include "rhino/viewport/displays.hpp"

namespace rhino::interactive::hosts {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr values::Correspondence refusals{
    values::Row{.encoded = scene::Parse_error::invalid, .decoded = L"Not a value"},
    values::Row{.encoded = scene::Parse_error::divide_by_zero, .decoded = L"Divides by zero"},
    values::Row{.encoded = scene::Parse_error::overflow, .decoded = L"Too large"}
};

constexpr const wchar_t* refused = L"Not accepted";

// --- [OPERATIONS] ----------------------------------------------------------------------

auto reader_of(const Held_part& held, unsigned int viewport, scene::Clock::time_point now) -> scene::Reader {
    const auto shown = held.list->evaluation(viewport);
    return scene::Reader{*held.list, shown ? *shown : scene::viewless(*held.list, now), held.index};
}

auto document_of(const gestures::Authority& held) -> std::optional<CRhinoDoc&> { return values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(held.document)); }

auto admits_entry(const Overlay& owner, const Held_part& held, const CRhinoViewport& viewport) -> bool {
    const auto aperture = [](const scene::Primitive& primitive) static { return scene::is_shape<scene::Aperture_marker>(primitive); };
    return scene::belongs_to(held.row(), viewport.ViewportId()) && !waits(owner, *held.list, viewport) && !held.list->marked[held.index].hidden && !scene::is_disabled(*held.list, held.index)
           && !magic_enum::enum_flags_test(held.rows->presence, rhino_presence_flags_hidden)
           && (std::ranges::none_of(scene::slice(held.rows->primitives, held.row().primitives), aperture) || scene::aperture_admitted(*held.list, viewport, held.index));
}

auto fields_at(const Overlay& owner, Part part, unsigned int viewport) {
    const auto port = viewport != 0U ? viewport::viewport_of(viewport) : viewport_for(owner, owner.focus_document);
    const auto held = port && owner.shows(*port) ? owner.part_of(part).and_then([&](Held_part row) {
        return admits_entry(owner, row, *port) ? std::optional{std::move(row)} : std::nullopt;
    }) : std::nullopt;
    const auto evaluation = held.and_then([&](const Held_part& row) { return row.list->evaluation(port->RuntimeSerialNumber()); });
    const auto* const pipeline = port ? port->DisplayPipeline() : nullptr;
    const bool drawing = pipeline != nullptr && viewport::active_viewport_of(*pipeline).transform(serial_of) == port.transform(serial_of);
    const auto visible = [&](const scene::Evaluation& layout) {
        return !drawing
               || (layout.frame && layout.frame->pipeline == pipeline->RuntimeSerialNumber()
                   && scene::view_of(*pipeline).transform([&](const scene::View& view) { return layout.view.matches(view); }).value_or(false));
    };
    const bool drawn = evaluation && evaluation->labeled && evaluation->labeled->refreshes == evaluation->refreshes && ON_IsValidPositiveNumber(evaluation->dpi) && visible(*evaluation);
    const auto labels = drawn ? std::span<const scene::Candidate>{evaluation->candidates} : std::span<const scene::Candidate>{};
    const double scale = drawn ? 1.0 / evaluation->dpi : 1.0;
    const auto accepted = [part](const scene::Candidate& candidate) { return candidate.part == part.part && candidate.verdict == scene::Verdict::accepted; };
    const auto editable = [held](const scene::Field& field) { return !scene::is_locked(*held->rows, field.component); };
    const ON_Xform unscaled = ON_Xform::DiagonalTransformation(scale, scale, 1.0);
    const auto logical = [unscaled, first = held ? held->row().primitives.first : 0U](scene::Field field) {
        field.candidate.primitive -= field.candidate.claim == scene::Claim::readout ? 0U : first;
        field.box = ON_BoundingBox{unscaled * field.box.m_min, unscaled * field.box.m_max};
        return field;
    };
    return labels
           | std::views::filter(accepted)
           | std::views::transform(&scene::Candidate::anchor)
           | std::views::transform(&scene::Anchor::fields)
           | std::views::join
           | std::views::filter(editable)
           | std::views::transform(logical);
}

auto primary_field(const Held_part& row) -> std::optional<scene::Field> {
    return gestures::step_of(*row.list, row.index).and_then([&](std::uint32_t component) -> std::optional<scene::Field> {
        return scene::is_locked(*row.rows, component) ? std::nullopt : std::optional{scene::Field{.component = component, .format = row.rows->components[component].format, .box = {}}};
    });
}

auto field_key(const scene::Field& field) { return std::tuple{field.candidate, field.occurrence, field.component, field.accelerator}; }

auto first_field(const Overlay& owner, const Held_part& row, unsigned int viewport, Direction direction) -> std::optional<scene::Field> {
    return next_of(fields_at(owner, row.part(), viewport), std::nullopt, direction, field_key).or_else([&] { return primary_field(row); });
}

auto resolve_field(const Overlay& owner, const Held_part& row, unsigned int viewport, const scene::Rows& source, scene::Field field) -> std::optional<scene::Field> {
    const auto component = row.rows.get() == &source ? std::optional{field.component} : row.rows->component_index(source.components[field.component].id);
    if (!field.box.IsValid()) {
        const auto primary = primary_field(row);
        return primary && primary->component == component ? primary : std::nullopt;
    }
    return component.and_then([&](std::uint32_t column) -> std::optional<scene::Field> {
        field.component = column;
        field.candidate.part = row.index;
        auto offered = fields_at(owner, row.part(), viewport);
        const auto found = std::ranges::find(offered, field_key(field), field_key);
        return found == offered.end() ? std::nullopt : std::optional{*found};
    });
}

auto caption_at(const CRhinoViewport& viewport, const ON_4iRect& port, const ON_4fRect& box, const ON_BoundingBox& plate, double gap) -> ON_2dPoint {
    const auto [left, right] = std::ranges::minmax({port.left, port.right});
    const auto [top, bottom] = std::ranges::minmax({port.top, port.bottom});
    const ON_2dVector size{plate.Diagonal()};
    const auto horizontal = [&](double x) { return std::clamp(x, static_cast<double>(left), std::max<double>(left, right - size.x)); };
    const auto vertical = [&](double y) { return std::clamp(y, static_cast<double>(top), std::max<double>(top, bottom - size.y)); };
    const ON_2dPoint start{static_cast<double>(box.left), static_cast<double>(box.top)};
    const double x = horizontal(start.x);
    const double y = vertical(start.y);
    const std::array sides{ON_2dPoint{x, static_cast<double>(box.bottom) + gap}, ON_2dPoint{x, start.y - gap - size.y},
        ON_2dPoint{static_cast<double>(box.right) + gap, y}, ON_2dPoint{start.x - gap - size.x, y}};
    const auto place = [&](ON_2dPoint corner) {
        const ON_2dPoint at{horizontal(corner.x), vertical(corner.y)};
        const ON_2dPoint end = at + size;
        const std::array corners{at, ON_2dPoint{end.x, at.y}, end, ON_2dPoint{at.x, end.y}};
        const auto outside = std::ranges::count_if(corners, [&](const ON_2dPoint& point) { return !contains(viewport, ON_2fPoint{point}); });
        return std::pair{std::pair{outside, at.DistanceTo(corner)}, at};
    };
    const auto best = std::ranges::min(sides | std::views::transform(place), {}, [](const auto& side) static { return side.first; });
    return best.second + ON_2dVector{-plate.m_min.x, plate.m_max.y};
}

}

// --- [SERVICES] ------------------------------------------------------------------------

Entry::Entry(std::weak_ptr<Overlay> overlay, const Held_part& part, gestures::Hold held, scene::Field field, rhino_display_pointer port,
    const std::shared_ptr<Pointer_drag>& drag)
    : target_{part.reference()}, held_{std::move(held)}, drag_{drag}, capture_{drag ? drag->held->authority : held_->authority}, list_{part.list}, source_{part.rows},
      field_{field}, overlay_{std::move(overlay)}, reading_{Reading{.value = list_->values[field.component].current}}, port_{port},
      checkpoint_{drag ? std::optional{checkpoint(*drag)} : std::nullopt} {}

auto Entry::checkpoint(const Pointer_drag& drag) -> Checkpoint {
    const auto& held = *drag.held;
    const auto& values = held.list->values;
    auto columns = held.increments.keys() | std::views::filter([&](std::uint32_t column) { return !scene::is_locked(*held.list->rows, column); });
    const auto column_values = [&](auto member) {
        return columns | std::views::transform([&](std::uint32_t index) { return std::invoke(member, values[index]); }) | std::ranges::to<std::vector>();
    };
    return {
        .values = {.components = columns | std::ranges::to<std::vector>(), .requested = column_values(&scene::Value::requested), .values = column_values(&scene::Value::current),
            .contact = gestures::contact_of(held)},
        .magnet = held.drag->capture,
        .pointer = drag.accepted,
        .sampled = held.authority->contact.sampled,
        .clamped = held.drag->clamped,
        .moved = drag.moved
    };
}

auto Entry::restore(Pointer_drag& drag, scene::Clock::time_point now) -> void {
    auto& held = *drag.held;
    auto& prior = *checkpoint_;
    std::ranges::for_each(std::views::zip(prior.values.components, prior.values.requested, prior.values.values), [&](const auto& column) {
        const auto [component, requested, accepted] = column;
        scene::track(*held.list, component, accepted, requested);
    });
    capture_->contact.sampled = prior.sampled;
    capture_->sample_version += 1U;
    held.accepted = std::move(prior.values);
    held.drag->capture = std::move(prior.magnet);
    held.drag->clamped = prior.clamped;
    drag.accepted = std::move(prior.pointer);
    drag.moved = prior.moved;
    held.lowering.mark(now, *held.accepted, capture_);
    if (drag.solver) {
        drag.solver->preview(drag.accepted.transform(&Accepted_pointer::transform).value_or(ON_Xform::IdentityTransformation));
    }
}

auto Entry::notify_field(rhino_display_event_kind kind) const -> void {
    auto contact = capture_->contact;
    contact.sampled = port_;
    const auto part = target_.index_in(*list_);
    contact.definition = list_->defined;
    contact.part = part.value_or(std::numeric_limits<std::uint32_t>::max());
    gestures::notify(*list_, gestures::Event{
        .object = {.document = capture_->document, .id = {}},
        .edit = field_.component,
        .kind = kind,
        .viewport = std::bit_cast<ON_UUID>(port_.viewport),
        .part = part,
        .contact = contact
    });
}

auto Entry::shown_in(const Overlay& owner, const CRhinoViewport& port) const -> std::optional<Held_part> {
    const bool same = owner.entry.get() == this && capture_->active() && port.RuntimeSerialNumber() == port_.viewport_serial && port.DocumentRuntimeSerialNumber() == capture_->document
                      && owner.shows(port);
    const auto part = same ? owner.part_of(target_) : std::nullopt;
    return part && admits_entry(owner, *part, port) ? part : std::nullopt;
}

auto Entry::place(const Overlay& owner, const Held_part& held, scene::Clock::time_point now) -> bool {
    const auto track = [&] {
        SetTrackingPoint(reader_of(held, IsBoundToViewport(), now).placement().frame.origin);
        return true;
    };
    const auto place = [&](const scene::Field& next) {
        field_.box = next.box;
        const ON_4fRect box = scene::rectangle_of(field_.box);
        SetLocation(box.left, box.top);
        SetSize(box.Width(), box.Height());
        return true;
    };
    return field_.box.IsValid() ? resolve_field(owner, held, IsBoundToViewport(), *source_, field_).transform(place).value_or(false) : track();
}

auto Entry::start(std::optional<wchar_t> typed, scene::Clock::time_point now) -> void {
    capture_->announce();
    const auto owner = overlay_.lock();
    if (!owner || owner->entry.get() != this || !capture_->active()) {
        return;
    }
    reported_ = true;
    notify_field(rhino_display_event_kind_field_opened);
    if (owner->entry.get() != this || !capture_->active()) {
        return;
    }
    const auto text = typed ? ON_wString{*typed, 1} : scene::format(*source_, source_->formats[field_.format], reading_->value, document_of(*capture_), scene::format_space(IsBoundToViewport()));
    SetText(text.Array());
    if (typed) {
        sample(read(), now);
    }
    const auto live = owner->entry.get() == this && capture_->active() ? document_of(*capture_) : std::nullopt;
    std::ranges::for_each(live, [&](CRhinoDoc& target) {
        TakeKeyboardFocus(&target);
        typed ? SetCaretPosition(text.Length()) : SelectAll();
    });
}

auto Entry::refresh(Overlay& overlay, scene::Clock::time_point now) -> void {
    const auto port = viewport::viewport_of(IsBoundToViewport());
    if (!port || !shown_in(overlay, *port)) {
        close(overlay, now);
    }
}

auto Entry::Draw(CRhinoDisplayPipeline& pipeline) -> void {
    const auto now = scene::Clock::now();
    values::contain([&] {
        const values::Protected_region region;
        const auto owner = scene::output_pass(pipeline) ? nullptr : overlay_.lock();
        const auto active = viewport::active_viewport_of(pipeline);
        const auto accepted = owner && active ? shown_in(*owner, *active).and_then([&](Held_part target) {
            return place(*owner, target, now) ? std::optional{std::move(target)} : std::nullopt;
        }) : std::nullopt;
        std::ranges::for_each(accepted, [&](const Held_part& held) {
            const scene::Reader reader = reader_of(held, IsBoundToViewport(), now);
            const scene::Look look = refusal().IsEmpty() ? scene::readout_look_of(reader, now) : scene::look_with(reader, held.row().readout_style, rhino_style_state_faulted, now);
            SetTextHeight(static_cast<float>(look.font_size));
            SetTextColor(scene::with_opacity(look.ink, look.opacity));
            SetBackgroundColor(scene::with_opacity(look.fill, look.opacity));
            SetBorderColor(scene::with_opacity(look.stroke, look.opacity));
            SetSelectionColor(scene::with_opacity(look.halo, look.opacity));
            CRhinoUserInterfaceTextBox::Draw(pipeline);
            const auto message = values::borrowed(refusal().IsEmpty() ? nullptr : &refusal());
            std::ranges::for_each(message, [&](const ON_wString& text) {
                const double dpi = scene::dpi_of(pipeline);
                const ON_4fRect box = ComputedRect(&pipeline, false);
                const auto caption = reading_ ? text + (asked_ ? L"\nPress Enter again to accept" : L"\nPress Enter twice to accept") : text;
                const scene::Run& run = gestures::measured(refusal_caption_, {.text = caption, .rows = held.rows, .style = &look.row.get(), .measures = {look.font_size, dpi}});
                ON_4iRect port{};
                const bool known = pipeline.VP().GetScreenPort(&port.left, &port.right, &port.bottom, &port.top);
                const auto at = caption_at(*active, known ? port : reader.evaluation().view.port, box, scene::plate_of(run, look.row, dpi), look.row.get().gap * dpi);
                scene::label(pipeline, run, scene::anchor_of(run, at, 0.0, look.row, dpi), look, false, *held.rows);
            });
        });
    });
}

auto Entry::IsMouseOver(const CRhinoMouseEventArgs& mouse) -> bool {
    const auto now = scene::Clock::now();
    return values::contain(false, [&] {
        const values::Protected_region region;
        const auto owner = overlay_.lock();
        const auto* const viewport = mouse.Viewport();
        if (!owner || viewport == nullptr || !is_primary(mouse) || !contains(*viewport, mouse.MousePositionDP())) {
            return false;
        }
        return shown_in(*owner, *viewport).transform([&](const Held_part& target) {
            return place(*owner, target, now) && CRhinoUserInterfaceTextBox::IsMouseOver(mouse);
        }).value_or(false);
    });
}

auto Entry::read() const -> std::expected<Reading, ON_wString> {
    return parse_value(*list_, *source_, field_.component, field_.format, Text(), document_of(*capture_), scene::format_space(IsBoundToViewport()))
        .transform([this](double value) { return describe(value); })
        .transform_error([](scene::Parse_error error) { return ON_wString{refusals.decode(error).value_or(refused)}; });
}

auto Entry::describe(double value) const -> Reading {
    const scene::Rows& rows = *source_;
    const rhino_component& stated = rows.components[field_.component];
    const rhino_format& format = rows.formats[field_.format];
    const std::optional<const CRhinoDoc&> document = document_of(*capture_);
    const auto space = scene::format_space(IsBoundToViewport());
    const scene::Scale scale = scene::scale_of(stated);
    const ON_Interval side = scale.side_of(value);
    const auto limited = [&] {
        const double admitted = std::clamp(value, side.Min(), side.Max());
        const bool low = scale.mirrored ? std::fabs(value) < std::fabs(admitted) : value < admitted;
        const ON_wString reason = scene::text_of(rows, low ? stated.low_refusal : stated.high_refusal);
        const auto shown = [&](double at) { return scene::format(rows, format, at, document, space); };
        const auto outside = reason.IsEmpty() ? ON_wString{L"Outside "} + shown(side.Min()) + L" to " + shown(side.Max()) : reason;
        return outside + L"\nShown at " + shown(admitted);
    };
    return {.value = value, .refusal = side.Includes(value) ? ON_wString::EmptyString : limited()};
}

auto Entry::sample(std::expected<Reading, ON_wString> input, scene::Clock::time_point now) -> void {
    const auto owner = overlay_.lock();
    const auto port = viewport::viewport_of(port_.viewport_serial);
    if (sampling_ || !owner || !port || !shown_in(*owner, *port)) {
        return;
    }
    if (!input) {
        reading_ = std::move(input);
        asked_ = false;
        scene::redraw(*list_);
        return;
    }
    const auto drag = drag_.lock();
    auto standalone = std::move(held_);
    auto* const edit = drag ? drag->held.get() : standalone.get();
    if (edit == nullptr) {
        return;
    }
    sampling_ = true;
    const auto settled = boost::scope::make_scope_exit([this] noexcept { sampling_ = false; });
    const auto prior = capture_->contact.sampled;
    capture_->at = now;
    capture_->contact.sampled = port_;
    const auto changed = gestures::apply_move(*edit, field_.component, input->value, now);
    if (owner->entry.get() == this && capture_->active()) {
        held_ = std::move(standalone);
        reading_ = changed ? std::move(input) : std::unexpected{ON_wString{refused}};
        changed_ = changed_ || changed.has_value();
        asked_ = false;
        owner->last_at = now;
        if (!changed) {
            capture_->contact.sampled = prior;
        } else if (drag) {
            drag->moved = true;
            const auto part = edit->part();
            if (part && drag->solver) {
                const ON_Xform transform = scene::viewless(*list_, now).placements[*part].frame.sized * edit->drag->inverse;
                std::ranges::for_each(values::borrowed(drag->accepted ? &*drag->accepted : nullptr), [&](Accepted_pointer& pointer) { pointer.transform = transform; });
                drag->solver->preview(transform);
            }
        }
    }
    scene::redraw(*list_);
}

auto Entry::accept(Overlay& overlay, scene::Clock::time_point now, bool confirm) -> bool {
    const auto port = viewport::viewport_of(port_.viewport_serial);
    const bool live = port && shown_in(overlay, *port).has_value();
    const bool accepted = live && !sampling_ && reading_ && (refusal().IsEmpty() || (confirm && std::exchange(asked_, true)));
    if (accepted) {
        auto held = std::move(held_);
        const auto gesture = overlay.gesture.authority();
        close(overlay, now, true);
        return checkpoint_.has_value()
               || (held && capture_->active() && !overlay.entry && overlay.gesture.authority() == gesture && commit(overlay, std::move(held), now).has_value());
    }
    if (!live || !confirm || !HasKeyboardFocus()) {
        close(overlay, now);
    } else if (asked_) {
        scene::redraw(*list_);
    }
    return false;
}

auto Entry::finish_pointer(Overlay& overlay, scene::Clock::time_point now) -> void {
    if (checkpoint_) {
        close(overlay, now, !sampling_ && reading_ && refusal().IsEmpty());
    }
}

auto Entry::step(double steps, scene::Clock::time_point now) -> void {
    const scene::List& list = *list_;
    const scene::Rows& rows = *source_;
    const double base = reading_.transform([](const Reading& current) static { return current.value; }).value_or(list.values[field_.component].current);
    const double next = gestures::step_value(list, field_.component, base, steps);
    SetText(scene::format(rows, rows.formats[field_.format], next, document_of(*capture_), scene::format_space(IsBoundToViewport())).Array());
    SelectAll();
    sample(describe(next), now);
}

auto Entry::advance(Overlay& owner, Part target, Direction direction, scene::Clock::time_point now) -> bool {
    const auto serial = IsBoundToViewport();
    const auto document = capture_->document;
    const auto rows = list_->rows;
    const auto port = viewport::viewport_of(serial);
    const auto selected = owner.part_of(target).and_then([&](const Held_part& row) { return resolve_field(owner, row, serial, *source_, field_); });
    const auto adjacent = selected && selected->box.IsValid() ? next_of(fields_at(owner, target, serial), field_key(*selected), direction, field_key) : std::nullopt;
    const auto destination = [&](Part part) {
        return owner.part_of(part).and_then([&](const Held_part& row) {
            const auto field = part == target ? adjacent : first_field(owner, row, serial, direction);
            return field.transform([&](const scene::Field& offered) { return std::pair{row.reference(), offered}; });
        });
    };
    const auto across = [&] {
        const auto parts = stops_of(owner, port->ViewportId());
        const auto following = [&](auto ordered) {
            auto choices = ordered | std::views::drop_while([target](Part part) { return part != target; }) | std::views::drop(1)
                           | std::views::filter([target](Part part) { return part.list == target.list; }) | std::views::transform(destination) | std::views::join;
            const auto first = choices.begin();
            return first == choices.end() ? std::nullopt : std::optional{*first};
        };
        return direction == Direction::forward ? following(std::views::all(parts)) : following(std::views::reverse(parts));
    };
    const auto next = port && selected ? (adjacent ? destination(target) : across()) : std::nullopt;
    const auto prior = owner.focus;
    const auto ready = [&] { return !owner.entry && stage_of(owner.gesture) == Stage::idle && owner.focus_document == document && owner.focus_viewport == serial; };
    const bool committed = accept(owner, now);
    const auto view = viewport::viewport_of(serial);
    const auto context = committed && ready() && owner.focus == prior && view && view->DocumentRuntimeSerialNumber() == document && owner.shows(*view) ? document_of(*capture_) : std::nullopt;
    std::ranges::for_each(context, [&](CRhinoDoc& doc) {
        const auto canvas = owner.canvas;
        if (!next) {
            if (selected && canvas && canvas->HasKeyboardFocus() && !canvas->MoveKeyboardFocusToSibling(direction == Direction::forward, &doc)) {
                canvas->release_keyboard_focus(doc);
            }
            return;
        }
        const auto reached = owner.part_of(next->first);
        if (reached && owner.focused() != reached->part()) {
            take_focus(owner, doc, reached->part(), CRhinoUserInterfaceObject::FocusReason::Navigation, now, serial);
        }
        const auto current = ready() && document_of(*capture_) ? owner.part_of(next->first) : std::nullopt;
        std::ranges::for_each(current, [&](const Held_part& row) {
            const auto field = owner.focused() == row.part() ? resolve_field(owner, row, serial, *rows, next->second) : std::nullopt;
            std::ranges::for_each(field, [&](const scene::Field& offered) { return enter_value(owner, doc, row.part(), std::nullopt, now, offered, serial); });
        });
    });
    return true;
}

auto Entry::OnKeyDown(unsigned int key, unsigned int flags) -> bool {
    const auto now = scene::Clock::now();
    return values::contain(false, [&] {
        const values::Protected_region region;
        const auto owner = overlay_.lock();
        const auto stroke = key_stroke_of(Key_delivery::editing, key, flags | gestures::modifiers(), NSApp.currentEvent);
        const auto handle = [&](const Key& action) {
            return action.visit(values::Overloaded{
                [&](Adjust arrow) {
                    step(arrow.steps, now);
                    return true;
                },
                [&](Direction direction) {
                    if (!refusal().IsEmpty()) {
                        return true;
                    }
                    if (checkpoint_) {
                        const bool accepted = accept(*owner, now);
                        return accepted || owner->entry.get() == this;
                    }
                    return owner->part_of(target_).transform([&](const Held_part& part) { return advance(*owner, part.part(), direction, now); }).value_or(false);
                },
                [&](Cancel) {
                    close(*owner, now);
                    return true;
                },
                [&](Activation activation) {
                    const auto enter = [&] {
                        const bool accepted = accept(*owner, now);
                        return accepted || owner->entry.get() == this || !capture_->active();
                    };
                    return activation == Activation::edit && enter();
                }
            });
        };
        return (owner && owner->entry.get() == this && capture_->active() && stroke.navigation && handle(*stroke.navigation)) || CRhinoUserInterfaceTextBox::OnKeyDown(key, flags);
    });
}

auto Entry::OnTextChanged() -> void {
    const auto now = scene::Clock::now();
    values::contain([&] {
        const values::Protected_region region;
        CRhinoUserInterfaceTextBox::OnTextChanged();
        const auto input = capture_->active() ? std::optional{read()} : std::nullopt;
        std::ranges::for_each(input, [&](const auto& parsed) { sample(parsed, now); });
    });
}

auto Entry::OnEditCanceled() -> void {
    const auto now = scene::Clock::now();
    values::contain([&] {
        const values::Protected_region region;
        CRhinoUserInterfaceTextBox::OnEditCanceled();
        const std::shared_ptr<Overlay> shown = overlay_.lock();
        std::ranges::for_each(values::borrowed(shown.get()), [&](Overlay& owner) {
            close(owner, now);
        });
    });
}

auto Entry::close(Overlay& overlay, scene::Clock::time_point now, bool keep) -> void {
    const values::Protected_region region;
    const auto ended = overlay.entry.get() == this ? std::exchange(overlay.entry, nullptr) : nullptr;
    values::Protected_region::end(ended);
    std::ranges::for_each(values::borrowed(ended.get()), [&](Entry& entry) {
        const bool owned = entry.HasKeyboardFocus();
        const auto prior = overlay.focus;
        const auto drag = entry.drag_.lock();
        const bool restore_drag = !keep && entry.changed_ && drag && drag->held && entry.capture_->active();
        if (restore_drag) {
            entry.restore(*drag, now);
        } else if (!keep && entry.sampling_ && entry.checkpoint_) {
            entry.capture_->sample_version += 1U;
            entry.capture_->contact.sampled = entry.checkpoint_->sampled;
        }
        if (!keep && !entry.checkpoint_ && entry.capture_->active()) {
            entry.capture_->at = now;
            entry.capture_->revoke();
        }
        entry.SetVisible(false);
        const bool removed = retire(entry);
        entry.held_.reset();
        if (entry.reported_ && (!overlay.entry || overlay.entry->authority() != entry.capture_)) {
            entry.notify_field(rhino_display_event_kind_field_closed);
        }
        if (!overlay.entry && overlay.canvas && overlay.focus == prior && !overlay.canvas->HasKeyboardFocus()) {
            const bool restore = owned && (overlay.gesture.authority() == entry.capture_ || overlay.focused());
            if (restore) {
                std::ranges::for_each(document_of(*entry.capture_), [&](CRhinoDoc& document) { overlay.canvas->take_keyboard_focus(document, FocusReason::Unknown); });
            } else {
                overlay.blur(now);
            }
        }
        if (removed) {
            scene::redraw(*entry.list_);
        }
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto parse_value(
    const scene::List& list, const scene::Rows& rows, std::uint32_t component, std::uint32_t format_index, const ON_wString& text, std::optional<const CRhinoDoc&> document, ON::active_space space)
    -> std::expected<double, scene::Parse_error> {
    const rhino_component& stated = rows.components[component];
    const rhino_format& format = rows.formats[format_index];
    ON_wString suffix = scene::text_of(rows, format.suffix);
    suffix.TrimLeftAndRight();
    ON_wString typed = text;
    typed.TrimLeftAndRight();
    const bool share = values::view_of(typed).ends_with(L'%') && !values::view_of(suffix).ends_with(L'%');
    const scene::Scale scale = scene::scale_of(stated);
    const auto relative = [&](double percent) {
        const double initial = list.values[component].initial;
        const ON_Interval range = scale.side_of(initial);
        const double fraction = percent / 100.0;
        const bool bounded = range.Min() < range.Max() && std::isfinite(range.Min()) && std::isfinite(range.Max());
        return stated.whole != 0.0 ? fraction * stated.whole : bounded ? std::lerp(range.Min(), range.Max(), fraction) : fraction * initial;
    };
    constexpr rhino_format plain_number{
        .factor = 1.0, .items = {}, .pieces = {}, .suffix = {}, .unset = {}, .digits = 0, .dimension = 0, .kind = rhino_format_kind_number, .angle = {}, .reserved = {}
    };
    return scene::parse(rows, share ? plain_number : format, share ? typed.Left(typed.Length() - 1) : typed, document, space).transform([&](double value) { return share ? relative(value) : value; });
}

auto Overlay::fields(Part part, unsigned int viewport) const -> std::vector<scene::Field> { return fields_at(*this, part, viewport) | std::ranges::to<std::vector>(); }

auto enter_value(Overlay& overlay, const CRhinoDoc& document, Part part, std::optional<wchar_t> typed, scene::Clock::time_point now, std::optional<scene::Field> offered, unsigned int viewport)
    -> std::expected<void, values::Rhino_error> {
    const auto document_serial = document.RuntimeSerialNumber();
    const auto target = viewport != 0U ? viewport::viewport_of(viewport) : viewport_for(overlay, document_serial);
    const auto port = target.transform(serial_of).value_or(0U);
    const auto open = [&](const Held_part& row, const scene::Field& field, const CRhinoViewport& view, const std::shared_ptr<Pointer_drag>& drag) {
        const auto origin = gestures::pointer_contact(view);
        const auto press = [&] {
            const auto authority = gestures::acquire(row.list, row.index, document_serial, now, origin);
            const bool track = !field.box.IsValid() && row.row().input.kind == rhino_input_kind_hold;
            return track ? gestures::press(row.list, row.index, {.point = reader_of(row, port, now).placement().frame.origin, .at = now}, document_serial, view, authority)
                         : gestures::press(row.list, std::array{field.component}, document_serial, row.index, authority);
        };
        auto pressed = drag ? std::expected<gestures::Hold, values::Rhino_error>{std::in_place} : press();
        return std::move(pressed).and_then([&](gestures::Hold editing) {
            const auto made = std::make_shared<Entry>(overlay.weak_from_this(), row, std::move(editing), field, origin, drag);
            made->SetDisplayOrder(overlay.canvas->DisplayOrder() + 1);
            return values::require(adopt({.owner = overlay.binding.owner, .document = document_serial, .viewport = port}, made), values::Rhino_error::declined).transform([&] {
                overlay.entry = made;
                overlay.focus_document = document_serial;
                overlay.focus_viewport = port;
                made->start(typed, now);
            });
        });
    };
    const auto current = overlay.part_of(part);
    const auto source = current.and_then([&](const Held_part& row) { return offered.or_else([&] { return first_field(overlay, row, port, Direction::forward); }); });
    const auto eligible = [&](const CRhinoViewport& view) { return view.DocumentRuntimeSerialNumber() == document_serial && overlay.shows(view); };
    return values::require(source && target.transform(eligible).value_or(false) && stage_of(overlay.gesture) != Stage::commanded, values::Rhino_error::declined).and_then([&] {
        const auto requested = current->reference();
        const auto solving = overlay.gesture.held<Solving>().transform(&Solving::state).value_or(nullptr);
        const auto earlier = overlay.entry;
        std::ranges::for_each(values::borrowed(earlier.get()), [&](Entry& held) { held.close(overlay, now); });
        if (!solving && (!earlier || (!overlay.entry && stage_of(overlay.gesture) == Stage::idle))) {
            abandon(overlay, now);
            scene::settle(*current->list, now);
        }
        const auto resolved = overlay.part_of(requested).and_then([&](Held_part row) -> std::optional<Held_part> {
            return (!solving && (row.list->pending || stage_of(overlay.gesture) != Stage::idle)) || overlay.entry ? std::nullopt : std::optional{std::move(row)};
        });
        return values::present(resolved, values::Rhino_error::declined).and_then([&](const Held_part& row) {
            const auto field = resolve_field(overlay, row, port, *current->rows, *source);
            const auto view = viewport::viewport_of(port);
            const auto visible = [&](const CRhinoViewport& at) { return eligible(at) && admits_entry(overlay, row, at); };
            const auto held = overlay.gesture.held<Solving>();
            const bool compatible = !solving || (held && held->state == solving && solving->held && solving->held->authority->active() && !solving->sampling
                                    && solving->held->list == row.list && solving->held->part() == row.index && solving->down.viewport == port
                                    && field && solving->held->increments.contains(field->component));
            return values::require(field && compatible && view.transform(visible).value_or(false), values::Rhino_error::declined).and_then([&] {
                return open(row, *field, *view, solving);
            });
        });
    });
}

}
