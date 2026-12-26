#pragma once

#include <array>
#include <concepts>
#include <optional>
#include <string>
#include <type_traits>
#include <utility>

#include "graphics/denoising/denoiser.h"
#include "graphics/scheduling/outcome.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

struct metal_error {
    metal_status status;
    std::string message{};
};

namespace graphics::denoising {

using scheduling::Cause;
using scheduling::Failure;

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr std::array statuses{metal_status_done, metal_status_failed, metal_status_invalid, metal_status_invalid, metal_status_unsupported, metal_status_out_of_memory, metal_status_failed};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto answered(std::optional<const metal_error* _Nullable&> error, std::invocable auto operation) noexcept -> metal_status {
    return scheduling::answered(error, scheduling::contain(std::move(operation)), statuses);
}

template <std::invocable Operation>
auto made(std::optional<const metal_error* _Nullable&> error, Operation operation) noexcept -> std::invoke_result_t<Operation>::value_type {
    const auto outcome = scheduling::contain(std::move(operation));
    return answered(error, [&] { return outcome.transform([](auto) static {}); }) == metal_status_done ? *outcome : typename std::invoke_result_t<Operation>::value_type{};
}

}
