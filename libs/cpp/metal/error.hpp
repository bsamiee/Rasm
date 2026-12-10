#pragma once

#import <Foundation/NSException.h>

#include <concepts>
#include <expected>
#include <functional>
#include <memory>
#include <new>
#include <optional>
#include <string>
#include <type_traits>
#include <utility>

#include "metal/bridge.h"

// --- [ERRORS] --------------------------------------------------------------------------

struct rasm_metal_error {
    std::string message{};
};

namespace rasm::metal {

// --- [MODELS] --------------------------------------------------------------------------

struct Metal_failure {
    rasm_metal_status status;
    std::string message{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto allocate_error(std::string message) noexcept -> std::unique_ptr<rasm_metal_error> {
    return message.empty() ? std::unique_ptr<rasm_metal_error>{} : std::unique_ptr<rasm_metal_error>{new(std::nothrow) rasm_metal_error{std::move(message)}};
}

template <typename Value>
constexpr auto borrowed(Value* _Nullable found [[clang::lifetimebound]]) noexcept -> std::optional<Value&> {
    return found == nullptr ? std::nullopt : std::optional<Value&>{*found};
}

inline auto write_error(std::optional<rasm_metal_error* _Nullable&> error_out, std::string message) noexcept -> void {
    if (error_out) {
        *error_out = allocate_error(std::move(message)).release();
    }
}

inline auto outcome_of(std::optional<rasm_metal_error* _Nullable&> error_out, std::expected<void, Metal_failure> result) noexcept -> rasm_metal_status {
    if (result) {
        return rasm_metal_status_done;
    }
    auto failure = std::move(result).error();
    write_error(error_out, std::move(failure.message));
    return failure.status;
}

template <typename Value>
inline auto outcome_of(std::optional<rasm_metal_error* _Nullable&> error_out, std::expected<Value, Metal_failure> result) noexcept -> Value {
    if (result) {
        return *result;
    }
    write_error(error_out, std::move(result).error().message);
    return Value{nullptr};
}

template <std::invocable Operation, typename Result = std::invoke_result_t<Operation&>>
auto boundary(std::optional<rasm_metal_error* _Nullable&> error_out, Operation&& operation) noexcept
    -> std::conditional_t<std::is_void_v<typename Result::value_type>, rasm_metal_status, typename Result::value_type> {
    if (error_out) {
        *error_out = nullptr;
    }
    @autoreleasepool {
        try {
            @try {
                return outcome_of(error_out, std::invoke(std::forward<Operation>(operation)));
            } @catch (NSException* exception) {
                NSString* const reason = exception.reason;
                const char* const text = reason != nil ? reason.UTF8String : exception.name.UTF8String;
                return outcome_of(error_out,
                                  Result{std::unexpected{Metal_failure{.status = rasm_metal_status_failed, .message = text != nullptr ? std::string{text} : std::string{"Objective-C exception"}}}});
            }
        } catch (const std::bad_alloc&) {
            return outcome_of(error_out, Result{std::unexpected{Metal_failure{.status = rasm_metal_status_out_of_memory}}});
        } catch (const std::exception& ex) {
            return outcome_of(error_out, Result{std::unexpected{Metal_failure{.status = rasm_metal_status_failed, .message = ex.what()}}});
        } catch (...) {
            return outcome_of(error_out, Result{std::unexpected{Metal_failure{.status = rasm_metal_status_failed}}});
        }
    }
}

}
