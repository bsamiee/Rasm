#include "events.hxx"

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include <boost/scope/scope_exit.hpp>
#include <dispatch/dispatch.h>
#include <magic_enum/magic_enum_flags.hpp>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "rhino/boundary.hxx"
#include "rhino/errors.hxx"
#include "rhino/geometry.h"
#include "rhino/geometry.hxx"
#include "rhino/identities.h"
#include "rhino/registrations.hxx"
#include "rhino/threads.hxx"
#include "rhino/widgets/drawing/styles.hxx"
#include "rhino/widgets/hosts/scenes.hxx"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino/widgets/lists/display_lists.hxx"
#include "rhino/widgets/lists/rows.hxx"

#include "drags.hxx"

using data::outcomes::borrowed;

namespace rhino::widgets {

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto held_component(const List& list, std::optional<std::uint32_t> part, std::span<const std::uint32_t> columns) -> std::uint32_t {
    const auto step = part.and_then([&list](std::uint32_t index) { return index < list.rows->parts.size() ? stepped_component(list, index) : std::nullopt; });
    return step.value_or(columns.size() == 1U ? columns.front() : no_part);
}

}

auto Edit_sample::capture(const List& list, std::vector<std::uint32_t> columns, rhino_display_contact pointer) -> std::shared_ptr<const Edit_sample> {
    const auto read = [&](double Value::* member) { return columns | std::views::transform([&](std::uint32_t column) { return list.values[column].*member; }) | std::ranges::to<std::vector>(); };
    auto asked = read(&Value::requested);
    auto current = read(&Value::current);
    return std::make_shared<const Edit_sample>(std::move(columns), std::move(asked), std::move(current), pointer);
}

auto Edit_sample::apply(List& list) const noexcept -> void {
    std::ranges::for_each(std::views::zip(components, requested, values), [&](const auto& cell) {
        const auto [column, request, value] = cell;
        track(list, column, value, request);
    });
}

// --- [OUTCOMES]

auto result_of(const std::expected<void, values::Rhino_error>& outcome) noexcept -> CRhinoCommand::result {
    return outcome ? CRhinoCommand::success : outcome.error() == values::Rhino_error::declined ? CRhinoCommand::cancel : CRhinoCommand::failure;
}

// --- [DELIVERY]

namespace {

auto encode(const List& list, const Event& event, std::optional<const Edit_sample&> sample, std::span<double> resolved = {}) -> rhino_display_event {
    const auto contact = borrowed(event.contact ? &*event.contact : sample ? &sample->contact : nullptr);
    const std::span<const std::uint32_t> columns = sample ? std::span{sample->components} : std::span<const std::uint32_t>{};
    const auto viewport = !ON_UuidIsNil(event.viewport) || !contact ? std::bit_cast<rhino_uuid>(event.viewport) : contact->sampled.viewport;
    return {
        .values = sample ? sample->values.data() : nullptr,
        .replacement = event.replacement ? &*event.replacement : nullptr,
        .xform = std::bit_cast<rhino_xform>(event.xform),
        .point = std::bit_cast<rhino_point>(event.point),
        .object = event.object,
        .component = event.component,
        .edit = event.edit,
        .kind = event.kind,
        .held = event.held
                    ? *event.held
                    : held_component(list, contact.transform([](const rhino_display_contact& pointer) static { return pointer.part; }).or_else([&] { return list.interaction.held(); }), columns),
        .parts = columns.data(),
        .part_count = columns.size(),
        .viewport = viewport,
        .grip_replacement = event.grip_replacement ? &*event.grip_replacement : nullptr,
        .definition = event.definition.value_or(contact ? contact->definition : list.defined),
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
    auto event = Event::in(rhino_display_event_kind_scrub, viewport, part, ON_3dPoint{initial, delta * axis, std::fabs(ON_WedgeProduct(delta, axis))});
    event.contact = contact;
    return list.registration.ask(encode(list, event, {}, std::span{&value, 1UZ})).and_then([&value] { return values::valid(value); });
}

// --- [LOWERING]

auto Lowering::Feedback::deliver() const -> void {
    const auto target = [this] { return capture->sample_version == version ? capture->target() : nullptr; };
    const auto source = target();
    const auto delivery = borrowed(source && magic_enum::enum_flags_test(source->rows->presence, rhino_presence_flags_follows) ? source.get() : nullptr);
    std::ranges::for_each(delivery, [&](List& held) {
        auto observed = sample->contact;
        observed.definition = held.defined;
        observed.part = capture->part(held).value_or(no_part);
        const Event event{.object = {.document = capture->document, .id = {}}, .kind = rhino_display_event_kind_moved, .contact = observed};
        const auto outcome = raise(held, event, *sample);
        const auto disposition = outcome ? std::optional{false} : outcome.error() == values::Rhino_error::declined ? std::optional{true} : std::nullopt;
        const auto pressed = disposition && target() && !capture->superseded_press ? held.interaction.held(capture->contact.hold) : std::nullopt;
        const auto settled = pressed.and_then([&](std::uint32_t part) -> std::optional<Press> {
            return capture->part(held) == part ? std::optional{Press{.part = part, .faulted = *disposition, .hold = held.interaction.pressed->hold}} : std::nullopt;
        });
        std::ranges::for_each(settled, [&](const Press& press) { interact(held, at, [&press](Interaction& next) { next.pressed = press; }); });
        const auto shown = target();
        std::ranges::for_each(borrowed(shown.get()), [](const List& live) static { redraw(live); });
    });
}

Lowering::Lowering(List& list, std::span<const std::uint32_t> components, std::optional<std::uint32_t> part)
    : components_{components},
      part_{part.transform([&](std::uint32_t index) { return list.rows->parts[index].id; })},
      edit_{values::shared_while_held(list.editing, [] static { return std::make_shared<Active_edit>(); })},
      pending_{std::make_shared<std::optional<Feedback>>()},
      source_{dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_OR, 0U, 0U, dispatch_get_main_queue())} {
    auto active = *edit_;
    active.parts.insert_range(part_);
    active.components.insert_range(components);
    *edit_ = std::move(active);
    freeze(list, components);
    const auto pending = pending_;
    dispatch_source_set_event_handler(source_.get(), ^{
        values::contain([pending] { std::ranges::for_each(std::exchange(*pending, std::nullopt), &Feedback::deliver); });
    });
    dispatch_activate(source_.get());
}

Lowering::~Lowering() { stop(); }

auto Lowering::mark(Clock::time_point at, const std::shared_ptr<const Edit_sample>& sample, const std::shared_ptr<Authority>& authority) -> void {
    *pending_ = Feedback{.sample = sample, .capture = authority, .version = authority->sample_version, .at = at};
    dispatch_source_merge_data(source_.get(), 1U);
}

auto Lowering::stop() noexcept -> void {
    const auto stopped = std::exchange(edit_, {});
    std::ranges::for_each(borrowed(stopped.get()), [this](Active_edit& edit) {
        std::ranges::for_each(components_, [&](std::uint32_t component) { edit.components.erase(edit.components.find(component)); });
        std::ranges::for_each(part_, [&](std::uint64_t part) { edit.parts.erase(edit.parts.find(part)); });
    });
    *pending_ = std::nullopt;
    source_.reset();
}

// --- [CAPTURES]

namespace {

auto older(const List& list, std::uint64_t hold) {
    return std::ranges::subrange(list.captures.begin(), list.captures.lower_bound(hold))
           | std::views::values
           | std::views::transform(&std::weak_ptr<Authority>::lock)
           | std::views::filter([](const std::shared_ptr<Authority>& prior) { return prior != nullptr; });
}

auto timeout_getter(const Authority& authority) -> void {
    const auto source = authority.revoked && !authority.finished && authority.getter ? authority.list.lock() : nullptr;
    const auto bound = borrowed(source.get()).and_then([&](const List& list) { return data::outcomes::find(list.captures, authority.contact.hold); });
    std::ranges::for_each(bound, [generation = authority.getter_generation](const std::weak_ptr<Authority>& capture) {
        values::post([capture, generation] {
            const auto held = capture.lock();
            const auto waiting = held && held->getter_generation == generation ? held->getter : std::nullopt;
            const auto* const document = waiting ? CRhinoDoc::FromRuntimeSerialNumber(held->document) : nullptr;
            const auto current = waiting.and_then([document](CRhinoGet& getter) { return borrowed(document && document->InGet() == &getter ? &getter : nullptr); });
            std::ranges::for_each(current, &CRhinoGet::SetImmediateTimeout);
        });
    });
}

auto overlaps_part(const Authority& left, const Authority& right) -> bool {
    return left.editing != 0U ? left.editing == right.editing : left.contact.part != no_part && left.contact.part == right.contact.part && left.contact.definition == right.contact.definition;
}

}

auto Authority::target() const -> std::shared_ptr<List> {
    const bool current = !revoked && !finished && (!primary || (!primary->revoked && !primary->finished));
    const auto source = current ? list.lock() : nullptr;
    const auto owner = source ? lock_scene(source->state) : nullptr;
    return owner && owner->lists.find(source->handle).transform([&](const std::shared_ptr<List>& found) { return found == source; }).value_or(false) ? source : nullptr;
}

auto Authority::part(const List& source) const -> std::optional<std::uint32_t> {
    return contact.part == no_part ? std::nullopt : source.current(contact.definition) ? std::optional{contact.part} : source.rows->part_index(editing);
}

auto Authority::canceled(const List& source) const -> void { notify(source, Event{.object = {.document = document, .id = {}}, .kind = rhino_display_event_kind_canceled, .contact = contact}); }

auto Authority::retarget(std::uint32_t part) -> void {
    const auto source = list.lock();
    contact.part = part;
    editing = source->rows->parts[part].id;
    contact.definition = source->defined;
}

auto Authority::announce() -> void {
    const auto source = announced ? nullptr : target();
    std::ranges::for_each(borrowed(source.get()), [&](List& held) {
        announced = true;
        std::ranges::for_each(older(held, contact.hold), [&](const std::shared_ptr<Authority>& prior) { prior->superseded_press |= overlaps_part(*prior, *this); });
        notify(held, Event{.object = {.document = document, .id = {}}, .kind = rhino_display_event_kind_acquired, .viewport = std::bit_cast<ON_UUID>(contact.origin.viewport), .contact = contact});
    });
}

auto Authority::claim(std::span<const std::uint32_t> columns) -> void {
    const auto source = list.lock();
    const auto supersede = [&] {
        claimed.assign_range(columns | std::views::filter([&](std::uint32_t column) { return !is_locked(*source->rows, column); }));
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
    const auto revoked_now = borrowed(std::exchange(revoked, true) ? nullptr : this);
    std::ranges::for_each(revoked_now, timeout_getter);
}

auto Unbind_getter::operator()() const noexcept -> void {
    const auto bound = borrowed(authority && authority->getter_generation == generation ? authority.get() : nullptr);
    std::ranges::for_each(bound, [](Authority& held) static { held.getter.reset(); });
}

auto acquire(const std::shared_ptr<List>& list, std::optional<std::uint32_t> part, std::uint32_t document, Clock::time_point now, rhino_display_pointer origin) -> std::shared_ptr<Authority> {
    std::erase_if(list->captures, [](const auto& entry) { return entry.second.expired(); });
    const auto hold = ++list->next_hold;
    const auto id = part.transform([&](std::uint32_t index) { return list->rows->parts[index].id; }).value_or(0U);
    auto authority = std::make_shared<Authority>(Authority{.at = now, .editing = id, .list = list, .contact = contact_of(list->defined, part, origin, hold), .document = document});
    list->captures.emplace(hold, authority);
    return authority;
}

auto authority_for(const List& list, std::uint64_t hold) -> std::optional<std::shared_ptr<Authority>> {
    const auto owned = data::outcomes::find(list.captures, hold).transform(&std::weak_ptr<Authority>::lock).value_or(nullptr);
    return owned && owned->active() ? std::optional{owned} : std::nullopt;
}

auto bind_getter(const std::shared_ptr<Authority>& authority, CRhinoGet& getter) -> boost::scope::scope_exit<Unbind_getter> {
    const auto bound = borrowed(authority && !authority->finished ? authority.get() : nullptr);
    std::ranges::for_each(bound, [&](Authority& held) {
        held.getter = getter;
        ++held.getter_generation;
        timeout_getter(held);
    });
    return boost::scope::scope_exit{Unbind_getter{.authority = authority, .generation = authority ? authority->getter_generation : 0U}};
}

}
