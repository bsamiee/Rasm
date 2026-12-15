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
#include "rhino/core/decoding.hpp"
#include "rhino/core/runtime.h"
#include "rhino/core/status.hpp"
#include "rhino/events/events.h"

namespace {

using rasm::rhino::Refusal;
using rasm::test::expected_value;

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

constexpr rasm::rhino::Correspondence compass{
    rasm::rhino::Row{.encoded = 19, .decoded = std::string_view{"east"}},
    rasm::rhino::Row{.encoded = -6, .decoded = std::string_view{"west"}},
    rasm::rhino::Row{.encoded = 42, .decoded = std::string_view{"north"}}
};

constexpr std::array lent{12, -4, 37};

constexpr auto beyond_address_space = (static_cast<std::size_t>(std::numeric_limits<std::ptrdiff_t>::max()) / sizeof(int)) + 1UZ;

constexpr auto decode_signed = [](int value) static -> std::expected<int, Refusal> {
    return value >= 0 ? std::expected<int, Refusal>{(3 * value) - 2} : std::unexpected{value == -7 ? Refusal::invalid : Refusal::missing};
};

// --- [TESTS] ---------------------------------------------------------------------------

// --- [STATUS]

TEST_CASE("ABI statuses decode to their refusal and unknown codes decode as failed without truncation", "[rhino][status]") {
    const auto [raw, want, encoded] = GENERATE(table<std::uint32_t, std::expected<void, Refusal>, rasm_rhino_status>(
        {{0U, std::expected<void, Refusal>{}, rasm_rhino_status_done},
            {1U, std::unexpected{Refusal::declined}, rasm_rhino_status_declined},
            {7U, std::unexpected{Refusal::out_of_memory}, rasm_rhino_status_out_of_memory},
            {8U, std::unexpected{Refusal::failed}, rasm_rhino_status_failed},
            {9U, std::unexpected{Refusal::failed}, rasm_rhino_status_failed},
            {256U, std::unexpected{Refusal::failed}, rasm_rhino_status_failed},
            {257U, std::unexpected{Refusal::failed}, rasm_rhino_status_failed},
            {std::numeric_limits<std::uint32_t>::max(), std::unexpected{Refusal::failed}, rasm_rhino_status_failed}}));
    CAPTURE(raw);
    const auto outcome = rasm::rhino::outcome_of(static_cast<rasm_rhino_status>(raw));
    CHECK(outcome == want);
    CHECK(rasm::rhino::status_of(outcome) == encoded);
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

    CHECK(rasm::rhino::status_of(std::expected<std::array<int, 2>, Refusal>{copied}, value_out) == rasm_rhino_status_done);
    CHECK(rasm::rhino::status_of(std::expected<std::reference_wrapper<int>, Refusal>{held}, borrow_out) == rasm_rhino_status_done);
    CHECK(rasm::rhino::status_of(std::expected<std::unique_ptr<Owned>, Refusal>{std::move(owned)}, owned_out) == rasm_rhino_status_done);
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

    CHECK(rasm::rhino::status_of(std::expected<std::array<int, 2>, Refusal>{std::unexpect, Refusal::missing}, value_out) == rasm_rhino_status_missing);
    CHECK(rasm::rhino::status_of(std::expected<std::reference_wrapper<int>, Refusal>{std::unexpect, Refusal::declined}, borrow_out) == rasm_rhino_status_declined);
    CHECK(rasm::rhino::status_of(std::expected<std::unique_ptr<Owned>, Refusal>{std::unexpect, Refusal::mismatched}, owned_out) == rasm_rhino_status_mismatched);

    CHECK(value_out == std::array{-5, 11});
    CHECK(borrow_out == &sentinel);
    CHECK(owned_out == kept.get());
    CHECK(destructions == 0);
}

// --- [DECODING]

TEST_CASE("a sparse correspondence decodes listed codes and refuses unlisted ones as invalid", "[rhino][decoding]") {
    const auto [code, want] = GENERATE(table<int, std::expected<std::string_view, Refusal>>(
        {{19, std::string_view{"east"}}, {-6, std::string_view{"west"}}, {42, std::string_view{"north"}}, {0, std::unexpected{Refusal::invalid}}, {43, std::unexpected{Refusal::invalid}}}));
    CAPTURE(code);
    CHECK_THAT(compass.decode(code), expected_value(want));
}

TEST_CASE("optional input decodes present values once, keeps absence empty, and propagates a refusal", "[rhino][decoding]") {
    const auto [input, want, calls] = GENERATE(
        table<std::optional<int>, std::expected<std::optional<int>, Refusal>, int>({{std::nullopt, std::optional<int>{}, 0}, {13, std::optional{37}, 1}, {-13, std::unexpected{Refusal::missing}, 1}}));
    CAPTURE(input);
    int invoked = 0;
    const auto given = input ? std::optional<const int&>{*input} : std::nullopt;
    const auto got = rasm::rhino::decode_optional(given, [&invoked](const int& value) {
        ++invoked;
        return decode_signed(value);
    });
    CHECK_THAT(got, expected_value(want));
    CHECK(invoked == calls);
}

TEST_CASE("a borrowed array is refused when null with elements or wider than the address space", "[rhino][decoding]") {
    const auto [first, count, want] = GENERATE(table<const int*, std::size_t, std::expected<std::size_t, Refusal>>(
        {{nullptr, 0UZ, 0UZ},
            {nullptr, 3UZ, std::unexpected{Refusal::invalid}},
            {lent.data(), 3UZ, 3UZ},
            {lent.data(), beyond_address_space, std::unexpected{Refusal::out_of_range}},
            {lent.data(), std::numeric_limits<std::size_t>::max(), std::unexpected{Refusal::out_of_range}}}));
    CAPTURE(count);
    const auto got = rasm::rhino::elements_of(first, count);
    CHECK_THAT(got.transform(std::ranges::size), expected_value(want));
    CHECK(got.transform(std::ranges::data).value_or(first) == first);
}

TEST_CASE("sequence decoding keeps order and stops at the first refusal", "[rhino][decoding]") {
    const auto [input, want, visited] = GENERATE(table<std::vector<int>, std::expected<std::vector<int>, Refusal>, std::vector<int>>(
        {{{}, std::vector<int>{}, {}},
            {{4, 7, 0}, std::vector{10, 19, -2}, {4, 7, 0}},
            {{-7, -11, 5}, std::unexpected{Refusal::invalid}, {-7}},
            {{9, -11, -7, 8}, std::unexpected{Refusal::missing}, {9, -11}},
            {{9, 5, -7}, std::unexpected{Refusal::invalid}, {9, 5, -7}}}));
    CAPTURE(input);
    std::vector<int> seen;
    const auto got = rasm::rhino::decode_each(input, [&seen](int value) {
        seen.push_back(value);
        return decode_signed(value);
    });
    CHECK_THAT(got, expected_value(want));
    CHECK(seen == visited);
}

TEST_CASE("a builder runs once on ordered parts only when every part holds, and the first refusal wins", "[rhino][decoding]") {
    const auto [left, right, want, calls] = GENERATE(table<std::expected<int, Refusal>, std::expected<int, Refusal>, std::expected<int, Refusal>, int>(
        {{17, -8, 33, 1},
            {-17, -8, std::unexpected{Refusal::declined}, 1},
            {std::unexpected{Refusal::missing}, -8, std::unexpected{Refusal::missing}, 0},
            {17, std::unexpected{Refusal::invalid}, std::unexpected{Refusal::invalid}, 0},
            {std::unexpected{Refusal::missing}, std::unexpected{Refusal::invalid}, std::unexpected{Refusal::missing}, 0}}));
    CAPTURE(left, right);
    int invoked = 0;
    const auto got = rasm::rhino::build_from(
        [&invoked](int first, int second) -> std::expected<int, Refusal> {
            ++invoked;
            return first > 0 ? std::expected<int, Refusal>{first - (2 * second)} : std::unexpected{Refusal::declined};
        },
        left,
        right);
    CHECK_THAT(got, expected_value(want));
    CHECK(invoked == calls);
}

TEST_CASE("headless flag decoding accepts every union of known bits and refuses any unknown bit", "[rhino][decoding]") {
    const auto [raw, want] = GENERATE(table<std::uint32_t, std::expected<rasm_rhino_headless_flags, Refusal>>(
        {{0U, rasm_rhino_headless_flags_none},
            {1U, rasm_rhino_headless_flags_documents},
            {3U, static_cast<rasm_rhino_headless_flags>(3U)},
            {4U, std::unexpected{Refusal::invalid}},
            {5U, std::unexpected{Refusal::invalid}},
            {(1U << 31U) | 3U, std::unexpected{Refusal::invalid}}}));
    CAPTURE(raw);
    CHECK_THAT(rasm::rhino::flag_set_of(static_cast<rasm_rhino_headless_flags>(raw)), expected_value(want));
}

}
