#pragma once

#ifdef __OBJC__
#include <Foundation/Foundation.h>
#include <MacTypes.h>
#include <Metal/Metal.h>
#endif

#include <algorithm>
#include <array>
#include <atomic>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <exception>
#include <expected>
#include <format>
#include <functional>
#include <initializer_list>
#include <memory>
#include <new>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/traversal.hpp"
#include "status.h"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Cause : std::uint8_t {
    failed = scheduling_status_failed,
    invalid = scheduling_status_invalid,
    missing = scheduling_status_missing,
    unsupported = scheduling_status_unsupported,
    out_of_memory = scheduling_status_out_of_memory,
    timed_out = scheduling_status_timed_out,
    diverged = scheduling_status_diverged,
    cancelled = scheduling_status_cancelled,
    interrupted = scheduling_status_interrupted
};

#ifdef __OBJC__
enum class Fault : std::uint8_t { unknown, discarded, out_of_memory, timeout, submissions_refused };
#endif

struct Detail {
    const char* key;
    std::variant<double, std::string> value;
};

struct Failure {
    Cause cause;
    std::string message{};
    std::string place{};
    std::shared_ptr<const void> underlying{};
    std::vector<Detail> details{};
};

struct Rule {
    bool holds;
    std::string_view reason;
    std::string_view control{};
    Cause cause{Cause::invalid};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ALIGNMENT]

constexpr auto aligned(std::size_t length, std::size_t alignment) -> std::size_t { return std::saturating_add(length, (alignment - length % alignment) % alignment); }

// --- [BOUNDARY_CONVERSIONS]

template <typename Item>
auto viewed(Item* _Nullable first [[clang::lifetimebound]], std::size_t length) -> std::span<Item> {
#pragma clang unsafe_buffer_usage begin
    return {first, first != nullptr ? length : 0U};
#pragma clang unsafe_buffer_usage end
}

template <typename Object>
auto filled(Object _Nullable object) -> std::optional<Object> {
    return object != nullptr ? std::optional<Object>{object} : std::nullopt;
}

// --- [CANCELLATION]

inline auto stopped(std::optional<const std::uint32_t&> cancelled) -> bool {
    return cancelled.transform([](const std::uint32_t& flag) static { return __atomic_load_n(&flag, __ATOMIC_RELAXED) != 0U; }).value_or(false);
}

// --- [FAILURES]

inline auto failure(Cause cause, std::string message) -> std::unexpected<Failure> { return std::unexpected{Failure{.cause = cause, .message = std::move(message)}}; }

template <typename Object>
auto required(Object _Nullable made, std::string_view subject, Cause cause = Cause::failed) -> std::expected<Object, Failure> {
    return made != nullptr ? std::expected<Object, Failure>{made} : failure(cause, std::string{subject});
}

inline auto drained(const std::expected<void, Failure>& submitted, const std::expected<void, Failure>& completed) -> std::expected<void, Failure> {
    const auto both = [&] {
        const auto& first = submitted.error();
        const auto& last = completed.error();
        return failure(first.cause == Cause::timed_out ? first.cause : last.cause, std::format("{}. While completing the work, {}", first.message, last.message));
    };
    const auto& outcome = submitted ? completed : submitted;
    return !submitted && !completed ? both() : outcome;
}

inline auto valid(std::initializer_list<Rule> rules) -> std::expected<void, Failure> {
    const auto* const broken = std::ranges::find(rules, false, &Rule::holds);
    const auto refused = [](const Rule& rule) static {
        const std::string control{rule.control};
        const auto named = [&] {
            return Failure{.cause = rule.cause, .message = std::format("{} {}", control, rule.reason), .place = control, .details = {Detail{.key = SCHEDULING_ERROR_CONTROL_KEY, .value = control}}};
        };
        return std::unexpected{control.empty() ? Failure{.cause = rule.cause, .message = std::string{rule.reason}} : named()};
    };
    return broken != rules.end() ? refused(*broken) : std::expected<void, Failure>{};
}

// --- [EXCEPTION_BOUNDARIES]

#ifndef __OBJC__
inline namespace portable {

template <std::invocable Operation>
auto contain(Operation operation) noexcept -> std::invoke_result_t<Operation> try {
    return std::invoke(std::move(operation));
} catch (const std::bad_alloc&) {
    return std::unexpected{Failure{.cause = Cause::out_of_memory}};
} catch (const std::exception& exception) {
    return failure(Cause::failed, exception.what());
} catch (...) {
    return std::unexpected{Failure{.cause = Cause::failed}};
}

}
#endif

template <typename Error, typename Status, std::size_t Count>
    requires(Count > std::to_underlying(Cause::timed_out))
auto answered(std::optional<const Error* _Nullable&> error, std::expected<void, Failure> outcome, const std::array<Status, Count>& statuses) noexcept -> Status {
    const auto index = outcome ? 0U : std::to_underlying(outcome.error().cause);
    const auto status = statuses[index < statuses.size() ? index : 1U];
    std::ranges::for_each(error, [&](const Error* _Nullable& into) { into = outcome ? nullptr : new(std::nothrow) Error{.status = status, .message = std::exchange(outcome.error().message, {})}; });
    return status;
}

// --- [OBJECTIVE_C]

#ifdef __OBJC__
inline auto text(NSString* _Nullable held) -> std::string_view {
    const char* const found = held.UTF8String;
    return found != nullptr ? std::string_view{found} : std::string_view{};
}

inline auto fault_of(NSError* _Nullable error) -> Fault {
    const auto code = error.code;
    const bool queue = [error.domain isEqualToString:MTL4CommandQueueErrorDomain];
    const bool commands = [error.domain isEqualToString:MTLCommandBufferErrorDomain];
    const bool driver = [error.domain isEqualToString:@"IOGPUCommandQueueErrorDomain"];
    const bool discarded = driver && code == 5;
    const bool revoked = (queue && code == MTL4CommandQueueErrorAccessRevoked) || (commands && code == MTLCommandBufferErrorAccessRevoked) || (driver && code == 4);
    const bool stalled = (queue && code == MTL4CommandQueueErrorTimeout) || (commands && code == MTLCommandBufferErrorTimeout) || (driver && (code == 2 || code == 3 || code == 14));
    const bool exhausted = (queue && code == MTL4CommandQueueErrorOutOfMemory) || (commands && code == MTLCommandBufferErrorOutOfMemory) || (driver && code == 8);
    auto found = std::max(
        {revoked ? Fault::submissions_refused : Fault::unknown,
            stalled ? Fault::timeout : Fault::unknown,
            exhausted ? Fault::out_of_memory : Fault::unknown,
            discarded ? Fault::discarded : Fault::unknown});
    [error.underlyingErrors enumerateObjectsUsingBlock:[&](NSError* inner, NSUInteger, BOOL*) { found = std::max(found, fault_of(inner)); }];
    return found;
}

inline auto failure(NSError* _Nullable error, std::string_view subject, Cause cause = Cause::failed) -> std::unexpected<Failure> {
    const auto reason = [&] {
        switch (fault_of(error)) {
        case Fault::unknown:
            return cause;
        case Fault::discarded:
            return Cause::interrupted;
        case Fault::out_of_memory:
            return Cause::out_of_memory;
        case Fault::timeout:
        case Fault::submissions_refused:
            return Cause::timed_out;
        }
    };
    constexpr auto release = [](const void* held) static { CFRelease(held); };
    return std::unexpected{Failure{
        .cause = reason(),
        .message = error != nil ? std::format("{}: {} ({} {})", subject, text(error.localizedDescription), text(error.domain), error.code) : std::string{subject},
        .underlying = error != nil ? std::shared_ptr<const void>{(__bridge_retained const void*)error, release} : nullptr
    }};
}

template <typename Object>
auto required(Object _Nullable made, NSError* _Nullable error, std::string_view subject, Cause cause = Cause::failed) -> std::expected<Object, Failure> {
    return made != nil ? std::expected<Object, Failure>{made} : failure(error, subject, cause);
}

inline namespace objective_c {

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

}

inline auto error_of(const Failure& refusal) -> NSError* {
    NSMutableDictionary<NSErrorUserInfoKey, id>* const details = [NSMutableDictionary new];
    details[NSLocalizedDescriptionKey] = @(refusal.message.c_str());
    details[NSLocalizedFailureReasonErrorKey] = refusal.place.empty() ? nil : @(refusal.place.c_str());
    details[NSUnderlyingErrorKey] = (__bridge NSError*)refusal.underlying.get();
    std::ranges::for_each(refusal.details, [&](const Detail& detail) {
        NSString* const key = @(detail.key);
        details[key] = detail.value.visit<id>(data::outcomes::Overloaded{[](double number) static { return @(number); }, [](const std::string& words) static { return @(words.c_str()); }});
    });
    return [NSError errorWithDomain:@SCHEDULING_ERROR_DOMAIN code:std::to_underlying(refusal.cause) userInfo:details];
}

template <std::invocable Operation>
auto reported(void* _Nullable* _Nullable error, Operation operation) noexcept -> scheduling_status {
    const auto outcome = contain(std::move(operation));
    std::ranges::for_each(data::outcomes::borrowed(error), [&](void* _Nullable& into) { into = outcome ? nullptr : (__bridge_retained void*)error_of(outcome.error()); });
    return outcome ? scheduling_status_done : static_cast<scheduling_status>(outcome.error().cause);
}

template <std::invocable Operation>
auto exclusive(std::atomic_flag& active, Operation operation) -> std::invoke_result_t<Operation> {
    const auto perform = [&] {
        constexpr auto release = [](std::atomic_flag* flag) static { flag->clear(std::memory_order_release); };
        const std::unique_ptr<std::atomic_flag, decltype(release)> held{&active, release};
        return contain(std::move(operation));
    };
    return active.test_and_set(std::memory_order_acquire) ? failure(Cause::invalid, "an active encoder cannot be reentered") : perform();
}
#endif

}

#pragma clang assume_nonnull end
