#include "delivery.hxx"

#include <array>
#include <bit>
#include <cmath>
#include <compare>
#include <cstddef>
#include <functional>
#include <limits>
#include <map>
#include <utility>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/traversal.hxx"
#include "graphics/imaging/relief/padding.h"

#include "region.h"

using graphics::scheduling::bytes;
using graphics::scheduling::filled;

namespace graphics::materials {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto format_of(const Plane& plane) {
    struct Format {
        MTLDataType type;
        imaging_padding_numbers numbers;
        const char* kernel;
    };

    static constexpr std::array integers{
        Format{.type = MTLDataTypeUInt, .numbers = imaging_padding_numbers_unsigned, .kernel = "material_export_counts"},
        Format{.type = MTLDataTypeInt, .numbers = imaging_padding_numbers_signed, .kernel = "material_export_integer"}
    };
    return data::outcomes::find(integers, pixel_type(plane.texture.pixelFormat), &Format::type)
        .value_or(Format{.type = MTLDataTypeFloat, .numbers = imaging_padding_numbers_real, .kernel = "material_export"});
}

auto unmeasured() -> material_texel_range {
    material_texel_range range{};
    std::ranges::fill(range.least, std::numeric_limits<std::uint32_t>::max());
    return range;
}

}

// --- [OUTPUTS]

auto states_lane(const Library& library, const material_lane& lane) -> bool { return library.catalog->lanes(lane.property) > lane.lane && std::isfinite(lane.least) && std::isfinite(lane.most); }

Plane::Plane(const Library& library, id<MTLTexture> into, std::span<const material_lane> held, std::optional<const shading_viewing_lamp&> lamp)
    : texture{std::move(into)} {
    lanes.count = static_cast<std::uint32_t>(held.size());
    std::ranges::transform(held, std::span{lanes.each}.begin(), [](const material_lane& lane) static {
        const bool ranged = std::is_neq(lane.least <=> lane.most);
        const float scale = ranged ? 1.0F / (lane.most - lane.least) : 1.0F;
        return material_delivery_lane{.property = lane.property, .lane = lane.lane, .scale = scale, .bias = ranged ? -lane.least * scale : 0.0F};
    });
    const bool lit = lamp && lamp->emitter.spectrum != shading_lamp_spectrum_color;
    lanes.light = lit ? shading_lamp_viewed(*lamp) : shading_lamp_colors{};
    lanes.lit = std::ranges::fold_left(std::views::enumerate(channels()), 0U, [&](std::uint32_t bits, const auto& entry) {
        const auto& [channel, lane] = entry;
        const bool reflects = lit && lane.property != material_property_emission && lane.property != material_property_fluorescence
                              && library.catalog->channel(lane.property).transform(&material_channel::color).value_or(0U) != 0U;
        return bits | static_cast<std::uint32_t>(reflects) << static_cast<std::uint32_t>(channel);
    });
}

auto Plane::rows() const -> std::uint64_t {
    const auto beside = (lanes.missing != 0U ? material_property_rows(material_property_coverage) : 0U) | (lanes.lit != 0U ? material_property_rows(material_property_metamerism) : 0U);
    return std::ranges::fold_left(
        channels(), beside, [](std::uint64_t held, const material_delivery_lane& lane) static { return held | material_property_rows(static_cast<material_property>(lane.property)); });
}

auto Output::over(const Library& library, const material_window& stated) -> std::expected<Output, scheduling::Failure> {
    const auto given = data::outcomes::borrowed(stated.planes, stated.plane_count);
    const auto plane = [&](const material_plane& target) {
        const id<MTLTexture> into = id<MTLTexture>{target.texture};
        const auto property = std::span{target.lanes}.front().property;
        const bool joined = material_property_is_split(property) && pixel_type(into.pixelFormat) != MTLDataTypeFloat;
        const auto held = lanes_of(target.lanes, target.lane_count, joined ? 1U : material_property_lanes(property));
        const bool fits = into != nil && target.lane_count <= material_plane_lanes && !held.empty() && std::ranges::all_of(held, std::bind_front(states_lane, std::cref(library)));
        return scheduling::valid({{.holds = fits, .reason = "a plane needs a texture and up to four lanes its properties have, each with a finite range"}}).transform([&] {
            return Plane{library, into, held, data::outcomes::borrowed(target.light)};
        });
    };
    return scheduling::valid({{.holds = given.size() == stated.plane_count, .reason = "the window names planes it does not supply"}})
        .and_then([&] { return data::outcomes::traverse(given, plane); })
        .transform([&](std::vector<Plane> planes) {
            Output made{
                .planes = std::move(planes),
                .base = {.x = stated.first.x, .y = stated.first.y},
                .rows = id<MTLTexture>{stated.rows},
                .row_mask = stated.row_mask,
                .reduction = std::max(1U, stated.reduction)
            };
            const auto extent = made.size();
            made.window = {.first = made.base, .size = Texels{.x = static_cast<std::int64_t>(extent.width), .y = static_cast<std::int64_t>(extent.height)} * made.reduction};
            return made;
        });
}

auto Output::size() const -> MTLSize {
    const auto target = rows != nil || planes.empty() ? rows : planes.front().texture;
    return {.width = target.width, .height = target.height, .depth = 1U};
}

auto Output::writable(const Library& library, MTLSize size) const -> bool {
    const auto fits = [&](id<MTLTexture> texture) { return texture.width == size.width && texture.height == size.height; };
    return (rows == nil || fits(rows)) && std::ranges::all_of(planes, [&](const Plane& plane) {
        return fits(plane.texture) && accepts(library, plane.texture, MTLTextureUsageShaderWrite, pixel_type(plane.texture.pixelFormat));
    });
}

auto Output::plane_rows() const -> std::uint64_t { return std::ranges::fold_left(planes | std::views::transform(&Plane::rows), std::uint64_t{}, std::bit_or{}); }

auto Output::measures() const -> Wanted_measures {
    constexpr auto sky = material_property_rows(material_property_sky) | material_property_rows(material_property_visibility);
    constexpr auto shape = material_property_rows(material_property_convexity);
    const auto rows_read = read();
    return {.sky = (rows_read & sky) != 0U, .shape = (rows_read & shape) != 0U};
}

// --- [WRITING]

auto Delivery::fit(double budget, std::uint32_t reduction, std::uint64_t rows) -> void {
    const auto side = stages_.fitting_side(budget, reduction);
    const auto resized = side != stages_.side ? std::optional{side} : std::nullopt;
    const id<MTLTexture> _Nullable kept = std::exchange(read_, rows) == rows && !resized ? held_rows_ : nil;
    held_rows_ = kept;
    std::ranges::for_each(resized, [this](std::uint32_t across) { stages_.resize(across); });
}

auto Delivery::begin(const Output& output) -> void { range_ = output.ranged ? stages_.recorder.storing().copy(std::array{unmeasured()}) : nil; }

auto Delivery::row_tile(std::uint64_t mask, std::uint32_t step) -> id<MTLTexture> _Nullable {
    const auto side = std::max<std::size_t>(step, held_rows_.width);
    const auto slices = std::max<std::size_t>(static_cast<std::size_t>(std::popcount(mask)), held_rows_.arrayLength);
    const auto grown = [&] { return held_rows_ = stages_.recorder.storing().image({.format = MTLPixelFormatRGBA32Float, .extent = {.width = side, .height = side, .depth = 1U}, .slices = slices}); };
    return held_rows_.width == side && held_rows_.arrayLength == slices ? held_rows_ : grown();
}

auto Delivery::write(const Output& output, id<MTLBuffer> state, const Tile& tile) -> void {
    auto& recorder = stages_.recorder;
    const auto& bounds = stages_.domain.bounds;
    const auto reduction = output.reduction;
    const auto step = stages_.side / reduction;
    const auto placed = [&](Texels base) {
        const auto at = (tile.lattice - base) / reduction;
        return Tile{.first = {.x = static_cast<std::uint32_t>(at.x), .y = static_cast<std::uint32_t>(at.y)}, .width = tile.width / reduction, .height = tile.height / reduction, .points = tile.points};
    };
    const auto mask = output.plane_rows();
    const id<MTLTexture> _Nullable rows = mask != 0U ? row_tile(mask, step) : nil;

    struct Destination {
        id<MTLTexture> _Nullable texture;
        Texels base;
        std::uint64_t mask;
        bool whole;
    };

    const std::array destinations{
        Destination{.texture = output.rows, .base = output.window.first, .mask = output.row_mask, .whole = true}, Destination{.texture = rows, .base = output.base, .mask = mask, .whole = false}
    };
    const auto write_rows = [&](const Destination& target) {
        const auto stored = placed(target.base);
        auto settings = stages_.domain.region(stored, stages_.side, tile.first);
        settings.rows = target.mask;
        settings.whole = target.whole ? 1U : 0U;
        settings.words = reduction;
        const auto samples = reduction * reduction;
        const id<MTLBuffer> _Nullable partials = samples > material_reduction_texels ? stages_.scratch_buffer(stages_.scratch.partials, sizeof(Reduced_area) * step * step) : nil;
        std::ranges::for_each(std::views::indices((samples + material_reduction_texels - 1U) / material_reduction_texels), [&](std::uint32_t index) {
            settings.word = index * material_reduction_texels;
            auto writing = stored.placed(Recorder::pass({.name = reduction > 1U ? "material_reduce" : "material_rows"},
                stored,
                {target.texture, id<MTLTexture>{bounds.positions}, id<MTLTexture>{bounds.slots}},
                {{3U, state}, {4U, partials, material_partials_constant}},
                settings));
            writing.weight = static_cast<double>(std::min<std::uint32_t>(material_reduction_texels, samples - settings.word));
            recorder.enqueue(std::move(writing));
        });
    };
    std::ranges::for_each(destinations | std::views::filter([](const Destination& target) static { return target.texture != nil; }), write_rows);
    const auto stored = placed(output.base);
    auto settings = stages_.domain.region(stored, stages_.side);
    settings.rows = mask;
    std::ranges::for_each(filled(rows), [&](id<MTLTexture> source) {
        std::ranges::for_each(output.planes, [&](const Plane& plane) {
            auto writing = stored.placed(Recorder::pass({.name = format_of(plane).kernel}, stored, {plane.texture, source}, {}, settings));
            writing.arguments.push_back({.slot = 0U, .value = bytes(plane.lanes)});
            recorder.enqueue(std::move(writing));
        });
    });
    std::ranges::for_each(filled(range_), [&](id<MTLBuffer> range) {
        recorder.enqueue(tile.placed(Recorder::pass(
            {.name = "material_rows_measured"}, tile, {id<MTLTexture>{bounds.positions}, id<MTLTexture>{bounds.slots}}, {{0U, range}, {3U, state}}, stages_.domain.region(tile, stages_.side))));
    });
}

auto Delivery::measured() const -> material_measure {
    constexpr auto sign = 1U << 31U;
    constexpr std::size_t row = sizeof(simd_float4) / sizeof(float);
    const auto found = data::outcomes::borrowed(static_cast<const material_texel_range*>(range_.contents)).value_or(unmeasured());
    const auto valued = [](std::span<const std::uint32_t, material_texel_lanes> ranks) static {
        std::array<float, material_texel_lanes> values{};
        std::ranges::transform(ranks, values.begin(), [](std::uint32_t rank) static { return std::bit_cast<float>((rank & sign) != 0U ? rank ^ sign : ~rank); });
        return std::bit_cast<material_texel>(values);
    };
    const std::span least{found.least};
    const std::span most{found.most};
    const auto varies = [&](std::size_t lane) { return least[lane] < most[lane]; };
    const auto varying = std::ranges::fold_left(std::views::indices(std::size_t{material_texel_lanes}) | std::views::filter(varies),
        std::uint64_t{0U},
        [](std::uint64_t held, std::size_t lane) static { return held | std::uint64_t{1U} << (lane / row); });
    return least.front() > most.front() ? material_measure{} : material_measure{.least = valued(least), .most = valued(most), .varying = varying};
}

// --- [PADDING]

auto Delivery::pads(const Output& output) const -> bool {
    auto lanes = output.planes | std::views::transform(&Plane::channels) | std::views::join;
    return stages_.domain.bounds.padding > 0U && !stages_.domain.covers_all()
           && std::ranges::any_of(lanes, [](const material_delivery_lane& lane) static { return lane.property != material_property_coverage; });
}

auto Delivery::widened(const Output& output) const -> Window {
    const auto& [first, size] = output.window;
    const auto end = output.window.end();
    const std::int64_t reduction = output.reduction;
    const std::int64_t padding = stages_.domain.bounds.padding;
    const auto room = [&](std::int64_t texels) { return std::min(padding, texels / reduction) * reduction; };
    const Texels before{.x = room(first.x), .y = room(first.y)};
    const Texels after{.x = room(stages_.domain.extent.x - end.x), .y = room(stages_.domain.extent.y - end.y)};
    return {.first = first - before, .size = size + before + after};
}

auto Delivery::padding_bytes(const Output& output) const -> double {
    constexpr auto searching = sizeof(float) + 3U * sizeof(std::uint16_t);
    const auto held = std::ranges::fold_left(output.planes, searching, [](std::size_t sum, const Plane& plane) static { return sum + texel_bytes(plane.texture.pixelFormat); });
    return pads(output) ? static_cast<double>(held) * widened(output).texels() / static_cast<double>(output.reduction * output.reduction) : 0.0;
}

auto Delivery::padded(const Output& output) -> std::optional<Padded_output> {
    const auto made = [&] {
        const auto whole = widened(output);
        const auto inner = output.window;
        const auto size = whole.size / output.reduction;
        const auto target = [&](MTLPixelFormat format) { return stages_.recorder.storing().image({.format = format, .extent = size.grid()}); };
        Output formed = output;
        formed.base = whole.first;
        std::ranges::for_each(formed.planes, [&](Plane& plane) { plane.texture = target(plane.texture.pixelFormat); });
        auto& coverage = formed.planes.emplace_back(*stages_.program->library, target(MTLPixelFormatR32Float), std::array{material_lane{.property = material_property_coverage}});
        coverage.lanes.formed = 1U;
        const auto below = inner.end().y;
        const std::array borders{
            Window{.first = whole.first, .size = {.x = whole.size.x, .y = inner.first.y - whole.first.y}},
            Window{.first = {.x = whole.first.x, .y = inner.first.y}, .size = {.x = inner.first.x - whole.first.x, .y = inner.size.y}},
            Window{.first = {.x = inner.end().x, .y = inner.first.y}, .size = {.x = whole.end().x - inner.end().x, .y = inner.size.y}},
            Window{.first = {.x = whole.first.x, .y = below}, .size = {.x = whole.size.x, .y = whole.end().y - below}}
        };
        return Padded_output{
            .formed = std::move(formed), .borders = borders | std::views::filter([](const Window& border) static { return border.size.x > 0 && border.size.y > 0; }) | std::ranges::to<std::vector>()
        };
    };
    return pads(output) ? std::optional{made()} : std::nullopt;
}

auto Delivery::pad(const Output& output, const Padded_output& padded) -> void {
    const id<MTLTexture> coverage = padded.formed.planes.back().texture;
    const auto inset = (output.window.first - padded.formed.base) / output.reduction;
    const auto alike = [&](std::size_t one, std::size_t other) {
        return one / imaging_relief_planes == other / imaging_relief_planes && format_of(output.planes[one]).numbers == format_of(output.planes[other]).numbers;
    };
    std::ranges::for_each(std::views::indices(output.planes.size()) | std::views::chunk_by(alike), [&](const auto& run) {
        imaging_padding asked{
            .reach = stages_.domain.bounds.padding,
            .numbers = format_of(output.planes[run.front()]).numbers,
            .first = {.x = static_cast<std::uint32_t>(inset.x), .y = static_cast<std::uint32_t>(inset.y)},
            .width = static_cast<std::uint32_t>(coverage.width),
            .height = static_cast<std::uint32_t>(coverage.height)
        };
        std::map<std::uint32_t, id<MTLResource> _Nullable> given{{imaging_padding_role_mask, coverage}};
        std::map<std::uint32_t, id<MTLResource> _Nullable> wanted{};
        std::ranges::for_each(run, [&](std::size_t index) {
            const auto& plane = output.planes[index];
            const auto place = static_cast<std::uint32_t>(index - run.front());
            given.emplace(imaging_padding_role_planes + place, padded.formed.planes[index].texture);
            wanted.emplace(imaging_padding_role_padded + place, plane.texture);
            std::ranges::transform(plane.channels(), std::span{asked.lanes}.subspan(std::size_t{material_plane_lanes} * place).begin(), [](const material_delivery_lane& lane) static {
                return imaging_carried_lane{.turn = lane.property == material_property_coverage ? imaging_turn_kept : imaging_turn_none};
            });
        });
        stages_.recorder.run<imaging_padding_plan>(asked, output.size(), given, wanted);
    });
}

}
