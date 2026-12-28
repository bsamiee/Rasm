#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <sstream>
#include <string>
#include <utility>
#include <vector>

#include "data/outcomes/traversal.hpp"

namespace data::outcomes {

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto positive = [](int value) static { return value > 0 ? std::expected<int, int>{value} : std::unexpected{value}; };

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a traversal returns the first failure and leaves the rows after it in their source", "[outcomes]") {
    std::istringstream source{"1 2 -3 4 -5"};
    auto rows = std::views::istream<int>(source);
    const auto traversal = GENERATE(0, 1, 2);
    CAPTURE(traversal);
    const auto failed = traversal == 0   ? each(rows, [](int value) static { return positive(value).transform([](int) static {}); })
                        : traversal == 1 ? fold(rows, 0, [](int sum, int value) static { return positive(value).transform([sum](int taken) { return sum + taken; }); }).transform([](int) static {})
                                         : traverse(rows, positive).transform([](const std::vector<int>&) static {});
    int unread{};
    source >> unread;
    CHECK(failed == std::expected<void, int>{std::unexpect, -3});
    CHECK(unread == 4);
}

TEST_CASE("a fold hands its state on and a traversal keeps the order of its rows", "[outcomes]") {
    const std::vector words{std::string{"warp"}, std::string{"weft"}};
    const auto joined = fold(words, std::make_unique<std::string>(), [](std::unique_ptr<std::string> held, const std::string& word) static -> std::expected<std::unique_ptr<std::string>, int> {
        *held += word;
        return held;
    });
    REQUIRE(joined.has_value());
    CHECK(**joined == "warpweft");
    CHECK(traverse(std::vector{std::expected<int, int>{2}, std::expected<int, int>{1}}) == std::expected<std::vector<int>, int>{std::vector{2, 1}});
}

TEST_CASE("a repeated step ends in the state that gives no next one, or in its failure", "[outcomes]") {
    const auto halved = [](int value) static { return value % 2 == 0 ? std::optional{value / 2} : std::nullopt; };
    CHECK(iterate(24, halved) == 3);
    const auto checked = [&](int value) { return value == 6 ? std::expected<std::optional<int>, std::string>{std::unexpect, "six"} : halved(value); };
    CHECK(iterate(40, checked) == std::expected<int, std::string>{5});
    CHECK(iterate(24, checked) == std::expected<int, std::string>{std::unexpect, "six"});
}

}
