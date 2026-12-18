#pragma once

#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <cerrno>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <filesystem>
#include <limits>
#include <memory>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#if defined(_WIN32)
#include <io.h>
#include <share.h>
#include <sys/types.h>
#else
#include <fcntl.h>
#include <unistd.h>
#endif
#include <sys/stat.h>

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

    const auto open = [&seed] {
#if defined(_WIN32)
        return ::_wfsopen(seed.c_str(), L"rbN", _SH_DENYNO);
#else
        const auto descriptor = ::open(seed.c_str(), O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOCTTY);
        REQUIRE(descriptor >= 0);
        auto* stream = ::fdopen(descriptor, "rb");
        if (stream == nullptr) {
            static_cast<void>(::close(descriptor));
        }
        return stream;
#endif
    };
    const std::unique_ptr<std::FILE, decltype([](std::FILE* stream) static noexcept { static_cast<void>(std::fclose(stream)); })> input{open()};
    REQUIRE(input != nullptr);

#if defined(_WIN32)
    const auto descriptor = ::_fileno(input.get());
#else
    const auto descriptor = ::fileno(input.get());
#endif
    const auto status_of = [descriptor] {
#if defined(_WIN32)
        struct __stat64 status{};
        REQUIRE(::_fstat64(descriptor, &status) == 0);
#else
        struct stat status{};
        REQUIRE(::fstat(descriptor, &status) == 0);
#endif
        return status;
    };
    const auto status = status_of();
#if defined(_WIN32)
    REQUIRE((status.st_mode & _S_IFMT) == _S_IFREG);
#else
    REQUIRE(S_ISREG(status.st_mode));
#endif

    const auto length = status.st_size;
    REQUIRE(length >= 0);
    REQUIRE(std::cmp_less_equal(length, std::vector<std::uint8_t>{}.max_size()));

    const auto read = [descriptor](std::span<std::uint8_t> destination) {
#if defined(_WIN32)
        const auto count = std::min(destination.size(), static_cast<std::size_t>(std::numeric_limits<int>::max()));
        return ::_read(descriptor, destination.data(), static_cast<unsigned int>(count));
#else
        return ::read(descriptor, destination.data(), destination.size());
#endif
    };
    auto bytes = std::vector<std::uint8_t>(static_cast<std::size_t>(length));
    auto pending = std::span{bytes};
    while (!pending.empty()) {
        const auto count = read(pending);
        if (count == -1 && errno == EINTR) {
            continue;
        }
        REQUIRE(count > 0);
        pending = pending.subspan(static_cast<std::size_t>(count));
    }
    std::array<std::uint8_t, 1> extra{};
    REQUIRE(read(extra) == 0);
    REQUIRE(status_of().st_size == length);
    return bytes;
}

}
