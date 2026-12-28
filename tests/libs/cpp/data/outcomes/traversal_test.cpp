#include <catch2/catch_test_macros.hpp>

#include <array>
#include <expected>
#include <optional>
#include <ranges>
#include <sstream>
#include <string>
#include <vector>

#include "data/outcomes/traversal.hpp"

namespace data::outcomes {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a traversal ends with the state of its last step, or at the first failure with the rows after it unread", "[outcomes]") {
    constexpr auto positive = [](int value) static { return value > 0 ? std::expected<int, int>{value} : std::unexpected{value}; };
    const auto summed = [&](int sum, int value) { return positive(value).transform([sum](int taken) { return sum + taken; }); };
    std::istringstream source{"1 2 -3 4 -5"};
    auto rows = std::views::istream<int>(source);
    CHECK(fold(rows, 0, summed) == std::expected<int, int>{std::unexpect, -3});
    int unread{};
    source >> unread;
    CHECK(unread == 4);
    CHECK(fold(std::array{1, 2, 4}, 0, summed) == 7);
    CHECK(traverse(std::array{2, 1}, positive) == std::expected<std::vector<int>, int>{std::vector{2, 1}});
}

TEST_CASE("a repeated step ends in the state that gives no next one, or in its failure", "[outcomes]") {
    const auto halved = [](int value) static { return value % 2 == 0 ? std::optional{value / 2} : std::nullopt; };
    const auto checked = [&](int value) { return value == 6 ? std::expected<std::optional<int>, std::string>{std::unexpect, "six"} : halved(value); };
    CHECK(iterate(24, halved) == 3);
    CHECK(iterate(40, checked) == std::expected<int, std::string>{5});
    CHECK(iterate(24, checked) == std::expected<int, std::string>{std::unexpect, "six"});
}

}
