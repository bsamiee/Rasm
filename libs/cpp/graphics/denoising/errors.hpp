#pragma once

#import <Foundation/NSException.h>
#import <Foundation/NSString.h>

#include <algorithm>
#include <concepts>
#include <exception>
#include <expected>
#include <functional>
#include <new>
#include <optional>
#include <string>
#include <string_view>
#include <type_traits>
#include <utility>

#include "graphics/denoising/denoiser.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct metal_error {
    metal_status status;
    std::string message{};
};

namespace graphics::denoising {

inline constexpr metal_error out_of_memory_error{.status = metal_status_out_of_memory, .message = "out of memory"};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Value>
constexpr auto borrowed(Value* _Nullable found [[clang::lifetimebound]]) noexcept -> std::optional<Value&> {
    return found == nullptr ? std::nullopt : std::optional<Value&>{*found};
}

inline auto failure(std::string_view message, metal_status status = metal_status_failed, std::string_view fallback = {}) -> std::unexpected<metal_error> {
    return std::unexpected{metal_error{.status = status, .message = std::string{message.empty() ? fallback : message}}};
}

template <std::invocable Operation>
auto contain(Operation operation) noexcept -> std::invoke_result_t<Operation> try {
    @autoreleasepool {
        try {
            return std::invoke(std::move(operation));
        } catch (NSException* __unsafe_unretained exception) {
            NSString* const detail = exception.reason.length > 0U ? exception.reason : exception.name;
            const auto status = [exception.name isEqualToString:NSMallocException] ? metal_status_out_of_memory : metal_status_failed;
            const auto* const text = detail.UTF8String;
            return failure(text != nullptr ? text : "", status, "Objective-C exception");
        } catch (const std::bad_alloc&) {
            return std::unexpected{metal_error{.status = metal_status_out_of_memory}};
        } catch (const std::exception& exception) {
            return failure(exception.what(), metal_status_failed, "native exception");
        } catch (...) {
            return failure("unknown native exception");
        }
    }
} catch (const std::bad_alloc&) {
    return std::unexpected{metal_error{.status = metal_status_out_of_memory}};
} catch (...) {
    return std::unexpected{metal_error{.status = metal_status_failed}};
}

inline constexpr auto boundary = [](const metal_error* _Nullable* _Nullable error, std::invocable auto operation) static noexcept {
    const auto output = borrowed(error);
    std::ranges::fill(output, nullptr);
    return contain(std::move(operation)).transform_error([output](metal_error cause) noexcept {
        const auto status = cause.status;
        return output
            .transform([&](const metal_error* _Nullable& slot) noexcept {
                const auto* const owned = status == metal_status_out_of_memory && cause.message.empty() ? nullptr : new(std::nothrow) metal_error{std::move(cause)};
                slot = owned != nullptr ? owned : &out_of_memory_error;
                return status;
            })
            .value_or(status);
    });
};

}
