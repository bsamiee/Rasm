#pragma once

#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <filesystem>
#include <memory>
#include <ranges>
#include <string>
#include <vector>

#ifdef _WIN32
#include <share.h>
#endif

namespace test {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto seeds_of(const std::filesystem::path& corpus) -> std::vector<std::filesystem::path> {
    auto seeds = std::filesystem::directory_iterator{corpus}
                 | std::views::filter([](const std::filesystem::directory_entry& entry) static { return entry.is_regular_file(); })
                 | std::views::transform(&std::filesystem::directory_entry::path)
                 | std::ranges::to<std::vector<std::filesystem::path>>();
    std::ranges::sort(seeds);
    return seeds;
}

inline auto bytes_of(const std::filesystem::path& seed) -> std::vector<std::uint8_t> {
    INFO("Seed " << (seed.u8string() | std::ranges::to<std::string>()));
    REQUIRE_FALSE(seed.empty());
    REQUIRE(seed.native().find(std::filesystem::path::value_type{}) == std::filesystem::path::string_type::npos);

    const auto length = std::filesystem::file_size(seed);
    REQUIRE(length <= std::vector<std::uint8_t>{}.max_size());
#ifdef _WIN32
    const std::unique_ptr<std::FILE, decltype(&std::fclose)> input{::_wfsopen(seed.c_str(), L"rbN", _SH_DENYNO), &std::fclose};
#else
    const std::unique_ptr<std::FILE, decltype(&std::fclose)> input{std::fopen(seed.c_str(), "rb"), &std::fclose};
#endif
    REQUIRE(input != nullptr);
    const auto next_byte = [&input](std::size_t) {
        const int byte = std::fgetc(input.get());
        REQUIRE(byte != EOF);
        return static_cast<std::uint8_t>(byte);
    };
    auto bytes = std::views::indices(static_cast<std::size_t>(length)) | std::views::transform(next_byte) | std::ranges::to<std::vector>();
    REQUIRE(std::fgetc(input.get()) == EOF);
    REQUIRE(std::ferror(input.get()) == 0);
    return bytes;
}

}
