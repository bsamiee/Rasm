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
#include <span>
#include <utility>

#include "data/outcomes/borrowed.hxx"
#include "graphics/imaging/filters/resizing.hxx"
#include "graphics/imaging/motion.hxx"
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
using scheduling::constant;
using scheduling::each_row;
using scheduling::every;
using scheduling::fields_of;
using scheduling::forgetting;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::sized;
using scheduling::storage;
using scheduling::texture;
using scheduling::until_faded;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr field_type measurement{.name = "imaging_codec_measurement", .size = sizeof(imaging_codec_measurement)};
constexpr double widest = std::numeric_limits<std::uint16_t>::max();

// --- [TYPES] ---------------------------------------------------------------------------

struct Saved {
    Resource picture;
    std::array<std::uint32_t, 2> extent;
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

auto tiled(std::span<const char> function, const scheduling_resource& image, std::uint32_t left = 0U, std::uint32_t top = 0U) -> scheduling_pass {
    constexpr std::uint32_t across = imaging_jpeg_limit_tile_width;
    constexpr std::uint32_t down = imaging_jpeg_limit_tile_height;
    const auto tiles = [](std::uint32_t pixels, std::uint32_t cut, std::uint32_t tile) static { return (imaging_jpeg_lead(cut, tile) + pixels - 1U) / tile + 1U; };
    return {
        .function = function.data(),
        .grid = {tiles(image.extent[0], left, across), tiles(image.extent[1], top, down), 1U},
        .unit = scheduling_unit_groups,
        .group = {across, down, 1U},
        .cut = scheduling_axis_flags_all
    };
}

// --- [REFUSALS]

constexpr auto encodable(imaging_jpeg_color color) -> bool {
    constexpr std::array models{
        imaging_jpeg_color_luminance,
        imaging_jpeg_color_rgb,
        imaging_jpeg_color_cmyk,
        imaging_jpeg_color_ycbcr_444,
        imaging_jpeg_color_ycck,
        imaging_jpeg_color_ycbcr_422,
        imaging_jpeg_color_ycbcr_411,
        imaging_jpeg_color_ycbcr_420,
        imaging_jpeg_color_ycbcr_410
    };
    return std::ranges::contains(models, color);
}

auto accepted(const imaging_codec& clip, const scheduling_request& request) -> std::expected<scheduling::Field_view, scheduling_refusal> {
    const auto& partition = clip.stream.partition;
    const auto fields = fields_of(clip.fields);
    const auto divided = [](scheduling::Control_name control, std::uint32_t side, double most) static {
        const auto power = std::bit_floor(side);
        return every(within(control, side, imaging_codec_limit_cell, most), within(control, side, power, power));
    };
    return every(sized(request, widest),
        fields.fits(imaging_codec_role_followed),
        motion_span(clip.stream.motion.field, scheduling::includes(request.held, imaging_codec_role_motion), "stream.motion.field.span"),
        motion_span(clip.stream.drag.field, scheduling::includes(request.held, imaging_codec_role_drag), "stream.drag.field.span"),
        scheduling::within_limits(clip, clip.stream.correction.quality),
        within("stream.correction.color", encodable(clip.stream.correction.color), true, true),
        divided("stream.partition.largest", partition.largest, imaging_codec_limit_block),
        divided("stream.partition.smallest", partition.smallest, partition.largest))
        .transform([&] { return fields; });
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

auto planned(const imaging_codec& clip, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return accepted(clip, request).transform([&](const scheduling::Field_view& fields) {
        const auto& stream = clip.stream;
        Plan plan{request, imaging_codec_role_shown};
        const auto image = plan.picture(scheduling_format_rgba16_float);
        const auto columns = imaging_codec_cells(request.width);
        const auto rows = imaging_codec_cells(request.height);
        const auto cells = std::uint64_t{columns} * rows;
        const auto picture = plan.required(imaging_codec_role_picture, plan.picture());
        const auto older = plan.supplied(imaging_codec_role_older, {.kind = scheduling_resource_kind_planes, .extent = {request.width, request.height}});
        const auto moved = [&](imaging_codec_role role) { return plan.supplied(role, plane(scheduling_format_any, 0U, 0U)); };
        const auto kept = [&, pictures = until_replaced(clip, static_cast<double>(cells))](
                              imaging_codec_pair pair, const scheduling_resource& content) { return plan.kept(pair, forgetting(content, pictures)); };
        const bool converts = !holds_codes(clip.pixels);
        const auto shown = kept(imaging_codec_pair_shown, converts ? image : as_role(imaging_codec_role_shown, image));
        const auto clean = kept(imaging_codec_pair_clean, converts ? image : as_role(imaging_codec_role_clean, image));
        const auto blocks = kept(imaging_codec_pair_blocks, buffer<imaging_codec_block>(cells));

        const std::array buffers{storage(0U, blocks.next, scheduling_access_written), storage(1U, blocks.previous)};
        const std::array pictures{picture, moved(imaging_codec_role_motion), moved(imaging_codec_role_drag), shown.previous, clean.previous, older};
        const auto textures = std::views::zip_transform([](std::uint32_t slot, Resource read) static { return texture(slot, read); }, std::views::iota(0U), pictures);
        auto reads = fields.reads(plan, imaging_codec_role_followed, {.records = {Record{stream}}}, clip.pixels);
        reads.constants.push_back(constant(imaging_codec_constant_previous, blocks.previous != Resource::none));
        plan.add({.function = "imaging_codec_blocks", .grid = {columns, rows, 1U}, .cut = scheduling_axis_flags_all}, {std::from_range, std::views::concat(buffers, textures)}, reads);

        const auto axes = stream.smoothing > 0.0F ? 2U : 0U;
        std::array<std::array<Resource, 2>, 3> stages{};
        std::ranges::generate(std::span{stages}.first(axes), [&] { return std::array{plan.scratch(image), plan.scratch(image)}; });
        stages[axes] = {shown.next, clean.next};
        plan.update(tiled("imaging_codec_prediction", image),
            stages.front(),
            {.resources = {picture, shown.previous, clean.previous, older, blocks.next}, .records = {Record{stream}, Record{clip.pixels}}},
            scheduling_access_written);
        std::ranges::for_each(std::views::indices(axes), [&](std::uint32_t axis) {
            plan.update(
                {.function = "imaging_codec_smoothing"}, stages[axis + 1U], {.resources = {std::from_range, stages[axis]}, .records = {Record{stream}, Record{axis}}}, scheduling_access_written);
        });
        const std::array returned{std::pair{imaging_codec_role_shown, shown.next}, std::pair{imaging_codec_role_clean, clean.next}};
        std::ranges::for_each(returned | std::views::filter([&](const auto& row) { return converts && plan.wants(row.first); }), [&](const auto& row) {
            const auto& [role, held] = row;
            plan.deliver(role, converted(plan, held, codes_of(clip.pixels), clip.pixels, plan.picture()));
        });
        return plan;
    });
}

// --- [JPEG]

auto planned(const imaging_jpeg_history& history, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto copies = borrowed(history.copies, history.copy_count);
    const auto accepted = [](const imaging_jpeg_copy& copy, std::uint32_t row) static {
        return every(scheduling::entry_within_limits<&imaging_jpeg_history::copies>(copy, row, copy.coding.quality),
            within("copies.coding.color", encodable(copy.coding.color), true, true, row),
            within("copies.width", copy.width, 0.0, widest, row),
            within("copies.height", copy.height, 0.0, widest, row));
    };
    const auto count = every(sized(request, widest), within("copy_count", static_cast<double>(copies.size()), 1.0, widest));
    return count.and_then([&] { return each_row(copies, accepted); }).transform([&] {
        Plan plan{request, imaging_jpeg_role_saved};
        const auto finished = plan.picture();
        const Saved first{.picture = plan.required(imaging_jpeg_role_picture, finished), .extent = {request.width, request.height}, .pixels = history.pixels};
        const auto codes = codes_of(history.pixels);
        const auto sized_as = [&](const Saved& from, const scheduling_resource& output) {
            const auto held = plane(scheduling_format_rgba16_float, from.extent[0], from.extent[1]);
            return resized(plan, holds_codes(from.pixels) ? from.picture : converted(plan, from.picture, from.pixels, codes, held), held, output);
        };
        const auto last = std::ranges::fold_left(std::views::enumerate(copies), first, [&](const Saved& before, const auto& row) {
            const auto& [index, copy] = row;
            const std::array extent{copy.width > 0U ? copy.width : before.extent[0], copy.height > 0U ? copy.height : before.extent[1]};
            const auto image = plane(scheduling_format_rgba16_float, extent[0], extent[1]);
            const bool ends = static_cast<std::size_t>(index) + 1U == copies.size() && extent == first.extent;
            const auto pixels = ends ? history.pixels : codes;
            const auto entered = extent == before.extent ? before : Saved{.picture = sized_as(before, image), .extent = extent, .pixels = codes};
            const auto made = plan.run(tiled("imaging_jpeg_generation", image, copy.left, copy.top),
                ends ? finished : image,
                {.resources = {entered.picture}, .records = {Record{copy}, Record{std::array{entered.pixels, pixels}}}});
            return Saved{.picture = made, .extent = extent, .pixels = pixels};
        });
        const auto returned = [&] {
            const auto image = plan.picture(scheduling_format_rgba16_float);
            return holds_codes(history.pixels) ? sized_as(last, finished) : converted(plan, sized_as(last, image), codes, history.pixels, finished);
        };
        plan.deliver(imaging_jpeg_role_saved, last.extent == first.extent ? last.picture : returned());
        return plan;
    });
}

}

// --- [INTERFACE]

extern "C" auto imaging_codec_measurement_type() noexcept -> const field_type* { return &measurement; }

SCHEDULING_PLAN(imaging_codec, imaging_codec, clip)
SCHEDULING_PLAN(imaging_jpeg, imaging_jpeg_history, history)

}
