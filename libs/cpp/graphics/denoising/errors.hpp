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
    bool owned{true};
};

namespace graphics::denoising {

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr rasm_metal_error out_of_memory_error{.message = "out of memory", .owned = false};

// --- [MODELS] --------------------------------------------------------------------------

struct Failure {
    rasm_metal_status status;
    std::string message{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Value>
constexpr auto borrowed(Value* _Nullable found [[clang::lifetimebound]]) noexcept -> std::optional<Value&> {
    return found == nullptr ? std::nullopt : std::optional<Value&>{*found};
}

template <std::invocable Operation>
auto allocating(Operation operation) noexcept -> std::optional<std::invoke_result_t<Operation&>> try {
    return std::invoke(operation);
} catch (...) {
    return std::nullopt;
}

inline auto described_failure(rasm_metal_status status, std::string_view text) noexcept -> Failure {
    return allocating([&] { return Failure{.status = status, .message = std::string{text}}; }).value_or(Failure{.status = rasm_metal_status_out_of_memory});
}

inline auto report(std::optional<const rasm_metal_error* _Nullable&> error_out, Failure failure) noexcept -> rasm_metal_status {
    const bool requested = error_out && !failure.message.empty();
    auto owned = requested ? allocating([&] { return std::make_unique<const rasm_metal_error>(std::move(failure.message)); }) : std::nullopt;
    const auto* const reported = owned ? (*owned).release() : requested || failure.status == rasm_metal_status_out_of_memory ? &out_of_memory_error : nullptr;
    std::ranges::fill(error_out, reported);
    return reported == &out_of_memory_error ? rasm_metal_status_out_of_memory : failure.status;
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

template <std::invocable Operation>
auto boundary(std::optional<const rasm_metal_error* _Nullable&> error_out, Operation&& operation) noexcept {
    std::ranges::fill(error_out, nullptr);
    return contain(std::forward<Operation>(operation)).transform_error([&](Failure failure) noexcept { return report(error_out, std::move(failure)); });
}

}
