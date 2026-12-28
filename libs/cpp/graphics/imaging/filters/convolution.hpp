#pragma once

#include "convolution.h"
#include "graphics/scheduling/plan.hpp"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto spread_spectrum(const imaging_convolution& convolution, const scheduling_request& request) -> scheduling_resource;

auto transform_spread(scheduling::Plan& plan, const imaging_convolution& convolution, const scheduling_request& request, scheduling::Resource spread, scheduling::Resource spectrum) -> void;

auto transform_lines(scheduling::Plan& plan, const imaging_convolution& convolution, const scheduling_request& request, scheduling::Resource spectrum, float sense) -> void;

auto spread_in_tiles(
    scheduling::Plan& plan, const imaging_convolution& convolution, const scheduling_request& request, scheduling::Resource scene, scheduling::Resource spectrum, scheduling::Resource picture) -> void;

}

#pragma clang assume_nonnull end
