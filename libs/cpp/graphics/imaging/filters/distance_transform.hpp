#pragma once

#include <algorithm>
#include <array>
#include <cstdint>
#include <iterator>

#include "distance_transform.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

// --- [TYPES] ---------------------------------------------------------------------------

struct Nearest_sites {
    imaging_distance_transform transform;
    std::uint32_t width;
    std::uint32_t height;
    scheduling::Resource storage;

    static auto of(scheduling::Plan& plan, const imaging_distance_transform& transform, scheduling::Resource mask, std::uint32_t width, std::uint32_t height) -> Nearest_sites {
        const auto sets = std::uint64_t{imaging_distance_sets(transform)};
        const auto storage = plan.scratch(scheduling::buffer(sets * width * height * (4U * imaging_distance_laps(transform.down) + 2U)));
        const auto lines = [&](scheduling_pass pass, std::uint32_t count, std::uint32_t steps) {
            std::ranges::copy(std::array{count, imaging_distance_sets(transform), 1U}, std::begin(pass.grid));
            pass.cut = scheduling_axis_flags_x;
            pass.weight = static_cast<float>(steps);
            return pass;
        };
        const scheduling::Reads reads{.resources = {mask}, .records = {scheduling::Record{transform}}};
        plan.update(lines({.function = "imaging_distance_rows"}, height, width), storage, reads, scheduling_access_written);
        plan.update(lines({.function = "imaging_distance_columns"}, width, height), storage, reads);
        return {.transform = transform, .width = width, .height = height, .storage = storage};
    }

    auto labels(scheduling::Plan& plan, scheduling_resource content) const -> scheduling::Resource { return read(plan, {.function = "imaging_distance_sites"}, content); }

    auto field(scheduling::Plan& plan, scheduling_resource content) const -> scheduling::Resource { return read(plan, {.function = "imaging_distance_field"}, content); }

private:
    auto read(scheduling::Plan& plan, const scheduling_pass& pass, const scheduling_resource& content) const -> scheduling::Resource {
        return plan.run(pass, content, {.resources = {storage}, .records = {scheduling::Record{transform}}});
    }
};

}

#pragma clang assume_nonnull end
