#include "jpeg.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::listed;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Saved {
    Resource picture;
    std::uint32_t width;
    std::uint32_t height;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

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
    steps.append_range(std::views::repeat(Step{.function = "cell_means", .width = narrow, .height = from.height}, narrow < from.width ? 1 : 0));
    steps.append_range(std::views::repeat(Step{.function = "cell_means", .width = narrow, .height = low}, low < from.height ? 1 : 0));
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
    return within("width", request.width, 1.0, widest)
        .and_then([&] { return within("height", request.height, 1.0, widest); })
        .and_then([&] { return within("copy_count", static_cast<double>(listed(history.copies, history.copy_count).size()), 1.0, widest); })
        .and_then([&] {
            return std::ranges::fold_left(std::views::enumerate(listed(history.copies, history.copy_count)), std::expected<void, scheduling_refusal>{}, [&](const auto& held, const auto& row) {
                const auto& [index, copy] = row;
                const auto number = static_cast<std::uint32_t>(index) + 1U;
                return held.and_then([&] { return within("copies.save.coding.quality", copy.save.coding.quality, 1.0, 100.0, number); })
                    .and_then([&] { return within("copies.width", copy.width, 0.0, widest, number); })
                    .and_then([&] { return within("copies.height", copy.height, 0.0, widest, number); });
            });
        });
}

auto planned(const imaging_jpeg_history& history, const scheduling_request& request) -> Plan {
    Plan plan{request, imaging_jpeg_role_saved};
    const auto finished = as_role(imaging_jpeg_role_saved, plane(scheduling_format_any, request.width, request.height));
    const Saved first{.picture = plan.required(imaging_jpeg_role_picture, plane(scheduling_format_any, request.width, request.height)), .width = request.width, .height = request.height};
    const auto copies = listed(history.copies, history.copy_count);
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

}

// --- [EXPORTED]

extern "C" auto imaging_jpeg_plan(const imaging_jpeg_history* history, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated(
        [&] { return graphics::imaging::accepted(*history, *request).transform([&] { return graphics::imaging::planned(*history, *request); }); }, storage, size, refusal);
}
