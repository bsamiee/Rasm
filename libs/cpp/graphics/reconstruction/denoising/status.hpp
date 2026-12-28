#pragma once

#include <array>
#include <concepts>
#include <expected>
#include <optional>
#include <string>
#include <utility>

#include "graphics/reconstruction/denoising/denoiser.h"
#include "graphics/scheduling/outcome.hpp"

namespace graphics::denoising {

using scheduling::Cause;
using scheduling::Failure;

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr std::array statuses{metal_status_done, metal_status_failed, metal_status_invalid, metal_status_invalid, metal_status_unsupported, metal_status_out_of_memory, metal_status_endless};

}

// --- [TYPES] ---------------------------------------------------------------------------

struct metal_error {
    metal_status status;
    std::string message{};
};

namespace graphics::denoising {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto report_status(std::optional<const metal_error* _Nullable&> error, std::invocable auto operation) noexcept -> metal_status {
    return scheduling::answered(error, scheduling::contain(std::move(operation)), statuses);
}

template <typename Handle>
auto report_handle(std::optional<Handle* _Nullable&> destination, std::optional<const metal_error* _Nullable&> error, std::invocable auto create) noexcept -> metal_status {
    return report_status(error, [&] -> std::expected<void, Failure> {
        const auto make = [&] {
            *destination = nullptr;
            return create().transform([&](Handle* value) { *destination = value; });
        };
        return destination ? make() : scheduling::failure(Cause::invalid, "missing handle output");
    });
}

}
