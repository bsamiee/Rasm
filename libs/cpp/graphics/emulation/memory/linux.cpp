#include <unistd.h>

#include <algorithm>
#include <array>
#include <charconv>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <limits>
#include <memory>
#include <numeric>
#include <span>
#include <string_view>
#include <system_error>
#include <utility>

#include "bytes.hxx"

namespace graphics::emulation {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto available_memory() -> std::uint64_t {
    constexpr std::string_view field{"MemAvailable:"};
    const std::unique_ptr<std::FILE, std::constant_wrapper<std::fclose>> file{std::fopen("/proc/meminfo", "re")};
    std::array<char, BUFSIZ> bytes{};
    const auto count = file != nullptr ? ::read(::fileno(file.get()), bytes.data(), bytes.size()) : 0;
    const std::string_view text{std::span{bytes}.first(static_cast<std::size_t>(std::max<std::ptrdiff_t>(count, 0)))};
    const auto digits = text.substr(std::min(text.find_first_not_of(" \t", std::saturating_add(text.find(field), field.size())), text.size()));
    std::uint64_t kibibytes{};
    return std::from_chars(std::to_address(digits.begin()), std::to_address(digits.end()), kibibytes).ec == std::errc{} ? kibibytes << 10U : std::numeric_limits<std::uint64_t>::max();
}

}
