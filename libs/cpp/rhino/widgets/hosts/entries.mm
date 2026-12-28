#import <AppKit/NSApplication.h>
#import <AppKit/NSEvent.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "attachments.hpp"
#include "interactions.hpp"
#include "overlay.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/text.hpp"
#include "rhino/viewport/captures.hpp"
#include "rhino/viewport/displays.hpp"
#include "rhino/widgets/drawing/evaluations.hpp"
#include "rhino/widgets/drawing/formats.hpp"
#include "rhino/widgets/drawing/model.hpp"
#include "rhino/widgets/drawing/screens.hpp"
#include "rhino/widgets/interaction/solvers.hpp"
#include "rhino/widgets/interaction/transforms.hpp"
#include "rhino/widgets/lists.h"

namespace rhino::widgets::hosts {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr values::Correspondence refusals{
    values::Row{.encoded = drawing::Parse_error::invalid, .decoded = L"Not a value"},
    values::Row{.encoded = drawing::Parse_error::divide_by_zero, .decoded = L"Divides by zero"},
    values::Row{.encoded = drawing::Parse_error::overflow, .decoded = L"Too large"}
};

constexpr const wchar_t* refused = L"Not accepted";

// --- [TYPES] ---------------------------------------------------------------------------

struct Field_key {
    drawing::Candidate_key candidate;
    std::size_t occurrence;
    std::uint32_t component;
    std::uint16_t accelerator;

    auto operator==(const Field_key&) const -> bool = default;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto reader_of(const Held_part& held, unsigned int viewport, drawing::Clock::time_point now) -> drawing::Reader {
    const auto shown = held.list->evaluation(viewport);
    return drawing::Reader{*held.list, shown ? *shown : drawing::viewless(*held.list, now), held.index};
}

auto document_of(const interaction::Authority& held) -> std::optional<CRhinoDoc&> { return values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(held.document)); }

auto admits_entry(const Overlay& owner, const Held_part& held, const CRhinoViewport& viewport) -> bool {
    const auto aperture = [](const drawing::Primitive& primitive) static { return drawing::is_shape<drawing::Aperture_marker>(primitive); };
    return drawing::belongs_to(held.row(), viewport.ViewportId()) && !waits(owner, *held.list, viewport) && !held.list->marked[held.index].hidden && !drawing::is_disabled(*held.list, held.index)
           && !magic_enum::enum_flags_test(held.rows->presence, rhino_presence_flags_hidden)
           && (std::ranges::none_of(drawing::slice(held.rows->primitives, held.row().primitives), aperture) || drawing::aperture_admitted(*held.list, viewport, held.index));
}

auto fields_at(const Overlay& owner, Part part, unsigned int viewport) {
    const auto port = viewport != 0U ? viewport::viewport_of(viewport) : viewport_for(owner, owner.focus_document);
    const auto held =
        port && owner.shows(*port) ? owner.part_of(part).and_then([&](Held_part row) { return admits_entry(owner, row, *port) ? std::optional{std::move(row)} : std::nullopt; }) : std::nullopt;
    const auto evaluation = held.and_then([&](const Held_part& row) { return row.list->evaluation(port->RuntimeSerialNumber()); });
    const auto* const pipeline = port ? port->DisplayPipeline() : nullptr;
    const bool drawing = pipeline != nullptr && viewport::active_viewport_of(*pipeline).transform(serial_of) == port.transform(serial_of);
    const auto visible = [&](const drawing::Evaluation& layout) {
        return !drawing
               || (layout.frame && layout.frame->pipeline == pipeline->RuntimeSerialNumber()
                   && drawing::view_of(*pipeline).transform([&](const drawing::View& view) { return layout.view.matches(view); }).value_or(false));
    };
    const bool drawn = evaluation && evaluation->labeled && evaluation->labeled->refreshes == evaluation->refreshes && ON_IsValidPositiveNumber(evaluation->dpi) && visible(*evaluation);
    const auto labels = drawn ? std::span<const drawing::Candidate>{evaluation->candidates} : std::span<const drawing::Candidate>{};
    const double scale = drawn ? 1.0 / evaluation->dpi : 1.0;
    const auto accepted = [part](const drawing::Candidate& candidate) { return candidate.part == part.part && candidate.verdict == drawing::Verdict::accepted; };
    const auto editable = [held](const drawing::Field& field) { return !drawing::is_locked(*held->rows, field.component); };
    const ON_Xform unscaled = ON_Xform::DiagonalTransformation(scale, scale, 1.0);
    const auto logical = [unscaled, first = held ? held->row().primitives.first : 0U](drawing::Field field) {
        field.candidate.primitive -= field.candidate.claim == drawing::Claim::readout ? 0U : first;
        field.box = ON_BoundingBox{unscaled * field.box.m_min, unscaled * field.box.m_max};
        return field;
    };
    return labels
           | std::views::filter(accepted)
           | std::views::transform(&drawing::Candidate::anchor)
           | std::views::transform(&drawing::Anchor::fields)
           | std::views::join
           | std::views::filter(editable)
           | std::views::transform(logical);
}

auto primary_field(const Held_part& row) -> std::optional<drawing::Field> {
    return interaction::step_of(*row.list, row.index).and_then([&](std::uint32_t component) -> std::optional<drawing::Field> {
        return drawing::is_locked(*row.rows, component) ? std::nullopt : std::optional{drawing::Field{.component = component, .format = row.rows->components[component].format, .box = {}}};
    });
}

auto field_key(const drawing::Field& field) -> Field_key { return {.candidate = field.candidate, .occurrence = field.occurrence, .component = field.component, .accelerator = field.accelerator}; }

auto first_field(const Overlay& owner, const Held_part& row, unsigned int viewport, Direction direction) -> std::optional<drawing::Field> {
    return next_of(fields_at(owner, row.part(), viewport), std::nullopt, direction, field_key).or_else([&] { return primary_field(row); });
}

auto resolve_field(const Overlay& owner, const Held_part& row, unsigned int viewport, const drawing::Rows& source, drawing::Field field) -> std::optional<drawing::Field> {
    const auto component = row.rows.get() == &source ? std::optional{field.component} : row.rows->component_index(source.components[field.component].id);
    const auto unplaced = [&] { return primary_field(row).and_then([&](const drawing::Field& primary) { return primary.component == component ? std::optional{primary} : std::nullopt; }); };
    const auto placed = [&](std::uint32_t column) -> std::optional<drawing::Field> {
        field.component = column;
        field.candidate.part = row.index;
        auto offered = fields_at(owner, row.part(), viewport);
        const auto found = std::ranges::find(offered, field_key(field), field_key);
        return found == offered.end() ? std::nullopt : std::optional{*found};
    };
    return field.box.IsValid() ? component.and_then(placed) : unplaced();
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
    const std::array sides{
        ON_2dPoint{x, static_cast<double>(box.bottom) + gap}, ON_2dPoint{x, start.y - gap - size.y}, ON_2dPoint{static_cast<double>(box.right) + gap, y}, ON_2dPoint{start.x - gap - size.x, y}
    };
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

Entry::Entry(std::weak_ptr<Overlay> overlay, const Held_part& part, interaction::Hold held, drawing::Field field, rhino_display_pointer port, const std::shared_ptr<Pointer_drag>& drag)
    : target_{part.reference()},
      held_{std::move(held)},
      drag_{drag},
      capture_{drag ? drag->held->authority : held_->authority},
      list_{part.list},
      source_{part.rows},
      field_{field},
      overlay_{std::move(overlay)},
      reading_{Reading{.value = list_->values[field.component].current}},
      port_{port},
      checkpoint_{drag ? std::optional{checkpoint(*drag)} : std::nullopt} {}

auto Entry::checkpoint(const Pointer_drag& drag) -> Checkpoint {
    const auto& held = *drag.held;
    const auto& values = held.list->values;
    auto columns = held.increments.keys() | std::views::filter([&](std::uint32_t column) { return !drawing::is_locked(*held.list->rows, column); });
    const auto column_values = [&](auto member) { return columns | std::views::transform([&](std::uint32_t index) { return std::invoke(member, values[index]); }) | std::ranges::to<std::vector>(); };
    return {
        .values =
            {.components = columns | std::ranges::to<std::vector>(),
                .requested = column_values(&drawing::Value::requested),
                .values = column_values(&drawing::Value::current),
                .contact = interaction::contact_of(held)},
        .magnet = held.drag->capture,
        .pointer = drag.accepted,
        .sampled = held.authority->contact.sampled,
        .clamped = held.drag->clamped,
        .moved = drag.moved
    };
}

auto Entry::restore(Pointer_drag& drag, drawing::Clock::time_point now) -> void {
    auto& held = *drag.held;
    auto& prior = *checkpoint_;
    std::ranges::for_each(std::views::zip(prior.values.components, prior.values.requested, prior.values.values), [&](const auto& column) {
        const auto [component, requested, accepted] = column;
        drawing::track(*held.list, component, accepted, requested);
    });
    capture_->contact.sampled = prior.sampled;
    capture_->sample_version += 1U;
    held.accepted = std::move(prior.values);
    held.drag->capture = std::move(prior.magnet);
    held.drag->clamped = prior.clamped;
    drag.accepted = std::move(prior.pointer);
    drag.moved = prior.moved;
    held.lowering.mark(now, *held.accepted, capture_);
    std::ranges::for_each(values::borrowed(drag.solver.get()),
        [&drag](interaction::Resolver& solver) { solver.preview(drag.accepted.transform(&Accepted_pointer::transform).value_or(ON_Xform::IdentityTransformation)); });
}

auto Entry::notify_field(rhino_display_event_kind kind) const -> void {
    auto contact = capture_->contact;
    contact.sampled = port_;
    const auto part = target_.index_in(*list_);
    contact.definition = list_->defined;
    contact.part = part.value_or(std::numeric_limits<std::uint32_t>::max());
    interaction::notify(*list_,
        interaction::Event{
            .object = {.document = capture_->document, .id = {}}, .edit = field_.component, .kind = kind, .viewport = std::bit_cast<ON_UUID>(port_.viewport), .part = part, .contact = contact
        });
}

auto Entry::shown_in(const Overlay& owner, const CRhinoViewport& port) const -> std::optional<Held_part> {
    const bool same =
        owner.entry.get() == this && capture_->active() && port.RuntimeSerialNumber() == port_.viewport_serial && port.DocumentRuntimeSerialNumber() == capture_->document && owner.shows(port);
    const auto part = same ? owner.part_of(target_) : std::nullopt;
    return part && admits_entry(owner, *part, port) ? part : std::nullopt;
}

auto Entry::place(const Overlay& owner, const Held_part& held, drawing::Clock::time_point now) -> bool {
    const auto track = [&] {
        SetTrackingPoint(reader_of(held, IsBoundToViewport(), now).placement().frame.origin);
        return true;
    };
    const auto place = [&](const drawing::Field& next) {
        field_.box = next.box;
        const ON_4fRect box = drawing::rectangle_of(field_.box);
        SetLocation(box.left, box.top);
        SetSize(box.Width(), box.Height());
        return true;
    };
    return field_.box.IsValid() ? resolve_field(owner, held, IsBoundToViewport(), *source_, field_).transform(place).value_or(false) : track();
}

auto Entry::start(std::optional<wchar_t> typed, drawing::Clock::time_point now) -> void {
    capture_->announce();
    const auto owner = overlay_.lock();
    const auto current = [&] { return values::borrowed(owner && owner->entry.get() == this && capture_->active() ? capture_.get() : nullptr); };
    std::ranges::for_each(current(), [this](const interaction::Authority&) {
        reported_ = true;
        notify_field(rhino_display_event_kind_field_opened);
    });
    std::ranges::for_each(current(), [&](const interaction::Authority& authority) {
        const auto text =
            typed ? ON_wString{*typed, 1} : drawing::format(*source_, source_->formats[field_.format], reading_->value, document_of(authority), drawing::format_space(IsBoundToViewport()));
        SetText(text.Array());
        std::ranges::for_each(typed, [&](wchar_t) { sample(read(), now); });
        std::ranges::for_each(current().and_then(document_of), [&](CRhinoDoc& target) {
            TakeKeyboardFocus(&target);
            typed ? SetCaretPosition(text.Length()) : SelectAll();
        });
    });
}

auto Entry::refresh(Overlay& overlay, drawing::Clock::time_point now) -> void {
    const auto shown = viewport::viewport_of(IsBoundToViewport()).and_then([&](const CRhinoViewport& port) { return shown_in(overlay, port); });
    const auto displaced = values::borrowed(overlay.entry.get()).and_then([&](Entry& open) { return shown || &open != this ? std::nullopt : std::optional<Entry&>{open}; });
    std::ranges::for_each(displaced, [&](Entry& open) { open.close(overlay, now); });
}

auto Entry::Draw(CRhinoDisplayPipeline& pipeline) -> void {
    const auto now = drawing::Clock::now();
    values::contain([&] {
        const values::Protected_region region;
        const auto owner = drawing::output_pass(pipeline) ? nullptr : overlay_.lock();
        const auto active = viewport::active_viewport_of(pipeline);
        const auto accepted =
            owner && active ? shown_in(*owner, *active).and_then([&](Held_part target) { return place(*owner, target, now) ? std::optional{std::move(target)} : std::nullopt; }) : std::nullopt;
        std::ranges::for_each(accepted, [&](const Held_part& held) {
            const drawing::Reader reader = reader_of(held, IsBoundToViewport(), now);
            const drawing::Look look = refusal().IsEmpty() ? drawing::readout_look_of(reader, now) : drawing::look_with(reader, held.row().readout_style, rhino_style_state_faulted, now);
            SetTextHeight(static_cast<float>(look.font_size));
            SetTextColor(drawing::with_opacity(look.ink, look.opacity));
            SetBackgroundColor(drawing::with_opacity(look.fill, look.opacity));
            SetBorderColor(drawing::with_opacity(look.stroke, look.opacity));
            SetSelectionColor(drawing::with_opacity(look.halo, look.opacity));
            CRhinoUserInterfaceTextBox::Draw(pipeline);
            const auto message = values::borrowed(refusal().IsEmpty() ? nullptr : &refusal());
            std::ranges::for_each(message, [&](const ON_wString& text) {
                const double dpi = drawing::dpi_of(pipeline);
                const ON_4fRect box = ComputedRect(&pipeline, false);
                const auto caption = reading_ ? text + (asked_ ? L"\nPress Enter again to accept" : L"\nPress Enter twice to accept") : text;
                const drawing::Run& run = interaction::measured(refusal_caption_, {.text = caption, .rows = held.rows, .style = &look.row.get(), .measures = {look.font_size, dpi}});
                ON_4iRect port{};
                const bool known = pipeline.VP().GetScreenPort(&port.left, &port.right, &port.bottom, &port.top);
                const auto at = caption_at(*active, known ? port : reader.evaluation().view.port, box, drawing::plate_of(run, look.row, dpi), look.row.get().gap * dpi);
                drawing::label(pipeline, run, drawing::anchor_of(run, at, 0.0, look.row, dpi), look, false, *held.rows);
            });
        });
    });
}

auto Entry::IsMouseOver(const CRhinoMouseEventArgs& mouse) -> bool {
    const auto now = drawing::Clock::now();
    return values::contain(false, [&] {
        const values::Protected_region region;
        const auto owner = overlay_.lock();
        const auto pointed = values::borrowed(owner ? mouse.Viewport() : nullptr).and_then([&](const CRhinoViewport& viewport) {
            return is_primary(mouse) && contains(viewport, mouse.MousePositionDP()) ? shown_in(*owner, viewport) : std::nullopt;
        });
        return pointed.transform([&](const Held_part& target) { return place(*owner, target, now) && CRhinoUserInterfaceTextBox::IsMouseOver(mouse); }).value_or(false);
    });
}

auto Entry::read() const -> std::expected<Reading, ON_wString> {
    return parse_value(*list_, *source_, field_.component, field_.format, Text(), document_of(*capture_), drawing::format_space(IsBoundToViewport()))
        .transform([this](double value) { return describe(value); })
        .transform_error([](drawing::Parse_error error) { return ON_wString{refusals.decode(error).value_or(refused)}; });
}

auto Entry::describe(double value) const -> Reading {
    const drawing::Rows& rows = *source_;
    const rhino_component& stated = rows.components[field_.component];
    const rhino_format& format = rows.formats[field_.format];
    const std::optional<const CRhinoDoc&> document = document_of(*capture_);
    const auto space = drawing::format_space(IsBoundToViewport());
    const drawing::Scale scale = drawing::scale_of(stated);
    const ON_Interval side = scale.side_of(value);
    const auto limited = [&] {
        const double admitted = std::clamp(value, side.Min(), side.Max());
        const bool low = scale.mirrored ? std::fabs(value) < std::fabs(admitted) : value < admitted;
        const ON_wString reason = drawing::text_of(rows, low ? stated.low_refusal : stated.high_refusal);
        const auto shown = [&](double at) { return drawing::format(rows, format, at, document, space); };
        const auto outside = reason.IsEmpty() ? ON_wString{L"Outside "} + shown(side.Min()) + L" to " + shown(side.Max()) : reason;
        return outside + L"\nShown at " + shown(admitted);
    };
    return {.value = value, .refusal = side.Includes(value) ? ON_wString::EmptyString : limited()};
}

auto Entry::sample(std::expected<Reading, ON_wString> input, drawing::Clock::time_point now) -> void {
    const auto owner = overlay_.lock();
    const auto port = viewport::viewport_of(port_.viewport_serial);
    const auto shown = !sampling_ && owner && port ? shown_in(*owner, *port) : std::nullopt;
    const auto show = [this](std::expected<Reading, ON_wString> sampled) {
        reading_ = std::move(sampled);
        asked_ = false;
    };
    const auto follow = [&](Pointer_drag& drag) {
        drag.moved = true;
        std::ranges::for_each(values::borrowed(drag.solver.get()), [&](interaction::Resolver& solver) {
            const auto moved = drag.held->drag.and_then([&](const interaction::Drag& held) {
                return drag.held->part().transform([&](std::uint32_t part) -> ON_Xform { return drawing::viewless(*list_, now).placements[part].frame.sized * held.inverse; });
            });
            std::ranges::for_each(moved, [&](const ON_Xform& transform) {
                std::ranges::for_each(drag.accepted, [&transform](Accepted_pointer& pointer) { pointer.transform = transform; });
                solver.preview(transform);
            });
        });
    };
    const auto apply = [&](const Reading& next) {
        const auto drag = drag_.lock();
        auto standalone = std::move(held_);
        sampling_ = true;
        const auto settled = boost::scope::make_scope_exit([this] noexcept { sampling_ = false; });
        const auto moved = values::borrowed(drag ? drag->held.get() : standalone.get()).and_then([&](interaction::Holding& edit) {
            const auto prior = capture_->contact.sampled;
            capture_->at = now;
            capture_->contact.sampled = port_;
            const auto changed = interaction::apply_move(edit, field_.component, next.value, now);
            const auto resume = [&] {
                held_ = std::move(standalone);
                owner->last_at = now;
                changed_ = changed_ || changed.has_value();
                show(changed.transform([&] { return next; }).transform_error([&](values::Rhino_error) {
                    capture_->contact.sampled = prior;
                    return ON_wString{refused};
                }));
                return changed ? values::borrowed(drag.get()) : std::nullopt;
            };
            return owner->entry.get() == this && capture_->active() ? resume() : std::nullopt;
        });
        std::ranges::for_each(moved, follow);
    };
    std::ranges::for_each(shown, [&](const Held_part& held) {
        input ? apply(*input) : show(input);
        drawing::redraw(*held.list);
    });
}

auto Entry::accept(Overlay& overlay, drawing::Clock::time_point now, bool confirm) -> bool {
    enum class Answer : std::uint8_t { submit, ask, stay, close };
    const auto port = viewport::viewport_of(port_.viewport_serial);
    const bool live = port && shown_in(overlay, *port).has_value();
    const bool accepted = live && !sampling_ && reading_ && (refusal().IsEmpty() || (confirm && std::exchange(asked_, true)));
    const bool editing = !accepted && live && confirm && HasKeyboardFocus();
    const auto submit = [&] {
        auto held = std::move(held_);
        const auto gesture = overlay.gesture.authority();
        close(overlay, now, true);
        return checkpoint_.has_value() || (held && capture_->active() && !overlay.entry && overlay.gesture.authority() == gesture && commit(overlay, std::move(held), now).has_value());
    };
    const auto answer = accepted ? Answer::submit : !editing ? Answer::close : asked_ ? Answer::ask : Answer::stay;
    switch (answer) {
    case Answer::submit:
        return submit();
    case Answer::ask:
        drawing::redraw(*list_);
        return false;
    case Answer::stay:
        return false;
    case Answer::close:
        close(overlay, now);
        return false;
    }
    __builtin_verbose_trap("hosts", "entry answer outside Answer");
}

auto Entry::finish_pointer(Overlay& overlay, drawing::Clock::time_point now) -> void {
    std::ranges::for_each(checkpoint_, [&](const Checkpoint&) { close(overlay, now, !sampling_ && reading_ && refusal().IsEmpty()); });
}

auto Entry::step(double steps, drawing::Clock::time_point now) -> void {
    const drawing::List& list = *list_;
    const drawing::Rows& rows = *source_;
    const double base = reading_.transform([](const Reading& current) static { return current.value; }).value_or(list.values[field_.component].current);
    const double next = interaction::step_value(list, field_.component, base, steps);
    SetText(drawing::format(rows, rows.formats[field_.format], next, document_of(*capture_), drawing::format_space(IsBoundToViewport())).Array());
    SelectAll();
    sample(describe(next), now);
}

auto Entry::advance(Overlay& owner, Part target, Direction direction, drawing::Clock::time_point now) -> bool {
    const auto serial = IsBoundToViewport();
    const auto document = capture_->document;
    const auto rows = list_->rows;
    const auto port = viewport::viewport_of(serial);
    const auto selected = owner.part_of(target).and_then([&](const Held_part& row) { return resolve_field(owner, row, serial, *source_, field_); });
    const auto adjacent = selected && selected->box.IsValid() ? next_of(fields_at(owner, target, serial), field_key(*selected), direction, field_key) : std::nullopt;
    const auto destination = [&](Part part) {
        return owner.part_of(part).and_then([&](const Held_part& row) {
            const auto field = part == target ? adjacent : first_field(owner, row, serial, direction);
            return field.transform([&](const drawing::Field& offered) { return std::pair{row.reference(), offered}; });
        });
    };
    const auto across = [&] {
        const auto parts = stops_of(owner, *port);
        const auto following = [&](auto ordered) {
            auto choices = ordered
                           | std::views::drop_while([target](Part part) { return part != target; })
                           | std::views::drop(1)
                           | std::views::filter([target](Part part) { return part.list == target.list; })
                           | std::views::transform(destination)
                           | std::views::join;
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
    const auto context =
        committed && selected && ready() && owner.focus == prior && view && view->DocumentRuntimeSerialNumber() == document && owner.shows(*view) ? document_of(*capture_) : std::nullopt;
    std::ranges::for_each(context, [&](CRhinoDoc& doc) {
        const auto canvas = owner.canvas;
        const auto leave = [&] {
            const auto last = values::borrowed(canvas.get()).and_then([&](Canvas& surface) {
                return surface.HasKeyboardFocus() && !surface.MoveKeyboardFocusToSibling(direction == Direction::forward, &doc) ? std::optional<Canvas&>{surface} : std::nullopt;
            });
            std::ranges::for_each(last, [&doc](Canvas& surface) { surface.release_keyboard_focus(doc); });
        };
        const auto enter = [&](const Part_reference& stop, const drawing::Field& offered) {
            const auto unfocused = owner.part_of(stop).transform(&Held_part::part).and_then([&](Part part) { return owner.focused() == part ? std::nullopt : std::optional{part}; });
            std::ranges::for_each(unfocused, [&](Part part) { take_focus(owner, doc, part, CRhinoUserInterfaceObject::FocusReason::Navigation, now, serial); });
            const auto current = ready() && document_of(*capture_) ? owner.part_of(stop) : std::nullopt;
            std::ranges::for_each(current, [&](const Held_part& row) {
                const auto field = owner.focused() == row.part() ? resolve_field(owner, row, serial, *rows, offered) : std::nullopt;
                std::ranges::for_each(field, [&](const drawing::Field& resolved) { return enter_value(owner, doc, row.part(), std::nullopt, now, resolved, serial); });
            });
        };
        next ? enter(next->first, next->second) : leave();
    });
    return true;
}

auto Entry::OnKeyDown(unsigned int key, unsigned int flags) -> bool {
    const auto now = drawing::Clock::now();
    return values::contain(false, [&] {
        const values::Protected_region region;
        const auto owner = overlay_.lock();
        const auto stroke = key_stroke_of(Key_delivery::editing, key, flags | interaction::modifiers(), NSApp.currentEvent);
        const auto handle = [&](const Key& action) {
            return action.visit(values::Overloaded{
                [&](Adjust arrow) {
                    step(arrow.steps, now);
                    return true;
                },
                [&](Direction direction) {
                    const auto submit = [&] {
                        const bool accepted = accept(*owner, now);
                        return accepted || owner->entry.get() == this;
                    };
                    const auto proceed = [&] { return owner->part_of(target_).transform([&](const Held_part& part) { return advance(*owner, part.part(), direction, now); }).value_or(false); };
                    return !refusal().IsEmpty() || (checkpoint_ ? submit() : proceed());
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
    const auto now = drawing::Clock::now();
    values::contain([&] {
        const values::Protected_region region;
        CRhinoUserInterfaceTextBox::OnTextChanged();
        const auto input = capture_->active() ? std::optional{read()} : std::nullopt;
        std::ranges::for_each(input, [&](const auto& parsed) { sample(parsed, now); });
    });
}

auto Entry::OnEditCanceled() -> void {
    const auto now = drawing::Clock::now();
    values::contain([&] {
        const values::Protected_region region;
        CRhinoUserInterfaceTextBox::OnEditCanceled();
        const std::shared_ptr<Overlay> shown = overlay_.lock();
        std::ranges::for_each(values::borrowed(shown.get()), [&](Overlay& owner) { close(owner, now); });
    });
}

auto Entry::close(Overlay& overlay, drawing::Clock::time_point now, bool keep) -> void {
    const values::Protected_region region;
    const auto ended = overlay.entry.get() == this ? std::exchange(overlay.entry, nullptr) : nullptr;
    values::Protected_region::end(ended);
    std::ranges::for_each(values::borrowed(ended.get()), [&](Entry& entry) {
        const bool owned = entry.HasKeyboardFocus();
        const auto prior = overlay.focus;
        const auto drag = entry.drag_.lock();
        const auto changed = values::borrowed(drag.get()).and_then([&](Pointer_drag& moved) {
            return !keep && entry.changed_ && moved.held && entry.capture_->active() ? std::optional<Pointer_drag&>{moved} : std::nullopt;
        });
        const auto interrupted = entry.checkpoint_.and_then([&](const Checkpoint& saved) { return !keep && !changed && entry.sampling_ ? std::optional{saved.sampled} : std::nullopt; });
        const auto cancelled = values::borrowed(entry.capture_.get()).and_then([&](interaction::Authority& own) {
            return !keep && !entry.checkpoint_ && own.active() ? std::optional<interaction::Authority&>{own} : std::nullopt;
        });
        std::ranges::for_each(changed, [&](Pointer_drag& moved) { entry.restore(moved, now); });
        std::ranges::for_each(interrupted, [&entry](const rhino_display_pointer& sampled) {
            entry.capture_->sample_version += 1U;
            entry.capture_->contact.sampled = sampled;
        });
        std::ranges::for_each(cancelled, [now](interaction::Authority& own) {
            own.at = now;
            own.revoke();
        });
        const auto withdraw = [&] {
            entry.SetVisible(false);
            return retire(entry) ? std::optional<const drawing::List&>{*entry.list_} : std::nullopt;
        };
        const auto uncovered = withdraw();
        entry.held_.reset();
        const auto reported = values::borrowed(entry.reported_ && (!overlay.entry || overlay.entry->authority() != entry.capture_) ? &entry : nullptr);
        std::ranges::for_each(reported, [](const Entry& closed) static { closed.notify_field(rhino_display_event_kind_field_closed); });
        const auto unfocused = values::borrowed(!overlay.entry && overlay.canvas && overlay.focus == prior && !overlay.canvas->HasKeyboardFocus() ? overlay.canvas.get() : nullptr);
        std::ranges::for_each(unfocused, [&](Canvas& canvas) {
            const auto refocus = [&] { std::ranges::for_each(document_of(*entry.capture_), [&](CRhinoDoc& document) { canvas.take_keyboard_focus(document, FocusReason::Unknown); }); };
            owned && (overlay.gesture.authority() == entry.capture_ || overlay.focused()) ? refocus() : overlay.blur(now);
        });
        std::ranges::for_each(uncovered, [](const drawing::List& list) static { drawing::redraw(list); });
    });
}

auto parse_value(
    const drawing::List& list, const drawing::Rows& rows, std::uint32_t component, std::uint32_t format_index, const ON_wString& text, std::optional<const CRhinoDoc&> document, ON::active_space space)
    -> std::expected<double, drawing::Parse_error> {
    const rhino_component& stated = rows.components[component];
    const rhino_format& format = rows.formats[format_index];
    ON_wString suffix = drawing::text_of(rows, format.suffix);
    suffix.TrimLeftAndRight();
    ON_wString typed = text;
    typed.TrimLeftAndRight();
    const bool share = values::view_of(typed).ends_with(L'%') && !values::view_of(suffix).ends_with(L'%');
    const drawing::Scale scale = drawing::scale_of(stated);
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
    return drawing::parse(rows, share ? plain_number : format, share ? typed.Left(typed.Length() - 1) : typed, document, space).transform([&](double value) {
        return share ? relative(value) : value;
    });
}

auto Overlay::fields(Part part, unsigned int viewport) const -> std::vector<drawing::Field> { return fields_at(*this, part, viewport) | std::ranges::to<std::vector>(); }

auto enter_value(Overlay& overlay, const CRhinoDoc& document, Part part, std::optional<wchar_t> typed, drawing::Clock::time_point now, std::optional<drawing::Field> offered, unsigned int viewport)
    -> std::expected<void, values::Rhino_error> {
    const auto document_serial = document.RuntimeSerialNumber();
    const auto target = viewport != 0U ? viewport::viewport_of(viewport) : viewport_for(overlay, document_serial);
    const auto port = target.transform(serial_of).value_or(0U);
    const auto open = [&](const Held_part& row, const drawing::Field& field, const CRhinoViewport& view, const std::shared_ptr<Pointer_drag>& drag) {
        const auto origin = interaction::pointer_contact(view);
        const auto press = [&] {
            const auto authority = interaction::acquire(row.list, row.index, document_serial, now, origin);
            const bool track = !field.box.IsValid() && row.row().input.kind == rhino_input_kind_hold;
            return track ? interaction::press(row.list, row.index, {.point = reader_of(row, port, now).placement().frame.origin, .at = now}, document_serial, view, authority)
                         : interaction::press(row.list, std::array{field.component}, document_serial, now, row.index, authority);
        };
        auto pressed = drag ? std::expected<interaction::Hold, values::Rhino_error>{std::in_place} : press();
        return std::move(pressed).and_then([&](interaction::Hold editing) {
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
        const bool idle = !solving && (!earlier || (!overlay.entry && stage_of(overlay.gesture) == Stage::idle));
        const auto settled = [&] {
            abandon(overlay, now);
            drawing::settle(*current->list, now);
            return overlay.part_of(requested);
        };
        const auto resolved = (idle ? settled() : overlay.part_of(requested)).and_then([&](Held_part row) -> std::optional<Held_part> {
            return (!solving && (row.list->pending || stage_of(overlay.gesture) != Stage::idle)) || overlay.entry ? std::nullopt : std::optional{std::move(row)};
        });
        return values::present(resolved, values::Rhino_error::declined).and_then([&](const Held_part& row) {
            const auto field = resolve_field(overlay, row, port, *current->rows, *source);
            const auto view = viewport::viewport_of(port);
            const auto visible = [&](const CRhinoViewport& at) { return eligible(at) && admits_entry(overlay, row, at); };
            const auto held = overlay.gesture.held<Solving>();
            const bool compatible = !solving
                                    || (held && held->state == solving && solving->held && solving->held->authority->active() && !solving->sampling && solving->held->list == row.list
                                        && solving->held->part() == row.index && solving->down.viewport == port && field && solving->held->increments.contains(field->component));
            return values::require(field && compatible && view.transform(visible).value_or(false), values::Rhino_error::declined).and_then([&] { return open(row, *field, *view, solving); });
        });
    });
}

}
