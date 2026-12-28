#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>

#include "graphics/imaging/filters/downsampling.hpp"
#include "graphics/scheduling/plan.hpp"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto softenable(scheduling::Plan& plan, scheduling::Resource picture, const scheduling_resource& content, float deviation) -> scheduling::Resource {
    constexpr float pointed = 0.6F;
    const auto levels = static_cast<std::uint32_t>(std::ceil(std::log2(std::max(deviation / pointed, 1.0F)))) + 2U;
    return deviation > pointed && picture != scheduling::Resource::none ? downsampled(plan, picture, content, levels) : picture;
}

}

#pragma clang assume_nonnull end
