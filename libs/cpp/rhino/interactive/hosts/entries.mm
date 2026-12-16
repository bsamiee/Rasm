#include "rhino/interactive/hosts/overlay.hpp"

#import <AppKit/NSApplication.h>
#import <AppKit/NSEvent.h>
#import <AppKit/NSText.h>

#include <algorithm>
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

auto reader_of(const Held_row<rasm_rhino_part>& held, Part target, scene::Clock::time_point now) -> scene::Reader { return scene::Reader{*held.list, scene::viewless(*held.list, now), target.part}; }

auto document_of(const Entry& entry) -> std::optional<CRhinoDoc&> { return values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(entry.DocumentRuntimeSerialNumber())); }

}

// --- [SERVICES] ------------------------------------------------------------------------

Entry::Entry(std::weak_ptr<Overlay> overlay, Part part, std::uint32_t written) noexcept
    : target_{part}, component_{written}, overlay_{std::move(overlay)} {}

Entry::~Entry() = default;

auto Entry::restyle(scene::Clock::time_point now) -> void {
    const std::shared_ptr<Overlay> shown = overlay_.lock();
    std::ranges::for_each(values::borrowed(shown.get()).and_then([this](const Overlay& owner) { return owner.part_of(target_); }), [&](const Held_row<rasm_rhino_part>& held) {
        const scene::Reader reader = reader_of(held, target_, now);
        const scene::Look look = refusal_.IsEmpty() ? scene::readout_look_of(reader, now) : scene::look_with(reader, held.row.get().readout_style, rasm_rhino_style_state_faulted, now);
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
        CRhinoUserInterfaceTextBox::Draw(pipeline);
        refusal_.IsEmpty() ? void() : refused_plate(pipeline, now);
    });
}

auto Entry::refused_plate(CRhinoDisplayPipeline& pipeline, scene::Clock::time_point now) -> void {
    const std::shared_ptr<Overlay> shown = overlay_.lock();
    const auto display = values::borrowed(shown.get()).transform([](const Overlay& owner) { return owner.display.lock(); }).value_or(nullptr);
    const auto found = values::borrowed(display.get()).and_then([&](const scene::Scene&) { return shown->part_of(target_); });
    std::ranges::for_each(found, [&](const Held_row<rasm_rhino_part>& held) {
            const scene::Reader reader = reader_of(held, target_, now);
            const scene::Look look = scene::look_with(reader, held.row.get().readout_style, rasm_rhino_style_state_faulted, now);
            const double dpi = scene::dpi_of(pipeline);
            const ON_4fRect box = ComputedRect(&pipeline, false);
            const scene::Run run = scene::measure(refusal_, *held.rows, look.row, look.font_size, dpi);
            const ON_2dPoint at{static_cast<double>(box.left), static_cast<double>(box.bottom) + (look.row.get().gap * dpi) + run.max.y};
            scene::label(pipeline, run, scene::anchor_of(run, at, 0.0, look.row, dpi), look, false, *display->viewport);
    });
}

auto Entry::accept(Overlay& overlay, scene::Clock::time_point now) -> std::expected<void, ON_wString> {
    const auto held = overlay.part_of(target_);
    const auto parsed = [&](const Held_row<rasm_rhino_part>& row) -> std::expected<double, ON_wString> {
        const scene::Rows& rows = *row.rows;
        const rasm_rhino_component& stated = rows.components[component_];
        const rasm_rhino_format& format = rows.formats[stated.format];
        const std::optional<const CRhinoDoc&> document = document_of(*this);
        const auto range = std::bit_cast<ON_Interval>(stated.range);
        const auto inside = [&](double value) -> std::expected<double, ON_wString> {
            return range.Includes(value) ? std::expected<double, ON_wString>{value}
                                         : std::unexpected{ON_wString{L"Outside "} + scene::format(rows, format, range.Min(), document) + L" to " + scene::format(rows, format, range.Max(), document)};
        };
        const ON_wString suffix = scene::text_of(rows, format.suffix);
        const ON_wString typed = Text();
        const bool share = values::view_of(typed).ends_with(L'%') && !values::view_of(suffix).ends_with(L'%');
        const ON_wString written = share ? typed.Left(typed.Length() - 1) : typed;
        const double current = row.list->values[component_].current;
        return scene::parse(rows, format, written, document)
            .transform([&](double value) { return share ? current * value / 100.0 : value; })
            .transform_error([](scene::Parse_error error) { return ON_wString{refusals.decode(error).value_or(refused)}; })
            .and_then(inside);
    };
    const auto committed = [&](double value) -> std::expected<void, ON_wString> {
        return mouse_at(overlay, DocumentRuntimeSerialNumber())
            .transform([&](const CRhinoMouseEventArgs& mouse) { return commit(overlay, mouse, target_.list, target_.part, component_, value, now); })
            .value_or(std::expected<void, values::Rhino_error>{std::unexpect, values::Rhino_error::missing})
            .transform_error([](values::Rhino_error) { return ON_wString{refused}; });
    };
    return (held ? parsed(*held) : std::expected<double, ON_wString>{std::unexpect, refused}).and_then(committed);
}

auto Entry::step(Overlay& overlay, double steps, scene::Clock::time_point now) -> void {
    std::ranges::for_each(overlay.part_of(target_), [&](const Held_row<rasm_rhino_part>& held) {
        const scene::Rows& rows = *held.rows;
        const rasm_rhino_format& format = rows.formats[rows.components[component_].format];
        const std::optional<const CRhinoDoc&> document = document_of(*this);
        const double base = scene::parse(rows, format, Text(), document).value_or(held.list->values[component_].current);
        SetText(scene::format(rows, format, gestures::step_value(*held.list, component_, base, steps), document).Array());
        SelectAll();
        refusal_ = ON_wString::EmptyString;
        restyle(now);
    });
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
            const auto accepted = accept(owner, now);
            refusal_ = accepted ? ON_wString::EmptyString : accepted.error();
            restyle(now);
            accepted ? end_entry(owner) : void();
            return true;
        };
        const auto stepping = [&](Overlay& owner) {
            step(owner, (pressed == NSUpArrowFunctionKey ? 1.0 : -1.0) * gestures::gear_of(gestures::modifiers()), now);
            return true;
        };
        const auto walking = [&](Overlay& owner) {
            const auto document = document_of(*this);
            const bool backward = pressed == NSBackTabCharacter || (gestures::modifiers() & NSEventModifierFlagShift) != 0U;
            const auto next = next_of(stops_of(owner, owner.targets), std::optional{target_}, backward ? Direction::backward : Direction::forward);
            const bool accepted = finish(owner) && refusal_.IsEmpty();
            return accepted && next && document ? enter_value(owner, *document, *next, std::nullopt, now) : true;
        };
        return shown == nullptr ? CRhinoUserInterfaceTextBox::OnKeyDown(key, flags) : entered ? finish(*shown) : stepped ? stepping(*shown) : walked ? walking(*shown) : CRhinoUserInterfaceTextBox::OnKeyDown(key, flags);
    });
}

auto Entry::OnTextChanged() -> void {
    const auto now = scene::Clock::now();
    values::contain([&] {
        CRhinoUserInterfaceTextBox::OnTextChanged();
        const bool cleared = !std::exchange(refusal_, ON_wString::EmptyString).IsEmpty();
        cleared ? restyle(now) : void();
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
        const auto changed = [&](Overlay& owner) {
            return owner.part_of(target_)
                .transform([&](const Held_row<rasm_rhino_part>& held) {
                    const scene::Rows& rows = *held.rows;
                    return !scene::format(rows, rows.formats[rows.components[component_].format], held.list->values[component_].current, document_of(*this)).EqualOrdinal(Text(), false);
                })
                .value_or(false);
        };
        const auto leave = [&](Overlay& owner) {
            const auto kept = changed(owner) ? accept(owner, now) : std::expected<void, ON_wString>{};
            end_entry(owner);
            refusal_ = kept ? ON_wString::EmptyString : kept.error();
        };
        leaving ? leave(*shown) : void();
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto enter_value(Overlay& overlay, CRhinoDoc& document, Part part, std::optional<wchar_t> typed, scene::Clock::time_point now) -> bool {
    const auto open = [&](const Held_row<rasm_rhino_part>& held) {
        const std::uint32_t written = held.row.get().step.first;
        const scene::Rows& rows = *held.rows;
        const ON_wString text = typed ? ON_wString{*typed, 1} : scene::format(rows, rows.formats[rows.components[written].format], held.list->values[written].current, document);
        const auto made = std::make_shared<Entry>(overlay.weak_from_this(), part, written);
        made->SetText(text.Array());
        made->restyle(now);
        end_entry(overlay);
        const bool adopted = adopt(overlay.binding, made);
        const auto focus = [&] {
            overlay.entry = made;
            made->TakeKeyboardFocus(&document);
            typed ? made->SetSelection(text.Length(), 0) : made->SelectAll();
        };
        adopted ? focus() : void();
        return adopted;
    };
    const auto held = overlay.part_of(part);
    const auto editable = [&] { return held->row.get().step.count != 0U && !held->list->pending && !scene::is_locked(*held->rows, held->row.get().step.first); };
    return held && editable() && open(*held);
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
