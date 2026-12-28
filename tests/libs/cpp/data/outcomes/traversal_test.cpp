#include <catch2/catch_test_macros.hpp>

#include <array>
#include <cstddef>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <sstream>
#include <string>
#include <utility>
#include <vector>

#include "data/outcomes/requirements.hpp"
#include "data/outcomes/traversal.hpp"

namespace data::outcomes {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("rows that arrive once and can only be moved pass through their steps, and the first refusal names its row and leaves the rest unread", "[outcomes]") {
    std::istringstream source{"4 2 -3 8"};
    auto scans = std::views::istream<int>(source) | std::views::transform([](int value) static { return std::make_unique<int>(value); });
    const auto checked = [](std::unique_ptr<int> scan) static { return require(*scan > 0, *scan).transform([&scan] { return std::move(scan); }); };
    const auto placed = [](int refusal, std::size_t row) static { return std::array{static_cast<int>(row), refusal}; };
    const auto kept = traverse(scans, checked, placed);
    REQUIRE_FALSE(kept.has_value());
    CHECK(kept.error() == std::array{2, -3});
    int unread{};
    source >> unread;
    CHECK(unread == 8);
    const auto summed = [&](int sum, std::unique_ptr<int> scan) { return checked(std::move(scan)).transform([sum](std::unique_ptr<int> held) { return sum + *held; }); };
    CHECK(fold(std::array{1, 2, 4} | std::views::transform([](int value) static { return std::make_unique<int>(value); }), 0, summed) == 7);
}

TEST_CASE("what a step borrows from its row ends before the next row is read", "[outcomes]") {
    std::vector<int> ended;
    const auto lent = [&ended](int& row) {
        auto release = [&ended](const int* held) { ended.push_back(*held); };
        return std::expected<std::unique_ptr<const int, decltype(release)>, int>{std::in_place, &row, release};
    };
    std::istringstream source{"1 2 3"};
    CHECK(each(std::views::istream<int>(source), lent).has_value());
    CHECK(ended == std::vector{1, 2, 3});
}

TEST_CASE("a repeated step ends in the state that gives no next one, or in its failure", "[outcomes]") {
    const auto halved = [](int value) static { return value % 2 == 0 ? std::optional{value / 2} : std::nullopt; };
    const auto checked = [&](int value) { return value == 6 ? std::expected<std::optional<int>, std::string>{std::unexpect, "six"} : halved(value); };
    CHECK(iterate(24, halved) == 3);
    CHECK(iterate(40, checked) == std::expected<int, std::string>{5});
    CHECK(iterate(24, checked) == std::expected<int, std::string>{std::unexpect, "six"});
}

TEST_CASE("a refusal is built where its condition fails alone, and parts join in the order they are given", "[outcomes]") {
    int built{};
    const auto refused = [&built] { return std::unexpected{std::string(static_cast<std::size_t>(++built), 'x')}; };
    CHECK(require(true, refused).has_value());
    CHECK(built == 0);
    CHECK(require(false, refused).error() == "x");
    const auto wide = present(std::optional{3}, std::string{"no width"});
    const auto high = present(std::optional<int>{}, std::string{"no height"});
    const auto area = [](int width, int height) static { return width * height; };
    CHECK(build_from(area, wide, wide) == 9);
    CHECK(build_from(area, high, present(std::optional<int>{}, std::string{"no depth"})) == std::expected<int, std::string>{std::unexpect, "no height"});
}

}
