#pragma once

#include <concepts>
#include <cstddef>
#include <exception>
#include <functional>
#include <iterator>
#include <optional>
#include <string_view>
#include <type_traits>
#include <utility>

#import <Foundation/NSMethodSignature.h>
#import <Foundation/NSObject.h>
#import <Foundation/NSString.h>
#import <objc/objc.h>
#include <os/log.h>

#pragma clang assume_nonnull begin

namespace spi {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Operation, typename... Arguments>
    requires std::invocable<Operation, Arguments...>
auto invoke_or(std::invocable auto fallback, Operation&& operation, Arguments&&... arguments) noexcept -> std::invoke_result_t<Operation, Arguments...> try {
    @autoreleasepool {
        try {
            return std::invoke(std::forward<Operation>(operation), std::forward<Arguments>(arguments)...);
        } catch (id __unsafe_unretained exception) {
            os_log_fault(OS_LOG_DEFAULT, "%{public}@", exception);
        } catch (const std::exception& exception) {
            os_log_fault(OS_LOG_DEFAULT, "%{public}@", @(exception.what()));
        } catch (...) {
            os_log_fault(OS_LOG_DEFAULT, "Unknown native exception");
        }
        return fallback();
    }
} catch (...) {
    os_log_fault(OS_LOG_DEFAULT, "Native exception during cleanup");
    return fallback();
}

template <typename Operation, typename... Arguments>
    requires std::invocable<Operation, Arguments...>
auto contain(const std::invoke_result_t<Operation, Arguments...> fallback, Operation&& operation, Arguments&&... arguments) noexcept -> std::invoke_result_t<Operation, Arguments...> {
    return invoke_or([&fallback] { return fallback; }, std::forward<Operation>(operation), std::forward<Arguments>(arguments)...);
}

template <typename Operation, typename... Arguments>
    requires std::same_as<std::invoke_result_t<Operation, Arguments...>, void>
auto contain(Operation&& operation, Arguments&&... arguments) noexcept -> void {
    invoke_or([] static noexcept {}, std::forward<Operation>(operation), std::forward<Arguments>(arguments)...);
}

template <typename Value>
auto encoding() -> std::string_view {
    return std::data(@encode(Value));
}

template <typename Result, typename Argument = void>
auto matches(NSMethodSignature* const _Nullable method) -> bool {
    constexpr std::size_t first = 2;
    constexpr auto count = std::is_void_v<Argument> ? first : first + 1;
    return method.numberOfArguments == count && method.methodReturnType == encoding<Result>() && (std::is_void_v<Argument> || [method getArgumentTypeAtIndex:first] == encoding<Argument>());
}

auto signature(const auto receiver, const SEL selector) -> NSMethodSignature* _Nullable { return [receiver respondsToSelector:selector] ? [receiver methodSignatureForSelector:selector] : nil; }

template <typename Value>
auto returns_value(NSMethodSignature* const _Nullable method) -> bool {
    return matches<Value>(method) && method.methodReturnLength == sizeof(Value);
}

template <std::integral Value>
auto read_value(Value& result, std::invocable auto read) noexcept -> bool {
    return contain(std::nullopt, std::move(read))
        .transform([&result](const Value value) {
            result = value;
            return true;
        })
        .value_or(false);
}

template <std::integral Value, std::invocable Read>
    requires std::same_as<Value, std::invoke_result_t<Read>>
auto read_value(Value& result, NSObject* const receiver, const SEL getter, Read read) noexcept -> bool {
    return read_value(result, [&] { return returns_value<Value>(signature(receiver, getter)) ? std::optional{read()} : std::nullopt; });
}

}

#pragma clang assume_nonnull end
