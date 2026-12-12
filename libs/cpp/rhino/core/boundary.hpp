#pragma once

#include <CoreFoundation/CFString.h>
#import <Foundation/NSException.h>
#include <os/log.h>

#include <algorithm>
#include <concepts>
#include <exception>
#include <functional>
#include <new>
#include <optional>
#include <type_traits>
#include <utility>

#include "rhino/core/runtime.h"
#include "rhino/core/status.hpp"

namespace rasm::rhino {

// --- [ERRORS] --------------------------------------------------------------------------

[[gnu::cold]] inline auto logged(NSException* _Nonnull caught) noexcept -> rasm_rhino_status {
    os_log_error(OS_LOG_DEFAULT, "%{public}@: %{public}@", caught.name, caught.reason);
    return rasm_rhino_status_failed;
}

[[gnu::cold]] inline auto logged(const std::exception& caught, rasm_rhino_status status) noexcept -> rasm_rhino_status {
    NSString* const message = CFBridgingRelease(CFStringCreateWithCString(kCFAllocatorDefault, caught.what(), kCFStringEncodingUTF8));
    os_log_error(OS_LOG_DEFAULT, "%{public}@", message == nil ? @"C++ exception" : message);
    return status;
}

[[gnu::cold]] inline auto logged() noexcept -> rasm_rhino_status {
    os_log_error(OS_LOG_DEFAULT, "exception of an unknown type");
    return rasm_rhino_status_failed;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::invocable<rasm_rhino_status> Recover, std::invocable Operation>
auto pooled_catch(Recover&& recover, Operation&& operation) noexcept -> std::invoke_result_t<Operation&> {
    @autoreleasepool {
        try {
            @try {
                return std::invoke(std::forward<Operation>(operation));
            } @catch (NSException* caught) {
                return std::invoke(std::forward<Recover>(recover), logged(caught));
            }
        } catch (const std::bad_alloc& caught) {
            return std::invoke(std::forward<Recover>(recover), logged(caught, rasm_rhino_status_out_of_memory));
        } catch (const std::exception& caught) {
            return std::invoke(std::forward<Recover>(recover), logged(caught, rasm_rhino_status_failed));
        } catch (...) {
            return std::invoke(std::forward<Recover>(recover), logged());
        }
    }
}

template <std::invocable Operation>
auto contain(Operation&& operation) noexcept -> void {
    pooled_catch([](rasm_rhino_status) static noexcept {}, [&operation] { static_cast<void>(std::invoke(std::forward<Operation>(operation))); });
}

template <std::invocable Fallback, std::invocable Operation>
    requires std::convertible_to<std::invoke_result_t<Fallback&>, std::invoke_result_t<Operation&>>
auto contain(Fallback&& fallback, Operation&& operation) noexcept -> std::invoke_result_t<Operation&> {
    return pooled_catch([&fallback](rasm_rhino_status) -> std::invoke_result_t<Operation&> { return std::invoke(std::forward<Fallback>(fallback)); }, std::forward<Operation>(operation));
}

template <typename Fallback, std::invocable Operation>
    requires(!std::invocable<Fallback&>) && std::convertible_to<Fallback, std::invoke_result_t<Operation&>>
auto contain(Fallback&& fallback, Operation&& operation) noexcept -> std::invoke_result_t<Operation&> {
    return pooled_catch([&fallback](rasm_rhino_status) -> std::invoke_result_t<Operation&> { return std::forward<Fallback>(fallback); }, std::forward<Operation>(operation));
}

template <typename... Lent, std::invocable<Lent&...> Work>
auto boundary(Work&& work, std::optional<Lent&>... lent) noexcept -> rasm_rhino_status {
    return pooled_catch(std::identity{}, [&] { return (lent && ...) ? status_of(std::invoke(std::forward<Work>(work), *lent...)) : rasm_rhino_status_invalid; });
}

template <typename Out, typename... Lent, std::invocable<Lent&...> Work>
    requires std::is_trivially_copyable_v<Out>
auto boundary(std::optional<Out&> out, Work&& work, std::optional<Lent&>... lent) noexcept -> rasm_rhino_status {
    return pooled_catch(std::identity{}, [&] {
        std::ranges::for_each(out, [](Out& held) static noexcept { held = Out{}; });
        return (out && ... && lent) ? status_of(std::invoke(std::forward<Work>(work), *lent...), *out) : rasm_rhino_status_invalid;
    });
}

}
