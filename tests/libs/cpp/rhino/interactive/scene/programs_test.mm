#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>

#include "catch2/corpus.hpp"
#include "lists_fuzzer.hpp"

namespace rhino::interactive::scene {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Text slices and postfix expressions agree with substring bounds and the expression tree", "[rhino][lists]") {
    const auto path = GENERATE(from_range(test::seeds_of(DISPLAY_LIST_CORPUS)));
    CAPTURE(path.filename().string());
    const auto bytes = test::bytes_of(path);
    const auto failure = violation(bytes);
    CAPTURE(failure);
    CHECK_FALSE(failure.has_value());
}

}
