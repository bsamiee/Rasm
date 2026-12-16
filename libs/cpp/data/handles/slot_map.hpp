#pragma once

#include <boost/scope/defer.hpp>
#include <boost/scope/scope_exit.hpp>

#include <compare>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <type_traits>
#include <utility>

namespace data::handles {

// --- [MODELS] --------------------------------------------------------------------------

template <std::unsigned_integral Word = std::uint32_t>
    requires (!std::same_as<Word, bool>)
struct Handle {
    Word index{};
    Word generation{};
    Word pool{};

    constexpr auto operator<=>(const Handle&) const noexcept = default;
};

// --- [ERRORS] --------------------------------------------------------------------------

enum class Slot_error : std::uint8_t { mismatched, missing, out_of_range };

// --- [SERVICES] ------------------------------------------------------------------------

template <typename Value, typename Key = Handle<>, typename Error = Slot_error>
    requires std::is_nothrow_move_constructible_v<Value> && std::is_trivially_copyable_v<Key> && std::unsigned_integral<decltype(Key::index)> && std::unsigned_integral<decltype(Key::generation)> &&
             std::unsigned_integral<decltype(Key::pool)> && std::is_enum_v<Error> && requires(Key key) {
                 Key{.index = key.index, .generation = key.generation, .pool = key.pool};
                 Error::mismatched;
                 Error::missing;
                 Error::out_of_range;
             }
class Slot_map {
public:
    explicit constexpr Slot_map(decltype(Key::pool) serial) noexcept(std::is_nothrow_default_constructible_v<decltype(slots_)>)
        : serial_{serial} {}

    constexpr ~Slot_map() { next_.reset(); }
    Slot_map(const Slot_map&) = delete("a slot map owns its serial and all issued keys");
    auto operator=(const Slot_map&) -> Slot_map& = delete("a slot map owns its serial and all issued keys");
    Slot_map(Slot_map&&) = delete("a slot map owns its serial and all issued keys");
    auto operator=(Slot_map&&) -> Slot_map& = delete("a slot map owns its serial and all issued keys");

    constexpr auto serial() const noexcept -> decltype(Key::pool) { return serial_; }

    template <typename Make>
        requires std::is_invocable_r_v<std::expected<Value, Error>, Make, Key>
    auto add(Make&& make) -> std::expected<Key, Error> {
        const auto index = next_ && *next_ < std::numeric_limits<decltype(Key::index)>::max() && *next_ < slots_.max_size()
                               ? std::expected<decltype(Key::index), Error>{*next_}
                               : std::unexpected{Error::out_of_range};
        return index.and_then([&](auto position) {
            const bool append = position == slots_.size();
            Slot& slot = append ? slots_.emplace_back() : slots_[position];
            next_ = append ? static_cast<decltype(Key::index)>(position + 1U) : slot.next;
            const Key key{.index = position, .generation = std::exchange(slot.generation, 0U), .pool = serial_};
            auto rollback = boost::scope::make_scope_exit([this, key] noexcept { recycle(key); });
            const auto stored = std::invoke_r<std::expected<Value, Error>>(std::forward<Make>(make), Key{key}).transform([&slot](Value&& value) noexcept { slot.value.emplace(std::move(value)); });
            return stored.transform([&] noexcept {
                slot.generation = key.generation;
                rollback.set_active(false);
                return key;
            });
        });
    }

    auto find(this auto& self [[clang::lifetimebound]], Key key) noexcept {
        const bool owned = key.pool == self.serial_;
        auto* const slot = owned && self.next_ && key.index < self.slots_.size() ? &self.slots_[key.index] : nullptr;
        auto* const value = slot != nullptr && slot->generation == key.generation && slot->live() ? std::addressof(*slot->value) : nullptr;
        return value != nullptr ? std::expected<std::reference_wrapper<std::remove_reference_t<decltype(*value)>>, Error>{std::in_place, *value}
                                : std::unexpected{owned ? Error::missing : Error::mismatched};
    }

    auto take(Key key) noexcept -> std::expected<Value, Error> {
        return find(key).transform([this, key](Value& value) noexcept -> Value {
            slots_[key.index].generation = 0U;
            const boost::scope::defer_guard release{[this, key] noexcept { recycle(key); }};
            return std::move(value);
        });
    }

    auto remove(Key key) noexcept -> std::expected<void, Error> {
        return take(key).transform([](const Value&) static noexcept {});
    }

    auto entries(this const Slot_map& self [[clang::lifetimebound]]) noexcept {
        return std::views::indices(self.next_ ? self.slots_.size() : 0UZ)
               | std::views::filter([&self](std::size_t index) noexcept { return self.slots_[index].live(); })
               | std::views::transform([&self](std::size_t index) noexcept {
                     const auto& slot = self.slots_[index];
                     return std::pair<Key, const Value&>{Key{.index = static_cast<decltype(Key::index)>(index), .generation = slot.generation, .pool = self.serial_}, *slot.value};
                 });
    }

private:
    struct Slot {
        decltype(Key::generation) generation{1U};
        decltype(Key::index) next{};
        std::optional<Value> value{};

        auto live() const noexcept -> bool { return generation != 0U && value.has_value(); }
    };

    auto recycle(Key key) noexcept -> void {
        Slot& slot = slots_[key.index];
        slot.value.reset();
        slot.generation = static_cast<decltype(Key::generation)>(key.generation + 1U);
        slot.next = slot.generation == std::numeric_limits<decltype(Key::generation)>::max() ? key.index : std::exchange(*next_, key.index);
    }

    decltype(Key::pool) serial_;
    std::optional<decltype(Key::index)> next_{0U};
    std::deque<Slot> slots_{};
};

}
