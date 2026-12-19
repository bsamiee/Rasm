#import <AppKit/NSApplication.h>
#import <AppKit/NSEvent.h>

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

// --- [OPERATIONS] ----------------------------------------------------------------------

auto reader_of(const Held_part& held, Part target, scene::Clock::time_point now) -> scene::Reader { return scene::Reader{*held.list, scene::viewless(*held.list, now), target.part}; }

auto document_of(const gestures::Holding& held) -> std::optional<CRhinoDoc&> { return values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(held.document)); }

}

// --- [SERVICES] ------------------------------------------------------------------------

Entry::Entry(std::weak_ptr<Overlay> overlay, Part part, gestures::Hold held, scene::Field field, std::optional<std::size_t> index) noexcept
    : target_{part}, held_{std::move(held)}, field_{field}, index_{index}, overlay_{std::move(overlay)} {}

auto Entry::place(const ON_BoundingBox& bounds) -> void {
    const ON_4fRect box = scene::rectangle_of(bounds);
    SetLocation(box.left, box.top);
    SetSize(box.Width(), box.Height());
}

auto Entry::restyle(scene::Clock::time_point now) -> void {
    const std::shared_ptr<Overlay> shown = overlay_.lock();
    std::ranges::for_each(values::borrowed(shown.get()).and_then([this](const Overlay& owner) { return owner.part_of(target_); }), [&](const Held_part& held) {
        const scene::Reader reader = reader_of(held, target_, now);
        const scene::Look look = refusal_.IsEmpty() ? scene::readout_look_of(reader, now) : scene::look_with(reader, held.row().readout_style, rhino_style_state_faulted, now);
        SetTextHeight(static_cast<float>(look.font_size));
        SetTextColor(scene::with_opacity(look.ink, look.opacity));
        SetBackgroundColor(scene::with_opacity(look.fill, look.opacity));
        SetBorderColor(scene::with_opacity(look.stroke, look.opacity));
        SetSelectionColor(scene::with_opacity(look.halo, look.opacity));
        field_.box.IsValid() ? place(field_.box) : SetTrackingPoint(reader.placement().frame.origin);
    });
}

auto Entry::Draw(CRhinoDisplayPipeline& pipeline) -> void {
    const auto now = scene::Clock::now();
    values::contain([&] {
        const auto owner = captures(pipeline) ? nullptr : overlay_.lock();
        std::ranges::for_each(values::borrowed(owner.get()), [&](const Overlay& shown) {
            const auto field = index_.and_then([&](std::size_t index) { return shown.field_at(target_, index); });
            std::ranges::for_each(field | std::views::filter([this](const Indexed_field& next) { return next.field.component == field_.component; }), [this](const Indexed_field& next) {
                field_.box = next.field.box;
                place(field_.box);
            });
            CRhinoUserInterfaceTextBox::Draw(pipeline);
            const auto faulted = refusal_.IsEmpty() ? std::nullopt : shown.part_of(target_);
            std::ranges::for_each(faulted, [&](const Held_part& held) { refused_plate(pipeline, held, now); });
        });
    });
}

auto Entry::IsMouseOver(const CRhinoMouseEventArgs& mouse) -> bool {
    return values::contain(false, [&] { return is_primary(mouse) && CRhinoUserInterfaceTextBox::IsMouseOver(mouse); });
}

auto Entry::refused_plate(CRhinoDisplayPipeline& pipeline, const Held_part& held, scene::Clock::time_point now) -> void {
    const scene::Reader reader = reader_of(held, target_, now);
    const scene::Look look = scene::look_with(reader, held.row().readout_style, rhino_style_state_faulted, now);
    const double dpi = scene::dpi_of(pipeline);
    const ON_4fRect box = ComputedRect(&pipeline, false);
    const scene::Run run = scene::measure(std::array{scene::Word{.text = refusal_, .font = look.row.get().font}}, *held.rows, look.row, look.font_size, dpi);
    const ON_2dPoint at{static_cast<double>(box.left), static_cast<double>(box.bottom) + (look.row.get().gap * dpi) + run.max.y};
    scene::label(pipeline, run, scene::anchor_of(run, at, 0.0, look.row, dpi), look, false, *held.rows);
}

auto Entry::read() const -> std::expected<Reading, ON_wString> {
    const scene::List& list = *held_->list;
    const scene::Rows& rows = *list.rows;
    const rhino_component& stated = rows.components[field_.component];
    const rhino_format& format = rows.formats[field_.format];
    const std::optional<const CRhinoDoc&> document = document_of(*held_);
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
    refusal_ = std::move(reason);
    restyle(now);
}

auto Entry::accept(Overlay& overlay, scene::Clock::time_point now) -> void {
    const auto offered = [&](Reading reading) -> std::expected<void, ON_wString> {
        const bool takes = reading.refusal.IsEmpty() || std::exchange(asked_, true);
        return takes ? commit(overlay, std::move(held_), now).transform_error([](values::Rhino_error) { return ON_wString{refused}; }) : std::unexpected{std::move(reading.refusal)};
    };
    const auto kept = held_ ? read().and_then(offered) : std::expected<void, ON_wString>{std::unexpect, refused};
    kept || !held_ || !HasKeyboardFocus() ? close(overlay) : refuse(kept.error(), now);
}

auto Entry::step(double steps) -> void {
    const scene::List& list = *held_->list;
    const scene::Rows& rows = *list.rows;
    const double base = read().transform([](const Reading& reading) static { return reading.value; }).value_or(list.values[field_.component].current);
    SetText(scene::format(rows, rows.formats[field_.format], gestures::step_value(list, field_.component, base, steps), document_of(*held_)).Array());
    SelectAll();
}

auto Entry::OnKeyDown(unsigned int key, unsigned int flags) -> bool {
    const auto now = scene::Clock::now();
    return values::contain(false, [&] {
        const values::Protected_region region;
        const std::shared_ptr<Overlay> shown = overlay_.lock();
        const auto stroke = key_stroke_of(Key_delivery::editing, key, flags | gestures::modifiers(), NSApp.currentEvent);
        const auto stepping = [&](Adjust arrow) {
            step(arrow.steps);
            return true;
        };
        const auto walking = [&](Direction direction) {
            Overlay& owner = *shown;
            const auto document = document_of(*held_);
            const bool backward = direction == Direction::backward;
            const auto adjacent = index_.and_then([&](std::size_t at) -> std::optional<std::size_t> {
                return backward ? (at > 0U ? std::optional{at - 1U} : std::nullopt) : owner.field_at(target_, at + 1U).transform([](const Indexed_field& next) { return next.index; });
            });
            const auto distinct = [&] {
                const auto& rows = *held_->list->rows;
                const auto step = [&](Part part) { return rows.parts[part.part].step; };
                const auto editable = [&](Part part) { return part.list == target_.list && step(part).count != 0U && !scene::is_locked(rows, step(part).first); };
                const auto values = stops_of(owner, document.transform(active_viewport).value_or(ON_nil_uuid)) | std::views::filter(editable) | std::views::transform([&](Part part) {
                    return std::pair{step(part).first, part};
                }) | std::ranges::to<std::flat_map<std::uint32_t, Part>>();
                const auto component = [](const auto& entry) { return entry.first; };
                return next_of(std::views::all(values), step(target_).first, direction, component, true).transform([](const auto& entry) { return entry.second; });
            };
            const auto next = adjacent ? std::optional{target_} : distinct();
            accept(owner, now);
            const auto reached = !owner.entry && document && next ? owner.part_of(*next) : std::nullopt;
            std::ranges::for_each(reached, [&](const Held_part& row) {
                const Part part{.list = row.list->handle, .part = row.index};
                const auto last = [&] {
                    const auto count = std::ranges::distance(owner.fields(part));
                    return count > 0 ? std::optional{static_cast<std::size_t>(count - 1)} : std::nullopt;
                };
                const auto position = backward ? adjacent.or_else(last) : adjacent;
                const auto selected = position.and_then([&](std::size_t index) { return owner.field_at(part, index); });
                return values::require(!position || selected, values::Rhino_error::missing)
                    .and_then([&] { return enter_value(owner, *document, part, std::nullopt, now, selected); })
                    .or_else([&](values::Rhino_error) -> std::expected<void, values::Rhino_error> {
                        take_focus(owner, *document, part, CRhinoUserInterfaceObject::FocusReason::Navigation, now);
                        return {};
                    });
            });
            return true;
        };
        const auto handle = [&](const Key& action) {
            return action.visit(values::Overloaded{
                stepping,
                walking,
                [](Cancel) { return false; },
                [&](Activation activation) {
                    const auto enter = [&] {
                        accept(*shown, now);
                        return true;
                    };
                    return activation == Activation::edit && enter();
                }
            });
        };
        return (shown && held_ && stroke.navigation && handle(*stroke.navigation)) || CRhinoUserInterfaceTextBox::OnKeyDown(key, flags);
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
        std::ranges::for_each(values::borrowed(shown.get()), [this](Overlay& owner) { close(owner); });
    });
}

auto Entry::close(Overlay& overlay) -> void {
    auto ended = overlay.entry.get() == this ? std::exchange(overlay.entry, nullptr) : nullptr;
    std::ranges::for_each(values::borrowed(ended.get()), [](Entry& entry) {
        const auto document = entry.DocumentRuntimeSerialNumber();
        entry.held_.reset();
        const auto removed_from = retire(entry) ? values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(document)) : std::nullopt;
        std::ranges::for_each(removed_from, [](CRhinoDoc& shown) { shown.Redraw(); });
    });
    values::Protected_region::end(std::move(ended));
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

auto Overlay::field_at(Part part, std::size_t index) const -> std::optional<Indexed_field> {
    auto offered = fields(part) | std::views::drop(static_cast<std::ptrdiff_t>(index));
    const auto found = offered.begin();
    return found == offered.end() ? std::nullopt : std::optional{*found};
}

auto enter_value(Overlay& overlay, CRhinoDoc& document, Part part, std::optional<wchar_t> typed, scene::Clock::time_point now, std::optional<Indexed_field> offered)
    -> std::expected<void, values::Rhino_error> {
    const auto selected = offered.or_else([&] { return overlay.field_at(part, 0U); });
    const auto held = overlay.part_of(part);
    const auto step = held.transform([](const Held_part& row) { return row.row().step; }).value_or(rhino_range{});
    const bool ready = held && !held->list->pending && (selected || (step.count != 0U && !scene::is_locked(*held->rows, step.first)));
    return values::require(ready, values::Rhino_error::declined).and_then([&] {
        const Held_part& row = *held;
        const scene::Field field = selected ? selected->field : scene::Field{.component = step.first, .format = row.rows->components[step.first].format, .box = {}};
        const auto pressed = [&] {
            const std::uint32_t serial = document.RuntimeSerialNumber();
            return !selected && row.row().input.kind == rhino_input_kind_hold
                       ? gestures::press(row.list, part.part, {.point = scene::viewless(*row.list, now).placements[part.part].frame.origin, .at = now}, serial)
                       : gestures::press(row.list, std::array{field.component}, serial);
        };
        const ON_wString text = typed ? ON_wString{*typed, 1} : scene::format(*row.rows, row.rows->formats[field.format], row.list->values[field.component].current, document);
        abandon(overlay, now);
        std::ranges::for_each(values::borrowed(overlay.entry.get()), [&](Entry& current) { current.close(overlay); });
        return pressed().and_then([&](gestures::Hold editing) {
            const auto made = std::make_shared<Entry>(overlay.weak_from_this(), part, std::move(editing), field, selected.transform([](const Indexed_field& choice) { return choice.index; }));
            Binding binding = overlay.binding;
            binding.document = document.RuntimeSerialNumber();
            made->SetDisplayOrder(overlay.canvas->DisplayOrder() + 1);
            return values::require(adopt(binding, made), values::Rhino_error::declined).transform([&] {
                overlay.entry = made;
                overlay.focus_document = document.RuntimeSerialNumber();
                made->SetText(text.Array());
                made->restyle(now);
                made->TakeKeyboardFocus(&document);
                typed ? made->SetCaretPosition(text.Length()) : made->SelectAll();
            });
        });
    });
}

}
