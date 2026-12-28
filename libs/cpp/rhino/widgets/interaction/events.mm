#include <boost/scope/scope_exit.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"
#include "rhino/viewport/captures.hpp"
#include "rhino/widgets/drawing/evaluations.hpp"
#include "rhino/widgets/drawing/model.hpp"
#include "rhino/widgets/drawing/screens.hpp"
#include "rhino/widgets/lists.h"
#include "solvers.hpp"
#include "transforms.hpp"

namespace rhino::widgets::interaction {

// --- [VALUES] --------------------------------------------------------------------------

namespace {

constexpr auto no_part = std::numeric_limits<std::uint32_t>::max();

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto result_of(const std::expected<void, values::Rhino_error>& outcome) noexcept -> CRhinoCommand::result {
    return outcome ? CRhinoCommand::success : outcome.error() == values::Rhino_error::declined ? CRhinoCommand::cancel : CRhinoCommand::failure;
}

// --- [CAPTURES]

namespace {

auto older(const drawing::List& list, std::uint64_t hold) {
    return std::ranges::subrange(list.captures.begin(), list.captures.lower_bound(hold))
           | std::views::values
           | std::views::transform(&std::weak_ptr<Authority>::lock)
           | std::views::filter([](const std::shared_ptr<Authority>& prior) { return prior != nullptr; });
}

auto time_out(const std::weak_ptr<Authority>& bound, std::uint64_t generation) -> void {
    const auto held = bound.lock();
    const auto waiting = values::borrowed(held.get())
                             .and_then([generation](const Authority& authority) {
                                 const bool owned = authority.revoked && !authority.finished && authority.getter_generation == generation;
                                 return owned ? authority.getter : std::nullopt;
                             })
                             .and_then([&held](CRhinoGet& getter) {
                                 const auto document = values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(held->document));
                                 const bool current = document && document->InGet() == &getter;
                                 return current ? std::optional<CRhinoGet&>{getter} : std::nullopt;
                             });
    std::ranges::for_each(waiting, &CRhinoGet::SetImmediateTimeout);
}

auto timeout_of(const Authority& authority) {
    const auto source = authority.list.lock();
    return values::borrowed(source.get()).and_then([&authority](const drawing::List& list) {
        const auto found = list.captures.find(authority.contact.hold);
        const bool waiting = authority.revoked && !authority.finished && authority.getter && found != list.captures.end();
        return waiting ? std::optional{std::bind_front(time_out, found->second, authority.getter_generation)} : std::nullopt;
    });
}

auto overlaps_part(const Authority& left, const Authority& right) -> bool {
    return left.contact.editing_part != 0U ? left.contact.editing_part == right.contact.editing_part
                                           : left.contact.part != no_part && left.contact.part == right.contact.part && left.contact.definition == right.contact.definition;
}

}

auto Authority::active() const -> bool {
    const auto source = list.lock();
    const auto owner = source ? drawing::lock_scene(source->state) : nullptr;
    return !revoked && !finished && owner && owner->lists.find(source->handle).transform([&](const std::shared_ptr<drawing::List>& current) { return current == source; }).value_or(false);
}

auto Authority::retarget(std::uint32_t part) -> void {
    const auto source = list.lock();
    contact.part = part;
    contact.editing_part = source->rows->parts[part].id;
    contact.definition = source->defined;
}

auto Authority::announce() -> void {
    const auto source = !announced && active() ? list.lock() : nullptr;
    std::ranges::for_each(values::borrowed(source.get()), [&](drawing::List& target) {
        announced = true;
        std::ranges::for_each(older(target, contact.hold), [&](const std::shared_ptr<Authority>& prior) { prior->superseded_press |= overlaps_part(*prior, *this); });
        notify(target, Event{.object = {.document = document, .id = {}}, .kind = rhino_display_event_kind_acquired, .viewport = std::bit_cast<ON_UUID>(contact.origin.viewport), .contact = contact});
    });
}

auto Authority::claim(std::span<const std::uint32_t> columns) -> void {
    const auto source = list.lock();
    const auto supersede = [&] {
        claimed.assign_range(columns | std::views::filter([&](std::uint32_t column) { return !drawing::is_locked(*source->rows, column); }));
        const auto shared_with = [this](const Authority& prior [[clang::lifetimebound]]) {
            return claimed | std::views::filter([&prior](std::uint32_t column) { return std::ranges::binary_search(prior.claimed, column); });
        };
        auto displaced = older(*source, contact.hold) | std::views::filter([&shared_with](const std::shared_ptr<Authority>& prior) { return !shared_with(*prior).empty(); });
        std::ranges::for_each(displaced, [&](const std::shared_ptr<Authority>& prior) {
            prior->superseded_columns.insert_range(shared_with(*prior));
            prior->superseded_press |= overlaps_part(*prior, *this);
            prior->revoke();
        });
    };
    source ? supersede() : revoke();
}

auto Authority::finish() noexcept -> bool {
    getter.reset();
    return !std::exchange(finished, true);
}

auto Authority::revoke() -> void {
    const auto timeout = std::exchange(revoked, true) ? std::nullopt : timeout_of(*this);
    std::ranges::for_each(timeout, [](const auto& command) static { values::post(command); });
}

auto acquire(const std::shared_ptr<drawing::List>& list, std::optional<std::uint32_t> part, std::uint32_t document, drawing::Clock::time_point now, rhino_display_pointer origin)
    -> std::shared_ptr<Authority> {
    std::erase_if(list->captures, [](const auto& entry) { return entry.second.expired(); });
    const auto hold = ++list->next_hold;
    const auto id = part.transform([&](std::uint32_t index) { return list->rows->parts[index].id; }).value_or(0U);
    auto authority = std::make_shared<Authority>(Authority{
        .at = now,
        .list = list,
        .contact =
            {.hold = hold,
                .initiating_part = id,
                .editing_part = id,
                .captured_definition = list->defined,
                .definition = list->defined,
                .origin = origin,
                .sampled = origin,
                .part = part.value_or(no_part),
                .reserved = 0U},
        .document = document
    });
    list->captures.emplace(hold, authority);
    return authority;
}

auto authority_for(const std::shared_ptr<drawing::List>& list, std::uint64_t hold) -> std::optional<std::shared_ptr<Authority>> {
    const auto& registered = list->captures;
    const auto found = registered.find(hold);
    const auto owned = found == registered.end() ? nullptr : found->second.lock();
    return owned && owned->active() ? std::optional{owned} : std::nullopt;
}

auto bind_getter(const std::shared_ptr<Authority>& authority, CRhinoGet& getter) -> boost::scope::scope_exit<Unbind_getter> {
    const auto bind = [&] {
        authority->getter = getter;
        ++authority->getter_generation;
        return timeout_of(*authority);
    };
    const auto timeout = authority && !authority->finished ? bind() : std::nullopt;
    std::ranges::for_each(timeout, [](const auto& command) static { values::post(command); });
    return boost::scope::scope_exit{Unbind_getter{.authority = authority, .getter = getter}};
}

auto record(Holding& held, const CRhinoViewport& viewport, const Pointer& pointer) -> void {
    std::ranges::for_each(values::borrowed(held.authority.get()), [&](Authority& authority) {
        authority.at = pointer.at;
        const auto computed = pointer_contact(viewport, pointer, pointer.device, pointer.dpi);
        const auto observed = [&computed](const rhino_display_pointer& observation) {
            constexpr auto properties = rhino_display_pointer_flags_device | rhino_display_pointer_flags_dpi | rhino_display_pointer_flags_source;
            auto merged = computed;
            merged.device = observation.device;
            merged.dpi = observation.dpi;
            merged.source = observation.source;
            merged.flags = static_cast<rhino_display_pointer_flags>((computed.flags & ~static_cast<std::uint32_t>(properties)) | (observation.flags & properties));
            return merged;
        };
        const bool simultaneous = held.observation && held.observation->at == pointer.at;
        auto sampled = simultaneous ? observed(held.observation->pointer) : computed;
        const bool image = (authority.contact.origin.flags & rhino_display_pointer_flags_source) != 0U;
        const auto omitted = image ? rhino_display_pointer_flags_world : rhino_display_pointer_flags_none;
        sampled.flags = static_cast<rhino_display_pointer_flags>(sampled.flags & ~std::to_underlying(omitted));
        authority.contact.sampled = sampled;
    });
}

auto contact_of(const Holding& held) -> std::optional<rhino_display_contact> {
    return values::borrowed(held.authority.get()).transform([&](const Authority& authority) {
        auto contact = authority.contact;
        contact.part = held.part().value_or(no_part);
        contact.definition = held.list->defined;
        return contact;
    });
}

// --- [FEEDBACK]

namespace {

auto held_for(const drawing::List& list, const Event& event, std::optional<const rhino_display_contact&> contact) -> std::optional<std::uint32_t> {
    const auto part = [&] {
        const auto current = contact.transform([](const rhino_display_contact& held) static { return held.part; }).or_else([&] { return event.part.or_else([&] { return list.interaction.held(); }); });
        return current.and_then([&](std::uint32_t ordinal) { return ordinal < list.rows->parts.size() ? step_of(list, ordinal) : std::nullopt; });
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

auto encode(const drawing::List& list, const Event& event, std::optional<const Edit_sample&> sample = {}, std::span<double> resolved = {}, std::optional<double&> scrubbed = {})
    -> rhino_display_event {
    const auto contact = values::borrowed(event.contact ? &*event.contact : sample && sample->contact ? &*sample->contact : nullptr);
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

auto notify(const drawing::List& list, const Event& event) -> void { list.registration.notify(encode(list, event)); }

auto pointer_contact(
    std::optional<const CRhinoViewport&> viewport, std::optional<const Pointer&> pointer, std::optional<ON_2dPoint> device, std::optional<double> dpi, std::optional<ON_2dPoint> source)
    -> rhino_display_pointer {
    const auto pipeline = viewport.and_then([](const CRhinoViewport& view) {
        return values::borrowed<const CRhinoDisplayPipeline>(view.DisplayPipeline()).and_then([&](const CRhinoDisplayPipeline& current) {
            const auto active = viewport::active_viewport_of(current);
            return values::borrowed(active && &*active == &view ? &current : nullptr);
        });
    });
    const auto projection = pipeline.transform([](const CRhinoDisplayPipeline& current) -> const ON_Viewport& { return current.VP(); }).or_else([&] {
        return viewport.transform([](const CRhinoViewport& view) -> const ON_Viewport& { return view.VP(); });
    });
    const auto local = projection.and_then(viewport::screen_port_of).and_then([&](const rhino_frame_screen_port& port) -> std::optional<ON_2dPoint> {
        return device && device->IsValid() && port.left != port.right && port.top != port.bottom
                   ? std::optional{ON_2dPoint{device->x - static_cast<double>(std::min(port.left, port.right)), device->y - static_cast<double>(std::min(port.top, port.bottom))}}
                   : std::nullopt;
    });
    const auto scale = dpi.or_else([&] { return pipeline.transform(drawing::dpi_of); });
    const auto world = pointer.transform(&Pointer::point);
    const auto ray = pointer.transform(&Pointer::ray);
    const auto snap = pointer.and_then(&Pointer::snap);
    const auto pressure = pointer.and_then(&Pointer::pressure);
    const bool known_scale = scale && ON_IsValidPositiveNumber(*scale);
    const bool known_world = world && world->IsValid();
    const bool known_ray = ray && ray->IsValid();
    const bool known_source = source && source->IsValid();
    const bool known_pressure = pressure && ON_IsValid(*pressure);
    const auto snap_source = [](Snap_source provenance) {
        switch (provenance) {
        case Snap_source::geometry:
            return rhino_display_snap_source_geometry;
        case Snap_source::added_point:
            return rhino_display_snap_source_added_point;
        case Snap_source::construction_point:
            return rhino_display_snap_source_construction_point;
        case Snap_source::inference:
            return rhino_display_snap_source_inference;
        }
        __builtin_verbose_trap("interaction", "unknown snap provenance");
    };
    return {
        .viewport = std::bit_cast<rhino_uuid>(viewport.transform(&CRhinoViewport::ViewportId).value_or(ON_nil_uuid)),
        .device = local.transform([](ON_2dPoint point) { return rhino_vector2d{.x = point.x, .y = point.y}; }).value_or(rhino_vector2d{}),
        .dpi = known_scale ? *scale : 0.0,
        .world = known_world ? std::bit_cast<rhino_point>(*world) : rhino_point{},
        .ray = known_ray ? rhino_line{.from = std::bit_cast<rhino_point>(ray->from), .to = std::bit_cast<rhino_point>(ray->to)} : rhino_line{},
        .source = known_source ? rhino_vector2d{.x = source->x, .y = source->y} : rhino_vector2d{},
        .snap = snap ? std::bit_cast<rhino_point>(snap->point) : rhino_point{},
        .pressure = known_pressure ? *pressure : 0.0,
        .viewport_serial = viewport ? viewport->RuntimeSerialNumber() : 0U,
        .snap_mode = snap ? static_cast<std::uint32_t>(snap->mode) : 0U,
        .snap_source = snap ? snap_source(snap->source) : rhino_display_snap_source_geometry,
        .flags = values::held_flags(std::array{
            values::Row{.encoded = rhino_display_pointer_flags_device, .decoded = local.has_value()},
            values::Row{.encoded = rhino_display_pointer_flags_dpi, .decoded = known_scale},
            values::Row{.encoded = rhino_display_pointer_flags_world, .decoded = known_world},
            values::Row{.encoded = rhino_display_pointer_flags_ray, .decoded = known_ray},
            values::Row{.encoded = rhino_display_pointer_flags_source, .decoded = known_source},
            values::Row{.encoded = rhino_display_pointer_flags_snap, .decoded = snap.has_value()},
            values::Row{.encoded = rhino_display_pointer_flags_pressure, .decoded = known_pressure}
        })
    };
}

auto raise(const drawing::List& list, const Event& event, std::optional<const Edit_sample&> sample) -> std::expected<void, values::Rhino_error> {
    return list.registration.ask(encode(list, event, sample));
}

auto scrub(const drawing::List& list, std::uint32_t part, double initial, const ON_2dVector& delta, const ON_2dVector& axis, const CRhinoViewport& viewport, const rhino_display_contact& contact)
    -> std::expected<double, values::Rhino_error> {
    double value = initial;
    auto event = Event::in(rhino_display_event_kind_scrub, viewport, ON_3dPoint{initial, delta * axis, std::fabs(ON_WedgeProduct(delta, axis))}, {}, part);
    event.contact = contact;
    return list.registration.ask(encode(list, event, {}, {}, value)).and_then([&value] { return values::valid(value); });
}

// --- [HOLDS]

namespace {

auto writable_columns(const Holding& held) {
    return held.increments.keys() | std::views::filter([&held](std::uint32_t column) {
        return !drawing::is_locked(*held.list->rows, column) && !held.list->values[column].external && (!held.authority || !held.authority->superseded_columns.contains(column));
    });
}

auto sample_of(const drawing::List& list, std::ranges::input_range auto&& columns) -> Edit_sample {
    auto components = std::forward<decltype(columns)>(columns) | std::ranges::to<std::vector>();
    auto requested = components | std::views::transform([&](std::uint32_t component) { return list.values[component].requested; }) | std::ranges::to<std::vector>();
    auto values = components | std::views::transform([&](std::uint32_t component) { return list.values[component].current; }) | std::ranges::to<std::vector>();
    return {.components = std::move(components), .requested = std::move(requested), .values = std::move(values), .contact = {}};
}

auto terminal(const Holding& held, rhino_display_event_kind kind, std::optional<void*&> replacement = {}) -> Event {
    auto contact = contact_of(held);
    std::ranges::for_each(contact, [&](rhino_display_contact& ended) {
        ended.sampled = held.accepted.and_then(&Edit_sample::contact).transform([](const rhino_display_contact& sample) static { return sample.sampled; }).value_or(ended.sampled);
    });
    return {
        .replacement = replacement,
        .object = {.document = held.document, .id = {}},
        .kind = kind,
        .viewport = contact ? std::bit_cast<ON_UUID>(contact->sampled.viewport) : held.viewport,
        .part = held.part(),
        .contact = contact
    };
}

auto owns(const Holding& held) -> bool { return !held.authority || held.authority->active(); }

auto release(Holding& held, drawing::Clock::time_point now) -> void {
    std::ranges::for_each(values::borrowed(held.authority.get()), &Authority::finish);
    const auto part = held.part();
    held.lowering.stop();
    const auto released = held.list->interaction.held(held.authority ? held.authority->contact.hold : 0U).and_then([&](std::uint32_t pressed) {
        auto next = held.list->interaction;
        next.pressed.reset();
        const bool owned = pressed == part && (!held.authority || !held.authority->superseded_press);
        return owned ? std::optional{next} : std::nullopt;
    });
    std::ranges::for_each(released, [&](const drawing::Interaction& next) { drawing::enter(*held.list, next, now); });
}

auto restore(drawing::List& list, std::span<const std::uint32_t> columns) -> void {
    std::ranges::for_each(columns, [&](std::uint32_t column) {
        auto& value = list.values[column];
        value = value.rested(value.initial);
    });
    list.revision += !columns.empty() ? 1U : 0U;
}

}

auto resolve(Holding& held, std::span<const std::uint32_t> components, std::span<const double> requested, std::span<double> resolved) -> std::expected<void, values::Rhino_error> {
    auto authority = held.authority;
    return values::require(owns(held), values::Rhino_error::declined).and_then([&] {
        const auto version = authority ? ++authority->sample_version : 0U;
        const auto rows = held.list->rows;
        Edit_sample sample{
            .components = components | std::ranges::to<std::vector>(),
            .requested = requested | std::ranges::to<std::vector>(),
            .values = resolved | std::ranges::to<std::vector>(),
            .contact = contact_of(held)
        };
        const Event event{.object = {.document = held.document, .id = {}}, .kind = rhino_display_event_kind_resolving, .part = held.part()};
        return held.list->registration.ask(encode(*held.list, event, sample, resolved))
            .and_then([&] {
                const bool current = owns(held) && held.list->rows == rows && (!authority || authority->sample_version == version);
                return values::require(current, values::Rhino_error::declined);
            })
            .and_then([&] { return values::require(std::ranges::all_of(resolved, [](double value) static { return ON_IsValid(value); }), values::Rhino_error::invalid); })
            .transform([&] {
                std::ranges::copy(resolved, sample.values.begin());
                held.accepted = std::move(sample);
            });
    });
}

auto Cancel_hold::operator()(Holding* _Nonnull held) const noexcept -> void {
    const std::unique_ptr<Holding> owned{held};
    values::contain([&] {
        const auto now = owned->authority ? owned->authority->at : owned->list->sampled_at;
        auto& list = *owned->list;
        const auto columns = writable_columns(*owned) | std::ranges::to<std::vector>();
        const auto event = terminal(*owned, rhino_display_event_kind_canceled);
        restore(list, columns);
        release(*owned, now);
        list.registration.notify(encode(list, event, values::borrowed<const Edit_sample>(owned->accepted ? &*owned->accepted : nullptr)));
        drawing::settle(list, now);
        drawing::redraw(list);
    });
}

auto drop(Hold held, drawing::Clock::time_point now, std::optional<void*&> replacement) -> std::expected<void, values::Rhino_error> {
    return values::require(owns(*held), values::Rhino_error::declined).and_then([&] {
        const std::unique_ptr<Holding> owned{held.release()};
        auto& list = *owned->list;
        return list.read(now, [&] {
            const auto event = terminal(*owned, rhino_display_event_kind_dropped, replacement);
            const auto sample = owned->accepted ? std::move(*owned->accepted) : sample_of(list, writable_columns(*owned));
            const auto rows = list.rows;
            const auto retained = sample.components | std::views::transform([&](std::uint32_t column) { return list.values[column]; }) | std::ranges::to<std::vector>();
            release(*owned, now);
            const auto outcome = raise(list, event, sample);
            const auto preserved = [&](const auto& column) {
                const auto& [index, before] = column;
                const auto& current = list.values[index];
                return (!owned->authority || !owned->authority->superseded_columns.contains(index)) && current.changed == before.changed && current.external == before.external
                       && drawing::identical(current.current, before.current) && drawing::identical(current.initial, before.initial) && drawing::identical(current.requested, before.requested)
                       && drawing::identical(current.from, before.from);
            };
            const auto unchanged = [&] {
                return std::views::zip(sample.components, retained) | std::views::filter(preserved) | std::views::transform([](const auto& column) {
                    return std::get<0>(column);
                }) | std::ranges::to<std::vector>();
            };
            const auto columns = list.rows == rows ? unchanged() : std::vector<std::uint32_t>{};
            outcome ? drawing::hold(list, columns) : restore(list, columns);
            drawing::settle(list, now);
            drawing::redraw(list);
            return outcome;
        });
    });
}

auto dismiss(Hold held, drawing::Clock::time_point now) -> void {
    const std::unique_ptr<Holding> owned{held.release()};
    std::ranges::for_each(values::borrowed(owned.get()), [now](Holding& ended) {
        release(ended, now);
        drawing::settle(*ended.list, now);
        drawing::redraw(*ended.list);
    });
}

}
