#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <filesystem>
#include <format>
#include <memory>
#include <optional>
#include <ranges>
#include <string>
#include <utility>
#include <vector>

#include "catch2/corpus.hpp"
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

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("an outer factory commits to its reserved slot after nested additions grow the pool") {
    const auto vacant = GENERATE(0, 1);
    CAPTURE(vacant);
    Pool<std::string, Handle, Test_error> pool{7U};
    std::ranges::for_each(std::views::indices(vacant), [&pool](int) {
        REQUIRE(pool.add([](Handle) { return std::expected<std::string, Test_error>{"vacated"}; }).and_then([&pool](Handle handle) { return pool.remove(handle); }).has_value());
    });
    std::vector<std::pair<Handle, std::string>> want;
    const auto outer = pool.add([&pool, &want](Handle) {
        want = std::views::indices(64) | std::views::transform([&pool](int index) {
            auto value = std::format("nested {}", index);
            const auto nested = pool.add([&value](Handle) { return std::expected<std::string, Test_error>{value}; });
            return std::pair{nested.value_or(Handle{}), std::move(value)};
        }) | std::ranges::to<std::vector>();
        return std::expected<std::string, Test_error>{"outer"};
    });
    REQUIRE(outer.has_value());
    want.emplace_back(*outer, "outer");
    const auto listed = pool.entries() | std::views::transform([](const auto& entry) static { return std::pair{entry.handle, entry.value.get()}; }) | std::ranges::to<std::vector>();
    CHECK_THAT(listed, UnorderedRangeEquals(want));
}

TEST_CASE("a value destroyed by remove finds its slot vacant and can remove a peer") {
    constexpr auto discarded = [](const auto&) static noexcept {};
    std::optional<std::array<std::expected<void, Test_error>, 3UZ>> reentered;
    bool armed = false;
    Pool<std::shared_ptr<void>, Handle, Test_error> pool{7U};
    const auto peer = pool.add([](Handle) { return std::shared_ptr<void>{std::make_shared<int>(17)}; });
    REQUIRE(peer.has_value());
    const auto added = pool.add([&, target = *peer](Handle self) {
        return std::shared_ptr<void>{nullptr, [&, self, target](std::nullptr_t) noexcept {
                                         reentered = armed ? std::optional{std::array{pool.find(self).transform(discarded), pool.remove(self), pool.remove(target)}} : std::nullopt;
                                     }};
    });
    REQUIRE(added.has_value());
    armed = true;
    const auto removed = pool.remove(*added);
    armed = false;
    REQUIRE(reentered.has_value());
    const auto [found, removed_self, removed_peer] = reentered.value_or(decltype(reentered)::value_type{});
    CHECK_THAT(removed, expected_value());
    CHECK_THAT(found, expected_refusal(Test_error::missing));
    CHECK_THAT(removed_self, expected_refusal(Test_error::missing));
    CHECK_THAT(removed_peer, expected_value());
    CHECK(std::ranges::empty(pool.entries()));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t* data, std::size_t size);

TEST_CASE("the handle model replays each checked-in command sequence", "[replay]") {
    const auto path = GENERATE(Catch::Generators::from_range(rasm::test::seeds_of(RASM_HANDLES_SEED_CORPUS)));
    CAPTURE(path.string());
    const auto bytes = rasm::test::bytes_of(path);
    REQUIRE_FALSE(bytes.empty());
    CHECK(LLVMFuzzerTestOneInput(bytes.data(), bytes.size()) == 0);
}
