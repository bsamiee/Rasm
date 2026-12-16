#pragma once

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <filesystem>
#include <memory>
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
    const std::unique_ptr<std::FILE, decltype([](std::FILE* opened) static noexcept { static_cast<void>(std::fclose(opened)); })> file{std::fopen(seed.c_str(), "rb")};
    std::vector<std::uint8_t> bytes(file == nullptr ? 0UZ : std::filesystem::file_size(seed));
    std::ranges::generate(bytes, [&file] { return static_cast<std::uint8_t>(std::fgetc(file.get())); });
    return bytes;
}

}
