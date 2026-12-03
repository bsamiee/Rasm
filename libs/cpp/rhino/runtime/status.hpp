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
#include <tuple>
#include <type_traits>
#include <utility>

#include "rhino/runtime/runtime.h"

namespace rasm::rhino {

// --- [ERRORS] --------------------------------------------------------------------------

enum class Refusal : std::uint8_t {
    Declined = RasmRhinoStatusDeclined,
    Missing = RasmRhinoStatusMissing,
    Invalid = RasmRhinoStatusInvalid,
    OutOfRange = RasmRhinoStatusOutOfRange,
    Mismatched = RasmRhinoStatusMismatched,
    Unsupported = RasmRhinoStatusUnsupported,
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto status_of(const std::expected<void, Refusal>& result) noexcept -> RasmRhinoStatus { return result ? RasmRhinoStatusDone : static_cast<RasmRhinoStatus>(result.error()); }

constexpr auto outcome_of(RasmRhinoStatus status) noexcept -> std::expected<void, Refusal> {
    return status == RasmRhinoStatusDone ? std::expected<void, Refusal>{} : std::unexpected{static_cast<Refusal>(status)};
}

template <typename Value>
    requires std::is_trivially_copyable_v<Value>
auto status_of(const std::expected<Value, Refusal>& result, Value& out) noexcept -> RasmRhinoStatus {
    return status_of(result.transform([&out](const Value& value) noexcept { out = value; }));
}

template <typename Owned, typename Out>
    requires std::assignable_from<Out&, Owned*>
auto status_of(std::expected<std::unique_ptr<Owned>, Refusal> result, Out& out) noexcept -> RasmRhinoStatus {
    return status_of(std::move(result).transform([&out](std::unique_ptr<Owned> owned) noexcept { out = owned.release(); }));
}

[[noreturn, gnu::cold]] inline auto verbose_abort(std::string_view message, const std::source_location site = std::source_location::current()) noexcept -> void {
    std::array<char, std::numeric_limits<std::uint_least32_t>::digits10 + 1> digits{};
    const std::to_chars_result number = std::to_chars(std::to_address(digits.begin()), std::to_address(digits.end()), site.line());
    const std::array<std::string_view, 6> parts{site.file_name(), ":", std::string_view{std::to_address(digits.begin()), number.ptr}, ": rasm-rhino: ", message, "\n"};
    std::array<char, 1024> line{};
    const auto copied = std::ranges::copy(parts | std::views::join | std::views::take(line.size()), line.begin());
    std::ignore = ::write(STDERR_FILENO, line.data(), static_cast<std::size_t>(std::ranges::distance(line.begin(), copied.out)));
    std::abort();
}

[[noreturn, gnu::cold]] inline auto unreachable_enumerator(const std::source_location site = std::source_location::current()) noexcept -> void {
    verbose_abort("enumeration value past its cases", site);
}

}
