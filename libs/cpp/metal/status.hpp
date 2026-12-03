#pragma once

#include <unistd.h>

#include <algorithm>
#include <array>
#include <charconv>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <expected>
#include <iterator>
#include <limits>
#include <memory>
#include <ranges>
#include <source_location>
#include <string_view>
#include <type_traits>
#include <utility>

#include "metal/bridge.h"

namespace rasm::metal {

// --- [ERRORS] --------------------------------------------------------------------------

enum class Refusal : std::uint8_t {
    Declined = RasmMetalStatusDeclined,
    Missing = RasmMetalStatusMissing,
    Invalid = RasmMetalStatusInvalid,
    Unsupported = RasmMetalStatusUnsupported,
    OutOfMemory = RasmMetalStatusOutOfMemory,
    Cancelled = RasmMetalStatusCancelled,
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto require(bool condition, Refusal refusal) noexcept -> std::expected<void, Refusal> { return condition ? std::expected<void, Refusal>{} : std::unexpected{refusal}; }

constexpr auto status_of(const std::expected<void, Refusal>& result) noexcept -> RasmMetalStatus { return result ? RasmMetalStatusDone : static_cast<RasmMetalStatus>(result.error()); }

template <typename Owned, typename Out>
    requires std::assignable_from<Out&, Owned*>
auto status_of(std::expected<std::unique_ptr<Owned>, Refusal> result, Out& out) noexcept -> RasmMetalStatus {
    return status_of(std::move(result).transform([&out](std::unique_ptr<Owned> owned) noexcept { out = owned.release(); }));
}

template <typename Value>
    requires std::is_trivially_copyable_v<Value>
auto status_of(const std::expected<Value, Refusal>& result, Value& out) noexcept -> RasmMetalStatus {
    return status_of(result.transform([&out](const Value& value) noexcept { out = value; }));
}

[[noreturn, gnu::cold]] inline auto verbose_abort(std::string_view message, const std::source_location site = std::source_location::current()) noexcept -> void {
    std::array<char, std::numeric_limits<std::uint_least32_t>::digits10 + 1> digits{};
    const std::to_chars_result number = std::to_chars(std::to_address(digits.begin()), std::to_address(digits.end()), site.line());
    const std::array<std::string_view, 6> parts{site.file_name(), ":", std::string_view{std::to_address(digits.begin()), number.ptr}, ": rasm-metal: ", message, "\n"};
    std::array<char, 1024> line{};
    const auto copied = std::ranges::copy(parts | std::views::join | std::views::take(line.size()), line.begin());
    ::write(STDERR_FILENO, line.data(), static_cast<std::size_t>(std::ranges::distance(line.begin(), copied.out)));
    std::abort();
}

[[noreturn, gnu::cold]] inline auto unreachable_enumerator(const std::source_location site = std::source_location::current()) noexcept -> void {
    verbose_abort("enumeration value past its cases", site);
}

}
