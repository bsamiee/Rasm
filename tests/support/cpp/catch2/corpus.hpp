#pragma once

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <filesystem>
#include <memory>
#include <ranges>
#include <set>
#include <system_error>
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
    const std::unique_ptr<std::FILE, decltype([](std::FILE* held) static { std::fclose(held); })> file{std::fopen(seed.c_str(), "rb")};
    std::error_code unsized;
    const auto size = std::filesystem::file_size(seed, unsized);
    std::vector<std::uint8_t> bytes(file && !unsized ? size : 0U);
    std::ranges::generate(bytes, [stream = file.get()] { return std::feof(stream) != 0 || std::ferror(stream) != 0 ? std::uint8_t{} : static_cast<std::uint8_t>(std::fgetc(stream)); });
    return bytes;
}

}
