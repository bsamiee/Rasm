#pragma once

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstdint>
#include <exception>
#include <expected>
#include <format>
#include <functional>
#include <new>
#include <ranges>
#include <string>
#include <string_view>
#include <tuple>
#include <type_traits>
#include <utility>
#include <vector>
#include <MacTypes.h>
#include <cstddef>

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Cause : std::uint8_t { failed, invalid, missing, unsupported, out_of_memory, endless };

enum class Fault : std::int64_t { timeout = 2, hang = 3, submissions_refused = 4, out_of_memory = 8, display_delayed = 14 };

struct Failure {
    Cause cause;
    std::string message{};
};

template <typename Value = void>
using Outcome = std::expected<Value, Failure>;

template <typename... Arms>
struct Overloaded : Arms... {
    using Arms::operator()...;
};

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr auto causes = std::to_underlying(Cause::endless) + 1UZ;

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto aligned(std::size_t length, std::size_t alignment) -> std::size_t { return (length + alignment - 1U) / alignment * alignment; }

inline auto text(NSString* _Nullable held) -> std::string_view {
    const char* const found = held.UTF8String;
    return found != nullptr ? std::string_view{found} : std::string_view{};
}

// --- [FAILURES]

inline auto failure(Cause cause, std::string message) -> std::unexpected<Failure> { return std::unexpected{Failure{.cause = cause, .message = std::move(message)}}; }

inline auto faults_of(NSError* _Nullable error) -> std::vector<Fault> {
    std::vector<Fault> found{};
    [error.underlyingErrors enumerateObjectsUsingBlock:[&](NSError* inner, NSUInteger, BOOL*) { found.append_range(faults_of(inner)); }];
    const bool leaf = found.empty() && [error.domain isEqualToString:@"IOGPUCommandQueueErrorDomain"];
    leaf ? found.push_back(static_cast<Fault>(error.code)) : void();
    return found;
}

inline auto failure(NSError* _Nullable error, std::string_view subject, Cause cause = Cause::failed) -> std::unexpected<Failure> {
    const auto faults = faults_of(error);
    const auto met = [&](auto... kinds) { return (... || std::ranges::contains(faults, kinds)); };
    const auto found = met(Fault::timeout, Fault::hang, Fault::display_delayed, Fault::submissions_refused) ? Cause::endless : met(Fault::out_of_memory) ? Cause::out_of_memory : cause;
    const auto codes = faults | std::views::transform([](Fault fault) static { return std::to_underlying(fault); });
    const auto listed = faults.empty() ? std::string{} : std::format(" (GPU faults {})", codes);
    return failure(found, error != nil ? std::format("{}: {}{}", subject, text(error.localizedDescription), listed) : std::string{subject});
}

template <typename Object>
auto required(Object _Nullable made, NSError* _Nullable error, std::string_view subject, Cause cause = Cause::failed) -> Outcome<Object> {
    return made != nil ? Outcome<Object>{made} : failure(error, subject, cause);
}

template <std::ranges::input_range Items, typename Step>
auto each(Items&& items, Step step) -> Outcome<> {
    Outcome<> held{};
    std::ignore = std::ranges::all_of(std::forward<Items>(items), [&](auto&& item) -> bool {
        held = std::invoke(step, std::forward<decltype(item)>(item));
        return held.has_value();
    });
    return held;
}

// --- [BOUNDARY]

template <std::invocable Operation>
auto contain(Operation operation) noexcept -> std::invoke_result_t<Operation> try {
    @autoreleasepool {
        try {
            return std::invoke(std::move(operation));
        } catch (NSException* __unsafe_unretained exception) {
            return failure([exception.name isEqualToString:NSMallocException] ? Cause::out_of_memory : Cause::failed, std::string{text(exception.description)});
        } catch (const std::bad_alloc&) {
            return std::unexpected{Failure{.cause = Cause::out_of_memory}};
        } catch (const std::exception& exception) {
            return failure(Cause::failed, exception.what());
        }
    }
} catch (...) {
    return std::unexpected{Failure{.cause = Cause::failed}};
}

template <typename Error, typename Status>
auto answered(const Error* _Nullable* _Nullable error, Outcome<> outcome, const std::array<Status, causes + 1U>& statuses) noexcept -> Status {
    const auto status = outcome ? statuses.front() : statuses[std::to_underlying(outcome.error().cause) + 1U];
    error != nullptr ? void(*error = outcome ? nullptr : new(std::nothrow) Error{.status = status, .message = std::move(outcome.error().message)}) : void();
    return status;
}

}

#pragma clang assume_nonnull end
