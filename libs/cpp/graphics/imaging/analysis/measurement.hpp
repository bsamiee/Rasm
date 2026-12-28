#pragma once

#include <algorithm>
#include <array>
#include <cstdint>
#include <span>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "measurement.h"

namespace graphics::imaging {

// --- [TYPES] ---------------------------------------------------------------------------

struct Measured_pictures {
    scheduling::Resource picture;
    scheduling::Resource other{};
    scheduling::Resource selection{};
    scheduling::Resource ranks{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto region_extent(const Sample_region& region) -> std::array<std::uint32_t, 2> {
    return {static_cast<std::uint32_t>(std::max(region.right - region.left, 0)), static_cast<std::uint32_t>(std::max(region.bottom - region.top, 0))};
}

auto measured_rows(scheduling::Plan& plan, const Measured_pictures& pictures, std::span<const Imaging_measured> rows, scheduling::Resource table, std::uint32_t first) -> scheduling::Resource;

auto measured_rows(scheduling::Plan& plan, const Measured_pictures& pictures, std::span<const Imaging_measured> rows, const scheduling_resource& table) -> scheduling::Resource;

auto followed(scheduling::Plan& plan, scheduling::Resource table, const scheduling_resource& content, std::uint32_t pair, const Imaging_followed& settings) -> scheduling::Resource;

}
