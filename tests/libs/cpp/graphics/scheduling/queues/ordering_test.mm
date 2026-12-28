#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <initializer_list>
#include <numeric>
#include <random>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/scheduling/ordering.h"
#include "metal/operation.hpp"

namespace {

using Catch::Matchers::RangeEquals;
using test::metal::Operation_stage;

// --- [FIXTURES] ------------------------------------------------------------------------

struct Pair {
    std::uint32_t key;
    std::uint32_t item;

    auto operator==(const Pair&) const -> bool = default;
};

constexpr auto whole_words(std::uint32_t capacity) -> std::size_t { return (capacity / 4UZ + 1UZ) * 4UZ; }

auto drawn(std::size_t count, std::uint32_t most) -> std::vector<std::uint32_t> {
    std::mt19937 engine{static_cast<std::uint32_t>(count)};
    return std::views::repeat(0U, count) | std::views::transform([&](std::uint32_t) { return std::uniform_int_distribution<std::uint32_t>{0U, most}(engine); }) | std::ranges::to<std::vector>();
}

auto paired(std::span<const std::uint32_t> keys) -> std::vector<Pair> {
    return std::views::zip_transform([](std::uint32_t key, std::uint32_t at) static { return Pair{.key = key, .item = at}; }, keys, std::views::iota(0U)) | std::ranges::to<std::vector>();
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a sum holds what stands before each count and ends with the total, whether the host or the GPU counted", "[gpu][scheduling]") {
    const auto [capacity, held] = GENERATE(table<std::uint32_t, std::uint32_t>({{1U, 1U}, {1023U, 1023U}, {1024U, 1024U}, {1025U, 1025U}, {5000U, 0U}, {5000U, 4097U}, {1'100'000U, 1'100'000U}}));
    CAPTURE(capacity, held);
    @autoreleasepool {
        const Operation_stage stage{1U, 1U};
        const auto counts = drawn(whole_words(capacity), 15U);
        const auto values = stage.buffer(counts);
        const auto count = stage.buffer(std::array{held});
        const auto sums = [&](std::initializer_list<test::metal::Supplied> supplied) {
            return stage.items<std::uint32_t>(scheduling_sum_plan, scheduling_sum{.capacity = capacity}, scheduling_sum_role_sums, whole_words(capacity), supplied);
        };
        const auto summed = [&](std::uint32_t last) {
            std::vector<std::uint32_t> expected(last + 1UZ);
            std::partial_sum(counts.begin(), counts.begin() + last, expected.begin() + 1);
            return expected;
        };
        CHECK_THAT(sums({{scheduling_sum_role_values, values}, {scheduling_sum_role_count, count}}) | std::views::take(held + 1U), RangeEquals(summed(held)));
        CHECK_THAT(sums({{scheduling_sum_role_values, values}}) | std::views::take(capacity + 1U), RangeEquals(summed(capacity)));
    }
}

TEST_CASE("compaction lists the places of what counts, in order", "[gpu][scheduling]") {
    const auto capacity = GENERATE(1U, 255U, 256U, 70'000U);
    CAPTURE(capacity);
    @autoreleasepool {
        const Operation_stage stage{1U, 1U};
        const auto flags = drawn(whole_words(capacity), 1U);
        const auto places = stage.items<std::uint32_t>(
            scheduling_sum_plan, scheduling_sum{.capacity = capacity}, scheduling_sum_role_places, whole_words(capacity), {{scheduling_sum_role_values, stage.buffer(flags)}});
        const auto expected = std::views::indices(capacity) | std::views::filter([&](std::uint32_t at) { return flags[at] != 0U; }) | std::ranges::to<std::vector>();
        CHECK_THAT(places | std::views::take(expected.size()), RangeEquals(expected));
    }
}

TEST_CASE("a sort compares only the bits it is given and keeps pairs alike there in their order", "[native][gpu][scheduling]") {
    const auto [capacity, held] = GENERATE(table<std::uint32_t, std::uint32_t>({{1U, 1U}, {4096U, 4096U}, {4097U, 4097U}, {100'000U, 33'000U}}));
    const auto [first, last] = GENERATE(table<std::uint32_t, std::uint32_t>({{0U, 32U}, {8U, 21U}, {0U, 1U}}));
    const auto descending = GENERATE(0U, 1U);
    CAPTURE(capacity, held, first, last, descending);
    @autoreleasepool {
        const Operation_stage stage{1U, 1U};
        const auto pairs = paired(drawn(capacity, ~0U));
        const scheduling_sort sort{.capacity = capacity, .first = first, .last = last, .descending = descending};
        const auto sorted = stage.items<Pair>(
            scheduling_sort_plan, sort, scheduling_sort_role_sorted, capacity, {{scheduling_sort_role_pairs, stage.buffer(pairs)}, {scheduling_sort_role_count, stage.buffer(std::array{held})}});
        const auto compared = [&](const Pair& pair) { return static_cast<std::uint32_t>(((descending != 0U ? ~pair.key : pair.key) >> first) & ((1ULL << (last - first)) - 1U)); };
        auto expected = pairs | std::views::take(held) | std::ranges::to<std::vector>();
        std::ranges::stable_sort(expected, {}, compared);
        CHECK_THAT(sorted | std::views::take(held), RangeEquals(expected));
    }
}

TEST_CASE("an index bounds the items of each bucket, empty ones too, and leaves out those that belong to none", "[native][gpu][scheduling]") {
    const auto [capacity, held] = GENERATE(table<std::uint32_t, std::uint32_t>({{1U, 1U}, {100'000U, 0U}, {100'000U, 33'000U}}));
    const auto buckets = GENERATE(1U, 45U, 70'000U);
    CAPTURE(capacity, held, buckets);
    @autoreleasepool {
        const Operation_stage stage{1U, 1U};
        const auto pairs = paired(drawn(capacity, buckets));
        const scheduling_index index{.capacity = capacity, .buckets = buckets};
        const auto items = stage.buffer(pairs);
        const auto count = stage.buffer(std::array{held});
        const std::initializer_list<test::metal::Supplied> supplied{{scheduling_index_role_pairs, items}, {scheduling_index_role_count, count}};
        const auto starts = stage.items<std::uint32_t>(scheduling_index_plan, index, scheduling_index_role_starts, buckets + 1UZ, supplied);
        const auto sorted = stage.items<Pair>(scheduling_index_plan, index, scheduling_index_role_sorted, capacity, supplied);
        auto expected = pairs | std::views::take(held) | std::ranges::to<std::vector>();
        std::ranges::stable_sort(expected, {}, &Pair::key);
        const auto place = [&](std::uint32_t bucket) { return static_cast<std::uint32_t>(std::ranges::distance(expected.begin(), std::ranges::lower_bound(expected, bucket, {}, &Pair::key))); };
        CHECK_THAT(sorted | std::views::take(held), RangeEquals(expected));
        CHECK_THAT(starts, RangeEquals(std::views::indices(buckets + 1U) | std::views::transform(place) | std::ranges::to<std::vector>()));
    }
}
