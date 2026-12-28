#pragma once

#include <cstdint>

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
        const auto storage = plan.scratch(scheduling::buffer(imaging_distance_bytes(transform, width, height)));
        const auto lines = [&](const char* function, std::uint32_t count, std::uint32_t steps) {
            return scheduling_pass{.function = function, .grid = {count, imaging_distance_sets(transform), 1U}, .cut = scheduling_axis_flags_x, .weight = static_cast<float>(steps)};
        };
        const scheduling::Reads reads{.resources = {mask}, .records = {scheduling::Record{transform}}};
        plan.update(lines("imaging_distance_rows", height, width), storage, reads, scheduling_access_written);
        plan.update(lines("imaging_distance_columns", width, height), storage, reads);
        return {.transform = transform, .width = width, .height = height, .storage = storage};
    }

    auto labels(scheduling::Plan& plan, scheduling_resource content) const -> scheduling::Resource { return read(plan, "imaging_distance_sites", content); }

    auto field(scheduling::Plan& plan, scheduling_resource content) const -> scheduling::Resource { return read(plan, "imaging_distance_field", content); }

private:
    auto read(scheduling::Plan& plan, const char* function, const scheduling_resource& content) const -> scheduling::Resource {
        return plan.run({.function = function}, content, {.resources = {storage}, .records = {scheduling::Record{transform}}});
    }
};

}

#pragma clang assume_nonnull end
