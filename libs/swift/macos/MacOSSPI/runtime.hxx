#pragma once

#include <concepts>
#include <cstddef>
#include <exception>
#include <functional>
#include <iterator>
#include <new>
#include <optional>
#include <string>
#include <string_view>
#include <type_traits>
#include <utility>

#import <Foundation/NSMethodSignature.h>
#import <Foundation/NSObject.h>
#import <Foundation/NSValue.h>
#include <objc/objc.h>
#include <os/log.h>

#pragma clang assume_nonnull begin

namespace spi {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONTAINMENT]

template <typename Failure, typename Operation, typename... Arguments>
    requires std::invocable<Operation, Arguments...> && std::is_nothrow_invocable_r_v<std::invoke_result_t<Operation, Arguments...>, Failure&>
auto invoke_or(Failure fallback, Operation&& operation, Arguments&&... arguments) noexcept -> std::invoke_result_t<Operation, Arguments...> {
    try {
        @autoreleasepool {
            try {
                return std::invoke(std::forward<Operation>(operation), std::forward<Arguments>(arguments)...);
            } catch (const std::bad_alloc&) {
                os_log_fault(OS_LOG_DEFAULT, "Native allocation failed");
            } catch (id __unsafe_unretained exception) {
                os_log_fault(OS_LOG_DEFAULT, "%{public}@", exception);
            } catch (const std::exception& exception) {
                const std::string reason{exception.what()};
                os_log_fault(OS_LOG_DEFAULT, "%{public}s", reason.c_str());
            } catch (...) {
                os_log_fault(OS_LOG_DEFAULT, "Unknown native exception");
            }
        }
    } catch (...) {
        os_log_fault(OS_LOG_DEFAULT, "Native exception during cleanup");
    }
    return fallback();
}

template <typename Operation, typename... Arguments>
    requires std::invocable<Operation, Arguments...>
auto contain(const std::invoke_result_t<Operation, Arguments...> fallback, Operation&& operation, Arguments&&... arguments) noexcept -> std::invoke_result_t<Operation, Arguments...> {
    return invoke_or([&fallback] noexcept { return fallback; }, std::forward<Operation>(operation), std::forward<Arguments>(arguments)...);
}

template <typename Operation, typename... Arguments>
    requires std::same_as<std::invoke_result_t<Operation, Arguments...>, void>
auto contain(Operation&& operation, Arguments&&... arguments) noexcept -> void {
    invoke_or([] static noexcept {}, std::forward<Operation>(operation), std::forward<Arguments>(arguments)...);
}

// --- [SIGNATURES]

template <typename Value>
auto encoding() -> std::string_view {
    return std::data(@encode(Value));
}

template <typename Result>
inline constexpr std::size_t result_width = sizeof(Result);

template <>
inline constexpr std::size_t result_width<void> = 0;

template <typename Result, typename... Arguments>
auto matches(NSMethodSignature* const _Nullable method) -> bool {
    constexpr std::size_t first = 2;
    return [method]<std::size_t... Index>(std::index_sequence<Index...>) {
        return method.numberOfArguments == first + sizeof...(Arguments) && (std::is_void_v<Result> || method.methodReturnLength == result_width<Result>)
               && method.methodReturnType == encoding<Result>() && (([method getArgumentTypeAtIndex:first + Index] == encoding<Arguments>()) && ...);
    }(std::index_sequence_for<Arguments...>{});
}

template <typename Result, typename... Arguments>
auto answering(const id _Nullable candidate, const SEL selector) -> id _Nullable {
    NSObject* const _Nullable receiver = candidate;
    return matches<Result, Arguments...>([receiver respondsToSelector:selector] ? [receiver methodSignatureForSelector:selector] : nil) ? receiver : nil;
}

template <typename Result, typename... Arguments>
auto implements(const Class _Nullable type, const SEL selector) -> bool {
    return [type instancesRespondToSelector:selector] && matches<Result, Arguments...>([type instanceMethodSignatureForSelector:selector]);
}

template <typename Value>
auto has_property(const Class _Nullable type, const SEL getter, const SEL setter) -> bool {
    return implements<Value>(type, getter) && implements<void, Value>(type, setter);
}

// --- [REPLIES]

template <typename... Arguments, std::invocable<id> Read>
auto reply(const id _Nullable receiver, const SEL selector, Read read) -> std::optional<std::invoke_result_t<Read, id>> {
    const id target = answering<std::invoke_result_t<Read, id>, Arguments...>(receiver, selector);
    return target != nil ? std::optional{read(target)} : std::nullopt;
}

template <typename... Arguments, std::invocable<id> Read>
auto boxed(const id _Nullable receiver, const SEL selector, Read read) noexcept -> NSNumber* _Nullable {
    return contain(nil, [&] {
        const auto value = reply<Arguments...>(receiver, selector, read);
        return value ? @(*value) : nil;
    });
}

template <typename Kind>
auto checked(NSObject* const _Nullable value) -> Kind* _Nullable {
    return static_cast<Kind*>([value isKindOfClass:[Kind class]] ? value : nil);
}

}

#pragma clang assume_nonnull end
