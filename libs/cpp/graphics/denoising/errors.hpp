#pragma once

#include <array>
#include <concepts>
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
using scheduling::Outcome;

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr std::array statuses{
    metal_status_done, metal_status_failed, metal_status_invalid, metal_status_invalid, metal_status_unsupported, metal_status_out_of_memory, metal_status_failed};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto answered(const metal_error* _Nullable* _Nullable error, std::invocable auto operation) noexcept -> metal_status {
    return scheduling::answered(error, scheduling::contain(std::move(operation)), statuses);
}

template <std::invocable Operation>
auto made(const metal_error* _Nullable* _Nullable error, Operation operation) noexcept -> std::invoke_result_t<Operation>::value_type {
    typename std::invoke_result_t<Operation>::value_type value{};
    answered(error, [&] { return std::invoke(operation).transform([&](auto held) { value = held; }); });
    return value;
}

}
