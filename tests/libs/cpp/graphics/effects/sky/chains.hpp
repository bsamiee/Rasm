#pragma once

#include <cstddef>
#include <cstdint>
#include <vector>

#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/values.h"
#include "graphics/shading/parameter.h"
#include "metal/chains.hpp"

namespace effects {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Record>
auto following(Record& record, std::uint32_t control, const field_ramp& share) -> std::vector<std::byte> {
    const field_node node{.type = field_kind_ramp, .record = &share};
    const field_control follower{.field = 1U, .lane = field_lane_y, .reach = field_reach_texel, .offset = control, .lanes = 1U, .scalar = parameter_scalar_float32};
    return test::metal::lowered({.fields = &node, .field_count = 1U, .controls = &follower, .control_count = 1U}, &record);
}

}
