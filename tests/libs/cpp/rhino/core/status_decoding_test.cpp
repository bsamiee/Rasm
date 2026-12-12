#include <catch2/catch_message.hpp>
#include <catch2/catch_template_test_macros.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <string_view>
#include <tuple>
#include <type_traits>
#include <utility>
#include <vector>

#include "catch2/matchers.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/runtime.h"
#include "rhino/core/status.hpp"
#include "rhino/events/events.h"

namespace {

using Catch::Generators::table;
using rasm::rhino::Refusal;
using rasm::test::expected_refusal;
using rasm::test::expected_value;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Mark : std::int8_t {
    lower = -3,
    middle = 1,
    upper = 7,
};

// --- [MODELS] --------------------------------------------------------------------------

struct Owned {
    int& destructions;

    explicit Owned(int& count [[clang::lifetimebound]]) noexcept
        : destructions{count} {}

    Owned(Owned&&) = delete;
    auto operator=(Owned&&) -> Owned& = delete;

    ~Owned() noexcept { ++destructions; }
};

constexpr rasm::rhino::Correspondence mapping{
    rasm::rhino::Row{.encoded = 19, .decoded = std::string_view{"east"}},
    rasm::rhino::Row{.encoded = -6, .decoded = std::string_view{"west"}},
    rasm::rhino::Row{.encoded = 42, .decoded = std::string_view{"north"}},
};

// --- [TESTS] ---------------------------------------------------------------------------

// --- [STATUS]

TEST_CASE("ABI status conversion maps success and each named refusal in both directions", "[rhino][status]") {
    const auto [status, want] = GENERATE(table<rasm_rhino_status, std::expected<void, Refusal>>({
        {rasm_rhino_status_done, std::expected<void, Refusal>{}},
        {rasm_rhino_status_declined, std::unexpected{Refusal::declined}},
        {rasm_rhino_status_missing, std::unexpected{Refusal::missing}},
        {rasm_rhino_status_invalid, std::unexpected{Refusal::invalid}},
        {rasm_rhino_status_out_of_range, std::unexpected{Refusal::out_of_range}},
        {rasm_rhino_status_mismatched, std::unexpected{Refusal::mismatched}},
        {rasm_rhino_status_unsupported, std::unexpected{Refusal::unsupported}},
        {rasm_rhino_status_out_of_memory, std::unexpected{Refusal::out_of_memory}},
        {rasm_rhino_status_failed, std::unexpected{Refusal::failed}},
    }));
    CAPTURE(status);
    CHECK(rasm::rhino::status_of(want) == status);
    CHECK(rasm::rhino::outcome_of(status) == want);
}

TEST_CASE("unknown ABI statuses become failed, even when truncating would produce a known status", "[rhino][status]") {
    const auto raw = GENERATE(9U, 256U, 257U, std::numeric_limits<std::uint32_t>::max());
    CAPTURE(raw);
    const auto result = rasm::rhino::outcome_of(static_cast<rasm_rhino_status>(raw));
    REQUIRE_FALSE(result.has_value());
    CHECK(result.error() == Refusal::failed);
}

TEST_CASE("status conversion writes caller storage only on success", "[rhino][status]") {
    const auto [refusal, status, want] = GENERATE(table<std::optional<Refusal>, rasm_rhino_status, std::array<int, 2>>({
        {std::nullopt, rasm_rhino_status_done, std::array<int, 2>{17, -31}},
        {Refusal::declined, rasm_rhino_status_declined, std::array<int, 2>{-5, 11}},
        {Refusal::missing, rasm_rhino_status_missing, std::array<int, 2>{-5, 11}},
    }));
    const auto result = refusal ? std::expected<std::array<int, 2>, Refusal>{std::unexpect, *refusal} : std::expected<std::array<int, 2>, Refusal>{std::array<int, 2>{17, -31}};
    CAPTURE(result);
    std::array<int, 2> output{-5, 11};
    CHECK(rasm::rhino::status_of(result, output) == status);
    CHECK(output == want);
}

TEMPLATE_LIST_TEST_CASE("successful borrowed status conversion returns the same object", "[rhino][status]", decltype(std::tuple<int, const int>{})) {
    TestType held{37};
    TestType sentinel{-9};
    TestType* output = &sentinel;
    const std::expected<std::reference_wrapper<TestType>, Refusal> result{held};

    CHECK(rasm::rhino::status_of(result, output) == rasm_rhino_status_done);
    REQUIRE(output == &held);
    CHECK(*output == 37);
}

TEMPLATE_LIST_TEST_CASE("refused borrowed outcomes preserve caller pointer identity", "[rhino][status]", decltype(std::tuple<int, const int>{})) {
    const auto [status, refusal] = GENERATE(table<rasm_rhino_status, Refusal>({{rasm_rhino_status_missing, Refusal::missing}, {rasm_rhino_status_declined, Refusal::declined}}));
    CAPTURE(status, refusal);
    TestType sentinel{-9};
    TestType* output = &sentinel;

    CHECK(rasm::rhino::status_of(std::expected<std::reference_wrapper<TestType>, Refusal>{std::unexpect, refusal}, output) == status);
    CHECK(output == &sentinel);
}

TEST_CASE("successful owning status conversion transfers the same live object to the caller", "[rhino][status]") {
    int destructions = 0;
    auto owned = std::make_unique<Owned>(destructions);
    const auto* original = owned.get();
    Owned* output = nullptr;

    CHECK(rasm::rhino::status_of(std::expected<std::unique_ptr<Owned>, Refusal>{std::move(owned)}, output) == rasm_rhino_status_done);
    REQUIRE(destructions == 0);
    REQUIRE(output == original);
    {
        const std::unique_ptr<Owned> adopted{output};
        CHECK(destructions == 0);
    }
    CHECK(destructions == 1);
}

TEST_CASE("refused owning outcomes do not modify or destroy the caller's object", "[rhino][status]") {
    const auto [status, refusal] = GENERATE(table<rasm_rhino_status, Refusal>({{rasm_rhino_status_missing, Refusal::missing}, {rasm_rhino_status_declined, Refusal::declined}}));
    CAPTURE(status, refusal);
    int destructions = 0;
    const auto sentinel = std::make_unique<Owned>(destructions);
    Owned* output = sentinel.get();

    CHECK(rasm::rhino::status_of(std::expected<std::unique_ptr<Owned>, Refusal>{std::unexpect, refusal}, output) == status);
    CHECK(output == sentinel.get());
    CHECK(destructions == 0);
}

// --- [CORRESPONDENCE]

TEST_CASE("a sparse correspondence decodes and encodes every supplied pair", "[rhino][decoding]") {
    const auto [encoded, decoded] = GENERATE(Catch::Generators::table<int, std::string_view>({{19, "east"}, {-6, "west"}, {42, "north"}}));
    CAPTURE(encoded, decoded);
    const auto result = mapping.decode(encoded);
    REQUIRE(result.has_value());
    CHECK(*result == decoded);
    const auto code = mapping.encode(decoded);
    CHECK(code == std::optional{encoded});
}

TEST_CASE("a correspondence refuses unlisted codes and omits unmapped values", "[rhino][decoding]") {
    const auto unknown = GENERATE(-7, 0, 20, 43);
    CAPTURE(unknown);
    const auto result = mapping.decode(unknown);
    REQUIRE_FALSE(result.has_value());
    CHECK(result.error() == Refusal::invalid);
    CHECK_FALSE(mapping.encode("south").has_value());
}

// --- [HOST_ANSWERS]

TEMPLATE_LIST_TEST_CASE("present and borrowed retain the identity of a nonnull object", "[rhino][decoding]", decltype(std::tuple<int, const int>{})) {
    TestType held{29};

    const auto present = rasm::rhino::present(&held, Refusal::missing);
    const auto borrowed = rasm::rhino::borrowed(&held);

    REQUIRE(present.has_value());
    CHECK(&present->get() == &held);
    CHECK(borrowed.transform([](TestType& value [[clang::lifetimebound]]) static noexcept { return std::addressof(value); }) == std::optional{&held});
}

TEMPLATE_LIST_TEST_CASE("a null object keeps the supplied refusal or is simply absent", "[rhino][decoding]", decltype(std::tuple<int, const int>{})) {
    const auto refusal = GENERATE(Catch::Generators::from_range(magic_enum::enum_values<Refusal>()));
    CAPTURE(refusal);
    TestType* const missing = nullptr;
    const auto result = rasm::rhino::present(missing, refusal);
    REQUIRE_FALSE(result.has_value());
    CHECK(result.error() == refusal);
    CHECK_FALSE(rasm::rhino::borrowed(missing).has_value());
}

TEST_CASE("absent optional input succeeds empty without invoking its decoder", "[rhino][decoding]") {
    int calls = 0;
    const auto result = rasm::rhino::decode_optional(std::optional<int&>{}, [&calls](int& input) -> std::expected<int, Refusal> {
        ++calls;
        return input + 8;
    });

    REQUIRE(result.has_value());
    CHECK_FALSE(result->has_value());
    CHECK(calls == 0);
}

TEST_CASE("present optional input keeps its decoded value", "[rhino][decoding]") {
    int input = 13;
    int calls = 0;
    const auto result = rasm::rhino::decode_optional(std::optional<int&>{input}, [&calls](int& value) -> std::expected<int, Refusal> {
        ++calls;
        return (value * 3) - 2;
    });

    REQUIRE(result.has_value());
    CHECK(*result == std::optional{37});
    CHECK(calls == 1);
}

TEST_CASE("present optional input propagates a decoder refusal rather than treating it as absent", "[rhino][decoding]") {
    const auto refusal = GENERATE(Catch::Generators::from_range(magic_enum::enum_values<Refusal>()));
    CAPTURE(refusal);
    int input = -13;
    int calls = 0;
    const auto result = rasm::rhino::decode_optional(std::optional<int&>{input}, [&calls, refusal](int& value) -> std::expected<int, Refusal> {
        ++calls;
        return value < 0 ? std::expected<int, Refusal>{std::unexpect, refusal} : std::expected<int, Refusal>{value};
    });

    REQUIRE_FALSE(result.has_value());
    CHECK(result.error() == refusal);
    CHECK(calls == 1);
}

// --- [ELEMENTS]

TEST_CASE("a null array is valid only at zero length", "[rhino][decoding]") {
    const auto empty = rasm::rhino::elements_of<int>(nullptr, 0UZ);
    REQUIRE(empty.has_value());
    CHECK(empty->empty());

    const auto count = GENERATE(1UZ, 3UZ);
    CAPTURE(count);
    const auto result = rasm::rhino::elements_of<int>(nullptr, count);
    REQUIRE_FALSE(result.has_value());
    CHECK(result.error() == Refusal::invalid);
}

TEST_CASE("an array decoder borrows precisely the requested prefix", "[rhino][decoding]") {
    const std::array input{12, -4, 37};
    const auto [count, expected] = GENERATE(Catch::Generators::table<std::size_t, std::vector<int>>({{0UZ, {}}, {1UZ, {12}}, {3UZ, {12, -4, 37}}}));
    CAPTURE(count);
    const auto result = rasm::rhino::elements_of(input.data(), count);

    REQUIRE(result.has_value());
    CHECK(result->data() == input.data());
    CHECK(std::ranges::equal(*result, expected));
}

TEST_CASE("sequence decoding preserves order and invokes the decoder once per accepted input", "[rhino][decoding]") {
    const auto [input, expected] = GENERATE(Catch::Generators::table<std::vector<int>, std::vector<int>>({
        {{}, {}},
        {{7}, {19}},
        {{-2, 7, 0, 7}, {-8, 19, -2, 19}},
    }));
    CAPTURE(input);
    std::vector<int> visited;
    const auto result = rasm::rhino::decode_each(input, [&visited](int value) -> std::expected<int, Refusal> {
        visited.push_back(value);
        return (3 * value) - 2;
    });

    REQUIRE(result.has_value());
    CHECK(*result == expected);
    CHECK(visited == input);
}

TEST_CASE("sequence decoding stops at the first refusal, including first and last elements", "[rhino][decoding]") {
    const auto [input, prefix, refusal] = GENERATE(Catch::Generators::table<std::vector<int>, std::vector<int>, Refusal>({
        {{-7, -11, 5}, {-7}, Refusal::invalid},
        {{9, -11, -7, 8}, {9, -11}, Refusal::missing},
        {{9, 5, -7}, {9, 5, -7}, Refusal::invalid},
    }));
    CAPTURE(input, refusal);
    std::vector<int> visited;
    const auto result = rasm::rhino::decode_each(input, [&visited](int value) -> std::expected<int, Refusal> {
        visited.push_back(value);
        return value >= 0 ? std::expected<int, Refusal>{(value * 3) - 2} : std::expected<int, Refusal>{std::unexpect, value == -7 ? Refusal::invalid : Refusal::missing};
    });

    REQUIRE_FALSE(result.has_value());
    CHECK(result.error() == refusal);
    CHECK(visited == prefix);
}

// --- [AGGREGATES]

TEST_CASE("all accepts empty and entirely successful sets of heterogeneous outcomes", "[rhino][decoding]") {
    CHECK(rasm::rhino::all().has_value());
    CHECK(rasm::rhino::all(std::expected<void, Refusal>{}, std::expected<int, Refusal>{17}, std::expected<bool, Refusal>{false}).has_value());
}

TEST_CASE("all preserves a refusal at any position in a heterogeneous outcome set", "[rhino][decoding]") {
    const auto [position, refusal] = GENERATE(table<std::size_t, Refusal>({{0UZ, Refusal::missing}, {1UZ, Refusal::unsupported}, {2UZ, Refusal::invalid}}));
    const auto first = position == 0UZ ? std::expected<void, Refusal>{std::unexpect, refusal} : std::expected<void, Refusal>{};
    const auto second = position == 1UZ ? std::expected<int, Refusal>{std::unexpect, refusal} : std::expected<int, Refusal>{17};
    const auto third = position == 2UZ ? std::expected<bool, Refusal>{std::unexpect, refusal} : std::expected<bool, Refusal>{false};
    CAPTURE(position, refusal);
    CHECK_THAT(rasm::rhino::all(first, second, third), expected_refusal(refusal));
}

TEMPLATE_LIST_TEST_CASE(
    "a refused argument prevents a void, value or fallible builder from running", "[rhino][decoding]", decltype(std::type_identity<std::tuple<void, int, std::expected<int, Refusal>>>{})::type) {
    const auto [first_refused, refusal] = GENERATE(table<bool, Refusal>({{true, Refusal::missing}, {false, Refusal::invalid}}));
    const auto left = first_refused ? std::expected<int, Refusal>{std::unexpect, refusal} : std::expected<int, Refusal>{17};
    const auto right = first_refused ? std::expected<int, Refusal>{8} : std::expected<int, Refusal>{std::unexpect, refusal};
    CAPTURE(left, right, refusal);
    int calls = 0;
    const auto result = rasm::rhino::build_from(
        [&calls](int first, int second) -> TestType {
            ++calls;
            return static_cast<TestType>(first - (2 * second));
        },
        left,
        right);

    REQUIRE_FALSE(result.has_value());
    CHECK(result.error() == refusal);
    CHECK(calls == 0);
}

TEST_CASE("a void builder runs once with successful arguments in their original order", "[rhino][decoding]") {
    std::vector<int> recorded;
    const auto result =
        rasm::rhino::build_from([&recorded](int first, int second) { recorded.insert(recorded.end(), {first, second}); }, std::expected<int, Refusal>{17}, std::expected<int, Refusal>{-8});

    CHECK(result.has_value());
    CHECK(recorded == std::vector{17, -8});
}

TEST_CASE("a total builder lifts its constructed value into a successful outcome", "[rhino][decoding]") {
    const auto result = rasm::rhino::build_from([](int first, int second) { return first - (2 * second); }, std::expected<int, Refusal>{17}, std::expected<int, Refusal>{-8});
    REQUIRE(result.has_value());
    CHECK(*result == 33);
}

TEST_CASE("a fallible builder preserves either its constructed value or its refusal", "[rhino][decoding]") {
    const auto [first, value] = GENERATE(table<int, std::optional<int>>({{17, 33}, {-17, std::nullopt}}));
    const auto want = value ? std::expected<int, Refusal>{*value} : std::expected<int, Refusal>{std::unexpect, Refusal::declined};
    CAPTURE(first);
    int calls = 0;
    const auto result = rasm::rhino::build_from(
        [&calls](int left, int right) -> std::expected<int, Refusal> {
            ++calls;
            return left > 0 ? std::expected<int, Refusal>{left - (2 * right)} : std::expected<int, Refusal>{std::unexpect, Refusal::declined};
        },
        std::expected<int, Refusal>{first},
        std::expected<int, Refusal>{-8});
    CAPTURE(result, want);
    const bool matched = result == want;
    CHECK(matched);
    CHECK(calls == 1);
}

// --- [ENUMERATIONS]

TEST_CASE("enumeration decoding accepts sparse named cases without changing their values", "[rhino][decoding]") {
    const auto mark = GENERATE(Catch::Generators::from_range(magic_enum::enum_values<Mark>()));
    CAPTURE(mark);
    const auto result = rasm::rhino::enumerator_of(mark);
    REQUIRE(result.has_value());
    CHECK(*result == mark);
}

TEST_CASE("enumeration decoding refuses holes between cases and values outside them", "[rhino][decoding]") {
    const auto raw = GENERATE(std::int8_t{-4}, std::int8_t{0}, std::int8_t{2}, std::int8_t{8}, std::numeric_limits<std::int8_t>::max());
    CAPTURE(raw);
    const auto result = rasm::rhino::enumerator_of(static_cast<Mark>(raw));
    REQUIRE_FALSE(result.has_value());
    CHECK(result.error() == Refusal::invalid);
}

TEST_CASE("headless flag decoding accepts the empty set and every union of the two known bits", "[rhino][decoding]") {
    constexpr auto documents = rasm_rhino_headless_flags_documents;
    constexpr auto application = rasm_rhino_headless_flags_application;
    const auto flags = GENERATE_COPY(rasm_rhino_headless_flags_none, documents, application, static_cast<rasm_rhino_headless_flags>(std::to_underlying(documents) | std::to_underlying(application)));
    CAPTURE(std::to_underlying(flags));
    CHECK_THAT(rasm::rhino::flag_set_of(flags), expected_value(flags));
}

TEST_CASE("headless flag decoding refuses unknown bits even beside valid bits", "[rhino][decoding]") {
    const auto raw = GENERATE(4U, 5U, 1U << 31U, (1U << 31U) | 3U, std::numeric_limits<std::uint32_t>::max());
    CAPTURE(raw);
    const auto result = rasm::rhino::flag_set_of(static_cast<rasm_rhino_headless_flags>(raw));
    REQUIRE_FALSE(result.has_value());
    CHECK(result.error() == Refusal::invalid);
}

}
