#include "codecs.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/fields/lowering.h"

namespace graphics::imaging {

namespace {

using data::outcomes::borrowed;
using scheduling::as_role;
using scheduling::buffer;
using scheduling::chain_of;
using scheduling::each_row;
using scheduling::every;
using scheduling::Kept;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reads;
using scheduling::Record;
using scheduling::Resource;
using scheduling::sized;
using scheduling::storage;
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

// --- [TYPES] ---------------------------------------------------------------------------

struct Saved {
    Resource picture;
    std::uint32_t width;
    std::uint32_t height;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIELDS]

auto followed(Plan& plan, const imaging_codec& clip) -> Reads {
    const auto chain = chain_of(clip.fields);
    return {.records = {Record{clip.stream}, Record{chain.bytes}}, .handles = chain.handles(plan, imaging_codec_role_followed, 1U)};
}

// --- [REFUSALS]

auto accepted(const imaging_codec& clip, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto& stream = clip.stream;
    constexpr double most_pictures = std::numeric_limits<std::uint64_t>::digits - imaging_codec_role_followed;
    constexpr double widest = std::numeric_limits<std::uint16_t>::max();
    constexpr double cell = imaging_codec_limit_cell;
    const auto divided = [](scheduling::Control_name control, std::uint32_t side, double most) {
        return within(control, side, cell, most).and_then([&] { return within(control, side, std::bit_floor(side), std::bit_floor(side)); });
    };
    return sized(request, widest)
        .and_then([&] { return within("fields", chain_of(clip.fields).pictures, 0.0, most_pictures); })
        .and_then([&] { return divided("stream.partition.largest", stream.partition.largest, imaging_codec_limit_block); })
        .and_then([&] { return divided("stream.partition.smallest", stream.partition.smallest, stream.partition.largest); });
}

// --- [PASSES]

auto starts(const imaging_codec& clip) -> bool {
    const auto& stream = clip.stream;
    const bool whole = stream.frame == 0U || (stream.group > 0U && stream.frame % stream.group == 0U);
    return whole && clip.fields == nullptr && !(std::max({stream.damage.pictures.x, stream.damage.pictures.y, stream.damage.holds}) > 0.0F);
}

auto planned(const imaging_codec& clip, const scheduling_request& request) -> Plan {
    const auto& stream = clip.stream;
    const auto image = plane(scheduling_format_rgba16_float, request.width, request.height);
    const auto columns = imaging_codec_cells(request.width);
    const auto rows = imaging_codec_cells(request.height);
    Plan plan{request, imaging_codec_role_shown};
    const auto picture = plan.required(imaging_codec_role_picture, plan.picture(scheduling_format_any));
    const auto older = plan.supplied(imaging_codec_role_older, {.kind = scheduling_resource_kind_planes, .extent = {request.width, request.height}});
    const auto moved = [&](imaging_codec_role role) { return plan.supplied(role, plane(scheduling_format_any, 0U, 0U)); };
    const auto kept = [&, starts = starts(clip)](imaging_codec_pair pair, const scheduling_resource& content) {
        const auto held = plan.kept(pair, content);
        return Kept{.previous = starts ? Resource::none : held.previous, .next = held.next};
    };
    const auto shown = kept(imaging_codec_pair_shown, as_role(imaging_codec_role_shown, image));
    const auto clean = kept(imaging_codec_pair_clean, as_role(imaging_codec_role_clean, image));
    const auto blocks = kept(imaging_codec_pair_blocks, buffer(std::uint64_t{columns} * rows * sizeof(imaging_codec_block)));

    std::vector<scheduling_argument> arguments{storage(0U, blocks.next, scheduling_access_written), storage(1U, blocks.previous)};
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

// --- [JPEG]

auto resized(Plan& plan, const Saved& from, const scheduling_resource& output) -> Resource {
    struct Step {
        const char* function;
        std::uint32_t width;
        std::uint32_t height;
    };

    const auto width = output.extent[0];
    const auto height = output.extent[1];
    const auto narrow = std::min(from.width, width);
    const auto low = std::min(from.height, height);
    std::vector<Step> steps{};
    steps.append_range(std::views::repeat(Step{.function = "imaging_area_mean", .width = narrow, .height = from.height}, narrow < from.width ? 1 : 0));
    steps.append_range(std::views::repeat(Step{.function = "imaging_area_mean", .width = narrow, .height = low}, low < from.height ? 1 : 0));
    steps.append_range(std::views::repeat(Step{.function = "imaging_cubic_upsample", .width = width, .height = height}, narrow < width || low < height ? 1 : 0));
    return std::ranges::fold_left(std::views::enumerate(steps), from.picture, [&](Resource held, const auto& row) {
        const auto& [index, step] = row;
        const bool ends = static_cast<std::size_t>(index) + 1U == steps.size();
        return plan.run({.function = step.function}, ends ? output : plane(scheduling_format_rgba16_float, step.width, step.height), {.resources = {held}});
    });
}

auto coded(Plan& plan, const imaging_jpeg_save& save, Resource picture, const scheduling_resource& output) -> Resource {
    constexpr std::uint32_t across = jpeg_limit_tile_width;
    constexpr std::uint32_t down = jpeg_limit_tile_height;
    const auto tiles = [](std::uint32_t pixels, std::uint32_t cut, std::uint32_t tile) { return (imaging_jpeg_lead(cut, tile) + pixels - 1U) / tile + 1U; };
    return plan.run({.function = "imaging_jpeg_generation",
                        .grid = {tiles(output.extent[0], save.left, across), tiles(output.extent[1], save.top, down), 1U},
                        .unit = scheduling_unit_groups,
                        .group = {across, down, 1U},
                        .cut = scheduling_axis_flags_all},
        output,
        {.resources = {picture}, .records = {Record{save}}});
}

auto accepted(const imaging_jpeg_history& history, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr double widest = std::numeric_limits<std::uint16_t>::max();
    return sized(request, widest).and_then([&] { return within("copy_count", static_cast<double>(borrowed(history.copies, history.copy_count).size()), 1.0, widest); }).and_then([&] {
        return each_row(borrowed(history.copies, history.copy_count), [&](const auto& copy, std::uint32_t row) {
            return every(within("copies.save.coding.quality", copy.save.coding.quality, 1.0, 100.0, row), within("copies.width", copy.width, 0.0, widest, row)).and_then([&] {
                return within("copies.height", copy.height, 0.0, widest, row);
            });
        });
    });
}

auto planned(const imaging_jpeg_history& history, const scheduling_request& request) -> Plan {
    Plan plan{request, imaging_jpeg_role_saved};
    const auto finished = as_role(imaging_jpeg_role_saved, plan.picture(scheduling_format_any));
    const Saved first{.picture = plan.required(imaging_jpeg_role_picture, plan.picture(scheduling_format_any)), .width = request.width, .height = request.height};
    const auto copies = borrowed(history.copies, history.copy_count);
    const auto last = std::ranges::fold_left(std::views::enumerate(copies), first, [&](const Saved& before, const auto& row) {
        const auto& [index, copy] = row;
        const auto width = copy.width > 0U ? copy.width : before.width;
        const auto height = copy.height > 0U ? copy.height : before.height;
        const auto image = plane(scheduling_format_rgba16_float, width, height);
        const bool ends = static_cast<std::size_t>(index) + 1U == copies.size() && width == request.width && height == request.height;
        return Saved{.picture = coded(plan, copy.save, resized(plan, before, image), ends ? finished : image), .width = width, .height = height};
    });
    resized(plan, last, finished);
    return plan;
}

}

// --- [INTERFACE]

extern "C" auto imaging_codec_measurement_type() noexcept -> const field_type* { return &measurement; }

extern "C" auto imaging_codec_plan(const imaging_codec* clip, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return accepted(*clip, *request).transform([&] { return planned(*clip, *request); }); }, storage, size, refusal);
}

extern "C" auto imaging_jpeg_plan(const imaging_jpeg_history* history, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return accepted(*history, *request).transform([&] { return planned(*history, *request); }); }, storage, size, refusal);
}

}
