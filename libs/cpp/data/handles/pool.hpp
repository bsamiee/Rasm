#pragma once

#include <boost/scope/scope_exit.hpp>

#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <type_traits>
#include <utility>
#include <vector>

namespace rasm::data {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Candidate>
concept Generational_handle = std::is_trivially_copyable_v<Candidate> && requires(Candidate handle) {
    { handle.index } -> std::same_as<std::uint32_t&>;
    { handle.generation } -> std::same_as<std::uint32_t&>;
    { handle.pool } -> std::same_as<std::uint32_t&>;
    Candidate{.index = handle.index, .generation = handle.generation, .pool = handle.pool};
};

template <typename Candidate>
concept Pool_error = std::is_enum_v<Candidate> && requires {
    { Candidate::mismatched } -> std::convertible_to<Candidate>;
    { Candidate::missing } -> std::convertible_to<Candidate>;
    { Candidate::out_of_range } -> std::convertible_to<Candidate>;
};

// --- [MODELS] --------------------------------------------------------------------------

struct Handle {
    std::uint32_t index{};
    std::uint32_t generation{};
    std::uint32_t pool{};

    constexpr auto operator==(const Handle&) const noexcept -> bool = default;
};

// --- [ERRORS] --------------------------------------------------------------------------

enum class Lookup_error : std::uint8_t {
    mismatched,
    missing,
    out_of_range,
};

// --- [SERVICES] ------------------------------------------------------------------------

template <typename Value, Generational_handle HandleType = Handle, Pool_error Error = Lookup_error>
    requires std::is_nothrow_move_constructible_v<Value>
class Pool {
public:
    explicit constexpr Pool(std::uint32_t serial) noexcept
        : serial_{serial} {}

    ~Pool() = default;
    Pool(const Pool&) = delete("a pool owns one serial and its issued handles");
    auto operator=(const Pool&) -> Pool& = delete("a pool owns one serial and its issued handles");
    Pool(Pool&&) = delete("a pool owns one serial and its issued handles");
    auto operator=(Pool&&) -> Pool& = delete("a pool owns one serial and its issued handles");

    constexpr auto serial() const noexcept -> std::uint32_t { return serial_; }

    // --- [HANDLES]

    struct Entry {
        HandleType handle;
        std::reference_wrapper<const Value> value;
    };

    template <std::invocable<HandleType> Make>
        requires std::convertible_to<std::invoke_result_t<Make, HandleType>, std::expected<Value, Error>>
    auto add(Make make) -> std::expected<HandleType, Error> {
        return reserve().and_then([this, &make](HandleType handle) -> std::expected<HandleType, Error> {
            auto rollback = boost::scope::make_scope_exit([this, slot = handle.index] noexcept { vacate(slot); });
            auto result = std::expected<Value, Error>{std::invoke(std::move(make), handle)}.transform([this, handle](Value made) noexcept {
                slots_[handle.index].value.emplace(std::move(made));
                return handle;
            });
            rollback.set_active(!result.has_value());
            return result;
        });
    }

    auto find(this auto& self [[clang::lifetimebound]], HandleType handle) noexcept {
        const bool owned = handle.pool == self.serial_;
        auto* const slot = owned && handle.index < self.slots_.size() ? &self.slots_[handle.index] : nullptr;
        auto* const value = slot != nullptr && slot->generation == handle.generation && slot->value ? std::addressof(*slot->value) : nullptr;
        return value != nullptr ? std::expected<decltype(std::ref(*value)), Error>{std::ref(*value)} : std::unexpected{owned ? Error::missing : Error::mismatched};
    }

    auto take(HandleType handle) noexcept -> std::expected<Value, Error> {
        return find(handle).transform([this, handle](Value& held) noexcept -> Value {
            Value taken = std::move(held);
            vacate(handle.index);
            return taken;
        });
    }

    auto remove(HandleType handle) noexcept -> std::expected<void, Error> {
        return take(handle).transform([](const Value&) noexcept {});
    }

    auto entries(this const Pool& self [[clang::lifetimebound]]) noexcept {
        return std::views::zip(std::views::iota(std::uint32_t{0U}), self.slots_) | std::views::filter([](const auto& numbered) static noexcept {
            const auto& [_, slot] = numbered;
            return slot.value.has_value();
        }) | std::views::transform([&self](const auto& numbered) noexcept {
            const auto& [index, slot] = numbered;
            return Entry{.handle = HandleType{.index = index, .generation = slot.generation, .pool = self.serial_}, .value = *slot.value};
        });
    }

private:
    // --- [SLOTS]

    static constexpr std::uint32_t no_slot = std::numeric_limits<std::uint32_t>::max();

    struct Slot {
        std::uint32_t generation{1U};
        std::uint32_t next{no_slot};
        std::optional<Value> value{};
    };

    static_assert((alignof(std::optional<Value>) != 4U && alignof(std::optional<Value>) != 8U) || sizeof(Slot) == sizeof(std::optional<Value>) + (2U * sizeof(std::uint32_t)));

    constexpr auto handle_at(std::uint32_t index) const noexcept -> HandleType { return {.index = index, .generation = slots_[index].generation, .pool = serial_}; }

    auto reserve() -> std::expected<HandleType, Error> {
        const auto append = [this] {
            slots_.emplace_back();
            return handle_at(static_cast<std::uint32_t>(slots_.size() - 1U));
        };
        return free_ != no_slot          ? std::expected<HandleType, Error>{handle_at(std::exchange(free_, slots_[free_].next))}
               : slots_.size() < no_slot ? std::expected<HandleType, Error>{append()}
                                         : std::expected<HandleType, Error>{std::unexpect, Error::out_of_range};
    }

    auto vacate(std::uint32_t index) noexcept -> void {
        Slot& slot = slots_[index];
        slot.generation += 1U;
        slot.value.reset();
        slot.next = slot.generation == no_slot ? no_slot : std::exchange(free_, index);
    }

    std::vector<Slot> slots_{};
    std::uint32_t serial_;
    std::uint32_t free_{no_slot};
};

}
