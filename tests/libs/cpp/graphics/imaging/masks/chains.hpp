#pragma once

#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>

#include <array>
#include <cstddef>
#include <cstdint>
#include <span>
#include <vector>

extern "C" {
#include "graphics/imaging/masks/selection.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/shading/fields/values.h"
#include "graphics/shading/textures.h"
}

namespace imaging {

// --- [FIELDS]

inline auto picture_field(id<MTLTexture> _Nullable picture) -> field_picture {
    return {
        .picture = {.texture = (__bridge void*)picture, .path = nullptr, .content = field_picture_content_data, .form = field_picture_form_single, .slot = 0U},
        .place = {},
        .extent = {},
        .sides = {metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp},
        .fit = picture_fit_stretched,
        .sampling = field_sampling_nearest,
        .texel = {},
        .layer = 0.0F
    };
}

constexpr auto window_key(std::uint32_t source, imaging_measure measure, float low, float high, float softness = 0.0F, metal_pixel_alpha alpha = metal_pixel_alpha_premultiplied) -> imaging_key {
    return {
        .source = source,
        .measure = measure,
        .alpha = alpha,
        .light = {.rgb = {.x = 0.25F, .y = 0.25F, .z = 0.5F}},
        .stops = 0U,
        .answer = imaging_key_answer_window,
        .low = low,
        .high = high,
        .softness = softness
    };
}

constexpr auto joined(field_operation operation, std::uint32_t first, std::uint32_t second, float other = 0.0F, std::uint32_t mask = 0U) -> field_combination {
    return {
        .operation = operation,
        .first = first,
        .second = second,
        .mask = mask,
        .first_lane = field_lane_x,
        .second_lane = field_lane_x,
        .mask_lane = field_lane_x,
        .other = {other, other, other, other},
        .share = 1.0F,
        .softness = 0.0F
    };
}

// --- [CHAINS]

constexpr auto type_of(const field_picture&) -> std::uint32_t { return field_kind_picture; }

constexpr auto type_of(const field_ramp&) -> std::uint32_t { return field_kind_ramp; }

constexpr auto type_of(const field_combination&) -> std::uint32_t { return field_kind_combination; }

constexpr auto type_of(const imaging_key&) -> std::uint32_t { return field_kind_added; }

inline auto lowered(const field_graph& graph, const void* _Nullable record = nullptr) -> std::vector<std::byte> {
    const auto lower = [&](std::span<std::byte> room) {
        const field_storage storage{.record = record, .bytes = room.data(), .capacity = room.size()};
        const auto answer = field_graph_lower(&graph, &storage);
        REQUIRE(answer.refusal == field_refusal_none);
        return answer.bytes;
    };
    std::vector<std::byte> chain(lower({}));
    lower(chain);
    return chain;
}

template <typename... Record>
auto chained(const Record&... records) -> std::vector<std::byte> {
    const std::array nodes{field_node{.type = type_of(records), .control_count = 0U, .record = &records, .controls = nullptr}...};
    const auto last = static_cast<std::uint32_t>(nodes.size());
    return lowered({.fields = nodes.data(), .field_count = nodes.size(), .results = &last, .result_count = 1U, .added = imaging_key_type(), .added_count = 1U});
}

}
