#pragma once

#import <Foundation/NSException.h>
#import <Foundation/NSString.h>

#include <algorithm>
#include <concepts>
#include <exception>
#include <expected>
#include <functional>
#include <memory>
#include <new>
#include <optional>
#include <string>
#include <type_traits>
#include <utility>

#include "graphics/denoising/denoiser.h"

// --- [ERRORS] --------------------------------------------------------------------------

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

inline auto failure(std::string message, metal_status status = metal_status_failed) noexcept -> std::unexpected<metal_error> {
    return std::unexpected{metal_error{.status = status, .message = std::move(message)}};
}

template <std::invocable Operation>
auto contain(Operation operation) noexcept -> std::invoke_result_t<Operation> try {
    @autoreleasepool {
        try {
            return std::invoke(std::move(operation));
        } catch (NSException* __unsafe_unretained exception) {
            NSString* const detail = exception.reason.length > 0U ? exception.reason : exception.name;
            const char* const text = detail.UTF8String;
            return failure(text != nullptr && *text != '\0' ? text : "Objective-C exception");
        } catch (const std::bad_alloc&) {
            return std::unexpected{metal_error{.status = metal_status_out_of_memory}};
        } catch (const std::exception& exception) {
            const char* const text = exception.what();
            return failure(text != nullptr && *text != '\0' ? text : "native exception");
        } catch (...) {
            return failure("unknown native exception");
        }
    }
} catch (...) {
    return std::unexpected{metal_error{.status = metal_status_out_of_memory}};
}

inline constexpr auto boundary = [](const metal_error* _Nullable* _Nullable error, std::invocable auto operation) static noexcept {
    const auto output = borrowed(error);
    std::ranges::fill(output, nullptr);
    return contain(std::move(operation)).transform_error([output](metal_error cause) noexcept {
        const auto status = cause.status;
        return output
            .transform([&](const metal_error* _Nullable& slot) noexcept {
                auto owned =
                    status == metal_status_out_of_memory && cause.message.empty() ? std::unique_ptr<metal_error>{} : std::unique_ptr<metal_error>{new(std::nothrow) metal_error{std::move(cause)}};
                slot = owned ? owned.release() : &out_of_memory_error;
                return slot->status;
            })
            .value_or(status);
    });
};

}
