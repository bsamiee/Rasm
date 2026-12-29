#include "delivery.hxx"

#include <array>
#include <bit>
#include <cmath>
#include <compare>
#include <cstddef>
#include <limits>
#include <map>
#include <string>
#include <utility>

#include "data/outcomes/borrowed.hxx"
#include "graphics/imaging/relief/padding.h"
#include "region.h"

using graphics::scheduling::bytes;
using graphics::scheduling::filled;

namespace graphics::materials {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto blank(const Plane& plane, id<MTLTexture> texture) -> Plane {
    auto made = plane;
    made.texture = texture;
    return made;
}

auto plane_kernel(std::string name, MTLPixelFormat format) -> std::string {
    const auto type = pixel_type(format);
    return type == MTLDataTypeUInt ? name + "_counts" : type == MTLDataTypeInt ? name + "_integer" : name;
}

auto unmeasured() -> material_texel_range {
    material_texel_range range{};
    std::ranges::fill(range.least, std::numeric_limits<std::uint32_t>::max());
    return range;
}

}

// --- [OUTPUTS]

auto states_lane(const Library& library, const material_lane& lane) -> bool { return library.catalog->lanes(lane.property) > lane.lane && std::isfinite(lane.least) && std::isfinite(lane.most); }

auto states_lanes(const Library& library, const material_plane& plane) -> bool {
    return plane.texture != nullptr && plane.lane_count <= material_plane_lanes
           && std::ranges::all_of(lanes_of(plane.lanes, plane.lane_count, 1U), [&](const material_lane& lane) { return states_lane(library, lane); });
}

Plane::Plane(const Library& library, id<MTLTexture> into, std::span<const material_lane> held, std::optional<const shading_viewing_lamp&> lamp)
    : texture{into} {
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
        const bool reflects = lane.property != material_property_emission && lane.property != material_property_fluorescence
                              && library.catalog->channel(lane.property).transform(&material_channel::color).value_or(0U) != 0U;
        return bits | static_cast<std::uint32_t>(lit && reflects) << static_cast<std::uint32_t>(channel);
    });
}

auto Plane::of(const Library& library, const material_plane& stated) -> Plane {
    const id<MTLTexture> into = id<MTLTexture>{stated.texture};
    const auto property = std::span{stated.lanes}.front().property;
    const bool joined = material_property_is_split(property) && pixel_type(into.pixelFormat) != MTLDataTypeFloat;
    return {library, into, lanes_of(stated.lanes, stated.lane_count, joined ? 1U : library.catalog->lanes(property)), data::outcomes::borrowed(stated.light)};
}

auto Plane::rows() const -> std::uint64_t {
    const auto beside = (lanes.missing != 0U ? material_property_rows(material_property_coverage) : 0U) | (lanes.lit != 0U ? material_property_rows(material_property_metamerism) : 0U);
    return std::ranges::fold_left(
        channels(), beside, [](std::uint64_t held, const material_delivery_lane& lane) static { return held | material_property_rows(static_cast<material_property>(lane.property)); });
}

auto Plane::kept() const -> std::uint32_t {
    return std::ranges::fold_left(std::views::enumerate(channels()), 0U, [](std::uint32_t held, const auto& entry) static {
        const auto& [channel, lane] = entry;
        return held | static_cast<std::uint32_t>(lane.property == material_property_coverage) << static_cast<std::uint32_t>(channel);
    });
}

auto Plane::writable(const Library& library, MTLSize size) const -> bool {
    return texture.width == size.width && texture.height == size.height && library.accepts(texture, MTLTextureUsageShaderWrite, pixel_type(texture.pixelFormat));
}

auto Output::over(const Library& library, const material_window& stated) -> Output {
    Output made{
        .planes = data::outcomes::borrowed(stated.planes, stated.plane_count) | std::views::transform([&](const material_plane& plane) {
            return Plane::of(library, plane);
        }) | std::ranges::to<std::vector>(),
        .base = {.x = stated.first.x, .y = stated.first.y},
        .rows = id<MTLTexture>{stated.rows},
        .row_mask = stated.row_mask,
        .reduction = std::max(1U, stated.reduction)
    };
    const auto extent = made.size();
    made.window = {.first = made.base, .size = Texels{.x = static_cast<std::int64_t>(extent.width), .y = static_cast<std::int64_t>(extent.height)} * made.reduction};
    return made;
}

auto Output::size() const -> MTLSize {
    const auto target = rows != nil || planes.empty() ? rows : planes.front().texture;
    return MTLSizeMake(target.width, target.height, 1U);
}

auto Output::read() const -> std::uint64_t {
    return std::ranges::fold_left(planes, row_mask, [](std::uint64_t held, const Plane& plane) static { return held | plane.rows(); });
}

auto Output::measures() const -> Wanted_measures {
    constexpr auto sky = material_property_rows(material_property_sky) | material_property_rows(material_property_visibility);
    constexpr auto shape = material_property_rows(material_property_convexity);
    return {.sky = (read() & sky) != 0U, .shape = (read() & shape) != 0U};
}

// --- [WRITING]

auto Delivery::fit(double budget, std::uint32_t reduction, std::uint64_t rows) -> void {
    const auto side = stages_.fitting_side(budget, reduction);
    const auto resized = side != stages_.side ? std::optional{side} : std::nullopt;
    held_rows_ = std::exchange(read_, rows) == rows && !resized ? held_rows_ : nil;
    std::ranges::for_each(resized, [this](std::uint32_t across) { stages_.resize(across); });
}

auto Delivery::begin(const Output& output) -> void { range_ = output.ranged ? stages_.recorder.storing.copy(std::array{unmeasured()}) : nil; }

auto Delivery::row_tile(std::uint64_t mask, std::uint32_t step) -> id<MTLTexture> _Nullable {
    const auto side = std::max<std::size_t>(step, held_rows_.width);
    const auto slices = std::max<std::size_t>(static_cast<std::size_t>(std::popcount(mask)), held_rows_.arrayLength);
    held_rows_ = held_rows_.width == side && held_rows_.arrayLength == slices
                     ? held_rows_
                     : stages_.recorder.storing.image({.format = MTLPixelFormatRGBA32Float, .extent = MTLSizeMake(side, side, 1U), .slices = slices});
    return held_rows_;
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
    const auto mask = std::ranges::fold_left(output.planes, std::uint64_t{0U}, [](std::uint64_t held, const Plane& plane) static { return held | plane.rows(); });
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
        const id<MTLBuffer> partials = samples > material_reduction_texels ? stages_.scratch_buffer("reduced area " + std::to_string(reduction), sizeof(Reduced_area) * step * step) : nil;
        std::ranges::for_each(std::views::indices((samples + material_reduction_texels - 1U) / material_reduction_texels), [&](std::uint32_t index) {
            settings.word = index * material_reduction_texels;
            auto writing = stored.placed(Recorder::pass({.name = reduction > 1U ? "material_reduce" : "material_rows"},
                stored,
                {target.texture, id<MTLTexture>{bounds.positions}, id<MTLTexture>{bounds.slots}},
                {{3U, state}, {4U, partials, material_partials_constant}},
                settings));
            writing.weight = static_cast<double>(std::min<std::uint32_t>(material_reduction_texels, samples - settings.word));
            recorder.enqueue(writing);
        });
    };
    std::ranges::for_each(destinations | std::views::filter([](const Destination& target) static { return target.texture != nil; }), write_rows);
    const auto stored = placed(output.base);
    auto settings = stages_.domain.region(stored, stages_.side);
    settings.rows = mask;
    const auto planes = rows != nil ? std::span<const Plane>{output.planes} : std::span<const Plane>{};
    const auto exported = [&](const Plane& plane) {
        auto writing = stored.placed(Recorder::pass({.name = plane_kernel("material_export", plane.texture.pixelFormat)}, stored, {plane.texture, rows}, {}, settings));
        writing.arguments.push_back({.slot = 0U, .value = bytes(plane.lanes)});
        return writing;
    };
    const auto measured = filled(output.ranged ? range_ : nil).transform([&](id<MTLBuffer> range) {
        return tile.placed(Recorder::pass(
            {.name = "material_rows_measured"}, tile, {id<MTLTexture>{bounds.positions}, id<MTLTexture>{bounds.slots}}, {{0U, range}, {3U, state}}, stages_.domain.region(tile, stages_.side)));
    });
    std::ranges::for_each(std::views::concat(planes | std::views::transform(exported), measured), [&](const scheduling::Pass& pass) { recorder.enqueue(pass); });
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
    const auto extends = [](const Plane& plane) static { return std::cmp_less(std::popcount(plane.kept()), plane.lanes.count); };
    return stages_.domain.bounds.padding > 0U && !stages_.domain.covers_all() && std::ranges::any_of(output.planes, extends);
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
        const auto target = [&](MTLPixelFormat format) { return stages_.recorder.image(format, size.grid()); };
        Output formed = output;
        formed.base = whole.first;
        formed.planes = output.planes | std::views::transform([&](const Plane& plane) { return blank(plane, target(plane.texture.pixelFormat)); }) | std::ranges::to<std::vector>();
        Plane coverage{*stages_.program->library, target(MTLPixelFormatR32Float), std::array{material_lane{.property = material_property_coverage}}};
        coverage.lanes.formed = 1U;
        formed.planes.push_back(coverage);
        const auto below = inner.end().y;
        const std::array borders{
            Window{.first = whole.first, .size = {.x = whole.size.x, .y = inner.first.y - whole.first.y}},
            Window{.first = {.x = whole.first.x, .y = inner.first.y}, .size = {.x = inner.first.x - whole.first.x, .y = inner.size.y}},
            Window{.first = {.x = inner.end().x, .y = inner.first.y}, .size = {.x = whole.end().x - inner.end().x, .y = inner.size.y}},
            Window{.first = {.x = whole.first.x, .y = below}, .size = {.x = whole.size.x, .y = whole.end().y - below}}
        };
        return Padded_output{.formed = std::move(formed), .coverage = coverage, .borders = borders | std::views::filter([](const Window& border) static {
                                 return border.size.x > 0 && border.size.y > 0;
                             }) | std::ranges::to<std::vector>()};
    };
    return pads(output) ? std::optional{made()} : std::nullopt;
}

auto Delivery::pad(const Output& output, const Padded_output& padded) -> void {
    const auto inset = (output.window.first - padded.formed.base) / output.reduction;
    const auto numbers_of = [](const Plane& plane) static {
        const auto type = pixel_type(plane.texture.pixelFormat);
        return type == MTLDataTypeUInt ? imaging_padding_numbers_unsigned : type == MTLDataTypeInt ? imaging_padding_numbers_signed : imaging_padding_numbers_real;
    };
    const auto alike = [&](std::size_t one, std::size_t other) {
        return one / imaging_relief_planes == other / imaging_relief_planes && numbers_of(output.planes[one]) == numbers_of(output.planes[other]);
    };
    std::ranges::for_each(std::views::indices(output.planes.size()) | std::views::chunk_by(alike), [&](const auto& run) {
        imaging_padding asked{
            .reach = stages_.domain.bounds.padding,
            .numbers = numbers_of(output.planes[run.front()]),
            .first = {.x = static_cast<std::uint32_t>(inset.x), .y = static_cast<std::uint32_t>(inset.y)},
            .width = static_cast<std::uint32_t>(padded.coverage.texture.width),
            .height = static_cast<std::uint32_t>(padded.coverage.texture.height)
        };
        std::map<std::uint32_t, id<MTLResource> _Nullable> given{{imaging_padding_role_mask, padded.coverage.texture}};
        std::map<std::uint32_t, id<MTLResource> _Nullable> wanted{};
        std::ranges::for_each(run, [&](std::size_t index) {
            const auto& plane = output.planes[index];
            const auto place = static_cast<std::uint32_t>(index - run.front());
            given.emplace(imaging_padding_role_planes + place, padded.formed.planes[index].texture);
            wanted.emplace(imaging_padding_role_padded + place, plane.texture);
            std::ranges::for_each(std::views::indices(std::uint32_t{material_plane_lanes}) | std::views::filter([&](std::uint32_t channel) { return (plane.kept() >> channel & 1U) != 0U; }),
                [&](std::uint32_t channel) { std::span{asked.lanes}[material_plane_lanes * place + channel].turn = imaging_turn_kept; });
        });
        stages_.recorder.enqueue<imaging_padding_plan>(asked, output.size(), given, wanted);
    });
}

}
