#pragma once

#include <concepts>
#include <expected>
#include <functional>
#include <memory>
#include <new>
#include <optional>
#include <type_traits>
#include <utility>

#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::invocable Operation>
auto contain(Operation&& operation) noexcept -> void {
    @autoreleasepool {
        try {
            std::invoke(std::forward<Operation>(operation));
        } catch (...) {
            return;
        }
    }
}

template <typename Fallback, std::invocable Operation>
    requires(!std::invocable<Fallback&>)
auto contain(Fallback&& fallback, Operation&& operation) noexcept -> std::invoke_result_t<Operation&> {
    @autoreleasepool {
        try {
            return std::invoke(std::forward<Operation>(operation));
        } catch (...) {
            return std::forward<Fallback>(fallback);
        }
    }
}

template <std::invocable Fallback, std::invocable Operation>
    requires std::same_as<std::invoke_result_t<Fallback&>, std::invoke_result_t<Operation&>>
auto contain(Fallback&& fallback, Operation&& operation) noexcept -> std::invoke_result_t<Operation&> {
    @autoreleasepool {
        try {
            return std::invoke(std::forward<Operation>(operation));
        } catch (...) {
            return std::invoke(std::forward<Fallback>(fallback));
        }
    }
}

template <std::invocable Operation>
auto boundary(Operation&& operation) noexcept -> rasm_rhino_status {
    @autoreleasepool {
        try {
            return status_of(std::invoke(std::forward<Operation>(operation)));
        } catch (const std::bad_alloc&) {
            return rasm_rhino_status_out_of_memory;
        } catch (...) {
            return rasm_rhino_status_failed;
        }
    }
}

template <typename Out, std::invocable Operation>
    requires std::is_trivially_copyable_v<Out>
auto boundary(std::optional<Out&> out, Operation&& operation) noexcept -> rasm_rhino_status {
    if (!out) {
        return rasm_rhino_status_invalid;
    }
    *out = Out{};
    @autoreleasepool {
        try {
            return status_of(std::invoke(std::forward<Operation>(operation)), *out);
        } catch (const std::bad_alloc&) {
            return rasm_rhino_status_out_of_memory;
        } catch (...) {
            return rasm_rhino_status_failed;
        }
    }
}

template <std::invocable Operation>
auto void_boundary(Operation&& operation) noexcept -> void {
    @autoreleasepool {
        try {
            std::invoke(std::forward<Operation>(operation));
        } catch (...) {
            return;
        }
    }
}

}
