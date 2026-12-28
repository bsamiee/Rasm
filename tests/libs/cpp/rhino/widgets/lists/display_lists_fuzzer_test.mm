#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>

#include <array>
#include <cstdint>
#include <ranges>
#include <vector>

#include "display_lists_fuzzer.hpp"
#include "testing/corpus.hpp"
#include "testing/string_makers.hpp"

namespace rhino::widgets {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("List decoding agrees with the text and postfix corpus", "[rhino][lists]") {
    const auto path = GENERATE(from_range(test::seeds_of("widgets/lists/display_lists_fuzzer_seed_corpus")));
    const auto outcome = replay_list(test::bytes_of(path));
    CAPTURE(path, outcome);
    CHECK(outcome.has_value());
}

TEST_CASE("A deep postfix sum needs its final addition", "[rhino][lists]") {
    const auto depth = GENERATE(33UZ, 65536UZ);
    CAPTURE(depth);
    constexpr std::uint8_t constant = 0U;
    constexpr std::uint8_t addition = 1U;
    constexpr std::array postfix{addition};
    auto program = std::views::concat(std::views::repeat(constant, depth), std::views::repeat(addition, depth - 1U), postfix) | std::ranges::to<std::vector>();
    REQUIRE(replay_list(program) == true);
    program[program.size() - 2U] = constant;
    CHECK(replay_list(program) == false);
}

}
