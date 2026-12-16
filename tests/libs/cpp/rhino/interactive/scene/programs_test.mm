#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>

#include <cstdint>
#include <optional>
#include <span>
#include <string_view>

#include "catch2/corpus.hpp"

namespace rhino::interactive::scene {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto violation(std::span<const std::uint8_t> bytes) -> std::optional<std::string_view>;

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Text slices and postfix expressions agree with substring bounds and the expression tree", "[rhino][lists]") {
    const auto path = GENERATE(from_range(test::seeds_of(DISPLAY_LIST_CORPUS)));
    CAPTURE(path.filename().string());
    const auto bytes = test::bytes_of(path);
    const auto failure = violation(bytes);
    CAPTURE(failure);
    CHECK_FALSE(failure.has_value());
}

}
