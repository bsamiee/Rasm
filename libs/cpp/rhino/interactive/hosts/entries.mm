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

auto reader_of(const Held_part& held, scene::Clock::time_point now) -> scene::Reader { return scene::Reader{*held.list, scene::viewless(*held.list, now), held.index}; }

auto document_of(const gestures::Holding& held) -> std::optional<CRhinoDoc&> { return values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(held.document)); }

}

// --- [SERVICES] ------------------------------------------------------------------------

Entry::Entry(std::weak_ptr<Overlay> overlay, const Held_part& part, gestures::Hold held, scene::Field field) noexcept
    : target_{part.reference()}, held_{std::move(held)}, source_{part.rows}, field_{field}, overlay_{std::move(overlay)} {}

auto Entry::place(const ON_BoundingBox& bounds) -> void {
    const ON_4fRect box = scene::rectangle_of(bounds);
    SetLocation(box.left, box.top);
    SetSize(box.Width(), box.Height());
}

auto Entry::restyle(scene::Clock::time_point now) -> void {
    const std::shared_ptr<Overlay> shown = overlay_.lock();
    std::ranges::for_each(values::borrowed(shown.get()).and_then([this](const Overlay& owner) { return owner.part_of(target_); }), [&](const Held_part& held) {
        const scene::Reader reader = reader_of(held, now);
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
        const values::Protected_region region;
        const auto owner = captures(pipeline) ? nullptr : overlay_.lock();
        const auto* const viewport = pipeline.GetRhinoVP();
        const auto serial = IsBoundToViewport();
        const auto shown = owner && viewport != nullptr && owner->shows(*viewport) && viewport->DocumentRuntimeSerialNumber() == DocumentRuntimeSerialNumber()
                                   && (serial == 0U || serial == viewport->RuntimeSerialNumber())
                               ? owner->part_of(target_)
                               : std::nullopt;
        std::ranges::for_each(shown, [&](const Held_part& held) {
            auto offered = owner->fields(held.part(), serial);
            const auto current = [&] -> std::optional<scene::Field> {
                const auto found = std::ranges::find_if(offered, [&](const scene::Field& field) { return field.component == field_.component && field.accelerator == field_.accelerator; });
                return found == offered.end() ? std::nullopt : std::optional{*found};
            };
            std::ranges::for_each(field_.box.IsValid() ? current() : std::nullopt, [this](const scene::Field& next) {
                field_.box = next.box;
                place(field_.box);
            });
            CRhinoUserInterfaceTextBox::Draw(pipeline);
            std::ranges::for_each(values::borrowed(refusal_.IsEmpty() ? nullptr : &held), [&](const Held_part& faulted) { refused_plate(pipeline, faulted, now); });
        });
    });
}

auto Entry::IsMouseOver(const CRhinoMouseEventArgs& mouse) -> bool {
    return values::contain(false, [&] { return is_primary(mouse) && CRhinoUserInterfaceTextBox::IsMouseOver(mouse); });
}

auto Entry::refused_plate(CRhinoDisplayPipeline& pipeline, const Held_part& held, scene::Clock::time_point now) -> void {
    const scene::Reader reader = reader_of(held, now);
    const scene::Look look = scene::look_with(reader, held.row().readout_style, rhino_style_state_faulted, now);
    const double dpi = scene::dpi_of(pipeline);
    const ON_4fRect box = ComputedRect(&pipeline, false);
    const scene::Run run = scene::measure(std::array{scene::Word{.text = refusal_, .font = look.row.get().font}}, *held.rows, look.row, look.font_size, dpi);
    const ON_2dPoint at{static_cast<double>(box.left), static_cast<double>(box.bottom) + (look.row.get().gap * dpi) + run.max.y};
    scene::label(pipeline, run, scene::anchor_of(run, at, 0.0, look.row, dpi), look, false, *held.rows);
}

auto Entry::read() const -> std::expected<Reading, ON_wString> {
    const scene::List& list = *held_->list;
    const scene::Rows& rows = *source_;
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
    return parse_value(list, rows, field_.component, field_.format, Text(), document).transform(limited).transform_error([](scene::Parse_error error) {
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
    const scene::Rows& rows = *source_;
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
        const auto walking = [&](Part target, Direction direction) {
            Overlay& owner = *shown;
            const auto document = document_of(*held_);
            const auto serial = IsBoundToViewport();
            const auto field_key = [](const scene::Field& field) { return std::pair{field.component, field.accelerator}; };
            const auto adjacent = field_.box.IsValid() ? next_of(owner.fields(target, serial), field_key(field_), direction, field_key) : std::nullopt;
            const auto distinct = [&] {
                const auto& rows = *held_->list->rows;
                const auto step = [&](Part part) { return rows.parts[part.part].step; };
                const auto editable = [&](Part part) { return part.list == target.list && step(part).count != 0U && !scene::is_locked(rows, step(part).first); };
                const auto port = values::borrowed(CRhinoViewport::FromRuntimeSerialNumber(serial)).transform([](const CRhinoViewport& viewport) { return viewport.ViewportId(); });
                const auto scope = port.or_else([&] { return document.transform(active_viewport); }).value_or(ON_nil_uuid);
                const auto values = stops_of(owner, scope) | std::views::filter(editable) | std::views::transform([&](Part part) {
                    return std::pair{step(part).first, part};
                }) | std::ranges::to<std::flat_map<std::uint32_t, Part>>();
                const auto component = [](const auto& entry) { return entry.first; };
                return next_of(std::views::all(values), field_.component, direction, component, true).transform([](const auto& entry) { return entry.second; });
            };
            const auto next = (adjacent ? std::optional{target} : distinct()).and_then([&](Part part) { return owner.part_of(part); }).transform(&Held_part::reference);
            const auto adjacent_component = adjacent.transform([&](const scene::Field& field) { return held_->list->rows->components[field.component].id; }).value_or(0U);
            accept(owner, now);
            const auto reached = !owner.entry && document && next ? owner.part_of(*next) : std::nullopt;
            std::ranges::for_each(reached, [&](const Held_part& row) {
                const Part part = row.part();
                const auto chosen = [&] {
                    return row.defined == next->defined ? adjacent
                                                        : row.rows->component_index(adjacent_component).and_then([&](std::uint32_t component) { return owner.field_for(part, component, serial); });
                };
                const auto selected = adjacent ? chosen() : next_of(owner.fields(part, serial), std::nullopt, direction, &scene::Field::component);
                return values::require(!adjacent || selected, values::Rhino_error::missing)
                    .and_then([&] { return enter_value(owner, *document, part, std::nullopt, now, selected, serial); })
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
                [&](Direction direction) { return shown->part_of(target_).transform([&](const Held_part& part) { return walking(part.part(), direction); }).value_or(false); },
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

auto parse_value(const scene::List& list, const scene::Rows& rows, std::uint32_t component, std::uint32_t format_index, const ON_wString& text, std::optional<const CRhinoDoc&> document)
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
    return scene::parse(rows, share ? plain_number : format, share ? typed.Left(typed.Length() - 1) : typed, document).transform([&](double value) { return share ? relative(value) : value; });
}

auto Overlay::field_for(Part part, std::uint32_t component, unsigned int viewport) const -> std::optional<scene::Field> {
    auto offered = fields(part, viewport);
    const auto found = std::ranges::find(offered, component, &scene::Field::component);
    return found == offered.end() ? std::nullopt : std::optional{*found};
}

auto enter_value(Overlay& overlay, CRhinoDoc& document, Part part, std::optional<wchar_t> typed, scene::Clock::time_point now, std::optional<scene::Field> offered, unsigned int viewport)
    -> std::expected<void, values::Rhino_error> {
    const auto serial = document.RuntimeSerialNumber();
    const auto scope = [&] { return viewport_for(overlay, serial).transform([](const CRhinoViewport& active) { return active.RuntimeSerialNumber(); }).value_or(overlay.binding.viewport); };
    const auto port = viewport != 0U ? viewport : scope();
    const auto declare = [&](const Held_part& row, const std::optional<scene::Field>& selected) -> std::optional<scene::Field> {
        const auto fallback = [&](std::uint32_t component) -> std::optional<scene::Field> {
            return scene::is_locked(*row.rows, component) ? std::nullopt : std::optional{scene::Field{.component = component, .format = row.rows->components[component].format, .box = {}}};
        };
        return selected.or_else([&] { return gestures::step_of(*row.list, row.index).and_then(fallback); });
    };
    const auto open = [&](const Held_part& row, const scene::Field& field) {
        const auto track = [&] {
            const auto origin = scene::viewless(*row.list, now).placements[row.index].frame.origin;
            return gestures::press(row.list, row.index, {.point = origin, .at = now}, serial);
        };
        const auto components = std::array{field.component};
        auto pressed = !field.box.IsValid() && row.row().input.kind == rhino_input_kind_hold ? track() : gestures::press(row.list, components, serial);
        return std::move(pressed).and_then([&](gestures::Hold editing) {
            const ON_wString text = typed ? ON_wString{*typed, 1} : scene::format(*row.rows, row.rows->formats[field.format], row.list->values[field.component].current, document);
            const auto made = std::make_shared<Entry>(overlay.weak_from_this(), row, std::move(editing), field);
            made->SetDisplayOrder(overlay.canvas->DisplayOrder() + 1);
            return values::require(adopt({.owner = overlay.binding.owner, .document = serial, .viewport = port}, made), values::Rhino_error::declined).transform([&] {
                overlay.entry = made;
                overlay.focus_document = serial;
                made->SetText(text.Array());
                made->restyle(now);
                made->TakeKeyboardFocus(&document);
                typed ? made->SetCaretPosition(text.Length()) : made->SelectAll();
            });
        });
    };
    const auto current = overlay.part_of(part);
    const auto before = offered.or_else([&] { return next_of(overlay.fields(part, port), std::nullopt, Direction::forward, &scene::Field::component); });
    const auto source = current.and_then([&](const Held_part& row) { return declare(row, before); });
    return values::require(source && stage_of(overlay.gesture) != Stage::commanded, values::Rhino_error::declined).and_then([&] {
        const auto requested = current->reference();
        const auto component = current->rows->components[source->component].id;
        abandon(overlay, now);
        std::ranges::for_each(values::borrowed(overlay.entry.get()), [&](Entry& held) { held.close(overlay); });
        scene::settle(*current->list, now);
        const auto resolved =
            overlay.part_of(requested).and_then([&](Held_part row) -> std::optional<Held_part> { return row.list->pending || overlay.entry ? std::nullopt : std::optional{std::move(row)}; });
        return values::present(resolved, values::Rhino_error::declined).and_then([&](const Held_part& row) {
            const auto rebound = [&](std::uint32_t index) { return before ? overlay.field_for(row.part(), index, port) : std::nullopt; };
            const auto selected = row.defined == requested.defined ? before : row.rows->component_index(component).and_then(rebound);
            const auto field = declare(row, selected);
            const bool same = field && (row.defined == requested.defined || (component != 0U && row.rows->components[field->component].id == component));
            return values::require(same, values::Rhino_error::declined).and_then([&] { return open(row, *field); });
        });
    });
}

}
