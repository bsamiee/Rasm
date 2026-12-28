#include "events.hpp"

#include <boost/scope/scope_exit.hpp>
#include <dispatch/dispatch.h>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstdint>
#include <expected>
#include <flat_set>
#include <functional>
#include <iterator>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>

#include "data/outcomes/borrowed.hpp"
#include "drags.hpp"
#include "rhino/boundary.hpp"
#include "rhino/callbacks.hpp"
#include "rhino/errors.hpp"
#include "rhino/geometry.h"
#include "rhino/geometry.hpp"
#include "rhino/identities.h"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/lists.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/lists/scenes.hpp"
#include "rhino/widgets/lists/states.hpp"
#include "rhino/widgets/lists/values.hpp"
#include "rhino/widgets/styles/transitions.hpp"

using data::outcomes::borrowed;

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Lowering::Loop final {
    struct Feedback {
        Edit_sample sample;
        std::weak_ptr<Authority> capture;
        std::uint64_t version;
        Clock::time_point at;

        auto target() const -> std::shared_ptr<List> {
            const auto held = capture.lock();
            return held && held->active() && held->sample_version == version ? held->list.lock() : nullptr;
        }
    };

    std::flat_set<std::uint32_t> components;
    std::shared_ptr<Active_edit> edit;
    std::optional<std::uint32_t> part;
    std::optional<Feedback> pending{};

    auto lower() -> void {
        const auto marked = std::exchange(pending, std::nullopt);
        std::ranges::for_each(marked, [](const Feedback& feedback) static {
            const auto capture = feedback.capture.lock();
            const auto source = feedback.target();
            const auto delivery = source && magic_enum::enum_flags_test(source->rows->presence, rhino_presence_flags_follows) ? borrowed(source.get()) : std::nullopt;
            std::ranges::for_each(delivery, [&](List& held) {
                const Event event{.object = {.document = capture->document, .id = {}}, .kind = rhino_display_event_kind_moved};
                const auto outcome = raise(held, event, feedback.sample);
                const auto disposition = outcome ? std::optional{false} : outcome.error() == values::Rhino_error::declined ? std::optional{true} : std::nullopt;
                const auto settled = disposition.and_then([&](bool faulted) -> std::optional<Press> {
                    const auto& contact = feedback.sample.contact;
                    const auto current = feedback.target() && !capture->superseded_press && contact ? held.interaction.held(contact->hold) : std::nullopt;
                    const bool same = current && (held.current(contact->definition) ? *current == contact->part : held.rows->part_index(capture->editing) == current);
                    return same ? held.interaction.pressed.transform([faulted](const Press& pressed) { return Press{.part = pressed.part, .faulted = faulted, .hold = pressed.hold}; }) : std::nullopt;
                });
                std::ranges::for_each(settled, [&](const Press& pressed) { interact(held, feedback.at, [&pressed](Interaction& next) { next.pressed = pressed; }); });
                const auto shown = feedback.target();
                std::ranges::for_each(borrowed(shown.get()), [](const List& live) static { redraw(live); });
            });
        });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OUTCOMES]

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

// --- [LOWERING]

namespace {

auto edit_of(List& list) -> std::shared_ptr<Active_edit> {
    const auto opened = [&list] {
        auto edit = std::make_shared<Active_edit>();
        list.editing = edit;
        return edit;
    };
    auto shared = list.editing.lock();
    return shared ? std::move(shared) : opened();
}

}

Lowering::Lowering(const std::shared_ptr<List>& list, std::span<const std::uint32_t> components, std::optional<std::uint32_t> part)
    : loop_{std::make_shared<Loop>(Loop{.components = components | std::ranges::to<std::flat_set<std::uint32_t>>(), .edit = edit_of(*list), .part = part})},
      source_{dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_OR, 0U, 0U, dispatch_get_main_queue())} {
    auto active = *loop_->edit;
    active.parts.insert_range(part);
    active.components.insert_range(components);
    *loop_->edit = std::move(active);
    freeze(*list, components);
    const std::weak_ptr<Loop> loop = loop_;
    dispatch_source_set_event_handler(source_.get(), ^{
        values::contain([&loop] {
            const auto held = loop.lock();
            std::ranges::for_each(borrowed(held.get()), &Loop::lower);
        });
    });
    dispatch_activate(source_.get());
}

Lowering::~Lowering() { stop(); }

auto Lowering::components() const noexcept -> const std::flat_set<std::uint32_t>& { return loop_->components; }

auto Lowering::mark(Clock::time_point at, const Edit_sample& sample, const std::shared_ptr<Authority>& authority) -> void {
    std::ranges::for_each(borrowed(authority.get()), [&](const Authority& held) {
        loop_->pending = Loop::Feedback{.sample = sample, .capture = authority, .version = held.sample_version, .at = at};
        dispatch_source_merge_data(source_.get(), 1U);
    });
}

auto Lowering::stop() noexcept -> void {
    const auto stopped = std::exchange(loop_, nullptr);
    std::ranges::for_each(borrowed(stopped.get()), [](Loop& loop) {
        loop.pending.reset();
        const auto remove = [](auto& entries, std::uint32_t index) {
            const auto found = entries.find(index);
            entries.erase(found, std::ranges::next(found, 1, entries.end()));
        };
        std::ranges::for_each(loop.components, [&](std::uint32_t component) { remove(loop.edit->components, component); });
        std::ranges::for_each(loop.part, [&](std::uint32_t part) { remove(loop.edit->parts, part); });
        loop.edit.reset();
    });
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

auto time_out(const std::weak_ptr<Authority>& bound, std::uint64_t generation) -> void {
    const auto held = bound.lock();
    const auto waiting = borrowed(held.get())
                             .and_then([generation](const Authority& authority) {
                                 const bool owned = authority.revoked && !authority.finished && authority.getter_generation == generation;
                                 return owned ? authority.getter : std::nullopt;
                             })
                             .and_then([&held](CRhinoGet& getter) {
                                 const auto document = borrowed(CRhinoDoc::FromRuntimeSerialNumber(held->document));
                                 const bool current = document && document->InGet() == &getter;
                                 return current ? std::optional<CRhinoGet&>{getter} : std::nullopt;
                             });
    std::ranges::for_each(waiting, &CRhinoGet::SetImmediateTimeout);
}

auto timeout_of(const Authority& authority) {
    const auto source = authority.list.lock();
    return borrowed(source.get()).and_then([&authority](const List& list) {
        const auto found = list.captures.find(authority.contact.hold);
        const bool waiting = authority.revoked && !authority.finished && authority.getter && found != list.captures.end();
        return waiting ? std::optional{std::bind_front(time_out, found->second, authority.getter_generation)} : std::nullopt;
    });
}

auto overlaps_part(const Authority& left, const Authority& right) -> bool {
    return left.editing != 0U ? left.editing == right.editing : left.contact.part != no_part && left.contact.part == right.contact.part && left.contact.definition == right.contact.definition;
}

}

auto Authority::active() const -> bool {
    const auto source = list.lock();
    const auto owner = source ? lock_scene(source->state) : nullptr;
    return !revoked && !finished && owner && owner->lists.find(source->handle).transform([&](const std::shared_ptr<List>& current) { return current == source; }).value_or(false);
}

auto Authority::retarget(std::uint32_t part) -> void {
    const auto source = list.lock();
    contact.part = part;
    editing = source->rows->parts[part].id;
    contact.definition = source->defined;
}

auto Authority::announce() -> void {
    const auto source = !announced && active() ? list.lock() : nullptr;
    std::ranges::for_each(borrowed(source.get()), [&](List& target) {
        announced = true;
        std::ranges::for_each(older(target, contact.hold), [&](const std::shared_ptr<Authority>& prior) { prior->superseded_press |= overlaps_part(*prior, *this); });
        notify(target, Event{.object = {.document = document, .id = {}}, .kind = rhino_display_event_kind_acquired, .viewport = std::bit_cast<ON_UUID>(contact.origin.viewport), .contact = contact});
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
    const auto timeout = std::exchange(revoked, true) ? std::nullopt : timeout_of(*this);
    std::ranges::for_each(timeout, [](const auto& command) static { values::post(command); });
}

auto Unbind_getter::operator()() const noexcept -> void {
    std::ranges::for_each(
        borrowed(authority.get()), [&](Authority& held) { held.getter = held.getter.and_then([&](CRhinoGet& current) { return borrowed(&current == &getter.get() ? nullptr : &current); }); });
}

auto acquire(const std::shared_ptr<List>& list, std::optional<std::uint32_t> part, std::uint32_t document, Clock::time_point now, rhino_display_pointer origin) -> std::shared_ptr<Authority> {
    std::erase_if(list->captures, [](const auto& entry) { return entry.second.expired(); });
    const auto hold = ++list->next_hold;
    const auto id = part.transform([&](std::uint32_t index) { return list->rows->parts[index].id; }).value_or(0U);
    auto authority = std::make_shared<Authority>(Authority{
        .at = now,
        .editing = id,
        .list = list,
        .contact = {.hold = hold, .definition = list->defined, .origin = origin, .sampled = origin, .part = part.value_or(no_part), .reserved = 0U},
        .document = document
    });
    list->captures.emplace(hold, authority);
    return authority;
}

auto authority_for(const std::shared_ptr<List>& list, std::uint64_t hold) -> std::optional<std::shared_ptr<Authority>> {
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

}
