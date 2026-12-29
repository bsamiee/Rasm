#pragma once

#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <filesystem>
#include <memory>
#include <ranges>
#include <utility>
#include <vector>

namespace test {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto seeds_of(const std::filesystem::path& corpus) -> std::vector<std::filesystem::path> {
    auto seeds = std::filesystem::directory_iterator{corpus} | std::views::transform(&std::filesystem::directory_entry::path) | std::ranges::to<std::vector<std::filesystem::path>>();
    std::ranges::sort(seeds);
    return seeds;
}

inline auto bytes_of(const std::filesystem::path& seed) -> std::vector<std::uint8_t> {
#ifdef _WIN32
    const std::unique_ptr<std::FILE, std::constant_wrapper<std::fclose>> file{_wfopen(seed.c_str(), L"rb")};
#else
    const std::unique_ptr<std::FILE, std::constant_wrapper<std::fclose>> file{std::fopen(seed.c_str(), "rb")};
#endif
    REQUIRE(file != nullptr);
    std::vector<std::uint8_t> bytes(std::filesystem::file_size(seed));
    std::ranges::generate(bytes, [&file] {
        const auto byte = std::fgetc(file.get());
        REQUIRE(std::in_range<std::uint8_t>(byte));
        return static_cast<std::uint8_t>(byte);
    });
    return bytes;
}

}
