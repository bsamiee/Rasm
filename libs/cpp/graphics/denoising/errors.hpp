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

struct Build_failure {
    std::string_view text;

    auto operator()() const -> std::expected<Failure, Failure> { return Failure{.status = metal_status_failed, .message = std::string{text}}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Value>
constexpr auto borrowed(Value* _Nullable found [[clang::lifetimebound]]) noexcept -> std::optional<Value&> {
    return found == nullptr ? std::nullopt : std::optional<Value&>{*found};
}

template <typename Value, typename Error>
constexpr auto refusal(const std::expected<Value, Error>& outcome [[clang::lifetimebound]]) noexcept -> std::optional<const Error&> {
    return outcome ? std::nullopt : std::optional<const Error&>{outcome.error()};
}

template <std::invocable Operation>
auto contain(Operation&& operation) noexcept -> std::invoke_result_t<Operation> {
    const auto fail = [](std::string_view text) static noexcept -> std::unexpected<Failure> {
        auto built = contain(Build_failure{.text = text});
        return std::unexpected{built ? std::move(*built) : std::move(built.error())};
    };
    @autoreleasepool {
        try {
            return std::invoke(std::forward<Operation>(operation));
        } catch (NSException* __unsafe_unretained exception) {
            NSString* const detail = exception.reason.length > 0U ? exception.reason : exception.name;
            const char* const text = detail.UTF8String;
            return fail(text != nullptr && *text != '\0' ? text : "Objective-C exception");
        } catch (const std::bad_alloc&) {
            return std::unexpected{Failure{.status = metal_status_out_of_memory}};
        } catch (const std::exception& ex) {
            const char* const text = ex.what();
            return fail(text != nullptr && *text != '\0' ? text : "native exception");
        } catch (...) {
            return fail("unknown native exception");
        }
    }
}

template <std::invocable Operation>
auto boundary(std::optional<const metal_error* _Nullable&> output, Operation&& operation) noexcept {
    std::ranges::fill(output, nullptr);
    return contain(std::forward<Operation>(operation)).transform_error([output](Failure failure) noexcept {
        const auto publish = [&failure](const metal_error* _Nullable& slot) noexcept -> metal_status {
            const bool static_oom = failure.status == metal_status_out_of_memory && failure.message.empty();
            auto owned = static_oom ? std::unique_ptr<metal_error>{} : std::unique_ptr<metal_error>{new(std::nothrow) metal_error{.message = std::move(failure.message)}};
            const metal_status delivered = owned ? failure.status : metal_status_out_of_memory;
            slot = owned ? owned.release() : &out_of_memory_error;
            return delivered;
        };
        return output.transform(publish).value_or(failure.status);
    });
}

}
