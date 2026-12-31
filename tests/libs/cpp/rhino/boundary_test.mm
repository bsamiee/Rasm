#include <expected>
#include <new>
#include <optional>
#include <stdexcept>
#include <variant>

#import <Foundation/NSArray.h>
#import <Foundation/NSValue.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <objc/NSObjCRuntime.h>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/overloaded.hxx"
#include "rhino/arguments.hxx"
#include "rhino/boundary.hxx"
#include "rhino/errors.h"
#include "rhino/errors.hxx"
#include "testing/string_makers.hxx"

using data::outcomes::borrowed;
using data::outcomes::Overloaded;

namespace rhino::values {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A foreign failure clears caller storage before entry and crosses the ABI with its reason", "[rhino][abi]") {
    const auto [fault, expected] = GENERATE(table<std::variant<std::bad_alloc, std::runtime_error, int, NSUInteger>, rhino_status>(
        {{std::bad_alloc{}, rhino_status_out_of_memory}, {std::runtime_error{"host"}, rhino_status_failed}, {42, rhino_status_failed}, {NSUInteger{1U}, rhino_status_failed}}));
    CAPTURE(fault.index());
    int output = 37;
    std::optional<int> seen;
    const auto status = boundary(borrowed(&output), [&] -> std::expected<int, Rhino_error> {
        seen = output;
        return fault.visit(Overloaded{
            [](NSUInteger index) static {
                NSArray<NSNumber*>* const empty = @[];
                return empty[index].intValue;
            },
            [] [[noreturn]] (const auto& exception) static -> int { throw exception; }
        });
    });
    CHECK(status == expected);
    CHECK(seen == 0);
    CHECK(output == 0);
}

TEST_CASE("Missing input clears a stale result before refusing to enter the operation", "[rhino][abi]") {
    int output = 37;
    bool entered = false;
    const auto status = boundary(
        borrowed(&output),
        [&](int& input) -> std::expected<int, Rhino_error> {
            entered = true;
            return input;
        },
        std::optional<int&>{});
    CHECK(status == rhino_status_invalid);
    CHECK_FALSE(entered);
    CHECK(output == 0);
}

TEST_CASE("A refusal thrown inside a boundary reaches the caller as its own status", "[rhino][abi]") {
    const auto [refusal, expected] = GENERATE(table<Rhino_error, rhino_status>(
        {{Rhino_error::declined, rhino_status_declined}, {Rhino_error::out_of_range, rhino_status_out_of_range}, {Rhino_error::out_of_memory, rhino_status_out_of_memory}}));
    CAPTURE(refusal);
    const auto status = boundary([refusal] [[noreturn]] -> std::expected<void, Rhino_error> { throw std::bad_expected_access<Rhino_error>{refusal}; });
    CHECK(status == expected);
}

}
