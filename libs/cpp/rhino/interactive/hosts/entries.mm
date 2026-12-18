#import <AppKit/NSApplication.h>
#import <AppKit/NSEvent.h>
#import <AppKit/NSText.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <memory>
#include <optional>
#include <ranges>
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

namespace rhino::interactive::hosts {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr values::Correspondence refusals{
    values::Row{.encoded = scene::Parse_error::invalid, .decoded = L"Not a value"},
    values::Row{.encoded = scene::Parse_error::divide_by_zero, .decoded = L"Divides by zero"},
    values::Row{.encoded = scene::Parse_error::overflow, .decoded = L"Too large"}
};

constexpr const wchar_t* refused = L"Not accepted";

constexpr auto skip = [] static noexcept {};

// --- [MODELS] --------------------------------------------------------------------------

struct Key_event {
    unsigned int key;
    unsigned int modifiers;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto key_event_of(unsigned int key, unsigned int flags) -> Key_event {
    NSEvent* const event = NSApp.currentEvent;
    const bool native = event != nil && event.type == NSEventTypeKeyDown && event.characters.length == 1U;
    return native ? Key_event{.key = [event.characters characterAtIndex:0], .modifiers = static_cast<unsigned int>(event.modifierFlags)}
                  : Key_event{.key = key, .modifiers = flags | gestures::modifiers()};
}

auto reader_of(const Held_row<rhino_part>& held, Part target, scene::Clock::time_point now) -> scene::Reader { return scene::Reader{*held.list, scene::viewless(*held.list, now), target.part}; }

auto document_of(const Entry& entry) -> std::optional<CRhinoDoc&> { return values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(entry.DocumentRuntimeSerialNumber())); }

}

// --- [SERVICES] ------------------------------------------------------------------------

Entry::Entry(std::weak_ptr<Overlay> overlay, Part part, gestures::Hold held, scene::Field field, std::optional<std::size_t> index) noexcept
    : target_{part}, held_{std::move(held)}, field_{field}, index_{index}, overlay_{std::move(overlay)} {}

Entry::~Entry() { track_focus(*this, 0U, true, false); }

auto Entry::restyle(scene::Clock::time_point now) -> void {
    const std::shared_ptr<Overlay> shown = overlay_.lock();
    std::ranges::for_each(values::borrowed(shown.get()).and_then([this](const Overlay& owner) { return owner.part_of(target_); }), [&](const Held_row<rhino_part>& held) {
        const scene::Reader reader = reader_of(held, target_, now);
        const scene::Look look = refusal_.IsEmpty() ? scene::readout_look_of(reader, now) : scene::look_with(reader, held.row.get().readout_style, rhino_style_state_faulted, now);
        SetTextHeight(static_cast<float>(look.font_size));
        SetTextColor(scene::with_opacity(look.ink, look.opacity));
        SetBackgroundColor(scene::with_opacity(look.fill, look.opacity));
        SetBorderColor(scene::with_opacity(look.stroke, look.opacity));
        SetSelectionColor(scene::with_opacity(look.halo, look.opacity));
        const auto place = [&] {
            const ON_4fRect box = scene::rectangle_of(field_.box);
            SetLocation(box.left, box.top);
            SetSize(box.Width(), box.Height());
        };
        field_.box.IsValid() ? place() : SetTrackingPoint(reader.placement().frame.origin);
    });
}

auto Entry::Draw(CRhinoDisplayPipeline& pipeline) -> void {
    const auto now = scene::Clock::now();
    values::contain([&] {
        const auto shown = [&] {
            const auto update = [&](const Overlay& owner) {
                const auto fields = fields_of(owner, target_);
                const auto move = [&](const scene::Field& field) {
                    const ON_4fRect box = scene::rectangle_of(field.box);
                    SetLocation(box.left, box.top);
                    SetSize(box.Width(), box.Height());
                };
                index_ && *index_ < fields.size() && fields[*index_].component == field_.component ? move(fields[*index_]) : skip();
            };
            const auto owner = overlay_.lock();
            index_&& owner != nullptr ? update(*owner) : skip();
            CRhinoUserInterfaceTextBox::Draw(pipeline);
            refusal_.IsEmpty() ? skip() : refused_plate(pipeline, now);
        };
        pipeline.RequiresCompleteDraw() ? skip() : shown();
    });
}

auto Entry::IsMouseOver(const CRhinoMouseEventArgs& mouse) -> bool {
    return values::contain(false, [&] {
        switch (mouse.MouseButton()) {
        case CRhinoMouseCallback::no_mouse_button:
        case CRhinoMouseCallback::left_mouse_button:
            return CRhinoUserInterfaceTextBox::IsMouseOver(mouse);
        case CRhinoMouseCallback::right_mouse_button:
        case CRhinoMouseCallback::middle_mouse_button:
        case CRhinoMouseCallback::x_mouse_button:
            return false;
        }
        return false;
    });
}

auto Entry::refused_plate(CRhinoDisplayPipeline& pipeline, scene::Clock::time_point now) -> void {
    const std::shared_ptr<Overlay> shown = overlay_.lock();
    const auto display = values::borrowed(shown.get()).transform([](const Overlay& owner) { return owner.display.lock(); }).value_or(nullptr);
    const auto found = display != nullptr ? shown->part_of(target_) : std::nullopt;
    std::ranges::for_each(found, [&](const Held_row<rhino_part>& held) {
        const scene::Reader reader = reader_of(held, target_, now);
        const scene::Look look = scene::look_with(reader, held.row.get().readout_style, rhino_style_state_faulted, now);
        const double dpi = scene::dpi_of(pipeline);
        const ON_4fRect box = ComputedRect(&pipeline, false);
        const scene::Run run = scene::measure(std::array{scene::Word{.text = refusal_, .font = look.row.get().font}}, *held.rows, look.row, look.font_size, dpi);
        const ON_2dPoint at{static_cast<double>(box.left), static_cast<double>(box.bottom) + (look.row.get().gap * dpi) + run.max.y};
        scene::label(pipeline, run, scene::anchor_of(run, at, 0.0, look.row, dpi), look, false, *display->viewport);
    });
}

auto Entry::read() const -> std::expected<Reading, ON_wString> {
    const scene::List& list = *held_->list;
    const scene::Rows& rows = *list.rows;
    const rhino_component& stated = rows.components[field_.component];
    const rhino_format& format = rows.formats[field_.format];
    const std::optional<const CRhinoDoc&> document = document_of(*this);
    const scene::Scale scale = scene::scale_of(stated);
    const auto limited = [&](double value) {
        const ON_Interval side = scale.side_of(value);
        const double at = std::clamp(value, side.Min(), side.Max());
        const bool low = scale.mirrored ? std::fabs(value) < std::fabs(at) : value < at;
        const ON_wString reason = scene::text_of(rows, low ? stated.low_refusal : stated.high_refusal);
        const auto shown = [&] { return scene::format(rows, format, at, document); };
        const auto outside = [&] {
            return reason.IsEmpty() ? ON_wString{L"Outside "} + scene::format(rows, format, side.Min(), document) + L" to " + scene::format(rows, format, side.Max(), document) : reason;
        };
        return Reading{.value = value, .refusal = side.Includes(value) ? ON_wString::EmptyString : outside() + L"\nShown at " + shown() + L", Enter takes it"};
    };
    return parse_value(list, field_.component, field_.format, Text(), document).transform(limited).transform_error([](scene::Parse_error error) {
        return ON_wString{refusals.decode(error).value_or(refused)};
    });
}

auto Entry::refuse(ON_wString reason, scene::Clock::time_point now) -> void {
    const bool changed = !std::exchange(refusal_, std::move(reason)).EqualOrdinal(refusal_, false);
    changed ? restyle(now) : skip();
}

auto Entry::accept(Overlay& overlay, scene::Clock::time_point now) -> bool {
    const auto keep = [&](const Reading&) {
        return mouse_at(overlay, DocumentRuntimeSerialNumber())
            .transform([&](const CRhinoMouseEventArgs& mouse) { return run(overlay, mouse, Committing{.held = std::move(held_)}, now); })
            .value_or(std::expected<void, values::Rhino_error>{std::unexpect, values::Rhino_error::missing})
            .transform_error([](values::Rhino_error) { return ON_wString{refused}; });
    };
    const auto offered = [&](Reading reading) -> std::expected<Reading, ON_wString> {
        const bool takes = reading.refusal.IsEmpty() || std::exchange(asked_, true);
        return takes ? std::expected<Reading, ON_wString>{std::move(reading)} : std::unexpected{std::move(reading.refusal)};
    };
    const auto kept = held_ ? read().and_then(offered).and_then(keep) : std::expected<void, ON_wString>{std::unexpect, refused};
    refuse(kept ? ON_wString::EmptyString : kept.error(), now);
    return kept.has_value();
}

auto Entry::step(double steps) -> void {
    const scene::List& list = *held_->list;
    const scene::Rows& rows = *list.rows;
    const double base = read().transform([](const Reading& reading) static { return reading.value; }).value_or(list.values[field_.component].current);
    SetText(scene::format(rows, rows.formats[field_.format], gestures::step_value(list, field_.component, base, steps), document_of(*this)).Array());
    SelectAll();
}

auto Entry::OnKeyDown(unsigned int key, unsigned int flags) -> bool {
    const auto now = scene::Clock::now();
    return values::contain(false, [&] {
        const values::Protected_region region;
        const std::shared_ptr<Overlay> shown = overlay_.lock();
        const Key_event pressed = key_event_of(key, flags);
        const bool entered = pressed.key == NSCarriageReturnCharacter || pressed.key == NSEnterCharacter || pressed.key == NSNewlineCharacter;
        const bool stepped = pressed.key == NSUpArrowFunctionKey || pressed.key == NSDownArrowFunctionKey;
        const bool walked = pressed.key == NSTabCharacter || pressed.key == NSBackTabCharacter;
        const auto finish = [&](Overlay& owner) {
            const auto close = [&owner] { end_entry(owner); };
            accept(owner, now) ? close() : skip();
            return true;
        };
        const auto stepping = [&] {
            step((pressed.key == NSUpArrowFunctionKey ? 1.0 : -1.0) * gestures::gear_of(pressed.modifiers));
            return true;
        };
        const auto walking = [&](Overlay& owner) {
            const auto document = document_of(*this);
            const bool backward = pressed.key == NSBackTabCharacter || (pressed.modifiers & NSEventModifierFlagShift) != 0U;
            const std::size_t count = fields_of(owner, target_).size();
            const auto adjacent = index_.and_then(
                [&](std::size_t at) -> std::optional<std::size_t> { return backward ? (at > 0U ? std::optional{at - 1U} : std::nullopt) : (at + 1U < count ? std::optional{at + 1U} : std::nullopt); });
            const auto distinct = [&] {
                const auto& rows = *held_->list->rows;
                const auto step = [&](Part part) { return rows.parts[part.part].step; };
                const auto editable = [&](Part part) { return part.list == target_.list && step(part).count != 0U && !scene::is_locked(rows, step(part).first); };
                const auto values = stops_of(owner) | std::views::filter(editable) | std::views::transform([&](Part part) {
                    return std::pair{step(part).first, part};
                }) | std::ranges::to<std::flat_map<std::uint32_t, Part>>();
                const auto component = [](const auto& entry) { return entry.first; };
                const Direction direction = backward ? Direction::backward : Direction::forward;
                return next_of(std::views::all(values), step(target_).first, direction, component)
                    .or_else([&] { return next_of(std::views::all(values), std::nullopt, direction, component); })
                    .transform([](const auto& entry) { return entry.second; });
            };
            const auto next = adjacent ? std::optional{target_} : held_ ? distinct() : std::nullopt;
            const bool accepted = accept(owner, now);
            const auto close = [&owner] { end_entry(owner); };
            accepted ? close() : skip();
            const auto walk = [&](CRhinoDoc& model, Part part) {
                const auto focus = [&] { take_focus(owner, model, part, CRhinoUserInterfaceObject::FocusReason::Navigation, now); };
                const auto offered = fields_of(owner, part);
                const auto position = adjacent.or_else([&] { return backward && !offered.empty() ? std::optional{offered.size() - 1U} : std::nullopt; });
                enter_value(owner, model, part, std::nullopt, now, position) ? skip() : focus();
            };
            accepted && next && document ? walk(*document, *next) : skip();
            return true;
        };
        return shown == nullptr   ? CRhinoUserInterfaceTextBox::OnKeyDown(key, flags)
               : entered          ? finish(*shown)
               : stepped && held_ ? stepping()
               : walked           ? walking(*shown)
                                  : CRhinoUserInterfaceTextBox::OnKeyDown(key, flags);
    });
}

auto Entry::OnTextChanged() -> void {
    const auto now = scene::Clock::now();
    values::contain([&] {
        CRhinoUserInterfaceTextBox::OnTextChanged();
        const auto show = [&](gestures::Holding& held) {
            const auto reading = read().value_or(Reading{.value = held.list->values[field_.component].initial});
            asked_ = false;
            refuse(reading.refusal, now);
            return gestures::apply_move(held, field_.component, reading.value, now).transform([&held] { scene::redraw(*held.list); });
        };
        std::ranges::for_each(values::borrowed(held_.get()), show);
    });
}

auto Entry::OnEditCanceled() -> void {
    values::contain([&] {
        CRhinoUserInterfaceTextBox::OnEditCanceled();
        const values::Protected_region region;
        const std::shared_ptr<Overlay> shown = overlay_.lock();
        std::ranges::for_each(values::borrowed(shown.get()), end_entry);
    });
}

auto Entry::OnKeyboardFocusChanged(bool focused) -> void {
    const auto now = scene::Clock::now();
    values::contain([&] {
        CRhinoUserInterfaceTextBox::OnKeyboardFocusChanged(focused);
        const values::Protected_region region;
        const std::shared_ptr<Overlay> shown = overlay_.lock();
        const auto serial = DocumentRuntimeSerialNumber();
        const unsigned int target = serial != 0U ? serial
                                    : shown != nullptr && shown->focus_document != 0U
                                        ? shown->focus_document
                                        : values::borrowed(RhinoApp().ActiveDoc()).transform([](const CRhinoDoc& active) { return active.RuntimeSerialNumber(); }).value_or(0U);
        track_focus(*this, target, true, focused);
        const bool leaving = !focused && shown != nullptr && shown->entry.get() == this;
        const auto changed = [this](const gestures::Holding& held) { return !scene::equal(held.list->values[field_.component].current, held.list->values[field_.component].initial); };
        const auto leave = [&](Overlay& owner) {
            const auto revert = [this] { held_.reset(); };
            const bool committed = values::borrowed(held_.get()).transform(changed).value_or(false) && accept(owner, now);
            committed ? skip() : revert();
            end_entry(owner);
        };
        leaving ? leave(*shown) : skip();
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto parse_value(const scene::List& list, std::uint32_t component, std::uint32_t format_index, const ON_wString& text, std::optional<const CRhinoDoc&> document)
    -> std::expected<double, scene::Parse_error> {
    const scene::Rows& rows = *list.rows;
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
    return scene::parse(rows, share ? plain_number : format, share ? typed.Left(typed.Length() - 1) : typed, document).transform([&](double value) { return share ? relative(value) : value; });
}

auto fields_of(const Overlay& overlay, Part part) -> std::vector<scene::Field> {
    const unsigned int viewport = overlay.pointer.transform(&Pointer_position::viewport).value_or(overlay.binding.viewport);
    return overlay.part_of(part)
        .and_then([&](const Held_row<rhino_part>& row) {
            return row.list->evaluation(viewport).transform([&](const scene::Evaluation& evaluation) {
                const auto visible = [&](const scene::Candidate& candidate) { return candidate.part == part.part && candidate.verdict == scene::Verdict::accepted; };
                const auto unlocked = [&](const scene::Field& field) { return !scene::is_locked(*row.rows, field.component); };
                const auto logical = [&](scene::Field field) {
                    field.box.Transform(ON_Xform::DiagonalTransformation(1.0 / evaluation.dpi, 1.0 / evaluation.dpi, 1.0));
                    return field;
                };
                return evaluation.candidates
                       | std::views::filter(visible)
                       | std::views::transform(&scene::Candidate::anchor)
                       | std::views::transform(&scene::Anchor::fields)
                       | std::views::join
                       | std::views::filter(unlocked)
                       | std::views::transform(logical)
                       | std::ranges::to<std::vector>();
            });
        })
        .value_or(std::vector<scene::Field>{});
}

auto enter_value(Overlay& overlay, CRhinoDoc& document, Part part, std::optional<wchar_t> typed, scene::Clock::time_point now, std::optional<std::size_t> index) -> bool {
    const auto fields = fields_of(overlay, part);
    const auto selected = index.or_else([&] { return fields.empty() ? std::nullopt : std::optional{std::size_t{}}; });
    const auto held = overlay.part_of(part);
    const auto step = held.transform([](const Held_row<rhino_part>& row) { return row.row.get().step; }).value_or(rhino_range{});
    const bool ready = held && !held->list->pending && (selected ? *selected < fields.size() : step.count != 0U && !scene::is_locked(*held->rows, step.first));
    const auto open = [&](const Held_row<rhino_part>& row) {
        const scene::Field field = selected ? fields[*selected] : scene::Field{.component = step.first, .format = row.rows->components[step.first].format, .box = {}};
        const auto pressed = [&] {
            const std::uint32_t serial = document.RuntimeSerialNumber();
            return !selected && row.row.get().input.kind == rhino_input_kind_hold
                       ? gestures::press(row.list, part.part, scene::viewless(*row.list, now).placements[part.part].frame.origin, serial, now)
                       : gestures::press(row.list, std::array{field.component}, serial);
        };
        const ON_wString text = typed ? ON_wString{*typed, 1} : scene::format(*row.rows, row.rows->formats[field.format], row.list->values[field.component].current, document);
        const auto drop_held = [&] { abandon(overlay, overlay.gesture, now); };
        stage_of(overlay.gesture) == Stage::held ? drop_held() : skip();
        end_entry(overlay);
        return pressed()
            .transform([&](gestures::Hold editing) {
                const auto made = std::make_shared<Entry>(overlay.weak_from_this(), part, std::move(editing), field, selected);
                const bool adopted = adopt(overlay.binding, made);
                const auto focus = [&] {
                    overlay.entry = made;
                    overlay.focus_document = document.RuntimeSerialNumber();
                    made->SetText(text.Array());
                    made->restyle(now);
                    made->TakeKeyboardFocus(&document);
                    typed ? made->SetSelection(text.Length(), 0) : made->SelectAll();
                };
                adopted ? focus() : skip();
                return adopted;
            })
            .value_or(false);
    };
    return ready && open(*held);
}

auto end_entry(Overlay& overlay) -> void {
    const auto retired = [](std::shared_ptr<Entry> ended) {
        const auto document = document_of(*ended);
        const bool removed = retire(*ended);
        const auto redraw = [&document] { std::ranges::for_each(document, [](CRhinoDoc& shown) { shown.Redraw(); }); };
        removed ? redraw() : skip();
        values::Protected_region::end(std::move(ended));
    };
    std::shared_ptr<Entry> ended = std::exchange(overlay.entry, nullptr);
    ended == nullptr ? skip() : retired(std::move(ended));
}

}
