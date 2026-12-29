#include <array>
#include <charconv>
#include <cstdint>
#include <cstdio>
#include <limits>
#include <memory>
#include <optional>
#include <string_view>
#include <system_error>
#include <utility>

#include "bytes.hxx"
#include "data/outcomes/traversal.hxx"

namespace graphics::emulation {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto available_memory() -> std::uint64_t {
    const std::unique_ptr<std::FILE, std::constant_wrapper<std::fclose>> file{std::fopen("/proc/meminfo", "re")};
    std::array<char, BUFSIZ> line{};
    constexpr std::string_view field{"MemAvailable:"};
    const auto row = data::outcomes::iterate(std::string_view{""}, [&](std::string_view current) -> std::optional<std::string_view> {
        return !current.starts_with(field) && file && std::fgets(line.data(), BUFSIZ, file.get()) != nullptr ? std::optional{std::string_view{line.data()}} : std::nullopt;
    });
    const auto start = row.starts_with(field) ? row.find_first_not_of(" \t", field.size()) : std::string_view::npos;
    const auto digits = row.substr(start == std::string_view::npos ? row.size() : start);
    std::uint64_t kibibytes{};
    return std::from_chars(std::to_address(digits.begin()), std::to_address(digits.end()), kibibytes).ec == std::errc{} ? kibibytes << 10U : std::numeric_limits<std::uint64_t>::max();
}

}
