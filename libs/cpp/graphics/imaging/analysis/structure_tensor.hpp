#pragma once

#include <algorithm>
#include <array>
#include <initializer_list>

#include "graphics/scheduling/plan.hpp"
#include "structure_tensor.h"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

// --- [TYPES] ---------------------------------------------------------------------------

struct Form_guide {
    scheduling::Resource picture;
    Structure_source source{structure_source_picture};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto form(scheduling::Plan& plan, std::initializer_list<Form_guide> guides, const scheduling_resource& content, float deviation) -> scheduling::Resource {
    const auto measured = std::ranges::fold_left(guides, scheduling::Resource::none, [&](scheduling::Resource held, const Form_guide& guide) {
        const std::array constants{scheduling_constant{.index = structure_constant_source, .value = guide.source, .type = scheduling_constant_type_uint}};
        return plan.run({.function = "imaging_structure_tensor", .constants = constants.data(), .constant_count = constants.size()}, content, {.resources = {guide.picture, held}});
    });
    const auto smoothed = [&](scheduling::Resource read, packed_float2 axis) {
        return plan.run({.function = "imaging_structure_blur"}, content, {.resources = {read}, .records = {scheduling::Record{axis}}});
    };
    return deviation > 0.0F ? smoothed(smoothed(measured, {deviation, 0.0F}), {0.0F, deviation}) : measured;
}

}

#pragma clang assume_nonnull end
