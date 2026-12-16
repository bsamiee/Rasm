#pragma once

#import <Foundation/NSException.h>
#import <Foundation/NSString.h>

#include <algorithm>
#include <concepts>
#include <expected>
#include <exception>
#include <functional>
#include <new>
#include <optional>
#include <string>
#include <string_view>
#include <type_traits>
#include <utility>

#include "graphics/denoising/denoiser.h"

// --- [ERRORS] --------------------------------------------------------------------------

struct metal_error {
    std::string message{};
};

namespace graphics::denoising {

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr metal_error out_of_memory_error{.message = "out of memory"};

// --- [MODELS] --------------------------------------------------------------------------

struct Failure {
    metal_status status;
    std::string message{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Value>
constexpr auto borrowed(Value* _Nullable found [[clang::lifetimebound]]) noexcept -> std::optional<Value&> {
    return found == nullptr ? std::nullopt : std::optional<Value&>{*found};
}

inline auto described_failure(metal_status status, std::string_view text) noexcept -> Failure try {
    return {.status = status, .message = std::string{text}};
} catch (...) {
    return {.status = metal_status_out_of_memory};
}

template <std::invocable Operation>
auto contain(Operation&& operation) noexcept -> std::invoke_result_t<Operation&> {
    @autoreleasepool {
        try {
            return std::invoke(std::forward<Operation>(operation));
        } catch (NSException* __unsafe_unretained exception) {
            const char* const text = (exception.reason != nil ? exception.reason : exception.name).UTF8String;
            return std::unexpected{described_failure(metal_status_failed, text != nullptr ? text : "Objective-C exception")};
        } catch (const std::bad_alloc&) {
            return std::unexpected{Failure{.status = metal_status_out_of_memory}};
        } catch (const std::exception& ex) {
            return std::unexpected{described_failure(metal_status_failed, ex.what())};
        } catch (...) {
            return std::unexpected{described_failure(metal_status_failed, "unknown native exception")};
        }
    }
}

template <std::invocable Operation>
auto boundary(const metal_error* _Nullable* _Nullable error, Operation&& operation) noexcept {
    const auto output = borrowed(error);
    std::ranges::fill(output, nullptr);
    return contain(std::forward<Operation>(operation)).transform_error([&](Failure failure) noexcept {
        const auto report = [&]() noexcept -> const metal_error* {
            return failure.message.empty() ? nullptr : new (std::nothrow) metal_error{std::move(failure.message)};
        };
        const auto* const message = output ? report() : nullptr;
        std::ranges::fill(output, message != nullptr ? message : &out_of_memory_error);
        return output && message == nullptr ? metal_status_out_of_memory : failure.status;
    });
}

}
