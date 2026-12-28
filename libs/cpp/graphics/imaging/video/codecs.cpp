#include "codecs.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <ranges>
#include <utility>
#include <vector>

#include "codecs.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/fields/chain.h"
#include "graphics/shading/fields/lowering.h"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::buffer;
using scheduling::Handle;
using scheduling::listed;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reads;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr field_type measurement{
    .name = "imaging_codec_measurement",
    .size = sizeof(imaging_codec_measurement),
    .derived = 0U,
    .members = nullptr,
    .member_count = 0U,
    .constant = nullptr,
    .moving = nullptr,
    .reach = nullptr,
    .made = nullptr
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIELDS]

auto chain_length(const imaging_codec& clip, std::uint32_t field_chain_header::* length) -> std::uint32_t {
    return std::ranges::fold_left(listed(static_cast<const field_chain_header*>(clip.fields), 1UZ) | std::views::transform(length), 0U, std::plus{});
}

auto followed(Plan& plan, const imaging_codec& clip) -> Reads {
    const auto pictures = chain_length(clip, &field_chain_header::pictures);
    const auto bound = [&](std::uint32_t number) {
        return Handle{.record = 2U, .offset = number * sizeof(std::uint64_t), .texture = plan.supplied(imaging_codec_role_followed + number, plane(scheduling_format_any, 0U, 0U))};
    };
    return {
        .records = {Record{clip.stream}, Record{listed(static_cast<const std::byte*>(clip.fields), chain_length(clip, &field_chain_header::bytes))}, Record{std::vector<std::uint64_t>(pictures)}},
        .handles = std::views::indices(pictures) | std::views::transform(bound) | std::ranges::to<std::vector>()
    };
}

// --- [REFUSALS]

auto accepted(const imaging_codec& clip, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto& stream = clip.stream;
    constexpr double most_pictures = std::numeric_limits<std::uint64_t>::digits - imaging_codec_role_followed;
    constexpr double widest = std::numeric_limits<std::uint16_t>::max();
    constexpr double cell = imaging_codec_limit_cell;
    const auto divided = [](const char* control, std::uint32_t side, double most) {
        return within(control, side, cell, most).and_then([&] { return within(control, side, std::bit_floor(side), std::bit_floor(side)); });
    };
    return within("width", request.width, 1.0, widest)
        .and_then([&] { return within("height", request.height, 1.0, widest); })
        .and_then([&] { return within("fields", chain_length(clip, &field_chain_header::pictures), 0.0, most_pictures); })
        .and_then([&] { return divided("stream.partition.largest", stream.partition.largest, imaging_codec_limit_block); })
        .and_then([&] { return divided("stream.partition.smallest", stream.partition.smallest, stream.partition.largest); });
}

// --- [PASSES]

auto planned(const imaging_codec& clip, const scheduling_request& request) -> Plan {
    const auto& stream = clip.stream;
    const auto image = plane(scheduling_format_rgba16_float, request.width, request.height);
    const auto columns = codec_cells(request.width);
    const auto rows = codec_cells(request.height);
    Plan plan{request, imaging_codec_role_shown};
    const auto picture = plan.required(imaging_codec_role_picture, plane(scheduling_format_any, request.width, request.height));
    const auto older = plan.supplied(imaging_codec_role_older, {.kind = scheduling_resource_kind_planes, .extent = {request.width, request.height}});
    const auto moved = [&](imaging_codec_role role) { return plan.supplied(role, plane(scheduling_format_any, 0U, 0U)); };
    const auto shown = plan.kept(imaging_codec_pair_shown, as_role(imaging_codec_role_shown, image));
    const auto clean = plan.kept(imaging_codec_pair_clean, as_role(imaging_codec_role_clean, image));
    const auto blocks = plan.kept(imaging_codec_pair_blocks, buffer(std::uint64_t{columns} * rows * sizeof(Codec_block)));

    std::vector<scheduling_argument> arguments{
        {.kind = scheduling_argument_kind_buffer, .slot = 0U, .resource = std::to_underlying(blocks.next), .access = scheduling_access_written},
        {.kind = scheduling_argument_kind_buffer, .slot = 1U, .resource = std::to_underlying(blocks.previous), .access = scheduling_access_read}
    };
    std::ranges::for_each(std::array{picture, moved(imaging_codec_role_motion), moved(imaging_codec_role_drag), shown.previous, clean.previous, older},
        [&](Resource read) { arguments.push_back(plan.bound(arguments, read, scheduling_access_read)); });
    plan.add({.function = "imaging_codec_blocks", .grid = {columns, rows, 1U}, .cut = scheduling_axis_flags_all}, std::move(arguments), followed(plan, clip));

    std::vector<std::array<Resource, 2>> stages(stream.smoothing > 0.0F ? 2U : 0U);
    std::ranges::generate(stages, [&] { return std::array{plan.scratch(image), plan.scratch(image)}; });
    stages.push_back({shown.next, clean.next});
    plan.update({.function = "imaging_codec_prediction",
                    .grid = {(request.width - 1U) / jpeg_limit_tile_width + 1U, (request.height - 1U) / jpeg_limit_tile_height + 1U, 1U},
                    .unit = scheduling_unit_groups,
                    .group = {jpeg_limit_tile_width, jpeg_limit_tile_height, 1U},
                    .cut = scheduling_axis_flags_all},
        stages.front(),
        {.resources = {picture, shown.previous, clean.previous, older, blocks.next}, .records = {Record{stream}}},
        scheduling_access_written);
    std::ranges::for_each(std::views::indices(static_cast<std::uint32_t>(stages.size()) - 1U), [&](std::uint32_t axis) {
        plan.update({.function = "imaging_codec_smoothing", .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all},
            stages[axis + 1U],
            {.resources = {std::from_range, stages[axis]}, .records = {Record{stream}, Record{axis}}},
            scheduling_access_written);
    });
    return plan;
}

}

}

// --- [EXPORTED]

extern "C" auto imaging_codec_measurement_type() noexcept -> const field_type* { return &graphics::imaging::measurement; }

extern "C" auto imaging_codec_plan(const imaging_codec* clip, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::accepted(*clip, *request).transform([&] { return graphics::imaging::planned(*clip, *request); }); }, storage, size, refusal);
}
