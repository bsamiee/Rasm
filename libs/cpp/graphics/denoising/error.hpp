#pragma once

#if !__has_feature(objc_arc)
#error "Denoising requires Objective-C ARC"
#endif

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

namespace rasm::denoising {

struct Owned_error;

}

struct rasm_metal_error {
    const char* _Nonnull message{""};
    rasm::denoising::Owned_error* _Nullable owner{nullptr};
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

struct Owned_error {
    explicit Owned_error(std::string text) noexcept
        : storage(std::move(text)), handle{.message = storage.c_str(), .owner = this} {}

    std::string storage;
    rasm_metal_error handle;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto oom_error_sentinel() noexcept -> rasm_metal_error& { return Oom_sentinel::value; }

template <typename Value>
constexpr auto borrowed(Value* _Nullable found [[clang::lifetimebound]]) noexcept -> std::optional<Value&> {
    return found == nullptr ? std::nullopt : std::optional<Value&>{*found};
}

template <std::invocable Operation>
auto recover_oom(Operation&& operation) noexcept -> std::optional<std::invoke_result_t<Operation&>> {
    try {
        return std::invoke(std::forward<Operation>(operation));
    } catch (...) {
        return std::nullopt;
    }
}

inline auto described_failure(rasm_metal_status status, std::string_view text) noexcept -> Failure {
    auto copied = recover_oom([text] { return std::string{text}; });
    return copied ? Failure{.status = status, .message = std::move(*copied)} : Failure{.status = rasm_metal_status_out_of_memory};
}

inline auto write_error(std::optional<rasm_metal_error* _Nullable&> error_out, Failure failure) noexcept -> void {
    std::ranges::for_each(error_out, [&](rasm_metal_error* _Nullable& slot) {
        const bool described = !failure.message.empty();
        const auto allocated = described ? recover_oom([&] -> rasm_metal_error& { return std::make_unique<Owned_error>(std::move(failure.message)).release()->handle; }) : std::nullopt;
        slot = allocated ? &*allocated : described || failure.status == rasm_metal_status_out_of_memory ? &oom_error_sentinel() : nullptr;
    });
}

inline auto outcome_of(std::optional<rasm_metal_error* _Nullable&> error_out, std::expected<void, Failure> result) noexcept -> rasm_metal_status {
    return std::move(result)
        .transform([] static noexcept { return rasm_metal_status_done; })
        .or_else([&](Failure failure) noexcept -> std::expected<rasm_metal_status, Failure> {
            const auto status = failure.status;
            write_error(error_out, std::move(failure));
            return status;
        })
        .value_or(rasm_metal_status_failed);
}

template <typename Value>
inline auto outcome_of(std::optional<rasm_metal_error* _Nullable&> error_out, std::expected<Value, Failure> result) noexcept -> Value {
    return std::move(result)
        .or_else([&](Failure failure) noexcept -> std::expected<Value, Failure> {
            write_error(error_out, std::move(failure));
            return Value{nullptr};
        })
        .value_or(Value{nullptr});
}

template <std::invocable Operation>
auto contain(Operation&& operation) noexcept -> std::invoke_result_t<Operation&> {
    @autoreleasepool {
        try {
            return std::invoke(std::forward<Operation>(operation));
        } catch (NSException* __unsafe_unretained exception) {
            auto failure = recover_oom([exception] {
                NSString* const reason = exception.reason;
                const char* const text = reason != nil ? reason.UTF8String : exception.name.UTF8String;
                return described_failure(rasm_metal_status_failed, text != nullptr ? text : "Objective-C exception");
            });
            return std::unexpected{std::move(failure).value_or(Failure{.status = rasm_metal_status_out_of_memory})};
        } catch (const std::bad_alloc&) {
            return std::unexpected{Failure{.status = rasm_metal_status_out_of_memory}};
        } catch (const std::exception& ex) {
            return std::unexpected{described_failure(rasm_metal_status_failed, ex.what())};
        } catch (...) {
            return std::unexpected{Failure{.status = rasm_metal_status_failed}};
        }
    }
}

template <std::invocable Operation, typename Result = std::invoke_result_t<Operation&>>
auto boundary(std::optional<rasm_metal_error* _Nullable&> error_out, Operation&& operation) noexcept
    -> std::conditional_t<std::is_void_v<typename Result::value_type>, rasm_metal_status, typename Result::value_type> {
    std::ranges::fill(error_out, nullptr);
    return outcome_of(error_out, contain(std::forward<Operation>(operation)));
}

}
