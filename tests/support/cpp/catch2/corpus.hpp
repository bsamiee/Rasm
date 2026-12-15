#pragma once

#include <bit>
#include <cstdint>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <ranges>
#include <set>
#include <vector>

namespace rasm::test {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto seeds_of(const std::filesystem::path& corpus) -> std::set<std::filesystem::path> {
    return std::filesystem::directory_iterator{corpus}
           | std::views::filter([](const std::filesystem::directory_entry& entry) static { return entry.is_regular_file(); })
           | std::views::transform([](const std::filesystem::directory_entry& entry) static { return entry.path(); })
           | std::ranges::to<std::set>();
}

inline auto bytes_of(const std::filesystem::path& seed) -> std::vector<std::uint8_t> {
    return std::ranges::subrange{std::istreambuf_iterator<char>{std::ifstream{seed, std::ios::binary}.rdbuf()}, std::istreambuf_iterator<char>{}}
           | std::views::transform([](const char byte) static { return std::bit_cast<std::uint8_t>(byte); })
           | std::ranges::to<std::vector>();
}

}
