#pragma once

#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <filesystem>
#include <memory>
#include <ranges>
#include <set>
#include <utility>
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
    const std::unique_ptr<std::FILE, decltype([](std::FILE* held) static noexcept { std::fclose(held); })> input{std::fopen(seed.c_str(), "rb")};
    REQUIRE(input != nullptr);
    std::vector<std::uint8_t> bytes(std::filesystem::file_size(seed));
    std::ranges::generate(bytes, [&input] { return static_cast<std::uint8_t>(std::fgetc(input.get())); });
    REQUIRE(std::cmp_equal(std::ftell(input.get()), bytes.size()));
    REQUIRE(std::fgetc(input.get()) == EOF);
    return bytes;
}

}
