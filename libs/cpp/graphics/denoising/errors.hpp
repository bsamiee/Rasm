#pragma once

#import <Foundation/NSException.h>
#import <Foundation/NSString.h>

#include <algorithm>
#include <concepts>
#include <expected>
#include <functional>
#include <memory>
#include <new>
#include <optional>
#include <string>
#include <string_view>
#include <type_traits>
#include <utility>

#include "graphics/denoising/denoiser.h"

// --- [ERRORS] --------------------------------------------------------------------------

struct rasm_metal_error {
    std::string message{};
};

namespace graphics::denoising {

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr rasm_metal_error out_of_memory_error{.message = "out of memory"};

// --- [MODELS] --------------------------------------------------------------------------

struct Failure {
    rasm_metal_status status;
    std::string message{};
};

template <typename... Arms>
struct Overloaded : Arms... {
    using Arms::operator()...;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Value>
constexpr auto borrowed(Value* _Nullable found [[clang::lifetimebound]]) noexcept -> std::optional<Value&> {
    return found == nullptr ? std::nullopt : std::optional<Value&>{*found};
}

inline auto described_failure(rasm_metal_status status, std::string_view text) noexcept -> Failure try {
    return Failure{.status = status, .message = std::string{text}};
} catch (...) {
    return Failure{.status = rasm_metal_status_out_of_memory};
}

inline auto owned_error(std::string& message) noexcept -> const rasm_metal_error& try {
    return *std::make_unique<const rasm_metal_error>(std::move(message)).release();
} catch (...) {
    return out_of_memory_error;
}

inline auto report(std::optional<const rasm_metal_error* _Nullable&> error_out, Failure& failure) noexcept -> rasm_metal_status {
    const rasm_metal_error* const error = error_out && !failure.message.empty()                 ? &owned_error(failure.message)
                                          : failure.status == rasm_metal_status_out_of_memory ? &out_of_memory_error
                                                                                              : nullptr;
    std::ranges::fill(error_out, error);
    return error == &out_of_memory_error ? rasm_metal_status_out_of_memory : failure.status;
}

template <std::invocable Operation>
auto contain(Operation&& operation) noexcept -> std::invoke_result_t<Operation&> {
    @autoreleasepool {
        try {
            return std::invoke(std::forward<Operation>(operation));
        } catch (NSException* __unsafe_unretained exception) {
            const char* const text = (exception.reason != nil ? exception.reason : exception.name).UTF8String;
            return std::unexpected{described_failure(rasm_metal_status_failed, text != nullptr ? text : "Objective-C exception")};
        } catch (const std::bad_alloc&) {
            return std::unexpected{Failure{.status = rasm_metal_status_out_of_memory}};
        } catch (const std::exception& ex) {
            return std::unexpected{described_failure(rasm_metal_status_failed, ex.what())};
        } catch (...) {
            return std::unexpected{Failure{.status = rasm_metal_status_failed}};
        }
    }
}

template <std::invocable Operation, typename Value = std::invoke_result_t<Operation&>::value_type>
auto boundary(std::optional<const rasm_metal_error* _Nullable&> error_out, Operation&& operation) noexcept -> std::conditional_t<std::is_void_v<Value>, rasm_metal_status, Value> {
    std::ranges::fill(error_out, nullptr);
    const auto outcome = contain(std::forward<Operation>(operation)).transform_error([&](Failure&& failure) noexcept { return report(error_out, failure); });
    return Overloaded{
        [](const std::expected<void, rasm_metal_status>& done) static noexcept { return done.error_or(rasm_metal_status_done); },
        []<typename Held>(const std::expected<Held, rasm_metal_status>& held) static noexcept { return held.value_or(nullptr); },
    }(outcome);
}

}
