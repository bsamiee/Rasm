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
#include <numeric>
#include <optional>
#include <ranges>
#include <type_traits>
#include <utility>

namespace data::handles {

// --- [MODELS] --------------------------------------------------------------------------

template <std::unsigned_integral Word = std::uint32_t>
    requires requires { std::in_range<Word>(0U); }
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
    requires std::is_object_v<Value> && std::same_as<Value, std::remove_cvref_t<Value>> && std::destructible<Value> && std::is_trivially_copyable_v<Key> && std::unsigned_integral<decltype(Key::index)>
             && std::unsigned_integral<decltype(Key::generation)> && std::unsigned_integral<decltype(Key::pool)> && std::is_enum_v<Error> && requires(Key key) {
                    std::in_range<decltype(Key::index)>(0U);
                    std::in_range<decltype(Key::generation)>(0U);
                    std::in_range<decltype(Key::pool)>(0U);
                    Key{.index = key.index, .generation = key.generation, .pool = key.pool};
                    Error::mismatched;
                    Error::missing;
                    Error::out_of_range;
                }
class Slot_map {
public:
    explicit Slot_map(decltype(Key::pool) serial) noexcept(std::is_nothrow_default_constructible_v<decltype(slots_)>)
        : serial_{serial} {}

    ~Slot_map() noexcept {
        open_ = false;
        count_ = 0UZ;
    }

    Slot_map(const Slot_map&) = delete("a slot map owns its serial and all issued keys");
    auto operator=(const Slot_map&) -> Slot_map& = delete("a slot map owns its serial and all issued keys");
    Slot_map(Slot_map&&) = delete("a slot map owns its serial and all issued keys");
    auto operator=(Slot_map&&) -> Slot_map& = delete("a slot map owns its serial and all issued keys");

    auto serial() const noexcept -> decltype(Key::pool) { return serial_; }

    auto size() const noexcept -> std::size_t { return count_; }

    auto empty() const noexcept -> bool { return count_ == 0UZ; }

    template <typename... Args>
        requires std::constructible_from<Value, Args...>
    auto emplace(Args&&... args) -> std::expected<Key, Error> {
        return store([&](Slot& slot, Key) -> std::expected<void, Error> {
            slot.value.emplace(std::forward<Args>(args)...);
            return {};
        });
    }

    template <typename Make>
        requires std::is_move_constructible_v<Value> && std::is_invocable_r_v<std::expected<Value, Error>, Make, Key>
    auto add(Make&& make) -> std::expected<Key, Error> {
        return store([&make](Slot& slot, Key key) {
            return std::invoke_r<std::expected<Value, Error>>(std::forward<Make>(make), Key{key}).transform([&slot](Value&& value) noexcept(std::is_nothrow_move_constructible_v<Value>) {
                slot.value.emplace(std::move(value));
            });
        });
    }

    template <typename Make>
        requires std::is_move_constructible_v<Value> && (!std::is_invocable_r_v<std::expected<Value, Error>, Make, Key>) && std::is_invocable_r_v<std::expected<Value, Error>, Make>
    auto add(Make&& make) -> std::expected<Key, Error> {
        return add([&make](Key) { return std::invoke_r<std::expected<Value, Error>>(std::forward<Make>(make)); });
    }

    auto find(this auto& self [[clang::lifetimebound]], Key key) noexcept {
        const bool owned = key.pool == self.serial_;
        auto* const slot = owned && self.open_ && key.generation != 0U && key.index < self.slots_.size() ? &self.slots_[key.index] : nullptr;
        auto* const value = slot != nullptr && slot->generation == key.generation && slot->value.has_value() ? std::addressof(*slot->value) : nullptr;
        return value != nullptr ? std::expected<std::reference_wrapper<std::remove_reference_t<decltype(*value)>>, Error>{std::in_place, *value}
                                : std::unexpected{owned ? Error::missing : Error::mismatched};
    }

    auto take(Key key) noexcept -> std::expected<Value, Error>
        requires std::is_nothrow_move_constructible_v<Value>
    {
        return find(key).transform([this, key](Value& value) noexcept -> Value {
            slots_[key.index].generation = 0U;
            --count_;
            const boost::scope::defer_guard release{[this, key] noexcept { recycle(key); }};
            return std::move(value);
        });
    }

    auto remove(Key key) noexcept -> std::expected<void, Error> {
        return find(key).transform([this, key](const Value&) noexcept {
            slots_[key.index].generation = 0U;
            --count_;
            recycle(key);
        });
    }

    auto entries(this auto& self [[clang::lifetimebound]]) noexcept {
        return (self.count_ != 0UZ ? std::ranges::subrange{self.slots_.begin(), self.slots_.end()} : std::ranges::subrange<decltype(self.slots_.begin())>{})
               | std::views::enumerate
               | std::views::filter([](const auto& item) static noexcept {
                     const auto& [_, slot] = item;
                     return slot.live();
                 })
               | std::views::transform([serial = self.serial_](const auto& item) noexcept {
                     const auto& [index, slot] = item;
                     return std::pair<Key, decltype(*slot.value)>{Key{.index = static_cast<decltype(Key::index)>(index), .generation = slot.generation, .pool = serial}, *slot.value};
                 });
    }

private:
    struct Slot {
        std::optional<Value> value{};
        decltype(Key::generation) generation{1U};
        decltype(Key::index) next{};

        auto live() const noexcept -> bool { return generation != 0U && value.has_value(); }
    };

    template <typename Put>
    auto store(Put&& put) -> std::expected<Key, Error> {
        const auto reserved = !open_  ? std::expected<decltype(Key::index), Error>{std::unexpect, Error::out_of_range}
                              : free_ ? std::expected<decltype(Key::index), Error>{*free_}
                              : std::in_range<decltype(Key::index)>(slots_.size()) && slots_.size() < slots_.max_size()
                                  ? std::expected<decltype(Key::index), Error>{static_cast<decltype(Key::index)>(slots_.size())}
                                  : std::unexpected{Error::out_of_range};
        return reserved.and_then([&](auto position) {
            const bool append = position == slots_.size();
            Slot& slot = append ? slots_.emplace_back() : slots_[position];
            free_ = !append && slot.next != position ? std::optional{slot.next} : std::nullopt;
            const Key key{.index = position, .generation = std::exchange(slot.generation, 0U), .pool = serial_};
            auto rollback = boost::scope::make_scope_exit([this, key] noexcept { recycle(key); });
            return std::invoke(std::forward<Put>(put), slot, key).transform([&] noexcept {
                slot.generation = key.generation;
                ++count_;
                rollback.set_active(false);
                return key;
            });
        });
    }

    auto recycle(Key key) noexcept -> void {
        Slot& slot = slots_[key.index];
        slot.value.reset();
        const bool retired = key.generation == std::numeric_limits<decltype(Key::generation)>::max();
        slot.generation = retired ? decltype(Key::generation){0U} : std::saturating_add(key.generation, decltype(Key::generation){1U});
        slot.next = retired ? key.index : std::exchange(free_, key.index).value_or(key.index);
    }

    std::size_t count_{};
    std::optional<decltype(Key::index)> free_{};
    decltype(Key::pool) serial_;
    bool open_{true};
    std::deque<Slot> slots_{};
};

}
