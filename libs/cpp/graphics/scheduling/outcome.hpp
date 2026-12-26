#pragma once

#import <Foundation/Foundation.h>
#include <MacTypes.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <exception>
#include <expected>
#include <format>
#include <functional>
#include <new>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <type_traits>
#include <utility>
#include <vector>

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Cause : std::uint8_t { failed, invalid, missing, unsupported, out_of_memory, endless };

enum class Fault : std::uint8_t { timeout = 2, hang = 3, submissions_refused = 4, out_of_memory = 8, display_delayed = 14 };

struct Failure {
    Cause cause;
    std::string message{};
};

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

template <typename Item>
constexpr auto target_of(Item* _Nullable place [[clang::lifetimebound]]) -> std::optional<Item&> {
    return place != nullptr ? std::optional<Item&>{*place} : std::nullopt;
}

template <typename Item>
auto viewed(Item* _Nullable first [[clang::lifetimebound]], std::size_t length) -> std::span<Item> {
#pragma clang unsafe_buffer_usage begin
    return {first, first != nullptr ? length : 0U};
#pragma clang unsafe_buffer_usage end
}

template <std::convertible_to<id> Object>
auto filled(Object _Nullable object) -> std::optional<Object> {
    return object != nil ? std::optional{object} : std::nullopt;
}

// --- [FAILURES]

inline auto failure(Cause cause, std::string message) -> std::unexpected<Failure> { return std::unexpected{Failure{.cause = cause, .message = std::move(message)}}; }

inline auto faults_of(NSError* _Nullable error) -> std::vector<NSInteger> {
    std::vector<NSInteger> found{};
    [error.underlyingErrors enumerateObjectsUsingBlock:[&](NSError* inner, NSUInteger, BOOL*) { found.append_range(faults_of(inner)); }];
    return found.empty() && [error.domain isEqualToString:@"IOGPUCommandQueueErrorDomain"] ? std::vector{error.code} : found;
}

inline auto failure(NSError* _Nullable error, std::string_view subject, Cause cause = Cause::failed) -> std::unexpected<Failure> {
    const auto faults = faults_of(error);
    const auto met = [&](auto... kinds) { return (... || std::ranges::contains(faults, std::to_underlying(kinds))); };
    const auto found = met(Fault::timeout, Fault::hang, Fault::display_delayed, Fault::submissions_refused) ? Cause::endless : met(Fault::out_of_memory) ? Cause::out_of_memory : cause;
    const auto listed = faults.empty() ? std::string{} : std::format(" (GPU faults {})", faults);
    return failure(found, error != nil ? std::format("{}: {}{}", subject, text(error.localizedDescription), listed) : std::string{subject});
}

template <typename Object>
auto required(Object _Nullable made, NSError* _Nullable error, std::string_view subject, Cause cause = Cause::failed) -> std::expected<Object, Failure> {
    return made != nil ? std::expected<Object, Failure>{made} : failure(error, subject, cause);
}

template <std::ranges::input_range Items, typename Step>
auto each(Items&& items, Step step) -> std::invoke_result_t<Step&, std::ranges::range_reference_t<Items>> {
    auto&& source = std::forward<Items>(items);
    auto item = std::ranges::begin(source);
    const auto last = std::ranges::end(source);
    std::invoke_result_t<Step&, std::ranges::range_reference_t<Items>> held{};
    while (held && item != last) {
        held = std::invoke(step, *item).transform([&item] { std::ranges::advance(item, 1); });
    }
    return held;
}

template <std::copyable State, std::invocable<const State&> Step>
auto settled(State state, Step step) -> State {
    while (const std::optional<State> next = std::invoke(step, state)) {
        state = *next;
    }
    return state;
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
auto answered(std::optional<const Error* _Nullable&> error, std::expected<void, Failure> outcome, const std::array<Status, causes + 1U>& statuses) noexcept -> Status {
    const auto status = outcome ? statuses.front() : statuses[std::to_underlying(outcome.error().cause) + 1U];
    std::ranges::for_each(error, [&](const Error* _Nullable& into) { into = outcome ? nullptr : new(std::nothrow) Error{.status = status, .message = std::exchange(outcome.error().message, {})}; });
    return status;
}

}

#pragma clang assume_nonnull end
