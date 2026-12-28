#pragma once

#include <boost/scope/defer.hpp>
#include <boost/scope/scope_exit.hpp>
#include <stdckdint.h>

#include <algorithm>
#include <concepts>
#include <cstddef>
#include <deque>
#include <expected>
#include <functional>
#include <iterator>
#include <optional>
#include <ranges>
#include <type_traits>
#include <utility>
#include <vector>

#include "errors.hpp"
#include "identities.h"

namespace rhino::values {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Value, typename Key = rhino_handle>
    requires std::same_as<Value, std::decay_t<Value>> && std::destructible<Value>
class Slot_map {
    template <typename Make, typename... Args>
    static constexpr bool builds = requires {
        { std::invoke(std::declval<Make>(), std::declval<Args>()...) } -> std::same_as<Value>;
    } || (std::is_move_constructible_v<Value> && std::is_invocable_r_v<std::expected<Value, Rhino_error>, Make, Args...>);

public:
    static constexpr decltype(Key::pool) pool_count{1U};

    explicit Slot_map(decltype(Key::pool) serial) noexcept(std::is_nothrow_default_constructible_v<decltype(slots_)>)
        : serial_{serial} {}

    ~Slot_map() noexcept {
        open_ = false;
        count_ = 0UZ;
    }

    Slot_map(Slot_map&&) = delete("a slot map owns its serial and all issued keys");
    auto operator=(Slot_map&&) -> Slot_map& = delete("a slot map owns its serial and all issued keys");

    auto serial() const noexcept -> decltype(Key::pool) { return serial_; }

    auto size() const noexcept -> std::size_t { return count_; }

    auto empty() const noexcept -> bool { return count_ == 0UZ; }

    // --- [INSERTION]

    template <typename... Args>
        requires std::constructible_from<Value, Args...>
    auto emplace(Args&&... args) -> std::expected<Key, Rhino_error> {
        return add([&] { return Value(std::forward<Args>(args)...); });
    }

    template <typename Make>
        requires builds<Make, Key>
    auto add(Make&& make) -> std::expected<Key, Rhino_error> {
        const auto insert = [&] {
            const auto position = free_ ? *free_ : static_cast<decltype(Key::index)>(slots_.size());
            Slot& slot = free_ ? slots_[static_cast<std::size_t>(position)] : slots_.emplace_back(position);
            free_ = slot.next != position ? std::optional{slot.next} : std::nullopt;
            const auto generation = std::exchange(slot.generation, 0U);
            auto rollback = boost::scope::make_scope_exit([&] noexcept { recycle(slot, position, generation); });
            const Key key = key_at(position, generation);
            return slot.construct([&] -> decltype(auto) { return std::invoke(std::forward<Make>(make), Key{key}); }).transform([&] noexcept {
                slot.generation = generation;
                ++count_;
                rollback.set_active(false);
                return key;
            });
        };
        return open_ && (free_ || (std::in_range<decltype(Key::index)>(slots_.size()) && slots_.size() < slots_.max_size())) ? insert() : std::unexpected{Rhino_error::out_of_range};
    }

    template <typename Make>
        requires(!builds<Make, Key>) && builds<Make>
    auto add(Make&& make) -> std::expected<Key, Rhino_error> {
        return add([&make](Key) -> decltype(auto) { return std::invoke(std::forward<Make>(make)); });
    }

    // --- [LOOKUP]

    auto find(this auto& self [[clang::lifetimebound]], Key key) noexcept {
        return self.locate(key).transform([](auto slot) static noexcept {
            auto& value = slot.get().stored->value;
            return std::reference_wrapper<std::remove_reference_t<decltype(value)>>{value};
        });
    }

    auto copy(Key key) const noexcept(std::is_nothrow_copy_constructible_v<Value>) -> std::expected<Value, Rhino_error>
        requires std::is_copy_constructible_v<Value>
    {
        return find(key).transform([](const Value& value) static { return Value(value); });
    }

    // --- [REMOVAL]

    auto take(Key key) noexcept -> std::expected<Value, Rhino_error>
        requires(std::is_nothrow_move_constructible_v<Value> || std::is_nothrow_copy_constructible_v<Value>)
    {
        return extract(key, [](Value& value) static noexcept { return Value(std::move_if_noexcept(value)); });
    }

    template <std::invocable<Value&> Consume>
        requires std::same_as<std::invoke_result_t<Consume, Value&>, void>
    auto consume(Key key, Consume&& consume) noexcept(std::is_nothrow_invocable_v<Consume, Value&>) -> std::expected<void, Rhino_error> {
        return extract(key, std::forward<Consume>(consume));
    }

    auto remove(Key key) noexcept -> std::expected<void, Rhino_error> {
        return consume(key, [](Value&) static noexcept {});
    }

    // --- [ENUMERATION]

    auto entries(this auto& self [[clang::lifetimebound]]) noexcept {
        return self.occupied_keys()
               | std::views::transform([&self](Key key) noexcept { return std::pair<Key, decltype(self.find(key)->get())>{key, self.slots_[static_cast<std::size_t>(key.index)].stored->value}; });
    }

    auto keys() const -> std::vector<Key> {
        std::vector<Key> occupied;
        occupied.reserve(count_);
        std::ranges::copy(occupied_keys(), std::back_inserter(occupied));
        return occupied;
    }

private:
    struct Stored {
        Value value;

        explicit Stored(std::invocable auto&& make)
            : value(std::invoke(std::forward<decltype(make)>(make))) {}
    };

    struct Slot {
        decltype(Key::index) next{};
        decltype(Key::generation) generation{1U};
        std::optional<Stored> stored{};

        auto occupied() const noexcept -> bool { return generation != 0U && stored.has_value(); }

        template <std::invocable Make>
            requires std::same_as<std::invoke_result_t<Make>, Value>
        auto construct(Make&& make) -> std::expected<void, Rhino_error> {
            stored.emplace(std::forward<Make>(make));
            return {};
        }

        template <std::invocable Make>
            requires(!std::same_as<std::invoke_result_t<Make>, Value>)
        auto construct(Make&& make) -> std::expected<void, Rhino_error> {
            return std::invoke_r<std::expected<Value, Rhino_error>>(std::forward<Make>(make)).transform([this](Value&& value) { stored.emplace([&] { return Value(std::move(value)); }); });
        }
    };

    // --- [GENERATIONS]

    auto key_at(decltype(Key::index) index, decltype(Key::generation) generation) const noexcept -> Key { return {.index = index, .generation = generation, .pool = serial_}; }

    auto occupied_keys() const& [[clang::lifetimebound]] {
        return std::views::indices(empty() ? 0UZ : slots_.size()) | std::views::transform([this](std::size_t index) noexcept {
            const auto& slot = slots_[index];
            return slot.occupied() ? std::optional{key_at(static_cast<decltype(Key::index)>(index), slot.generation)} : std::nullopt;
        }) | std::views::join;
    }

    template <std::invocable<Value&> Work>
    auto extract(Key key, Work&& work) noexcept(std::is_nothrow_invocable_v<Work, Value&>) {
        return locate(key).transform([&](auto held) noexcept(std::is_nothrow_invocable_v<Work, Value&>) {
            Slot& slot = held.get();
            const auto generation = std::exchange(slot.generation, 0U);
            --count_;
            const boost::scope::defer_guard release{[&] noexcept { recycle(slot, key.index, generation); }};
            return std::invoke(std::forward<Work>(work), slot.stored->value);
        });
    }

    auto locate(this auto& self [[clang::lifetimebound]], Key key) noexcept {
        const bool owned = key.pool == self.serial_;
        auto* const slot = owned && self.open_ && key.index < self.slots_.size() ? &self.slots_[static_cast<std::size_t>(key.index)] : nullptr;
        return slot != nullptr && slot->generation == key.generation && slot->occupied() ? std::expected<decltype(std::ref(*slot)), Rhino_error>{std::in_place, *slot}
                                                                                         : std::unexpected{owned ? Rhino_error::missing : Rhino_error::mismatched};
    }

    auto recycle(Slot& slot, decltype(Key::index) position, decltype(Key::generation) generation) noexcept -> void {
        slot.stored.reset();
        const bool retired = ckd_add(&slot.generation, generation, 1U);
        slot.next = retired ? position : std::exchange(free_, position).value_or(position);
    }

    std::size_t count_{};
    std::optional<decltype(Key::index)> free_{};
    decltype(Key::pool) serial_;
    bool open_{true};
    std::deque<Slot> slots_{};
};

}
