#pragma once

#include <catch2/catch_test_macros.hpp>

#include <cstdint>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <ranges>
#include <set>
#include <vector>

namespace test {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto seeds_of(const std::filesystem::path& corpus) -> std::set<std::filesystem::path> {
    return std::filesystem::directory_iterator{corpus}
           | std::views::filter([](const std::filesystem::directory_entry& entry) static { return entry.is_regular_file(); })
           | std::views::transform([](const std::filesystem::directory_entry& entry) static { return entry.path(); })
           | std::ranges::to<std::set>();
}

inline auto bytes_of(const std::filesystem::path& seed) -> std::vector<std::uint8_t> {
    std::ifstream input{seed, std::ios::binary};
    input.exceptions(std::ios::failbit | std::ios::badbit);
    const auto size = std::filesystem::file_size(seed);
    const auto bytes = std::ranges::subrange{std::istreambuf_iterator<char>{input}, std::istreambuf_iterator<char>{}}
                       | std::views::transform([](char byte) static { return static_cast<std::uint8_t>(byte); })
                       | std::ranges::to<std::vector>();
    REQUIRE(bytes.size() == size);
    return bytes;
}

}
