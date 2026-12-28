#include "captures.hpp"

#include <boost/scope/scope_exit.hpp>

#include <algorithm>
#include <bit>
#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>

#include "data/outcomes/borrowed.hpp"
#include "events.hpp"
#include "rhino/callbacks.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/evaluations.hpp"
#include "rhino/widgets/lists/lists.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/lists/scenes.hpp"
#include "rhino/widgets/styles/transitions.hpp"

using data::outcomes::borrowed;

namespace rhino::widgets {

// --- [OPERATIONS] ----------------------------------------------------------------------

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
        .list = list,
        .contact = {.hold = hold, .definition = list->defined, .origin = origin, .sampled = origin, .part = part.value_or(no_part), .reserved = 0U},
        .document = document,
        .editing = id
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
