#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <span>
#include <utility>
#include <variant>
#include <vector>

#include "catch2/string_makers.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A future status cannot alias success or a known refusal through narrowing", "[rhino][status]") {
    const auto low = GENERATE(rhino_status_done, rhino_status_declined);
    const auto bit = GENERATE(range(static_cast<std::uint32_t>(std::bit_width(std::to_underlying(rhino_status_failed))), std::uint32_t{std::numeric_limits<std::uint32_t>::digits}));
    CAPTURE(low, bit);
    const auto unknown = std::bit_cast<rhino_status>(std::to_underlying(low) | (std::uint32_t{1} << bit));
    CHECK(rhino::values::outcome_of(unknown) == std::unexpected{rhino::values::Rhino_error::failed});
}

TEST_CASE("A borrowed array must fit in a signed byte distance before a span can be formed", "[rhino][decoding]") {
    const auto first = GENERATE(as<std::variant<std::uint16_t, rhino_point, rhino_xform>>{}, std::uint16_t{}, rhino_point{}, rhino_xform{});
    const auto limit = first.visit([](const auto& item) { return static_cast<std::size_t>(std::numeric_limits<std::ptrdiff_t>::max()) / sizeof(item); });
    const auto count = GENERATE_COPY(limit + 1UZ, std::numeric_limits<std::size_t>::max());
    CAPTURE(first.index(), count);
    first.visit([&](const auto& item) { CHECK(rhino::values::elements_of(&item, count) == std::unexpected{rhino::values::Rhino_error::out_of_range}); });
}

TEST_CASE("An absent or misaligned array denotes an empty batch only at zero length", "[rhino][decoding]") {
    const std::array<rhino_point, 2> storage{};
    const auto* const misaligned = std::bit_cast<const rhino_point*>(std::bit_cast<std::uintptr_t>(storage.data()) + 1U);
    const std::unexpected refused{rhino::values::Rhino_error::invalid};
    const auto [first, count, expected] = GENERATE_COPY(table<const rhino_point*, std::size_t, std::expected<std::size_t, rhino::values::Rhino_error>>(
        {{nullptr, 0UZ, 0UZ}, {misaligned, 0UZ, 0UZ}, {nullptr, 1UZ, refused}, {misaligned, 1UZ, refused}}));
    CAPTURE(first == nullptr, count);
    CHECK(rhino::values::elements_of(first, count).transform([](std::span<const rhino_point> items) static { return items.size(); }) == expected);
}

TEST_CASE("A refused element stops ordered decoding before any later side effect can run", "[rhino][decoding]") {
    const auto stop = GENERATE(0, 1, 5);
    std::vector<int> seen;
    const auto decoded = rhino::values::traverse(std::views::indices(stop + 2), [&](int index) -> std::expected<int, rhino::values::Rhino_error> {
        seen.push_back(index);
        return index < stop ? std::expected<int, rhino::values::Rhino_error>{index} : std::unexpected{index == stop ? rhino::values::Rhino_error::missing : rhino::values::Rhino_error::invalid};
    });
    CHECK(decoded == std::unexpected{rhino::values::Rhino_error::missing});
    CHECK_THAT(seen, Catch::Matchers::RangeEquals(std::views::indices(stop + 1)));
}
