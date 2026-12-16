#include "rhino/interactive/hosts/overlay.hpp"

#import <AppKit/NSApplication.h>
#import <AppKit/NSEvent.h>
#import <AppKit/NSText.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>

#include "rhino/interactive/gestures/solvers.hpp"
#include "rhino/interactive/gestures/transforms.hpp"
#include "rhino/interactive/hosts/interactions.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/screens.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/retirement.hpp"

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

auto pressed_character() -> std::optional<unichar> {
    NSEvent* const event = NSApp.currentEvent;
    return event != nil && event.type == NSEventTypeKeyDown && event.characters.length == 1U ? std::optional{[event.characters characterAtIndex:0]} : std::nullopt;
}

auto reader_of(const Held_row<rhino_part>& held, Part target, scene::Clock::time_point now) -> scene::Reader { return scene::Reader{*held.list, scene::viewless(*held.list, now), target.part}; }

auto document_of(const Entry& entry) -> std::optional<CRhinoDoc&> { return values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(entry.DocumentRuntimeSerialNumber())); }

}

// --- [SERVICES] ------------------------------------------------------------------------

Entry::Entry(std::weak_ptr<Overlay> overlay, Part part, gestures::Hold held, std::uint32_t written) noexcept
    : target_{part}, held_{std::move(held)}, component_{written}, overlay_{std::move(overlay)} {}

Entry::~Entry() = default;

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
        SetTrackingPoint(reader.placement().frame.origin);
    });
}

auto Entry::Draw(CRhinoDisplayPipeline& pipeline) -> void {
    const auto now = scene::Clock::now();
    values::contain([&] {
        const auto shown = [&] {
            CRhinoUserInterfaceTextBox::Draw(pipeline);
            refusal_.IsEmpty() ? void() : refused_plate(pipeline, now);
        };
        pipeline.RequiresCompleteDraw() ? void() : shown();
    });
}

auto Entry::refused_plate(CRhinoDisplayPipeline& pipeline, scene::Clock::time_point now) -> void {
    const std::shared_ptr<Overlay> shown = overlay_.lock();
    const auto display = values::borrowed(shown.get()).transform([](const Overlay& owner) { return owner.display.lock(); }).value_or(nullptr);
    const auto found = values::borrowed(display.get()).and_then([&](const scene::Scene&) { return shown->part_of(target_); });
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
    const rhino_component& stated = rows.components[component_];
    const rhino_format& format = rows.formats[stated.format];
    const std::optional<const CRhinoDoc&> document = document_of(*this);
    const ON_wString suffix = scene::text_of(rows, format.suffix);
    const ON_wString typed = Text();
    const bool share = values::view_of(typed).ends_with(L'%') && !values::view_of(suffix).ends_with(L'%');
    const double whole = std::fabs(stated.whole) > 0.0 ? stated.whole : list.values[component_].initial;
    const auto limited = [&](double value) {
        const scene::Scale scale = scene::scale_of(stated);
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
    return scene::parse(rows, format, share ? typed.Left(typed.Length() - 1) : typed, document)
        .transform([&](double value) { return limited(share ? whole * value / 100.0 : value); })
        .transform_error([](scene::Parse_error error) { return ON_wString{refusals.decode(error).value_or(refused)}; });
}

auto Entry::refuse(ON_wString reason, scene::Clock::time_point now) -> void {
    const bool changed = !std::exchange(refusal_, std::move(reason)).EqualOrdinal(refusal_, false);
    changed ? restyle(now) : void();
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
    const double base = read().transform([](const Reading& reading) static { return reading.value; }).value_or(list.values[component_].current);
    SetText(scene::format(rows, rows.formats[rows.components[component_].format], gestures::step_value(list, component_, base, steps), document_of(*this)).Array());
    SelectAll();
}

auto Entry::OnKeyDown(unsigned int key, unsigned int flags) -> bool {
    const auto now = scene::Clock::now();
    return values::contain(false, [&] {
        const values::Protected_region region;
        const std::shared_ptr<Overlay> shown = overlay_.lock();
        const std::optional<unichar> pressed = pressed_character();
        const bool entered = pressed == NSCarriageReturnCharacter || pressed == NSEnterCharacter || pressed == NSNewlineCharacter;
        const bool stepped = pressed == NSUpArrowFunctionKey || pressed == NSDownArrowFunctionKey;
        const bool walked = pressed == NSTabCharacter || pressed == NSBackTabCharacter;
        const auto finish = [&](Overlay& owner) {
            accept(owner, now) ? end_entry(owner) : void();
            return true;
        };
        const auto stepping = [&] {
            step((pressed == NSUpArrowFunctionKey ? 1.0 : -1.0) * gestures::gear_of(gestures::modifiers()));
            return true;
        };
        const auto walking = [&](Overlay& owner) {
            const auto document = document_of(*this);
            const bool backward = pressed == NSBackTabCharacter || (gestures::modifiers() & NSEventModifierFlagShift) != 0U;
            const auto next = next_of(stops_of(owner, owner.targets), std::optional{target_}, backward ? Direction::backward : Direction::forward);
            const bool accepted = finish(owner) && refusal_.IsEmpty();
            const auto walk = [&](CRhinoDoc& model, Part part) {
                const auto focus = [&] {
                    std::ranges::for_each(values::borrowed(owner.canvas.get()),
                        [&](Focusable& canvas) { take_focus(owner, canvas, model, part, CRhinoUserInterfaceObject::FocusReason::Navigation, now); });
                };
                enter_value(owner, model, part, std::nullopt, now) ? void() : focus();
            };
            accepted && next && document ? walk(*document, *next) : void();
            return true;
        };
        return shown == nullptr ? CRhinoUserInterfaceTextBox::OnKeyDown(key, flags) : entered ? finish(*shown) : stepped && held_ ? stepping() : walked ? walking(*shown) : CRhinoUserInterfaceTextBox::OnKeyDown(key, flags);
    });
}

auto Entry::OnTextChanged() -> void {
    const auto now = scene::Clock::now();
    values::contain([&] {
        CRhinoUserInterfaceTextBox::OnTextChanged();
        const auto show = [&](gestures::Holding& held) {
            const auto reading = read().value_or(Reading{.value = held.list->values[component_].initial});
            asked_ = false;
            refuse(reading.refusal, now);
            return gestures::apply_move(held, component_, reading.value, now).transform([&held] { scene::redraw(*held.list); });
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
        const bool leaving = !focused && shown != nullptr && shown->entry.get() == this;
        const auto changed = [this](const gestures::Holding& held) { return !scene::equal(held.list->values[component_].current, held.list->values[component_].initial); };
        const auto leave = [&](Overlay& owner) {
            const bool kept = values::borrowed(held_.get()).transform(changed).value_or(false);
            std::ranges::for_each(values::borrowed(kept ? &owner : nullptr), [&](Overlay& writing) { return accept(writing, now); });
            end_entry(owner);
        };
        leaving ? leave(*shown) : void();
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto enter_value(Overlay& overlay, CRhinoDoc& document, Part part, std::optional<wchar_t> typed, scene::Clock::time_point now) -> bool {
    const auto editable = [](const Held_row<rhino_part>& row) {
        const rhino_range step = row.row.get().step;
        return step.count != 0U && !row.list->pending && !scene::is_locked(*row.rows, step.first);
    };
    const auto pressed = [&](const Held_row<rhino_part>& row) {
        const std::uint32_t serial = document.RuntimeSerialNumber();
        return row.row.get().input.kind == rhino_input_kind_hold
                   ? gestures::press(row.list, part.part, scene::viewless(*row.list, now).placements[part.part].frame.origin, serial, now)
                   : gestures::press(row.list, std::array{row.row.get().step.first}, serial);
    };
    const auto open = [&](const Held_row<rhino_part>& row) {
        const std::uint32_t written = row.row.get().step.first;
        const ON_wString text =
            typed ? ON_wString{*typed, 1} : scene::format(*row.rows, row.rows->formats[row.rows->components[written].format], row.list->values[written].current, document);
        stage_of(overlay.gesture) == Stage::held ? abandon(overlay, overlay.gesture, now) : void();
        end_entry(overlay);
        return pressed(row).transform([&](gestures::Hold held) {
            const auto made = std::make_shared<Entry>(overlay.weak_from_this(), part, std::move(held), written);
            const bool adopted = adopt(overlay.binding, made);
            const auto focus = [&] {
                overlay.entry = made;
                made->SetText(text.Array());
                made->restyle(now);
                made->TakeKeyboardFocus(&document);
                typed ? made->SetSelection(text.Length(), 0) : made->SelectAll();
            };
            adopted ? focus() : void();
            return adopted;
        }).value_or(false);
    };
    const auto held = overlay.part_of(part);
    return held && editable(*held) && open(*held);
}

auto end_entry(Overlay& overlay) -> void {
    const auto retired = [](std::shared_ptr<Entry> ended) {
        const auto document = document_of(*ended);
        const bool removed = retire(*ended);
        const auto redraw = [&document] { std::ranges::for_each(document, [](CRhinoDoc& shown) { shown.Redraw(); }); };
        removed ? redraw() : void();
        values::Protected_region::end(std::move(ended));
    };
    std::shared_ptr<Entry> ended = std::exchange(overlay.entry, nullptr);
    ended == nullptr ? void() : retired(std::move(ended));
}

}
