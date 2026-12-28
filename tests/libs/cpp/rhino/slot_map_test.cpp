#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>

#include <filesystem>
#include <optional>
#include <ranges>
#include <string>

#include "slot_map_fuzzer.hpp"
#include "testing/corpus.hpp"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A slot map and its model agree after every call of each recorded run", "[rhino][replay]") {
    const auto path = GENERATE(from_range(test::seeds_of("slot_map_fuzzer_seed_corpus")));
    const auto bytes = test::bytes_of(path);
    INFO("Seed " << (path.u8string() | std::ranges::to<std::string>()));
    REQUIRE_FALSE(bytes.empty());
    CHECK(rhino::values::violation(bytes) == std::nullopt);
}
