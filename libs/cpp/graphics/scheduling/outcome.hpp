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
#include <type_traits>
#include <utility>

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Cause : std::uint8_t { failed, invalid, missing, unsupported, out_of_memory, endless };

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

inline auto named(const std::string& name) -> NSString* { return [NSString stringWithFormat:@"%s", name.c_str()]; }

// --- [FAILURES]

inline auto failure(Cause cause, std::string message) -> std::unexpected<Failure> { return std::unexpected{Failure{.cause = cause, .message = std::move(message)}}; }

inline auto failure(NSError* _Nullable error, std::string_view subject, Cause cause = Cause::failed) -> std::unexpected<Failure> {
    const bool queued = [error.domain isEqualToString:MTL4CommandQueueErrorDomain];
    const bool buffered = [error.domain isEqualToString:MTLCommandBufferErrorDomain];
    const bool exhausted = (queued && error.code == MTL4CommandQueueErrorOutOfMemory) || (buffered && error.code == MTLCommandBufferErrorOutOfMemory);
    const bool overdue = (queued && error.code == MTL4CommandQueueErrorTimeout) || (buffered && error.code == MTLCommandBufferErrorTimeout);
    return failure(exhausted ? Cause::out_of_memory : overdue ? Cause::endless : cause, error != nil ? std::format("{}: {}", subject, text(error.localizedDescription)) : std::string{subject});
}

template <typename Object>
auto required(Object _Nullable made, NSError* _Nullable error, std::string_view subject, Cause cause = Cause::failed) -> Outcome<Object> {
    return made != nil ? Outcome<Object>{made} : failure(error, subject, cause);
}

template <std::ranges::input_range Items, typename Step>
auto each(Items&& items, Step step) -> Outcome<> {
    Outcome<> held{};
    const bool whole = std::ranges::all_of(std::forward<Items>(items), [&](auto&& item) -> bool {
        held = std::invoke(step, std::forward<decltype(item)>(item));
        return held.has_value();
    });
    return whole ? Outcome<>{} : held;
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
    error != nullptr ? void(*error = outcome ? nullptr : new (std::nothrow) Error{.status = status, .message = std::move(outcome.error().message)}) : void();
    return status;
}

}

#pragma clang assume_nonnull end
