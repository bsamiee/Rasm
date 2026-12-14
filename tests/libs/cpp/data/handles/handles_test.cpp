#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <expected>
#include <filesystem>
#include <format>
#include <memory>
#include <optional>
#include <ranges>
#include <set>
#include <string>
#include <utility>
#include <vector>

#include "catch2/matchers.hpp"
#include "data/handles/pool.hpp"
#include "test_pool.hpp"

namespace {

using Catch::Matchers::UnorderedRangeEquals;
using data::handles::Handle;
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

auto listed(const Pool<std::string, Handle, Test_error>& pool) -> std::vector<Entry_snapshot> {
    return pool.entries() | std::views::transform([](const auto& entry) static { return Entry_snapshot{.handle = entry.handle, .value = entry.value.get()}; }) | std::ranges::to<std::vector>();
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("an outer factory can commit after nested additions grow the pool") {
    Pool<std::string, Handle, Test_error> pool{7U};
    std::vector<Entry_snapshot> expected;
    std::optional<Handle> given;
    const auto outer = pool.add([&](Handle handle) {
        given = handle;
        CHECK_THAT(pool.find(handle), expected_refusal(Test_error::missing));
        expected = std::views::indices(64) | std::views::transform([&pool](int index) {
            auto value = std::format("nested {}", index);
            const auto nested = issued(pool, value);
            return Entry_snapshot{.handle = nested, .value = std::move(value)};
        }) | std::ranges::to<std::vector>();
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

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t* data, std::size_t size);

TEST_CASE("the handle model replays each checked-in command sequence", "[replay]") {
    const auto files = std::filesystem::directory_iterator{RASM_HANDLES_SEED_CORPUS} | std::views::transform([](const auto& entry) { return entry.path(); }) | std::ranges::to<std::set>();
    REQUIRE_FALSE(files.empty());
    const auto path = GENERATE_COPY(Catch::Generators::from_range(files));
    CAPTURE(path.string());
    const std::unique_ptr<std::FILE, decltype(&std::fclose)> file{std::fopen(path.c_str(), "rb"), &std::fclose};
    REQUIRE(file != nullptr);
    std::vector<std::uint8_t> bytes(std::filesystem::file_size(path));
    std::ranges::generate(bytes, [&file] { return static_cast<std::uint8_t>(std::fgetc(file.get())); });
    REQUIRE(std::feof(file.get()) == 0);
    REQUIRE_FALSE(bytes.empty());
    CHECK(LLVMFuzzerTestOneInput(bytes.data(), bytes.size()) == 0);
}
