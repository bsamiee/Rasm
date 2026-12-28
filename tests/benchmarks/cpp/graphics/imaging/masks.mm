#import <Metal/Metal.h>
#include <benchmark/state.h>

#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <span>
#include <string>
#include <vector>

#include "metal/compute.hpp"
#include "metal/runner.hpp"
#include "surfaces.hpp"

extern "C" {
#include "graphics/imaging/color/measures.h"
#include "graphics/imaging/masks/selection.h"
#include "graphics/shading/fields/combination.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/shading/textures.h"
}

namespace bench::imaging {

namespace {

using test::metal::Compute_error;
using test::metal::Compute_harness;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto picture_field(id<MTLTexture> _Nonnull picture) -> field_picture {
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

constexpr auto key(std::uint32_t source, imaging_measure measure, float low, float high, float softness, metal_pixel_alpha alpha = metal_pixel_alpha_straight) -> imaging_key {
    return {
        .source = source,
        .measure = measure,
        .alpha = alpha,
        .light = {.rgb = rec709_luminance},
        .stops = measure == imaging_measure_light ? 1U : 0U,
        .answer = imaging_key_answer_window,
        .low = low,
        .high = high,
        .softness = softness
    };
}

constexpr auto both(std::uint32_t first, std::uint32_t second) -> field_combination {
    return {
        .operation = field_operation_product,
        .first = first,
        .second = second,
        .mask = 0U,
        .first_lane = field_lane_x,
        .second_lane = field_lane_x,
        .mask_lane = field_lane_x,
        .other = {},
        .share = 1.0F,
        .softness = 0.0F
    };
}

auto face_chain(id<MTLTexture> _Nonnull shot, id<MTLTexture> _Nonnull depth) -> std::vector<std::byte> {
    const auto light = picture_field(shot);
    const auto meters = picture_field(depth);
    constexpr auto hue = key(1U, imaging_measure_perceived_hue, 0.05F, 0.2F, 0.03F);
    constexpr auto level = key(1U, imaging_measure_light, -6.0F, 2.0F, 0.5F);
    constexpr auto near = key(5U, imaging_measure_distance, 1.0F, 4.0F, 0.25F, metal_pixel_alpha_opaque);
    constexpr auto colored = both(2U, 3U);
    constexpr auto held = both(4U, 6U);
    const auto node = [](std::uint32_t type, const void* record) static { return field_node{.type = type, .control_count = 0U, .record = record, .controls = nullptr}; };
    const std::array nodes{
        node(field_kind_picture, &light),
        node(field_kind_added, &hue),
        node(field_kind_added, &level),
        node(field_kind_combination, &colored),
        node(field_kind_picture, &meters),
        node(field_kind_added, &near),
        node(field_kind_combination, &held)
    };
    constexpr auto result = std::uint32_t{nodes.size()};
    const field_graph graph{.fields = nodes.data(), .field_count = nodes.size(), .results = &result, .result_count = 1U, .added = imaging_key_type(), .added_count = 1U};
    const auto lower = [&](std::span<std::byte> room) {
        const field_storage storage{.bytes = room.data(), .capacity = room.size()};
        return field_graph_lower(&graph, &storage).bytes;
    };
    std::vector<std::byte> chain(lower({}));
    lower(chain);
    const std::array handles{table_handle(shot), table_handle(depth)};
    chain.append_range(std::as_bytes(std::span{handles}));
    return chain;
}

auto selection_of(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    struct Frame {
        id<MTLTexture> shot;
        id<MTLBuffer> chain;
    };

    const Extent extent = extent_of(state);
    return lift(
        [&](id<MTLTexture> depth, id<MTLTexture> first, id<MTLTexture> second, id<MTLBuffer> canvas, id<MTLTexture> matte) {
            return lift(
                [&](id<MTLBuffer> earlier, id<MTLBuffer> later) {
                    return workload_of(matte, std::array{Frame{.shot = first, .chain = earlier}, Frame{.shot = second, .chain = later}}, [=](const Frame& frame) {
                        return kernel({.entry = "imaging_selection_matte", .indirect_resources = {frame.shot, depth}}, extent, matte, {}, {frame.chain, canvas});
                    });
                },
                harness.upload(face_chain(first, depth)),
                harness.upload(face_chain(second, depth)));
        },
        image_of(harness, reduced(extent, 1U), 0U, Content::depth),
        image_of(harness, extent, 0U),
        image_of(harness, extent, 1U),
        harness.upload(std::array{imaging_canvas{.extent = {}, .time = 0.0F, .shutter = 0.0F}}),
        plane_of(harness, extent, MTLPixelFormatR16Unorm));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_masks(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void { register_workload(context, "imaging/masks/selection", selection_of); }

}
