#pragma once

#include <concepts>
#include <functional>
#include <new>
#include <optional>
#include <type_traits>
#include <utility>

#include "rhino/core/runtime.h"
#include "rhino/core/status.hpp"

namespace rasm::rhino {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::invocable OnAlloc, std::invocable OnOther, std::invocable Operation>
auto pooled_catch(OnAlloc&& on_alloc, OnOther&& on_other, Operation&& operation) noexcept -> std::invoke_result_t<Operation&> {
    @autoreleasepool {
        try {
            return std::invoke(std::forward<Operation>(operation));
        } catch (const std::bad_alloc&) {
            return std::invoke(std::forward<OnAlloc>(on_alloc));
        } catch (...) {
            return std::invoke(std::forward<OnOther>(on_other));
        }
    }
}

template <std::invocable Operation>
auto contain(Operation&& operation) noexcept -> void {
    const auto ignore = [] static noexcept {};
    pooled_catch(ignore, ignore, [&operation] {
        if constexpr (std::is_void_v<std::invoke_result_t<Operation&>>) {
            std::invoke(std::forward<Operation>(operation));
        } else {
            const auto _ = std::invoke(std::forward<Operation>(operation));
        }
    });
}

template <typename Fallback, std::invocable Operation>
    requires(!std::invocable<Fallback&>)
auto contain(Fallback&& fallback, Operation&& operation) noexcept -> std::invoke_result_t<Operation&> {
    const auto recover = [&fallback] noexcept -> std::invoke_result_t<Operation&> { return std::forward<Fallback>(fallback); };
    return pooled_catch(recover, recover, std::forward<Operation>(operation));
}

template <std::invocable Fallback, std::invocable Operation>
    requires std::same_as<std::invoke_result_t<Fallback&>, std::invoke_result_t<Operation&>>
auto contain(Fallback&& fallback, Operation&& operation) noexcept -> std::invoke_result_t<Operation&> {
    const auto recover = [&fallback] -> std::invoke_result_t<Operation&> { return std::invoke(std::forward<Fallback>(fallback)); };
    return pooled_catch(recover, recover, std::forward<Operation>(operation));
}

template <std::invocable Operation>
auto boundary(Operation&& operation) noexcept -> rasm_rhino_status {
    return pooled_catch([] static noexcept { return rasm_rhino_status_out_of_memory; },
                        [] static noexcept { return rasm_rhino_status_failed; },
                        [&operation] { return status_of(std::invoke(std::forward<Operation>(operation))); });
}

template <typename Out, std::invocable Operation>
    requires std::is_trivially_copyable_v<Out>
auto boundary(std::optional<Out&> out, Operation&& operation) noexcept -> rasm_rhino_status {
    if (!out) {
        return rasm_rhino_status_invalid;
    }
    *out = Out{};
    return pooled_catch([] static noexcept { return rasm_rhino_status_out_of_memory; },
                        [] static noexcept { return rasm_rhino_status_failed; },
                        [&out, &operation] { return status_of(std::invoke(std::forward<Operation>(operation)), *out); });
}

}
