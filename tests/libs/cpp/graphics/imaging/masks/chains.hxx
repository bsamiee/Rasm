#pragma once

#import <Metal/MTLTexture.h>

#include <array>
#include <cstddef>
#include <cstdint>
#include <span>
#include <vector>

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/imaging/color/measures.h"
#include "graphics/imaging/masks/selection.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/shading/fields/values.h"
#include "graphics/shading/textures.h"
#include "metal/chains.hxx"

namespace imaging {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIELDS]

inline auto picture_field(id<MTLTexture> _Nullable picture) -> field_picture {
    return {
        .picture = {.texture = (__bridge void*)picture, .content = field_picture_content_data, .form = field_picture_form_single},
        .sides = {shading_texture_wrap_clamp, shading_texture_wrap_clamp, shading_texture_wrap_clamp},
        .fit = shading_picture_fit_stretched,
        .sampling = field_sampling_nearest
    };
}

constexpr auto window_key(std::uint32_t source, imaging_measure measure, float low, float high, float softness = 0.0F, shading_color_alpha alpha = shading_color_alpha_premultiplied) -> imaging_key {
    return {
        .source = source, .measure = measure, .alpha = alpha, .light = {.rgb = {.x = 0.25F, .y = 0.25F, .z = 0.5F}}, .answer = imaging_key_answer_window, .low = low, .high = high, .softness = softness
    };
}

// --- [CHAINS]

constexpr auto type_of(const field_combination&) -> std::uint32_t { return field_kind_combination; }

constexpr auto type_of(const field_picture&) -> std::uint32_t { return field_kind_picture; }

constexpr auto type_of(const field_ramp&) -> std::uint32_t { return field_kind_ramp; }

constexpr auto type_of(const imaging_key&) -> std::uint32_t { return field_kind_added; }

template <typename... Record>
auto chained(const Record&... records) -> std::vector<std::byte> {
    const std::array nodes{field_node{.type = type_of(records), .record = &records}...};
    const auto last = static_cast<std::uint32_t>(nodes.size());
    return test::metal::lowered({.fields = nodes.data(), .field_count = nodes.size(), .results = &last, .result_count = 1U, .added = imaging_key_type(), .added_count = 1U});
}

template <typename Record, typename Field>
auto controlled(Record& record, std::size_t offset, const Field& field, field_reach reach = field_reach_texel, packed_float2 extent = {}) -> std::vector<std::byte> {
    const field_node node{.type = type_of(field), .record = &field};
    const field_control control{.field = 1U, .lane = field_lane_x, .reach = reach, .lanes = 1U, .offset = static_cast<std::uint32_t>(offset), .scalar = parameter_scalar_float32};
    return test::metal::lowered({.fields = &node, .field_count = 1U, .controls = &control, .control_count = 1U, .extent = extent}, std::as_writable_bytes(std::span{&record, 1UZ}));
}

}
