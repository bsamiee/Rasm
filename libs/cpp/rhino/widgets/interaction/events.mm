#include "events.hpp"

#include <bit>
#include <cmath>
#include <cstdint>
#include <expected>
#include <optional>
#include <span>

#include "captures.hpp"
#include "data/outcomes/borrowed.hpp"
#include "rhino/errors.hpp"
#include "rhino/geometry.h"
#include "rhino/geometry.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/lists.hpp"
#include "samples.hpp"
#include "steps.hpp"

using data::outcomes::borrowed;

namespace rhino::widgets {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto result_of(const std::expected<void, values::Rhino_error>& outcome) noexcept -> CRhinoCommand::result {
    return outcome ? CRhinoCommand::success : outcome.error() == values::Rhino_error::declined ? CRhinoCommand::cancel : CRhinoCommand::failure;
}

// --- [DELIVERY]

namespace {

auto held_for(const List& list, const Event& event, std::optional<const rhino_display_contact&> contact) -> std::optional<std::uint32_t> {
    const auto part = [&] {
        const auto current = contact.transform([](const rhino_display_contact& held) static { return held.part; }).or_else([&] { return event.part.or_else([&] { return list.interaction.held(); }); });
        return current.and_then([&](std::uint32_t ordinal) { return ordinal < list.rows->parts.size() ? stepped_component(list, ordinal) : std::nullopt; });
    };
    switch (event.kind) {
    case rhino_display_event_kind_grip_replacement_finished:
        return std::nullopt;
    case rhino_display_event_kind_hovered:
    case rhino_display_event_kind_adopted:
        return list.interaction.hovered;
    case rhino_display_event_kind_focused:
        return list.interaction.focused;
    case rhino_display_event_kind_ran:
    case rhino_display_event_kind_scrub:
        return event.part;
    case rhino_display_event_kind_moved:
    case rhino_display_event_kind_dropped:
    case rhino_display_event_kind_canceled:
    case rhino_display_event_kind_transformed:
    case rhino_display_event_kind_removed:
    case rhino_display_event_kind_detached:
    case rhino_display_event_kind_transforming:
    case rhino_display_event_kind_grips_deleted:
    case rhino_display_event_kind_resolving:
    case rhino_display_event_kind_acquired:
    case rhino_display_event_kind_field_opened:
    case rhino_display_event_kind_field_closed:
        return part();
    }
    __builtin_verbose_trap("interaction", "unknown display event");
}

auto encode(const List& list, const Event& event, std::optional<const Edit_sample&> sample, std::span<double> resolved = {}, std::optional<double&> scrubbed = {}) -> rhino_display_event {
    const auto contact = borrowed(event.contact ? &*event.contact : sample && sample->contact ? &*sample->contact : nullptr);
    const std::span<const std::uint32_t> columns = sample ? std::span{sample->components} : std::span<const std::uint32_t>{};
    const auto viewport = !ON_UuidIsNil(event.viewport) || !contact ? std::bit_cast<rhino_uuid>(event.viewport) : contact->sampled.viewport;
    return {
        .values = sample ? sample->values.data() : nullptr,
        .text = {.units = event.text.data(), .count = event.text.size()},
        .replacement = event.replacement ? &*event.replacement : nullptr,
        .value_count = sample ? sample->values.size() : 0U,
        .xform = std::bit_cast<rhino_xform>(event.xform),
        .point = std::bit_cast<rhino_point>(event.point),
        .object = event.object,
        .component = event.component,
        .edit = event.edit,
        .kind = event.kind,
        .held = held_for(list, event, contact).value_or(columns.size() == 1U ? columns.front() : no_part),
        .parts = columns.data(),
        .part_count = columns.size(),
        .scrubbed = scrubbed ? &*scrubbed : nullptr,
        .viewport = viewport,
        .grip_replacement = event.grip_replacement ? &*event.grip_replacement : nullptr,
        .definition = event.definition.value_or(contact ? contact->definition : list.defined),
        .requested = sample ? sample->requested.data() : nullptr,
        .resolved = resolved.data(),
        .contact = contact ? &*contact : nullptr
    };
}

}

auto notify(const List& list, const Event& event, std::optional<const Edit_sample&> sample) -> void { list.registration.notify(encode(list, event, sample)); }

auto raise(const List& list, const Event& event, std::optional<const Edit_sample&> sample, std::span<double> resolved) -> std::expected<void, values::Rhino_error> {
    return list.registration.ask(encode(list, event, sample, resolved));
}

auto scrub(const List& list, std::uint32_t part, double initial, const ON_2dVector& delta, const ON_2dVector& axis, const CRhinoViewport& viewport, const rhino_display_contact& contact)
    -> std::expected<double, values::Rhino_error> {
    double value = initial;
    auto event = Event::in(rhino_display_event_kind_scrub, viewport, ON_3dPoint{initial, delta * axis, std::fabs(ON_WedgeProduct(delta, axis))}, {}, part);
    event.contact = contact;
    return list.registration.ask(encode(list, event, {}, {}, value)).and_then([&value] { return values::valid(value); });
}

}
