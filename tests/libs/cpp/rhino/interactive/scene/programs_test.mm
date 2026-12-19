#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>

#include <cstdint>
#include <vector>

#include "catch2/corpus.hpp"
#include "catch2/string_makers.hpp"
#include "lists_fuzzer.hpp"

namespace rhino::interactive::scene {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("List decoding agrees with the text and postfix corpus", "[rhino][lists]") {
    const auto path = GENERATE(from_range(test::seeds_of(DISPLAY_LIST_CORPUS)));
    const auto outcome = replay_list(test::bytes_of(path));
    CAPTURE(path, outcome);
    CHECK(outcome.has_value());
}

TEST_CASE("A deep postfix sum needs its final addition", "[rhino][lists]") {
    const auto depth = GENERATE(33UZ, 65536UZ);
    CAPTURE(depth);
    std::vector<std::uint8_t> bytes(depth, 0U);
    bytes.resize(2U * depth, 1U);
    REQUIRE(replay_list(bytes) == true);
    bytes[bytes.size() - 2U] = 0U;
    CHECK(replay_list(bytes) == false);
}

}
