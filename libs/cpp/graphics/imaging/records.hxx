#pragma once

#include <algorithm>
#include <array>
#include <cstddef>
#include <optional>
#include <ranges>
#include <span>

#include "data/outcomes/traversal.hxx"
#include "data/parameters/parameter.h"

namespace graphics::imaging {

// --- [TYPES] ---------------------------------------------------------------------------

template <std::size_t Limit>
class Steps {
public:
    explicit Steps(std::span<const std::byte> bytes [[clang::lifetimebound]], std::size_t count = Limit);

    auto starts() const [[clang::lifetimebound]] -> std::span<const std::size_t> { return std::span{starts_}.first(count_ + 1UZ); }

    auto operator[](std::size_t index) const -> std::span<const std::byte> { return bytes_.subspan(starts_[index], starts_[index + 1UZ] - starts_[index]); }

    auto bodies() const [[clang::lifetimebound]] {
        return std::views::indices(count_) | std::views::transform([this](std::size_t index) { return (*this)[index].subspan(sizeof(parameter_step)); });
    }

    auto bytes() const -> std::size_t { return bytes_.size(); }

private:
    std::span<const std::byte> bytes_;
    std::array<std::size_t, Limit + 1UZ> starts_{};
    std::size_t count_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Value>
auto loaded(std::span<const std::byte> bytes) -> Value {
    Value held{};
    std::ranges::copy(bytes.first(std::min(sizeof(Value), bytes.size())), std::as_writable_bytes(std::span{&held, 1UZ}).begin());
    return held;
}

template <std::size_t Limit>
Steps<Limit>::Steps(std::span<const std::byte> bytes [[clang::lifetimebound]], std::size_t count)
    : bytes_{bytes}, count_{data::outcomes::iterate(0UZ, [&](std::size_t index) {
          const auto rest = bytes.subspan(starts_[index]);
          const auto stride = loaded<parameter_step>(rest).stride;
          const auto next = [&] {
              starts_[index + 1UZ] = starts_[index] + stride;
              return index + 1UZ;
          };
          return index < std::min(count, Limit) && stride >= sizeof(parameter_step) && stride <= rest.size() ? std::optional{next()} : std::nullopt;
      })} {}

}
