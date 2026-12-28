#pragma once

#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <cstdint>
#include <filesystem>
#include <fstream>
#include <ios>
#include <iterator>
#include <ranges>
#include <vector>

namespace test {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto seeds_of(const std::filesystem::path& corpus) -> std::vector<std::filesystem::path> {
    auto seeds = std::filesystem::directory_iterator{corpus} | std::views::transform(&std::filesystem::directory_entry::path) | std::ranges::to<std::vector<std::filesystem::path>>();
    std::ranges::sort(seeds);
    return seeds;
}

inline auto bytes_of(const std::filesystem::path& seed) -> std::vector<std::uint8_t> {
    std::ifstream file{seed, std::ios::binary};
    REQUIRE(file.is_open());
    return {std::istreambuf_iterator<char>{file}, {}};
}

}
