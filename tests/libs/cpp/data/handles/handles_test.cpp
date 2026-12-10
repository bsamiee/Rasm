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
#include "data/handles/pool.hpp"
#include "test_pool.hpp"

namespace {

using Catch::Matchers::UnorderedRangeEquals;
using rasm::data::Handle;
using rasm::test::ExpectedRefusal;
using rasm::test::Test_error;
using rasm::test::Test_pool;

// --- [TYPES] ---------------------------------------------------------------------------

using Found = std::expected<std::string, Test_error>;
using Ended = std::optional<std::expected<void, Test_error>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto issued(Test_pool<std::string>& pool, std::string value) -> Handle {
    const auto added = pool.add([&value](Handle) { return Found{std::move(value)}; });
    REQUIRE(added.has_value());
    return *added;
}

auto listed(const Test_pool<std::string>& pool) {
    return pool.entries() | std::views::transform([](const auto& entry) { return std::pair{entry.handle, entry.value.get()}; }) | std::ranges::to<std::vector>();
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("the default pool issues a generational handle and reports typed lookup failures") {
    rasm::data::Pool<int> pool{7U};
    using rasm::data::Lookup_error;
    const auto added = pool.add([](Handle) { return 17; });
    REQUIRE(added.has_value());
    const auto found = pool.find(*added);
    REQUIRE(found.has_value());
    CHECK(found->get() == 17);
    CHECK_THAT(pool.find(Handle{.index = added->index, .generation = added->generation, .pool = 8U}), ExpectedRefusal(Lookup_error::mismatched));
    CHECK_THAT(pool.take(*added), rasm::test::ExpectedValue(17));
    CHECK_THAT(pool.find(*added), ExpectedRefusal(Lookup_error::missing));
    CHECK_THAT(pool.add([](Handle) { return std::expected<int, Lookup_error>{std::unexpect, Lookup_error::out_of_range}; }), ExpectedRefusal(Lookup_error::out_of_range));
}

TEST_CASE("a foreign pool handle is mismatched before its other fields are considered") {
    Test_pool<std::string> pool{7U};
    Test_pool<std::string> foreign{8U};
    const auto live = issued(pool, "live");
    const auto other = issued(foreign, "other");
    const auto handle = GENERATE_COPY(other,
                                      Handle{.index = live.index + 1U, .generation = live.generation, .pool = other.pool},
                                      Handle{.index = std::numeric_limits<std::uint32_t>::max(), .generation = live.generation, .pool = other.pool},
                                      Handle{});
    CAPTURE(handle);
    CHECK_THAT(pool.find(handle), ExpectedRefusal(Test_error::mismatched));
    CHECK_THAT(pool.take(handle), ExpectedRefusal(Test_error::mismatched));
    CHECK_THAT(pool.remove(handle), ExpectedRefusal(Test_error::mismatched));
    CHECK_THAT(listed(pool), UnorderedRangeEquals(std::array{std::pair{live, std::string{"live"}}}));
    CHECK("other" == Found{foreign.find(other)}.value_or(""));
}

TEST_CASE("a same-pool handle outside live index or generation bounds is missing") {
    Test_pool<std::string> pool{7U};
    const auto live = issued(pool, "live");
    constexpr auto maximum = std::numeric_limits<std::uint32_t>::max();
    const auto handle = GENERATE_COPY(Handle{.index = live.index + 1U, .generation = live.generation, .pool = live.pool},
                                      Handle{.index = maximum, .generation = live.generation, .pool = live.pool},
                                      Handle{.index = live.index, .generation = 0U, .pool = live.pool},
                                      Handle{.index = live.index, .generation = live.generation + 1U, .pool = live.pool},
                                      Handle{.index = live.index, .generation = maximum - 1U, .pool = live.pool},
                                      Handle{.index = live.index, .generation = maximum, .pool = live.pool});
    CAPTURE(handle);
    CHECK_THAT(pool.find(handle), ExpectedRefusal(Test_error::missing));
    CHECK_THAT(pool.take(handle), ExpectedRefusal(Test_error::missing));
    CHECK_THAT(pool.remove(handle), ExpectedRefusal(Test_error::missing));
    CHECK_THAT(listed(pool), UnorderedRangeEquals(std::array{std::pair{live, std::string{"live"}}}));
}

TEST_CASE("an empty pool never resolves same-pool handles") {
    Test_pool<std::string> pool{7U};
    const auto handle = GENERATE(Handle{.index = 0U, .generation = 1U, .pool = 7U}, Handle{.index = std::numeric_limits<std::uint32_t>::max(), .generation = 1U, .pool = 7U});
    CAPTURE(handle);
    CHECK_THAT(pool.find(handle), ExpectedRefusal(Test_error::missing));
    CHECK_THAT(pool.take(handle), ExpectedRefusal(Test_error::missing));
    CHECK_THAT(pool.remove(handle), ExpectedRefusal(Test_error::missing));
    CHECK(std::ranges::empty(pool.entries()));
}

TEST_CASE("a refusing factory preserves its failure and leaves no live handle") {
    Test_pool<std::string> pool{7U};
    const auto kept = issued(pool, "kept");
    const auto recycled = GENERATE(0UZ, 1UZ);
    std::ranges::for_each(std::views::iota(0UZ, recycled), [&](std::size_t) { REQUIRE(pool.remove(issued(pool, "unused")).has_value()); });
    const auto refusal = GENERATE(Catch::Generators::from_range(magic_enum::enum_values<Test_error>()));
    CAPTURE(recycled, magic_enum::enum_name(refusal));
    std::optional<Handle> given;
    const auto refused = pool.add([&given, refusal](Handle handle) {
        given = handle;
        return Found{std::unexpect, refusal};
    });
    REQUIRE_FALSE(refused.has_value());
    CHECK(refusal == refused.error());
    REQUIRE(given.has_value());
    CHECK_THAT(pool.find(*given), ExpectedRefusal(Test_error::missing));
    CHECK_THAT(listed(pool), UnorderedRangeEquals(std::array{std::pair{kept, std::string{"kept"}}}));

    const auto later = issued(pool, "later");
    CHECK_THAT(pool.find(*given), ExpectedRefusal(Test_error::missing));
    CHECK_THAT(listed(pool), UnorderedRangeEquals(std::array{std::pair{kept, std::string{"kept"}}, std::pair{later, std::string{"later"}}}));
}

TEST_CASE("a throwing factory propagates the exception without publishing its value") {
    Test_pool<std::string> pool{7U};
    const auto kept = issued(pool, "kept");
    const auto recycled = GENERATE(0UZ, 1UZ);
    std::ranges::for_each(std::views::iota(0UZ, recycled), [&](std::size_t) { REQUIRE(pool.remove(issued(pool, "unused")).has_value()); });
    const auto nested = GENERATE(0, 64);
    CAPTURE(recycled, nested);
    std::vector<std::pair<Handle, std::string>> expected{std::pair{kept, std::string{"kept"}}};
    std::optional<Handle> given;
    REQUIRE_THROWS_AS(pool.add([&](Handle handle) -> Found {
        given = handle;
        expected.append_range(std::views::iota(0, nested) | std::views::transform([&pool](int index) {
                                  auto value = std::format("nested {}", index);
                                  return std::pair{issued(pool, value), std::move(value)};
                              }));
        throw std::runtime_error{"factory fault"};
    }),
                      std::runtime_error);
    REQUIRE(given.has_value());
    CHECK_THAT(pool.find(*given), ExpectedRefusal(Test_error::missing));
    CHECK_THAT(listed(pool), UnorderedRangeEquals(expected));

    const auto later = issued(pool, "later");
    CHECK_THAT(pool.find(*given), ExpectedRefusal(Test_error::missing));
    expected.push_back(std::pair{later, std::string{"later"}});
    CHECK_THAT(listed(pool), UnorderedRangeEquals(expected));
}

TEST_CASE("mutable lookup edits the stored value seen by const lookup and take") {
    Test_pool<std::string> pool{7U};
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
    Test_pool<std::unique_ptr<int>> pool{7U};
    auto owned = std::make_unique<int>(42);
    const auto* address = owned.get();
    const auto added = pool.add([value = std::move(owned)](this auto&& self, Handle) { return std::forward_like<decltype(self)>(value); });
    REQUIRE(added.has_value());

    auto taken = pool.take(*added);
    REQUIRE(taken.has_value());
    REQUIRE(*taken != nullptr);
    CHECK(taken->get() == address);
    CHECK(**taken == 42);
    CHECK_THAT(pool.take(*added), ExpectedRefusal(Test_error::missing));
    CHECK_THAT(pool.find(*added), ExpectedRefusal(Test_error::missing));
    CHECK_THAT(pool.remove(*added), ExpectedRefusal(Test_error::missing));
    CHECK(std::ranges::empty(pool.entries()));
}

TEST_CASE("an outer factory can commit after nested additions grow the pool") {
    Test_pool<std::string> pool{7U};
    const auto count = GENERATE(1, 64);
    CAPTURE(count);
    std::vector<std::pair<Handle, std::string>> expected;
    std::optional<Handle> given;
    const auto outer = pool.add([&](Handle handle) {
        given = handle;
        CHECK_THAT(pool.find(handle), ExpectedRefusal(Test_error::missing));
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
    Test_pool<std::shared_ptr<void>> pool{7U};
    const auto peer = pool.add([](Handle) { return std::shared_ptr<void>{std::make_shared<int>(17)}; });
    REQUIRE(peer.has_value());
    const auto added = pool.add([&](Handle handle) {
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
    CHECK_THAT(*found, ExpectedRefusal(Test_error::missing));
    CHECK_THAT(*removed_self, ExpectedRefusal(Test_error::missing));
    CHECK(removed_peer->has_value());
    CHECK(std::ranges::empty(pool.entries()));
}

TEST_CASE("entries list each live value under exactly its issued handle across deletion and reuse") {
    Test_pool<std::string> pool{7U};
    const auto first = issued(pool, "first");
    const auto second = issued(pool, "second");
    const auto last = issued(pool, "last");
    REQUIRE(pool.remove(first).has_value());
    CHECK_THAT(pool.find(first), ExpectedRefusal(Test_error::missing));
    const auto third = issued(pool, "third");
    REQUIRE(pool.remove(last).has_value());
    CHECK_THAT(listed(pool), UnorderedRangeEquals(std::array{std::pair{second, std::string{"second"}}, std::pair{third, std::string{"third"}}}));
    CHECK("second" == Found{pool.find(second)}.value_or(""));
    CHECK("third" == Found{pool.find(third)}.value_or(""));
    CHECK_THAT(pool.find(first), ExpectedRefusal(Test_error::missing));
    CHECK_THAT(pool.take(first), ExpectedRefusal(Test_error::missing));
    CHECK_THAT(pool.remove(first), ExpectedRefusal(Test_error::missing));
    CHECK_THAT(pool.find(last), ExpectedRefusal(Test_error::missing));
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
