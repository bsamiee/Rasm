#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <expected>
#include <filesystem>
#include <format>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <set>
#include <stdexcept>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "catch2/matchers.hpp"
#include "data/handles/errors.hpp"
#include "data/handles/pool.hpp"
#include "test_pool.hpp"

namespace {

using Catch::Matchers::UnorderedRangeEquals;
using data::handles::Handle;
using data::handles::Handles_error;
using data::handles::Pool;
using rasm::test::expected_refusal;
using rasm::test::expected_value;
using rasm::test::Test_error;

// --- [MODELS] --------------------------------------------------------------------------

struct Entry_snapshot {
    Handle handle{};
    std::string value{};

    auto operator==(const Entry_snapshot&) const -> bool = default;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto issued(Pool<std::string, Handle, Test_error>& pool, std::string value) -> Handle {
    const auto added = pool.add([&value](Handle) { return std::expected<std::string, Test_error>{std::move(value)}; });
    REQUIRE(added.has_value());
    return *added;
}

auto issue_nested(Pool<std::string, Handle, Test_error>& pool, int count) -> std::vector<Entry_snapshot> {
    std::vector<Entry_snapshot> entries;
    entries.reserve(static_cast<std::size_t>(count));
    std::ranges::for_each(std::views::iota(0, count), [&](int index) {
        auto value = std::format("nested {}", index);
        const auto handle = issued(pool, value);
        entries.emplace_back(handle, std::move(value));
    });
    return entries;
}

auto listed(const Pool<std::string, Handle, Test_error>& pool) -> std::vector<Entry_snapshot> {
    return pool.entries() | std::views::transform([](const auto& entry) static { return Entry_snapshot{.handle = entry.handle, .value = entry.value.get()}; }) | std::ranges::to<std::vector>();
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("the default pool issues a generational handle and reports typed lookup failures") {
    Pool<int> pool{7U};
    using data::handles::Handles_error;
    const auto added = pool.add([](Handle) { return 17; });
    REQUIRE(added.has_value());
    const auto found = pool.find(*added);
    REQUIRE(found.has_value());
    CHECK(found->get() == 17);
    CHECK_THAT(pool.find(Handle{.index = added->index, .generation = added->generation, .pool = 8U}), expected_refusal(Handles_error::mismatched));
    CHECK_THAT(pool.take(*added), expected_value(17));
    CHECK_THAT(pool.find(*added), expected_refusal(Handles_error::missing));
    CHECK_THAT(pool.add([](Handle) { return std::expected<int, Handles_error>{std::unexpect, Handles_error::out_of_range}; }), expected_refusal(Handles_error::out_of_range));
}

TEST_CASE("a foreign pool handle is mismatched before its other fields are considered") {
    Pool<std::string, Handle, Test_error> pool{7U};
    Pool<std::string, Handle, Test_error> foreign{8U};
    const auto live = issued(pool, "live");
    const auto other = issued(foreign, "other");
    const auto handle = GENERATE_COPY(other,
        Handle{.index = live.index + 1U, .generation = live.generation, .pool = other.pool},
        Handle{.index = std::numeric_limits<std::uint32_t>::max(), .generation = live.generation, .pool = other.pool},
        Handle{});
    CAPTURE(handle);
    CHECK_THAT(pool.find(handle), expected_refusal(Test_error::mismatched));
    CHECK_THAT(pool.take(handle), expected_refusal(Test_error::mismatched));
    CHECK_THAT(pool.remove(handle), expected_refusal(Test_error::mismatched));
    CHECK_THAT(listed(pool), UnorderedRangeEquals(std::array{Entry_snapshot{.handle = live, .value = "live"}}));
    CHECK("other" == std::expected<std::string, Test_error>{foreign.find(other)}.value_or(""));
}

TEST_CASE("a same-pool handle outside live index or generation bounds is missing") {
    Pool<std::string, Handle, Test_error> pool{7U};
    const auto live = issued(pool, "live");
    constexpr auto maximum = std::numeric_limits<std::uint32_t>::max();
    const auto handle = GENERATE_COPY(Handle{.index = live.index + 1U, .generation = live.generation, .pool = live.pool},
        Handle{.index = maximum, .generation = live.generation, .pool = live.pool},
        Handle{.index = live.index, .generation = 0U, .pool = live.pool},
        Handle{.index = live.index, .generation = live.generation + 1U, .pool = live.pool},
        Handle{.index = live.index, .generation = maximum - 1U, .pool = live.pool},
        Handle{.index = live.index, .generation = maximum, .pool = live.pool});
    CAPTURE(handle);
    CHECK_THAT(pool.find(handle), expected_refusal(Test_error::missing));
    CHECK_THAT(pool.take(handle), expected_refusal(Test_error::missing));
    CHECK_THAT(pool.remove(handle), expected_refusal(Test_error::missing));
    CHECK_THAT(listed(pool), UnorderedRangeEquals(std::array{Entry_snapshot{.handle = live, .value = "live"}}));
}

TEST_CASE("an empty pool never resolves same-pool handles") {
    Pool<std::string, Handle, Test_error> pool{7U};
    const auto handle = GENERATE(Handle{.index = 0U, .generation = 1U, .pool = 7U}, Handle{.index = std::numeric_limits<std::uint32_t>::max(), .generation = 1U, .pool = 7U});
    CAPTURE(handle);
    CHECK_THAT(pool.find(handle), expected_refusal(Test_error::missing));
    CHECK_THAT(pool.take(handle), expected_refusal(Test_error::missing));
    CHECK_THAT(pool.remove(handle), expected_refusal(Test_error::missing));
    CHECK(std::ranges::empty(pool.entries()));
}

TEST_CASE("a refusing factory preserves its failure and leaves no live handle") {
    Pool<std::string, Handle, Test_error> pool{7U};
    const auto kept = issued(pool, "kept");
    const auto recycled = GENERATE(0UZ, 1UZ);
    std::ranges::for_each(std::views::iota(0UZ, recycled), [&](std::size_t) { REQUIRE(pool.remove(issued(pool, "unused")).has_value()); });
    const auto refusal = GENERATE(Catch::Generators::from_range(magic_enum::enum_values<Test_error>()));
    CAPTURE(recycled, magic_enum::enum_name(refusal));
    std::optional<Handle> given;
    const auto refused = pool.add([&given, refusal](Handle handle) {
        given = handle;
        return std::expected<std::string, Test_error>{std::unexpect, refusal};
    });
    REQUIRE_FALSE(refused.has_value());
    CHECK(refusal == refused.error());
    REQUIRE(given.has_value());
    const Handle given_handle = given.value_or(Handle{});
    CHECK_THAT(pool.find(given_handle), expected_refusal(Test_error::missing));
    CHECK_THAT(listed(pool), UnorderedRangeEquals(std::array{Entry_snapshot{.handle = kept, .value = "kept"}}));

    const auto later = issued(pool, "later");
    CHECK_THAT(pool.find(given_handle), expected_refusal(Test_error::missing));
    CHECK_THAT(listed(pool), UnorderedRangeEquals(std::array{Entry_snapshot{.handle = kept, .value = "kept"}, Entry_snapshot{.handle = later, .value = "later"}}));
}

TEST_CASE("a throwing factory propagates the exception without publishing its value") {
    Pool<std::string, Handle, Test_error> pool{7U};
    const auto kept = issued(pool, "kept");
    const auto recycled = GENERATE(0UZ, 1UZ);
    std::ranges::for_each(std::views::iota(0UZ, recycled), [&](std::size_t) { REQUIRE(pool.remove(issued(pool, "unused")).has_value()); });
    const auto nested = GENERATE(0, 64);
    CAPTURE(recycled, nested);
    std::vector<Entry_snapshot> expected{Entry_snapshot{.handle = kept, .value = "kept"}};
    std::optional<Handle> given;
    const auto throwing_factory = [&](Handle handle) -> std::expected<std::string, Test_error> {
        given = handle;
        expected.append_range(issue_nested(pool, nested));
        return std::expected<std::string, Test_error>{std::string{std::string_view{}.substr(1UZ)}};
    };
    std::expected<Handle, Test_error> outcome{std::unexpect, Test_error::declined};
    REQUIRE_THROWS_AS(outcome = pool.add(throwing_factory), std::out_of_range);
    CHECK_THAT(outcome, expected_refusal(Test_error::declined));
    REQUIRE(given.has_value());
    const Handle given_handle = given.value_or(Handle{});
    CHECK_THAT(pool.find(given_handle), expected_refusal(Test_error::missing));
    CHECK_THAT(listed(pool), UnorderedRangeEquals(expected));

    const auto later = issued(pool, "later");
    CHECK_THAT(pool.find(given_handle), expected_refusal(Test_error::missing));
    expected.emplace_back(later, "later");
    CHECK_THAT(listed(pool), UnorderedRangeEquals(expected));
}

TEST_CASE("mutable lookup edits the stored value seen by const lookup and take") {
    Pool<std::string, Handle, Test_error> pool{7U};
    const auto handle = issued(pool, "initial");
    auto found = pool.find(handle);
    REQUIRE(found.has_value());
    CHECK(found->get() == "initial");
    found->get() = "updated";

    const auto read = std::as_const(pool).find(handle);
    CHECK("updated" == std::expected<std::string, Test_error>{read}.value_or(""));
    CHECK("updated" == pool.take(handle).value_or(""));
}

TEST_CASE("take transfers a move-only value exactly once") {
    Pool<std::unique_ptr<int>, Handle, Test_error> pool{7U};
    auto owned = std::make_unique<int>(42);
    const auto* address = owned.get();
    const auto added = pool.add([value = std::move(owned)](this auto&& self, Handle) { return std::forward_like<decltype(self)>(value); });
    REQUIRE(added.has_value());

    auto taken = pool.take(*added);
    REQUIRE(taken.has_value());
    REQUIRE(*taken != nullptr);
    CHECK(taken->get() == address);
    CHECK(**taken == 42);
    CHECK_THAT(pool.take(*added), expected_refusal(Test_error::missing));
    CHECK_THAT(pool.find(*added), expected_refusal(Test_error::missing));
    CHECK_THAT(pool.remove(*added), expected_refusal(Test_error::missing));
    CHECK(std::ranges::empty(pool.entries()));
}

TEST_CASE("an outer factory can commit after nested additions grow the pool") {
    Pool<std::string, Handle, Test_error> pool{7U};
    const auto count = GENERATE(1, 64);
    CAPTURE(count);
    std::vector<Entry_snapshot> expected;
    std::optional<Handle> given;
    const auto outer = pool.add([&](Handle handle) {
        given = handle;
        CHECK_THAT(pool.find(handle), expected_refusal(Test_error::missing));
        expected.append_range(issue_nested(pool, count));
        return std::expected<std::string, Test_error>{"outer"};
    });
    REQUIRE(outer.has_value());
    REQUIRE(given.has_value());
    const Handle given_handle = given.value_or(Handle{});
    CHECK(*outer == given_handle);
    expected.emplace_back(given_handle, "outer");
    CHECK_THAT(listed(pool), UnorderedRangeEquals(expected));
    std::ranges::for_each(expected, [&pool](const Entry_snapshot& entry) {
        const auto& [handle, value] = entry;
        CAPTURE(handle);
        CHECK(value == std::expected<std::string, Test_error>{pool.find(handle)}.value_or(""));
    });
}

TEST_CASE("a removed value can reenter the pool during destruction without resolving itself") {
    std::optional<std::expected<void, Test_error>> found;
    std::optional<std::expected<void, Test_error>> removed_self;
    std::optional<std::expected<void, Test_error>> removed_peer;
    std::optional<Handle> armed_peer;
    Pool<std::shared_ptr<void>, Handle, Test_error> pool{7U};
    const auto peer = pool.add([](Handle) { return std::shared_ptr<void>{std::make_shared<int>(17)}; });
    REQUIRE(peer.has_value());
    constexpr auto discard = [](const auto&) static noexcept {};
    const auto make_reentrant = [&](Handle handle) {
        return std::shared_ptr<void>{nullptr, [&, handle](std::nullptr_t) noexcept {
                                         std::ranges::for_each(armed_peer, [&](Handle target) {
                                             found = pool.find(handle).transform(discard);
                                             removed_self = pool.remove(handle);
                                             removed_peer = pool.remove(target);
                                         });
                                     }};
    };
    const auto added = pool.add(make_reentrant);
    REQUIRE(added.has_value());
    armed_peer = *peer;
    const auto removed = pool.remove(*added);
    armed_peer.reset();
    REQUIRE(removed.has_value());
    REQUIRE(found.has_value());
    REQUIRE(removed_self.has_value());
    REQUIRE(removed_peer.has_value());
    CHECK_THAT(found.value_or(std::expected<void, Test_error>{}), expected_refusal(Test_error::missing));
    CHECK_THAT(removed_self.value_or(std::expected<void, Test_error>{}), expected_refusal(Test_error::missing));
    CHECK_THAT(removed_peer.value_or(std::expected<void, Test_error>{std::unexpect, Test_error::declined}), expected_value());
    CHECK(std::ranges::empty(pool.entries()));
}

TEST_CASE("entries list each live value under exactly its issued handle across deletion and reuse") {
    Pool<std::string, Handle, Test_error> pool{7U};
    const auto first = issued(pool, "first");
    const auto second = issued(pool, "second");
    const auto last = issued(pool, "last");
    REQUIRE(pool.remove(first).has_value());
    CHECK_THAT(pool.find(first), expected_refusal(Test_error::missing));
    const auto third = issued(pool, "third");
    REQUIRE(pool.remove(last).has_value());
    CHECK_THAT(listed(pool), UnorderedRangeEquals(std::array{Entry_snapshot{.handle = second, .value = "second"}, Entry_snapshot{.handle = third, .value = "third"}}));
    CHECK("second" == std::expected<std::string, Test_error>{pool.find(second)}.value_or(""));
    CHECK("third" == std::expected<std::string, Test_error>{pool.find(third)}.value_or(""));
    CHECK_THAT(pool.find(first), expected_refusal(Test_error::missing));
    CHECK_THAT(pool.take(first), expected_refusal(Test_error::missing));
    CHECK_THAT(pool.remove(first), expected_refusal(Test_error::missing));
    CHECK_THAT(pool.find(last), expected_refusal(Test_error::missing));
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
    std::unique_ptr<std::FILE, decltype(&std::fclose)> file{std::fopen(path.c_str(), "rb"), &std::fclose};
    REQUIRE(file != nullptr);
    const auto size = std::filesystem::file_size(path);
    REQUIRE(size > 0U);
    std::vector<std::uint8_t> bytes(static_cast<std::size_t>(size));
    std::ranges::generate(bytes, [&file] {
        const int byte = std::fgetc(file.get());
        REQUIRE(byte != EOF);
        return static_cast<std::uint8_t>(byte);
    });
    REQUIRE(std::fgetc(file.get()) == EOF);
    REQUIRE(std::ferror(file.get()) == 0);
    REQUIRE(std::feof(file.get()) != 0);
    REQUIRE(std::fclose(file.release()) == 0);
    CHECK(LLVMFuzzerTestOneInput(bytes.data(), bytes.size()) == 0);
}
