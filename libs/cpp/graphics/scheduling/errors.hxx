#pragma once

#include <algorithm>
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
#include <string>
#include <string_view>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "data/outcomes/borrowed.hxx"

#include "plan.h"
#include "queue.h"

#ifdef __OBJC__
#include <array>
#include <unordered_set>

#import <Foundation/Foundation.h>
#include <MacTypes.h>
#import <Metal/Metal.h>

#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/traversal.hxx"
#endif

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
enum class Fault : std::uint8_t { discarded, out_of_memory, unknown, timeout, invalid_access, submissions_refused };
#endif

struct Detail {
    std::string key;
    std::variant<double, std::string> value;
};

struct Failure {
    Cause cause;
    std::string message{};
    std::string place{};
    std::vector<std::shared_ptr<const void>> underlying{};
    std::vector<Detail> details{};
};

struct Rule {
    bool holds;
    Cause cause{Cause::invalid};
    std::string_view reason;
    std::string_view control{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto aligned(std::size_t length, std::size_t alignment) -> std::size_t { return std::saturating_add(length, (alignment - length % alignment) % alignment); }

template <typename Object>
auto filled(Object _Nullable object) -> std::optional<Object> {
    return object != nullptr ? std::optional<Object>{object} : std::nullopt;
}

inline auto stopped(std::optional<const std::uint32_t&> cancelled) -> bool {
    return cancelled.transform([](const std::uint32_t& flag) static { return __atomic_load_n(&flag, __ATOMIC_RELAXED) != 0U; }).value_or(false);
}

// --- [FAILURES]

inline auto failure(Cause cause, std::string message) -> std::unexpected<Failure> { return std::unexpected{Failure{.cause = cause, .message = std::move(message)}}; }

inline auto refused(const scheduling_refusal& refusal) -> std::unexpected<Failure> {
    const auto& [control, value, least, most, row, _] = refusal;
    const auto stated = [&](const char& first) {
        const std::string place{&first};
        const auto numbered = row != 0U ? std::optional{row - 1U} : std::nullopt;
        const auto location = numbered.transform([](std::uint32_t index) static { return std::format(" of row {}", index); }).value_or(std::string{});
        const auto limits = least <= most ? std::format("outside {} to {}", least, most) : std::string{"which is invalid"};
        Failure reason{
            .cause = Cause::invalid,
            .message = std::format("{}{} is {}, {}", place, location, value, limits),
            .place = place,
            .details = {
                {.key = SCHEDULING_ERROR_CONTROL_KEY, .value = place},
                {.key = SCHEDULING_ERROR_VALUE_KEY, .value = value},
                {.key = SCHEDULING_ERROR_LEAST_KEY, .value = least},
                {.key = SCHEDULING_ERROR_MOST_KEY, .value = most}
            }
        };
        std::ranges::for_each(numbered, [&](std::uint32_t index) { reason.details.emplace_back(SCHEDULING_ERROR_ROW_KEY, static_cast<double>(index)); });
        return std::unexpected{std::move(reason)};
    };
    const auto name = data::outcomes::borrowed(control);
    return name ? stated(*name) : failure(Cause::out_of_memory, "a plan does not fit in memory");
}

template <typename Object>
auto required(Object _Nullable made, std::string_view subject, Cause cause = Cause::failed) -> std::expected<Object, Failure> {
    return made != nullptr ? std::expected<Object, Failure>{made} : failure(cause, std::string{subject});
}

inline auto drained(const std::expected<void, Failure>& submitted, const std::expected<void, Failure>& completed) -> std::expected<void, Failure> {
    const auto both = [&] {
        const auto& first = submitted.error();
        const auto& last = completed.error();
        auto selected = first.cause == Cause::timed_out ? first : last;
        selected.message = std::format("{}. While completing the work, {}", first.message, last.message);
        selected.underlying = first.underlying;
        selected.underlying.append_range(last.underlying);
        return std::unexpected{std::move(selected)};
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

// --- [OBJECTIVE_C]

#ifdef __OBJC__

inline auto text(NSString* _Nullable held [[clang::lifetimebound]]) -> std::string_view { return data::outcomes::text_of(held.UTF8String); }

inline auto reported_fault(NSError* error) -> std::optional<Fault> {
    NSArray<NSErrorDomain>* const domains = @[ MTL4CommandQueueErrorDomain, MTLCommandBufferErrorDomain, @"IOGPUCommandQueueErrorDomain" ];
    const auto domain = [domains indexOfObject:error.domain];
    const auto among = [&](std::initializer_list<NSInteger> queue, std::initializer_list<NSInteger> commands, std::initializer_list<NSInteger> driver) {
        return std::ranges::contains(std::array{queue, commands, driver}[domain], error.code);
    };
    const auto reason = [&] {
        return among({MTL4CommandQueueErrorNotPermitted, MTL4CommandQueueErrorAccessRevoked}, {MTLCommandBufferErrorNotPermitted, MTLCommandBufferErrorAccessRevoked}, {4}) ? Fault::submissions_refused
               : among({}, {MTLCommandBufferErrorPageFault, MTLCommandBufferErrorInvalidResource}, {9, 10, 11, 16, 17})                                                     ? Fault::invalid_access
               : among({MTL4CommandQueueErrorTimeout}, {MTLCommandBufferErrorTimeout}, {2, 3, 14})                                                                          ? Fault::timeout
               : among({MTL4CommandQueueErrorOutOfMemory}, {MTLCommandBufferErrorOutOfMemory}, {8})                                                                         ? Fault::out_of_memory
               : among({}, {}, {5, 0x10A})                                                                                                                                  ? Fault::discarded
                                                                                                                                                                            : Fault::unknown;
    };
    return domain != NSNotFound ? std::optional{reason()} : std::nullopt;
}

inline auto fault_of(NSError* root) -> std::optional<Fault> {
    struct Frame {
        NSError* held;
        NSArray<NSError*>* causes;
        NSUInteger next{};
    };

    std::optional<Fault> worst;
    std::unordered_set<const void*> active;
    const auto enter = [&](NSError* held) {
        active.insert((__bridge const void*)held);
        return Frame{.held = held, .causes = held.underlyingErrors};
    };
    data::outcomes::walk(std::vector{enter(root)}, [&](std::vector<Frame> path) -> std::optional<std::vector<Frame>> {
        auto& frame = path.back();
        const auto fresh = [&](NSUInteger at) { return !active.contains((__bridge const void*)frame.causes[at]); };
        auto children = std::views::iota(frame.next, frame.causes.count) | std::views::filter(fresh);
        const auto follow = [&](NSUInteger at) {
            frame.next = at + 1U;
            path.push_back(enter(frame.causes[at]));
        };
        const auto finish = [&] {
            worst = std::max(worst, frame.next == 0U ? reported_fault(frame.held) : std::nullopt);
            active.erase((__bridge const void*)frame.held);
            path.pop_back();
        };
        children.empty() ? finish() : follow(children.front());
        return path.empty() ? std::nullopt : std::optional{std::move(path)};
    });
    return worst;
}

inline auto failure(NSError* _Nullable error, std::string_view subject, Cause cause = Cause::failed) -> std::unexpected<Failure> {
    const auto reason = [&] {
        switch (filled(error).and_then(fault_of).value_or(Fault::unknown)) {
        case Fault::discarded:
            return Cause::interrupted;
        case Fault::out_of_memory:
            return Cause::out_of_memory;
        case Fault::unknown:
            return cause;
        case Fault::invalid_access:
            return Cause::failed;
        case Fault::timeout:
        case Fault::submissions_refused:
            return Cause::timed_out;
        }
    };
    const auto retained = [](NSError* report) static { return std::shared_ptr<const void>{(__bridge_retained const void*)report, [](const void* held) static { CFRelease(held); }}; };
    return std::unexpected{Failure{
        .cause = reason(),
        .message = error != nil ? std::format("{}: {} ({} {})", subject, text(error.localizedDescription), text(error.domain), error.code) : std::string{subject},
        .underlying = {std::from_range, filled(error) | std::views::transform(retained)}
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

inline auto error_of(const Failure& refusal, NSMutableDictionary<NSErrorUserInfoKey, id>* const details = [NSMutableDictionary new]) -> NSError* {
    details[NSLocalizedDescriptionKey] = @(refusal.message.c_str());
    details[NSLocalizedFailureReasonErrorKey] = refusal.place.empty() ? nil : @(refusal.place.c_str());
    NSMutableArray<NSError*>* const others = [NSMutableArray new];
    std::ranges::for_each(refusal.underlying | std::views::drop(1), [&](const std::shared_ptr<const void>& report) { [others addObject:(__bridge NSError*)report.get()]; });
    details[NSUnderlyingErrorKey] = refusal.underlying.empty() ? nil : (__bridge NSError*)refusal.underlying.front().get();
    details[NSMultipleUnderlyingErrorsKey] = others.count != 0U ? others : nil;
    std::ranges::for_each(refusal.details, [&](const Detail& detail) {
        NSString* const key = @(detail.key.c_str());
        details[key] = detail.value.visit<id>(data::outcomes::Overloaded{[](double number) static { return @(number); }, [](const std::string& words) static { return @(words.c_str()); }});
    });
    return [NSError errorWithDomain:@SCHEDULING_ERROR_DOMAIN code:std::to_underlying(refusal.cause) userInfo:details];
}

template <typename Value, std::invocable<const Failure&> Describe>
auto reported(std::optional<void* _Nullable&> error, const std::expected<Value, Failure>& outcome, Describe describe) noexcept -> scheduling_status {
    std::ranges::for_each(error, [&](void* _Nullable& into) {
        const auto retained = [&] -> std::expected<void*, Failure> { return (__bridge_retained void*)std::invoke(describe, outcome.error()); };
        into = outcome ? nullptr : contain(retained).value_or(nullptr);
    });
    return outcome ? scheduling_status_done : static_cast<scheduling_status>(outcome.error().cause);
}

template <std::invocable Operation>
auto reported(void* _Nullable* _Nullable error, Operation operation) noexcept -> scheduling_status {
    return reported(data::outcomes::borrowed(error), contain(std::move(operation)), [](const Failure& refusal) static { return error_of(refusal); });
}

#endif

}

#pragma clang assume_nonnull end
