#pragma once

#include <concepts>
#include <cstdint>
#include <functional>

#include "convolution.h"
#include "graphics/scheduling/plan.hpp"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto spread_spectrum(const imaging_convolution& convolution, const scheduling_request& request) -> scheduling_resource;

auto transform_spread(scheduling::Plan& plan, const imaging_convolution& convolution, const scheduling_request& request, scheduling::Resource spread, scheduling::Resource spectrum) -> void;

template <std::invocable<scheduling::Plan&> Make>
auto kept_spectrum(scheduling::Plan& plan, std::uint32_t role, const imaging_convolution& convolution, const scheduling_request& request, Make spread) -> scheduling::Resource {
    const auto content = spread_spectrum(convolution, request);
    return plan.prepared(role, content, [&](scheduling::Plan& made) {
        const auto taps = std::invoke(spread, made);
        const auto spectrum = made.result(role, content);
        transform_spread(made, convolution, request, taps, spectrum);
        return spectrum;
    });
}

auto transform_lines(scheduling::Plan& plan, const imaging_convolution& convolution, const scheduling_request& request, scheduling::Resource spectrum, float sense) -> void;

auto spread_in_tiles(
    scheduling::Plan& plan, const imaging_convolution& convolution, const scheduling_request& request, scheduling::Resource scene, scheduling::Resource spectrum, scheduling::Resource picture) -> void;

}

#pragma clang assume_nonnull end
