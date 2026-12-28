#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <span>
#include <utility>

#include "rhino/arguments.hpp"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "rhino/geometry.h"
#include "testing/string_makers.hpp"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A status this library does not know counts as a failure, whatever its low bits name", "[rhino][status]") {
    const auto raw = GENERATE(std::to_underlying(rhino_status_failed) + 1U, 1U << 8U, (1U << 8U) | std::to_underlying(rhino_status_missing), std::numeric_limits<std::uint32_t>::max());
    CAPTURE(raw);
    CHECK(rhino::values::outcome_of(std::bit_cast<rhino_status>(raw)) == std::unexpected{rhino::values::Rhino_error::failed});
}

TEST_CASE("A lent array is read only from an aligned address and within a signed byte distance, and an empty one needs no address", "[rhino][decoding]") {
    const std::array<rhino_point, 2> storage{};
    const auto* const misaligned = std::bit_cast<const rhino_point*>(std::bit_cast<std::uintptr_t>(storage.data()) + 1U);
    constexpr auto most = static_cast<std::size_t>(std::numeric_limits<std::ptrdiff_t>::max()) / sizeof(rhino_point);
    const std::unexpected invalid{rhino::values::Rhino_error::invalid};
    const auto [first, count, expected] = GENERATE_COPY(table<const rhino_point*, std::size_t, std::expected<std::size_t, rhino::values::Rhino_error>>(
        {{nullptr, 0UZ, 0UZ},
            {misaligned, 0UZ, 0UZ},
            {storage.data(), 2UZ, 2UZ},
            {nullptr, 1UZ, invalid},
            {misaligned, 1UZ, invalid},
            {storage.data(), most + 1UZ, std::unexpected{rhino::values::Rhino_error::out_of_range}}}));
    CAPTURE(first == nullptr, count);
    CHECK(rhino::values::elements_of(first, count).transform([](std::span<const rhino_point> items) static { return items.size(); }) == expected);
}
