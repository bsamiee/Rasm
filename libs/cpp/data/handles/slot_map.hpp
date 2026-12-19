#pragma once

#include <boost/scope/defer.hpp>
#include <boost/scope/scope_exit.hpp>
#include <stdckdint.h>

#include <compare>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <type_traits>
#include <utility>

namespace data::handles {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Word>
concept Handle_word = std::unsigned_integral<Word> && requires { std::in_range<Word>(0U); };

// --- [MODELS] --------------------------------------------------------------------------

template <Handle_word Word = std::uint32_t>
struct Handle {
    Word index{};
    Word generation{};
    Word pool{};

    constexpr auto operator<=>(const Handle&) const noexcept -> std::strong_ordering = default;
};

// --- [ERRORS] --------------------------------------------------------------------------

enum class Slot_error : std::uint8_t { mismatched, missing, out_of_range };

// --- [SERVICES] ------------------------------------------------------------------------

template <typename Value, typename Key = Handle<>, typename Error = Slot_error>
    requires std::same_as<Value, std::decay_t<Value>> && std::destructible<Value> && std::is_trivially_copy_constructible_v<Key> && Handle_word<decltype(Key::index)>
             && Handle_word<decltype(Key::generation)> && Handle_word<decltype(Key::pool)> && std::is_enum_v<Error> && requires(Key key) {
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
        return store([&make](Slot& slot, const Key& key) {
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
        auto* const slot = owned && self.open_ && key.index < self.slots_.size() ? &self.slots_[key.index] : nullptr;
        auto* const value = slot != nullptr && slot->generation == key.generation ? slot->get() : nullptr;
        return value != nullptr ? std::expected<std::reference_wrapper<std::remove_reference_t<decltype(*value)>>, Error>{std::in_place, *value}
                                : std::unexpected{owned ? Error::missing : Error::mismatched};
    }

    auto take(Key key) noexcept -> std::expected<Value, Error>
        requires std::is_nothrow_move_constructible_v<Value>
    {
        return extract<Value>(key);
    }

    auto remove(Key key) noexcept -> std::expected<void, Error> { return extract<void>(key); }

    auto entries(this auto& self [[clang::lifetimebound]]) noexcept {
        return std::views::indices(self.empty() ? 0UZ : self.slots_.size())
               | std::views::filter([&self](auto index) noexcept { return self.slots_[index].get() != nullptr; })
               | std::views::transform([&self](auto index) noexcept {
                     auto& slot = self.slots_[index];
                     return std::pair<Key, decltype(*slot.get())>{Key{.index = static_cast<decltype(Key::index)>(index), .generation = slot.generation, .pool = self.serial_}, *slot.get()};
                 });
    }

private:
    struct Slot {
        decltype(Key::index) next{};
        decltype(Key::generation) generation{1U};
        std::optional<Value> value{};

        auto get(this auto& self [[clang::lifetimebound]]) noexcept { return self.generation != 0U && self.value ? std::addressof(*self.value) : nullptr; }
    };

    template <typename Put>
    auto store(Put&& put) -> std::expected<Key, Error> {
        const auto insert = [&] {
            const auto position = free_ ? *free_ : static_cast<decltype(Key::index)>(slots_.size());
            Slot& slot = free_ ? slots_[position] : slots_.emplace_back(position);
            free_ = slot.next != position ? std::optional{slot.next} : std::nullopt;
            const Key key{.index = position, .generation = std::exchange(slot.generation, 0U), .pool = serial_};
            auto rollback = boost::scope::make_scope_exit([this, key] noexcept { recycle(key); });
            return std::invoke(std::forward<Put>(put), slot, key).transform([&] noexcept {
                slot.generation = key.generation;
                ++count_;
                rollback.set_active(false);
                return key;
            });
        };
        return open_ && (free_ || (std::in_range<decltype(Key::index)>(slots_.size()) && slots_.size() < slots_.max_size())) ? insert() : std::unexpected{Error::out_of_range};
    }

    template <typename Result>
    auto extract(Key key) noexcept -> std::expected<Result, Error> {
        return find(key).transform([this, key](Value& value) noexcept -> Result {
            slots_[key.index].generation = 0U;
            --count_;
            const boost::scope::defer_guard release{[this, key] noexcept { recycle(key); }};
            return static_cast<Result>(std::move(value));
        });
    }

    auto recycle(Key key) noexcept -> void {
        Slot& slot = slots_[key.index];
        slot.value.reset();
        const bool retired = ckd_add(&slot.generation, key.generation, 1U);
        slot.next = retired ? key.index : std::exchange(free_, key.index).value_or(key.index);
    }

    std::size_t count_{};
    std::optional<decltype(Key::index)> free_{};
    decltype(Key::pool) serial_;
    bool open_{true};
    std::deque<Slot> slots_{};
};

}
