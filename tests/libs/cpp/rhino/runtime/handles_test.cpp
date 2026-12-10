#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <filesystem>
#include <format>
#include <fstream>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <set>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

#include "catch2/matchers.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/status.hpp"

namespace {

using Catch::Matchers::UnorderedRangeEquals;
using rasm::rhino::Pool;
using rasm::rhino::Refusal;
using rasm::test::ExpectedRefusal;

// --- [TYPES] ---------------------------------------------------------------------------

using Found = std::expected<std::string, Refusal>;
using Ended = std::optional<std::expected<void, Refusal>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto issued(Pool<std::string>& pool, std::string value) -> rasm_rhino_handle {
    const auto added = pool.add([&value](rasm_rhino_handle) { return Found{std::move(value)}; });
    REQUIRE(added.has_value());
    return *added;
}

auto listed(const Pool<std::string>& pool) {
    return pool.entries() | std::views::transform([](const auto& entry) { return std::pair{entry.handle, entry.value.get()}; }) | std::ranges::to<std::vector>();
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a foreign pool handle is mismatched before its other fields are considered") {
    Pool<std::string> pool{7U};
    Pool<std::string> foreign{8U};
    const auto live = issued(pool, "live");
    const auto other = issued(foreign, "other");
    const auto handle = GENERATE_COPY(other,
                                      rasm_rhino_handle{.index = live.index + 1U, .generation = live.generation, .pool = other.pool},
                                      rasm_rhino_handle{.index = std::numeric_limits<std::uint32_t>::max(), .generation = live.generation, .pool = other.pool},
                                      rasm_rhino_handle{});
    CAPTURE(handle);
    CHECK_THAT(pool.find(handle), ExpectedRefusal(Refusal::mismatched));
    CHECK_THAT(pool.take(handle), ExpectedRefusal(Refusal::mismatched));
    CHECK_THAT(pool.remove(handle), ExpectedRefusal(Refusal::mismatched));
    CHECK_THAT(listed(pool), UnorderedRangeEquals(std::array{std::pair{live, std::string{"live"}}}));
    CHECK("other" == Found{foreign.find(other)}.value_or(""));
}

TEST_CASE("a same-pool handle outside live index or generation bounds is missing") {
    Pool<std::string> pool{7U};
    const auto live = issued(pool, "live");
    constexpr auto maximum = std::numeric_limits<std::uint32_t>::max();
    const auto handle = GENERATE_COPY(rasm_rhino_handle{.index = live.index + 1U, .generation = live.generation, .pool = live.pool},
                                      rasm_rhino_handle{.index = maximum, .generation = live.generation, .pool = live.pool},
                                      rasm_rhino_handle{.index = live.index, .generation = 0U, .pool = live.pool},
                                      rasm_rhino_handle{.index = live.index, .generation = live.generation + 1U, .pool = live.pool},
                                      rasm_rhino_handle{.index = live.index, .generation = maximum - 1U, .pool = live.pool},
                                      rasm_rhino_handle{.index = live.index, .generation = maximum, .pool = live.pool});
    CAPTURE(handle);
    CHECK_THAT(pool.find(handle), ExpectedRefusal(Refusal::missing));
    CHECK_THAT(pool.take(handle), ExpectedRefusal(Refusal::missing));
    CHECK_THAT(pool.remove(handle), ExpectedRefusal(Refusal::missing));
    CHECK_THAT(listed(pool), UnorderedRangeEquals(std::array{std::pair{live, std::string{"live"}}}));
}

TEST_CASE("an empty pool never resolves same-pool handles") {
    Pool<std::string> pool{7U};
    const auto handle = GENERATE(rasm_rhino_handle{.index = 0U, .generation = 1U, .pool = 7U}, rasm_rhino_handle{.index = std::numeric_limits<std::uint32_t>::max(), .generation = 1U, .pool = 7U});
    CAPTURE(handle);
    CHECK_THAT(pool.find(handle), ExpectedRefusal(Refusal::missing));
    CHECK_THAT(pool.take(handle), ExpectedRefusal(Refusal::missing));
    CHECK_THAT(pool.remove(handle), ExpectedRefusal(Refusal::missing));
    CHECK(std::ranges::empty(pool.entries()));
}

TEST_CASE("a refusing factory preserves its failure and leaves no live handle") {
    Pool<std::string> pool{7U};
    const auto kept = issued(pool, "kept");
    const auto recycled = GENERATE(0UZ, 1UZ);
    std::ranges::for_each(std::views::iota(0UZ, recycled), [&](std::size_t) { REQUIRE(pool.remove(issued(pool, "unused")).has_value()); });
    const auto refusal = GENERATE(Catch::Generators::from_range(magic_enum::enum_values<Refusal>()));
    CAPTURE(recycled, magic_enum::enum_name(refusal));
    std::optional<rasm_rhino_handle> given;
    const auto refused = pool.add([&given, refusal](rasm_rhino_handle handle) {
        given = handle;
        return Found{std::unexpect, refusal};
    });
    REQUIRE_FALSE(refused.has_value());
    CHECK(refusal == refused.error());
    REQUIRE(given.has_value());
    CHECK_THAT(pool.find(*given), ExpectedRefusal(Refusal::missing));
    CHECK_THAT(listed(pool), UnorderedRangeEquals(std::array{std::pair{kept, std::string{"kept"}}}));

    const auto later = issued(pool, "later");
    CHECK_THAT(pool.find(*given), ExpectedRefusal(Refusal::missing));
    CHECK_THAT(listed(pool), UnorderedRangeEquals(std::array{std::pair{kept, std::string{"kept"}}, std::pair{later, std::string{"later"}}}));
}

TEST_CASE("a throwing factory propagates the exception without publishing its value") {
    Pool<std::string> pool{7U};
    const auto kept = issued(pool, "kept");
    const auto recycled = GENERATE(0UZ, 1UZ);
    std::ranges::for_each(std::views::iota(0UZ, recycled), [&](std::size_t) { REQUIRE(pool.remove(issued(pool, "unused")).has_value()); });
    const auto nested = GENERATE(0, 64);
    CAPTURE(recycled, nested);
    std::vector<std::pair<rasm_rhino_handle, std::string>> expected{std::pair{kept, std::string{"kept"}}};
    std::optional<rasm_rhino_handle> given;
    REQUIRE_THROWS_AS(pool.add([&](rasm_rhino_handle handle) -> Found {
        given = handle;
        expected.append_range(std::views::iota(0, nested) | std::views::transform([&pool](int index) {
                                  auto value = std::format("nested {}", index);
                                  return std::pair{issued(pool, value), std::move(value)};
                              }));
        throw std::runtime_error{"factory fault"};
    }),
                      std::runtime_error);
    REQUIRE(given.has_value());
    CHECK_THAT(pool.find(*given), ExpectedRefusal(Refusal::missing));
    CHECK_THAT(listed(pool), UnorderedRangeEquals(expected));

    const auto later = issued(pool, "later");
    CHECK_THAT(pool.find(*given), ExpectedRefusal(Refusal::missing));
    expected.push_back(std::pair{later, std::string{"later"}});
    CHECK_THAT(listed(pool), UnorderedRangeEquals(expected));
}

TEST_CASE("mutable lookup edits the stored value seen by const lookup and take") {
    Pool<std::string> pool{7U};
    const auto handle = issued(pool, "initial");
    auto found = pool.find(handle);
    REQUIRE(found.has_value());
    CHECK(found->get() == "initial");
    found->get() = "updated";

    const auto read = std::as_const(pool).find(handle);
    CHECK("updated" == Found{read}.value_or(""));
    CHECK("updated" == pool.take(handle).value_or(""));
}

TEST_CASE("take transfers a move-only value exactly once") {
    Pool<std::unique_ptr<int>> pool{7U};
    auto owned = std::make_unique<int>(42);
    const auto* address = owned.get();
    const auto added = pool.add([value = std::move(owned)](rasm_rhino_handle) mutable { return std::move(value); });
    REQUIRE(added.has_value());

    auto taken = pool.take(*added);
    REQUIRE(taken.has_value());
    REQUIRE(*taken != nullptr);
    CHECK(taken->get() == address);
    CHECK(**taken == 42);
    CHECK_THAT(pool.take(*added), ExpectedRefusal(Refusal::missing));
    CHECK_THAT(pool.find(*added), ExpectedRefusal(Refusal::missing));
    CHECK_THAT(pool.remove(*added), ExpectedRefusal(Refusal::missing));
    CHECK(std::ranges::empty(pool.entries()));
}

TEST_CASE("an outer factory can commit after nested additions grow the pool") {
    Pool<std::string> pool{7U};
    const auto count = GENERATE(1, 64);
    CAPTURE(count);
    std::vector<std::pair<rasm_rhino_handle, std::string>> expected;
    std::optional<rasm_rhino_handle> given;
    const auto outer = pool.add([&](rasm_rhino_handle handle) {
        given = handle;
        CHECK_THAT(pool.find(handle), ExpectedRefusal(Refusal::missing));
        expected.append_range(std::views::iota(0, count) | std::views::transform([&pool](int index) {
                                  auto value = std::format("nested {}", index);
                                  return std::pair{issued(pool, value), std::move(value)};
                              }));
        return Found{"outer"};
    });
    REQUIRE(outer.has_value());
    REQUIRE(given.has_value());
    CHECK(*outer == *given);
    expected.push_back(std::pair{*given, std::string{"outer"}});
    CHECK_THAT(listed(pool), UnorderedRangeEquals(expected));
    for (const auto& [handle, value] : expected) {
        CAPTURE(handle);
        CHECK(value == Found{pool.find(handle)}.value_or(""));
    }
}

TEST_CASE("a removed value can reenter the pool during destruction without resolving itself") {
    Ended found;
    Ended removed_self;
    Ended removed_peer;
    bool armed = false;
    Pool<std::shared_ptr<void>> pool{7U};
    const auto peer = pool.add([](rasm_rhino_handle) { return std::shared_ptr<void>{std::make_shared<int>(17)}; });
    REQUIRE(peer.has_value());
    const auto added = pool.add([&](rasm_rhino_handle handle) {
        return std::shared_ptr<void>{nullptr, [&, handle](std::nullptr_t) noexcept {
                                         if (armed) {
                                             found = pool.find(handle).transform([](const auto&) {});
                                             removed_self = pool.remove(handle);
                                             removed_peer = pool.remove(*peer);
                                         }
                                     }};
    });
    REQUIRE(added.has_value());
    armed = true;
    const auto removed = pool.remove(*added);
    armed = false;
    REQUIRE(removed.has_value());
    REQUIRE(found.has_value());
    REQUIRE(removed_self.has_value());
    REQUIRE(removed_peer.has_value());
    CHECK_THAT(*found, ExpectedRefusal(Refusal::missing));
    CHECK_THAT(*removed_self, ExpectedRefusal(Refusal::missing));
    CHECK(removed_peer->has_value());
    CHECK(std::ranges::empty(pool.entries()));
}

TEST_CASE("entries list each live value under exactly its issued handle across deletion and reuse") {
    Pool<std::string> pool{7U};
    const auto first = issued(pool, "first");
    const auto second = issued(pool, "second");
    const auto last = issued(pool, "last");
    REQUIRE(pool.remove(first).has_value());
    CHECK_THAT(pool.find(first), ExpectedRefusal(Refusal::missing));
    const auto third = issued(pool, "third");
    REQUIRE(pool.remove(last).has_value());
    CHECK_THAT(listed(pool), UnorderedRangeEquals(std::array{std::pair{second, std::string{"second"}}, std::pair{third, std::string{"third"}}}));
    CHECK("second" == Found{pool.find(second)}.value_or(""));
    CHECK("third" == Found{pool.find(third)}.value_or(""));
    CHECK_THAT(pool.find(first), ExpectedRefusal(Refusal::missing));
    CHECK_THAT(pool.take(first), ExpectedRefusal(Refusal::missing));
    CHECK_THAT(pool.remove(first), ExpectedRefusal(Refusal::missing));
    CHECK_THAT(pool.find(last), ExpectedRefusal(Refusal::missing));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t* data, std::size_t size);

TEST_CASE("the handle model replays each checked-in command sequence", "[replay]") {
    const auto files = std::filesystem::directory_iterator{RASM_HANDLES_SEED_CORPUS} | std::views::transform([](const auto& entry) { return entry.path(); }) | std::ranges::to<std::set>();
    REQUIRE_FALSE(files.empty());
    const auto path = GENERATE_COPY(Catch::Generators::from_range(files));
    CAPTURE(path.string());
    REQUIRE(std::filesystem::is_regular_file(path));
    std::ifstream stream{path, std::ios::binary};
    REQUIRE(stream.is_open());
    const auto size = std::filesystem::file_size(path);
    REQUIRE(size > 0U);
    REQUIRE(std::in_range<std::streamsize>(size));
    std::vector<std::uint8_t> bytes(static_cast<std::size_t>(size));
    stream.read(reinterpret_cast<char*>(bytes.data()), static_cast<std::streamsize>(size));
    REQUIRE(stream.good());
    REQUIRE(stream.gcount() == static_cast<std::streamsize>(size));
    REQUIRE(stream.peek() == std::char_traits<char>::eof());
    CHECK(LLVMFuzzerTestOneInput(bytes.data(), bytes.size()) == 0);
}
