#pragma once

#import <Foundation/NSException.h>
#import <Foundation/NSString.h>

#include <algorithm>
#include <exception>
#include <functional>
#include <memory>
#include <new>
#include <optional>
#include <string>
#include <concepts>
#include <expected>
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
        const auto describe = [](const char* _Nullable text, const char* fallback, metal_status status = metal_status_failed) static {
            return failure(text != nullptr && *text != '\0' ? text : fallback, status);
        };
        try {
            return std::invoke(std::move(operation));
        } catch (NSException* __unsafe_unretained exception) {
            NSString* const detail = exception.reason.length > 0U ? exception.reason : exception.name;
            const auto status = [exception.name isEqualToString:NSMallocException] ? metal_status_out_of_memory : metal_status_failed;
            return describe(detail.UTF8String, "Objective-C exception", status);
        } catch (const std::bad_alloc&) {
            return std::unexpected{metal_error{.status = metal_status_out_of_memory}};
        } catch (const std::exception& exception) {
            return describe(exception.what(), "native exception");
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
        std::ranges::for_each(output, [&](const metal_error* _Nullable& slot) noexcept {
            auto owned = status == metal_status_out_of_memory && cause.message.empty() ? std::unique_ptr<metal_error>{} : std::unique_ptr<metal_error>{new (std::nothrow) metal_error{std::move(cause)}};
            slot = owned ? owned.release() : &out_of_memory_error;
        });
        return status;
    });
};

}
