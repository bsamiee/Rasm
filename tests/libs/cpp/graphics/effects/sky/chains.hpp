#pragma once

#include <catch2/catch_test_macros.hpp>

#include <cstddef>
#include <cstdint>
#include <span>
#include <vector>

#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/values.h"
#include "graphics/shading/parameter.h"

namespace effects {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Record>
auto following(Record& record, std::uint32_t control, const field_ramp& share) -> std::vector<std::max_align_t> {
    const field_node node{.type = field_kind_ramp, .record = &share};
    const field_control follower{.field = 1U, .lane = field_lane_y, .reach = field_reach_texel, .offset = control, .lanes = 1U, .scalar = parameter_scalar_float32};
    const field_graph graph{.fields = &node, .field_count = 1U, .controls = &follower, .control_count = 1U};
    const auto lowered = [&](std::span<std::max_align_t> room) {
        const field_storage storage{.record = &record, .bytes = room.data(), .capacity = room.size_bytes()};
        return field_graph_lower(&graph, &storage);
    };
    std::vector<std::max_align_t> chain((lowered({}).bytes / sizeof(std::max_align_t)) + 1U);
    REQUIRE(lowered(chain).refusal == field_refusal_none);
    return chain;
}

}
