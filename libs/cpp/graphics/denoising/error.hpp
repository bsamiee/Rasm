#pragma once

#import <Foundation/NSException.h>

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
    const char* _Nonnull message{""};
    std::string* _Nullable storage{nullptr};
};

namespace rasm::denoising {

// --- [MODELS] --------------------------------------------------------------------------

struct Failure {
    rasm_metal_status status;
    std::string message{};
};

struct Oom_sentinel {
    static inline constinit rasm_metal_error value{.message = "out of memory"};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto oom_error_sentinel() noexcept -> rasm_metal_error& { return Oom_sentinel::value; }

template <typename Value>
constexpr auto borrowed(Value* _Nullable found [[clang::lifetimebound]]) noexcept -> std::optional<Value&> {
    return found == nullptr ? std::nullopt : std::optional<Value&>{*found};
}

template <std::invocable Operation>
auto contain(Operation&& operation) noexcept -> void {
    const auto ignore = [] static noexcept {};
    @autoreleasepool {
        try {
            @try {
                std::invoke(std::forward<Operation>(operation));
            } @catch (...) {
                ignore();
            }
        } catch (...) {
            ignore();
        }
    }
}

template <std::invocable Operation>
auto recover_oom(Operation&& operation) noexcept -> std::optional<std::invoke_result_t<Operation&>> {
    try {
        return std::invoke(std::forward<Operation>(operation));
    } catch (...) {
        return std::nullopt;
    }
}

inline auto exception_failure(std::string_view text) noexcept -> Failure {
    auto copied = recover_oom([text] { return std::string{text}; });
    return copied ? Failure{.status = rasm_metal_status_failed, .message = std::move(*copied)} : Failure{.status = rasm_metal_status_out_of_memory};
}

inline auto allocate_error(std::string message, rasm_metal_status status) noexcept -> std::optional<rasm_metal_error&> {
    if (message.empty()) {
        return status == rasm_metal_status_out_of_memory ? std::optional<rasm_metal_error&>{oom_error_sentinel()} : std::nullopt;
    }
    const auto allocated = recover_oom([&] -> rasm_metal_error& {
        auto storage = std::make_unique<std::string>(std::move(message));
        auto created = std::make_unique<rasm_metal_error>(rasm_metal_error{.message = storage->c_str()});
        created->storage = storage.release();
        return *created.release();
    });
    return allocated ? allocated : std::optional<rasm_metal_error&>{oom_error_sentinel()};
}

inline auto write_error(std::optional<rasm_metal_error* _Nullable&> error_out, std::string message, rasm_metal_status status) noexcept -> void {
    if (error_out) {
        if (const auto allocated = allocate_error(std::move(message), status)) {
            *error_out = &*allocated;
        }
    }
}

inline auto outcome_of(std::optional<rasm_metal_error* _Nullable&> error_out, std::expected<void, Failure> result) noexcept -> rasm_metal_status {
    return std::move(result)
        .transform([] static noexcept { return rasm_metal_status_done; })
        .or_else([&](Failure failure) noexcept -> std::expected<rasm_metal_status, Failure> {
            write_error(error_out, std::move(failure.message), failure.status);
            return failure.status;
        })
        .value_or(rasm_metal_status_failed);
}

template <typename Value>
inline auto outcome_of(std::optional<rasm_metal_error* _Nullable&> error_out, std::expected<Value, Failure> result) noexcept -> Value {
    return std::move(result)
        .or_else([&](Failure failure) noexcept -> std::expected<Value, Failure> {
            write_error(error_out, std::move(failure.message), failure.status);
            return Value{nullptr};
        })
        .value_or(Value{nullptr});
}

template <std::invocable Operation, typename Result = std::invoke_result_t<Operation&>>
auto boundary(std::optional<rasm_metal_error* _Nullable&> error_out, Operation&& operation) noexcept
    -> std::conditional_t<std::is_void_v<typename Result::value_type>, rasm_metal_status, typename Result::value_type> {
    @autoreleasepool {
        for (auto& slot : error_out) {
            slot = nullptr;
        }
        try {
            @try {
                return outcome_of(error_out, std::invoke(std::forward<Operation>(operation)));
            } @catch (NSException* exception) {
                NSString* const reason = exception.reason;
                const char* const text = reason != nil ? reason.UTF8String : exception.name.UTF8String;
                return outcome_of(error_out, Result{std::unexpected{exception_failure(text != nullptr ? text : "Objective-C exception")}});
            }
        } catch (const std::bad_alloc&) {
            return outcome_of(error_out, Result{std::unexpected{Failure{.status = rasm_metal_status_out_of_memory}}});
        } catch (const std::exception& ex) {
            return outcome_of(error_out, Result{std::unexpected{exception_failure(ex.what())}});
        } catch (...) {
            return outcome_of(error_out, Result{std::unexpected{Failure{.status = rasm_metal_status_failed}}});
        }
    }
}

}
