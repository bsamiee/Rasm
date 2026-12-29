#include "codecs.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "graphics/imaging/filters/resizing.hxx"
#include "graphics/imaging/presentation.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/lowering.h"

namespace graphics::imaging {

namespace {

using data::outcomes::borrowed;
using scheduling::as_role;
using scheduling::buffer;
using scheduling::chain_of;
using scheduling::constant;
using scheduling::each_row;
using scheduling::every;
using scheduling::forgetting;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Reads;
using scheduling::Record;
using scheduling::Resource;
using scheduling::sized;
using scheduling::storage;
using scheduling::until_faded;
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
    shading_color_pixel pixels;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto codes_of(const shading_color_pixel& pixels) -> shading_color_pixel {
    return {.encoding = {.primaries = pixels.encoding.primaries, .transfer = shading_color_transfer_srgb}, .alpha = shading_color_alpha_premultiplied};
}

auto holds_codes(const shading_color_pixel& pixels) -> bool { return pixels.encoding.transfer == shading_color_transfer_srgb && pixels.alpha == shading_color_alpha_premultiplied; }

auto converted(Plan& plan, Resource picture, const shading_color_pixel& from, const shading_color_pixel& to, const scheduling_resource& output) -> Resource {
    return plan.run({.function = "imaging_present_convert"}, output, {.resources = {picture}, .records = {Record{imaging_present_color{.source = from, .destination = to}}}, .reach = {Reach{}}});
}

// --- [FIELDS]

auto followed(Plan& plan, const imaging_codec& clip, Resource previous) -> Reads {
    const auto chain = chain_of(clip.fields);
    return {
        .records = {Record{clip.stream}, Record{chain.bytes}, Record{clip.pixels}},
        .constants = {chain.form, chain.kinds, constant(imaging_codec_constant_previous, previous != Resource::none)},
        .handles = chain.handles(plan, imaging_codec_role_followed, 1U)
    };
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

// --- [EARLIER]

auto until_replaced(const imaging_codec& clip, double blocks) -> double {
    constexpr auto certainty = 10.0;
    const auto& stream = clip.stream;
    const auto& damage = stream.damage;
    const auto arriving = 1.0 - std::clamp(double{std::max(damage.pictures.x, damage.pictures.y)}, 0.0, 1.0);
    const auto staying = clip.fields != nullptr ? 1.0 : 1.0 - ((1.0 - std::clamp(double{damage.holds}, 0.0, 1.0)) * std::pow(arriving, std::max(damage.slice, 1U)));
    const auto group = stream.group > 0U ? static_cast<double>(stream.group) : std::numeric_limits<double>::infinity();
    return imaging_codec_since(stream.frame, stream.group) + (staying > 0.0 ? group * std::ceil(until_faded(staying, std::log2(blocks) + certainty)) : 0.0);
}

// --- [PASSES]

auto planned(const imaging_codec& clip, const scheduling_request& request) -> Plan {
    const auto& stream = clip.stream;
    const auto image = plane(scheduling_format_rgba16_float, request.width, request.height);
    const auto columns = imaging_codec_cells(request.width);
    const auto rows = imaging_codec_cells(request.height);
    Plan plan{request, imaging_codec_role_shown};
    const auto picture = plan.required(imaging_codec_role_picture, plan.picture(scheduling_format_any));
    const auto older = plan.supplied(imaging_codec_role_older, {.kind = scheduling_resource_kind_planes, .extent = {request.width, request.height}});
    const auto moved = [&](imaging_codec_role role) { return plan.supplied(role, plane(scheduling_format_any, 0U, 0U)); };
    const auto kept = [&, pictures = until_replaced(clip, static_cast<double>(columns) * rows)](
                          imaging_codec_pair pair, const scheduling_resource& content) { return plan.kept(pair, forgetting(content, pictures)); };
    const bool converts = !holds_codes(clip.pixels);
    const auto shown = kept(imaging_codec_pair_shown, converts ? image : as_role(imaging_codec_role_shown, image));
    const auto clean = kept(imaging_codec_pair_clean, converts ? image : as_role(imaging_codec_role_clean, image));
    const auto blocks = kept(imaging_codec_pair_blocks, buffer(std::uint64_t{columns} * rows * sizeof(imaging_codec_block)));

    std::vector<scheduling_argument> arguments{storage(0U, blocks.next, scheduling_access_written), storage(1U, blocks.previous)};
    std::ranges::for_each(std::array{picture, moved(imaging_codec_role_motion), moved(imaging_codec_role_drag), shown.previous, clean.previous, older},
        [&](Resource read) { arguments.push_back(plan.bound(arguments, read, scheduling_access_read)); });
    plan.add({.function = "imaging_codec_blocks", .grid = {columns, rows, 1U}, .cut = scheduling_axis_flags_all}, std::move(arguments), followed(plan, clip, blocks.previous));

    std::vector<std::array<Resource, 2>> stages(stream.smoothing > 0.0F ? 2U : 0U);
    std::ranges::generate(stages, [&] { return std::array{plan.scratch(image), plan.scratch(image)}; });
    stages.push_back({shown.next, clean.next});
    plan.update({.function = "imaging_codec_prediction",
                    .grid = {(request.width - 1U) / imaging_jpeg_limit_tile_width + 1U, (request.height - 1U) / imaging_jpeg_limit_tile_height + 1U, 1U},
                    .unit = scheduling_unit_groups,
                    .group = {imaging_jpeg_limit_tile_width, imaging_jpeg_limit_tile_height, 1U},
                    .cut = scheduling_axis_flags_all},
        stages.front(),
        {.resources = {picture, shown.previous, clean.previous, older, blocks.next}, .records = {Record{stream}, Record{clip.pixels}}},
        scheduling_access_written);
    std::ranges::for_each(std::views::indices(static_cast<std::uint32_t>(stages.size()) - 1U), [&](std::uint32_t axis) {
        plan.update({.function = "imaging_codec_smoothing", .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all},
            stages[axis + 1U],
            {.resources = {std::from_range, stages[axis]}, .records = {Record{stream}, Record{axis}}},
            scheduling_access_written);
    });
    const std::array returned{std::pair{imaging_codec_role_shown, shown.next}, std::pair{imaging_codec_role_clean, clean.next}};
    std::ranges::for_each(returned | std::views::take(converts ? 2 : 0), [&](const auto& row) {
        const auto& [role, held] = row;
        plan.deliver(role, converted(plan, held, codes_of(clip.pixels), clip.pixels, plan.picture(scheduling_format_any)));
    });
    return plan;
}

// --- [JPEG]

auto coded(Plan& plan, const imaging_jpeg_copy& copy, const Saved& before, const scheduling_resource& output, const shading_color_pixel& returned) -> Resource {
    constexpr std::uint32_t across = imaging_jpeg_limit_tile_width;
    constexpr std::uint32_t down = imaging_jpeg_limit_tile_height;
    const auto tiles = [](std::uint32_t pixels, std::uint32_t cut, std::uint32_t tile) { return (imaging_jpeg_lead(cut, tile) + pixels - 1U) / tile + 1U; };
    return plan.run({.function = "imaging_jpeg_generation",
                        .grid = {tiles(output.extent[0], copy.left, across), tiles(output.extent[1], copy.top, down), 1U},
                        .unit = scheduling_unit_groups,
                        .group = {across, down, 1U},
                        .cut = scheduling_axis_flags_all},
        output,
        {.resources = {before.picture}, .records = {Record{copy}, Record{before.pixels, returned}}});
}

auto accepted(const imaging_jpeg_history& history, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr double widest = std::numeric_limits<std::uint16_t>::max();
    return sized(request, widest).and_then([&] { return within("copy_count", static_cast<double>(borrowed(history.copies, history.copy_count).size()), 1.0, widest); }).and_then([&] {
        return each_row(borrowed(history.copies, history.copy_count), [&](const auto& copy, std::uint32_t row) {
            return every(within("copies.coding.quality", copy.coding.quality, 1.0, 100.0, row), within("copies.width", copy.width, 0.0, widest, row)).and_then([&] {
                return within("copies.height", copy.height, 0.0, widest, row);
            });
        });
    });
}

auto planned(const imaging_jpeg_history& history, const scheduling_request& request) -> Plan {
    Plan plan{request, imaging_jpeg_role_saved};
    const auto finished = as_role(imaging_jpeg_role_saved, plan.picture(scheduling_format_any));
    const Saved first{.picture = plan.required(imaging_jpeg_role_picture, plan.picture(scheduling_format_any)), .width = request.width, .height = request.height, .pixels = history.pixels};
    const auto copies = borrowed(history.copies, history.copy_count);
    const auto codes = codes_of(history.pixels);
    const auto sized_as = [&](const Saved& from, const scheduling_resource& output) {
        const auto held = plane(scheduling_format_rgba16_float, from.width, from.height);
        return resized(plan, holds_codes(from.pixels) ? from.picture : converted(plan, from.picture, from.pixels, codes, held), held, output);
    };
    const auto last = std::ranges::fold_left(std::views::enumerate(copies), first, [&](const Saved& before, const auto& row) {
        const auto& [index, copy] = row;
        const auto width = copy.width > 0U ? copy.width : before.width;
        const auto height = copy.height > 0U ? copy.height : before.height;
        const auto image = plane(scheduling_format_rgba16_float, width, height);
        const bool ends = static_cast<std::size_t>(index) + 1U == copies.size() && width == request.width && height == request.height;
        const auto pixels = ends ? history.pixels : codes;
        const Saved entered = width == before.width && height == before.height ? before : Saved{.picture = sized_as(before, image), .width = width, .height = height, .pixels = codes};
        return Saved{.picture = coded(plan, copy, entered, ends ? finished : image, pixels), .width = width, .height = height, .pixels = pixels};
    });
    const auto returned = [&] {
        const auto image = plan.picture(scheduling_format_rgba16_float);
        return holds_codes(history.pixels) ? sized_as(last, finished) : converted(plan, sized_as(last, image), codes, history.pixels, finished);
    };
    (last.width == request.width && last.height == request.height) ? last.picture : returned();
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
