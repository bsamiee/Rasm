#include <Foundation/NSArray.h>
#include <Foundation/NSValue.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <expected>
#include <new>
#include <optional>
#include <stdexcept>

#include "rhino/values/boundary.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"

namespace rhino::values {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A foreign failure clears caller storage before entry and crosses the ABI with its reason", "[rhino][abi]") {
    const auto [fault, expected] = GENERATE(table<int (*)(), rhino_status>(
        {{[] [[noreturn]] -> int { throw std::bad_alloc{}; }, rhino_status_out_of_memory},
            {[] [[noreturn]] -> int { throw std::runtime_error{"host"}; }, rhino_status_failed},
            {[] [[noreturn]] -> int { throw 42; }, rhino_status_failed},
            {[] { return [[NSArray<NSNumber*> array] objectAtIndex:1].intValue; }, rhino_status_failed}}));
    int output = 37;
    int seen = -1;
    const auto status = boundary(std::optional<int&>{output}, [&]() -> std::expected<int, Rhino_error> {
        seen = output;
        return fault();
    });
    CHECK(status == expected);
    CHECK(seen == 0);
    CHECK(output == 0);
}

TEST_CASE("Missing input clears a stale result before refusing to enter the operation", "[rhino][abi]") {
    int output = 37;
    bool entered = false;
    const auto status = boundary(
        std::optional<int&>{output},
        [&](int& input) -> std::expected<int, Rhino_error> {
            entered = true;
            return input;
        },
        std::optional<int&>{});
    CHECK(status == rhino_status_invalid);
    CHECK_FALSE(entered);
    CHECK(output == 0);
}

}
