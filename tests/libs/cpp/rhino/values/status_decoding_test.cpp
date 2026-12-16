#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers.hpp>

#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <string_view>
#include <utility>
#include <vector>

#include "catch2/matchers.hpp"
#include "rhino/events/events.h"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"

namespace {

using rasm::test::expected_value;
using rhino::values::Rhino_error;

// --- [MODELS] --------------------------------------------------------------------------

struct Owned {
    int& destructions;

    explicit Owned(int& count [[clang::lifetimebound]]) noexcept
        : destructions{count} {}

    Owned(Owned&&) = delete;
    auto operator=(Owned&&) -> Owned& = delete;

    ~Owned() noexcept { ++destructions; }
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr rhino::values::Correspondence compass{
    rhino::values::Row{.encoded = 19, .decoded = std::string_view{"east"}},
    rhino::values::Row{.encoded = -6, .decoded = std::string_view{"west"}},
    rhino::values::Row{.encoded = 42, .decoded = std::string_view{"north"}}
};

constexpr std::array lent{12, -4, 37};

constexpr auto beyond_address_space = (static_cast<std::size_t>(std::numeric_limits<std::ptrdiff_t>::max()) / sizeof(int)) + 1UZ;

constexpr auto decode_signed = [](int value) static -> std::expected<int, Rhino_error> {
    return value >= 0 ? std::expected<int, Rhino_error>{(3 * value) - 2} : std::unexpected{value == -7 ? Rhino_error::invalid : Rhino_error::missing};
};

// --- [TESTS] ---------------------------------------------------------------------------

// --- [STATUS]

TEST_CASE("ABI statuses decode to their refusal and unknown codes decode as failed without truncation", "[rhino][status]") {
    const auto [raw, want, encoded] = GENERATE(table<std::uint32_t, std::expected<void, Rhino_error>, rasm_rhino_status>(
        {{0U, std::expected<void, Rhino_error>{}, rasm_rhino_status_done},
            {1U, std::unexpected{Rhino_error::declined}, rasm_rhino_status_declined},
            {8U, std::unexpected{Rhino_error::out_of_memory}, rasm_rhino_status_out_of_memory},
            {9U, std::unexpected{Rhino_error::failed}, rasm_rhino_status_failed},
            {10U, std::unexpected{Rhino_error::failed}, rasm_rhino_status_failed},
            {256U, std::unexpected{Rhino_error::failed}, rasm_rhino_status_failed},
            {257U, std::unexpected{Rhino_error::failed}, rasm_rhino_status_failed},
            {std::numeric_limits<std::uint32_t>::max(), std::unexpected{Rhino_error::failed}, rasm_rhino_status_failed}}));
    CAPTURE(raw);
    const auto outcome = rhino::values::outcome_of(static_cast<rasm_rhino_status>(raw));
    CHECK(outcome == want);
    CHECK(rhino::values::status_of(outcome) == encoded);
}

TEST_CASE("a held outcome lands in caller storage as a copy, the borrowed address, or released ownership", "[rhino][status]") {
    const std::array copied{17, -31};
    std::array value_out{-5, 11};
    int held = 37;
    int sentinel = -9;
    int* borrow_out = &sentinel;
    int destructions = 0;
    auto owned = std::make_unique<Owned>(destructions);
    Owned* const original = owned.get();
    Owned* owned_out = nullptr;

    CHECK(rhino::values::status_of(std::expected<std::array<int, 2>, Rhino_error>{copied}, value_out) == rasm_rhino_status_done);
    CHECK(rhino::values::status_of(std::expected<std::reference_wrapper<int>, Rhino_error>{held}, borrow_out) == rasm_rhino_status_done);
    CHECK(rhino::values::status_of(std::expected<std::unique_ptr<Owned>, Rhino_error>{std::move(owned)}, owned_out) == rasm_rhino_status_done);
    const std::unique_ptr<Owned> adopted{owned_out};

    CHECK(value_out == copied);
    CHECK(borrow_out == &held);
    CHECK(owned_out == original);
    CHECK(destructions == 0);
}

TEST_CASE("a refused outcome returns its status and leaves every kind of caller storage untouched", "[rhino][status]") {
    int destructions = 0;
    const auto kept = std::make_unique<Owned>(destructions);
    std::array value_out{-5, 11};
    int sentinel = -9;
    int* borrow_out = &sentinel;
    Owned* owned_out = kept.get();

    CHECK(rhino::values::status_of(std::expected<std::array<int, 2>, Rhino_error>{std::unexpect, Rhino_error::missing}, value_out) == rasm_rhino_status_missing);
    CHECK(rhino::values::status_of(std::expected<std::reference_wrapper<int>, Rhino_error>{std::unexpect, Rhino_error::declined}, borrow_out) == rasm_rhino_status_declined);
    CHECK(rhino::values::status_of(std::expected<std::unique_ptr<Owned>, Rhino_error>{std::unexpect, Rhino_error::mismatched}, owned_out) == rasm_rhino_status_mismatched);

    CHECK(value_out == std::array{-5, 11});
    CHECK(borrow_out == &sentinel);
    CHECK(owned_out == kept.get());
    CHECK(destructions == 0);
}

// --- [DECODING]

TEST_CASE("a sparse correspondence decodes listed codes and refuses unlisted ones as invalid", "[rhino][decoding]") {
    const auto [code, want] = GENERATE(table<int, std::expected<std::string_view, Rhino_error>>(
        {{19, std::string_view{"east"}}, {-6, std::string_view{"west"}}, {42, std::string_view{"north"}}, {0, std::unexpected{Rhino_error::invalid}}, {43, std::unexpected{Rhino_error::invalid}}}));
    CAPTURE(code);
    CHECK_THAT(compass.decode(code), expected_value(want));
}

TEST_CASE("optional input decodes present values once, keeps absence empty, and propagates a refusal", "[rhino][decoding]") {
    const auto [input, want, calls] = GENERATE(table<std::optional<int>, std::expected<std::optional<int>, Rhino_error>, int>(
        {{std::nullopt, std::optional<int>{}, 0}, {13, std::optional{37}, 1}, {-13, std::unexpected{Rhino_error::missing}, 1}}));
    CAPTURE(input);
    int invoked = 0;
    const auto given = input ? std::optional<const int&>{*input} : std::nullopt;
    const auto got = rhino::values::decode_optional(given, [&invoked](const int& value) {
        ++invoked;
        return decode_signed(value);
    });
    CHECK_THAT(got, expected_value(want));
    CHECK(invoked == calls);
}

TEST_CASE("a borrowed array is refused when null with elements or wider than the address space", "[rhino][decoding]") {
    const auto [first, count, want] = GENERATE(table<const int*, std::size_t, std::expected<std::size_t, Rhino_error>>(
        {{nullptr, 0UZ, 0UZ},
            {nullptr, 3UZ, std::unexpected{Rhino_error::invalid}},
            {lent.data(), 3UZ, 3UZ},
            {lent.data(), beyond_address_space, std::unexpected{Rhino_error::out_of_range}},
            {lent.data(), std::numeric_limits<std::size_t>::max(), std::unexpected{Rhino_error::out_of_range}}}));
    CAPTURE(count);
    const auto got = rhino::values::elements_of(first, count);
    CHECK_THAT(got.transform(std::ranges::size), expected_value(want));
    CHECK(got.transform(std::ranges::data).value_or(first) == first);
}

TEST_CASE("sequence decoding keeps order and stops at the first refusal", "[rhino][decoding]") {
    const auto [input, want, visited] = GENERATE(table<std::vector<int>, std::expected<std::vector<int>, Rhino_error>, std::vector<int>>(
        {{{}, std::vector<int>{}, {}},
            {{4, 7, 0}, std::vector{10, 19, -2}, {4, 7, 0}},
            {{-7, -11, 5}, std::unexpected{Rhino_error::invalid}, {-7}},
            {{9, -11, -7, 8}, std::unexpected{Rhino_error::missing}, {9, -11}},
            {{9, 5, -7}, std::unexpected{Rhino_error::invalid}, {9, 5, -7}}}));
    CAPTURE(input);
    std::vector<int> seen;
    const auto got = rhino::values::traverse(input, [&seen](int value) {
        seen.push_back(value);
        return decode_signed(value);
    });
    CHECK_THAT(got, expected_value(want));
    CHECK(seen == visited);
}

TEST_CASE("a builder runs once on ordered parts only when every part holds, and the first refusal wins", "[rhino][decoding]") {
    const auto [left, right, want, calls] = GENERATE(table<std::expected<int, Rhino_error>, std::expected<int, Rhino_error>, std::expected<int, Rhino_error>, int>(
        {{17, -8, 33, 1},
            {-17, -8, std::unexpected{Rhino_error::declined}, 1},
            {std::unexpected{Rhino_error::missing}, -8, std::unexpected{Rhino_error::missing}, 0},
            {17, std::unexpected{Rhino_error::invalid}, std::unexpected{Rhino_error::invalid}, 0},
            {std::unexpected{Rhino_error::missing}, std::unexpected{Rhino_error::invalid}, std::unexpected{Rhino_error::missing}, 0}}));
    CAPTURE(left, right);
    int invoked = 0;
    const auto got = rhino::values::build_from(
        [&invoked](int first, int second) -> std::expected<int, Rhino_error> {
            ++invoked;
            return first > 0 ? std::expected<int, Rhino_error>{first - (2 * second)} : std::unexpected{Rhino_error::declined};
        },
        left,
        right);
    CHECK_THAT(got, expected_value(want));
    CHECK(invoked == calls);
}

TEST_CASE("headless flag decoding accepts every union of known bits and refuses any unknown bit", "[rhino][decoding]") {
    const auto [raw, want] = GENERATE(table<std::uint32_t, std::expected<rasm_rhino_headless_flags, Rhino_error>>(
        {{0U, rasm_rhino_headless_flags_none},
            {1U, rasm_rhino_headless_flags_documents},
            {3U, static_cast<rasm_rhino_headless_flags>(3U)},
            {4U, std::unexpected{Rhino_error::invalid}},
            {5U, std::unexpected{Rhino_error::invalid}},
            {(1U << 31U) | 3U, std::unexpected{Rhino_error::invalid}}}));
    CAPTURE(raw);
    CHECK_THAT(rhino::values::flag_set_of(static_cast<rasm_rhino_headless_flags>(raw)), expected_value(want));
}

}
