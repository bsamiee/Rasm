#include <Foundation/NSArray.h>
#include <Foundation/NSValue.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <exception>
#include <expected>
#include <new>
#include <optional>
#include <stdexcept>

#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/outcomes.hpp"

namespace rhino::values {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A foreign failure clears caller storage before entry and crosses the ABI with its reason", "[rhino][abi]") {
    const auto [fault, expected] = GENERATE(table<std::exception_ptr, rhino_status>({
        {std::make_exception_ptr(std::bad_alloc{}), rhino_status_out_of_memory},
        {std::make_exception_ptr(std::runtime_error{"host"}), rhino_status_failed},
        {std::make_exception_ptr(42), rhino_status_failed},
        {nullptr, rhino_status_failed}
    }));
    int output = 37;
    int seen = -1;
    const auto status = boundary(std::optional<int&>{output}, [&]() -> std::expected<int, Rhino_error> {
        seen = output;
        return fault ? (std::rethrow_exception(fault), 0) : [[NSArray<NSNumber*> array] objectAtIndex:1].intValue;
    });
    CHECK(status == expected);
    CHECK(seen == 0);
    CHECK(output == 0);
}

TEST_CASE("Missing input clears a stale result before refusing to enter the operation", "[rhino][abi]") {
    int output = 37;
    bool entered = false;
    const auto status = boundary(std::optional<int&>{output}, [&](int& input) -> std::expected<int, Rhino_error> {
        entered = true;
        return input;
    }, std::optional<int&>{});
    CHECK(status == rhino_status_invalid);
    CHECK_FALSE(entered);
    CHECK(output == 0);
}

}
