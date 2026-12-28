#include "delivery.hpp"

#include <array>
#include <bit>
#include <cmath>
#include <limits>

#include "data/outcomes/borrowed.hpp"
#include "graphics/imaging/relief/padding.h"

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

}

// --- [OUTPUTS]

auto states_lanes(const Library& library, const material_plane& plane) -> bool {
    const auto channels = std::span{plane.lanes}.first(std::clamp<std::size_t>(plane.lane_count, 1U, material_plane_lanes));
    return plane.texture != nullptr && plane.lane_count <= material_plane_lanes
           && std::ranges::all_of(channels, [&](const material_lane& lane) { return library.catalog->lanes(lane.property) > lane.lane && std::isfinite(lane.least) && std::isfinite(lane.most); });
}

auto plane_kernel(std::string name, MTLPixelFormat format) -> std::string {
    const auto type = pixel_type(format);
    return type == MTLDataTypeUInt ? name + "_counts" : type == MTLDataTypeInt ? name + "_integer" : name;
}

Plane::Plane(const Library& library, const material_plane& stated)
    : texture{borrowed(stated.texture)} {
    const std::span given{stated.lanes};
    const auto& first = given.front();
    const bool joined = material_property_is_split(first.property) && pixel_type(texture.pixelFormat) != MTLDataTypeFloat;
    lanes.count = std::min<std::uint32_t>(material_plane_lanes, stated.lane_count > 0U ? stated.lane_count : joined ? 1U : library.catalog->lanes(first.property));
    std::ranges::for_each(std::views::indices(lanes.count), [&](std::uint32_t channel) {
        const auto lane = stated.lane_count > 0U ? given[channel] : material_lane{.property = first.property, .lane = channel, .least = first.least, .most = first.most};
        const bool ranged = std::is_neq(lane.least <=> lane.most);
        const float scale = ranged ? 1.0F / (lane.most - lane.least) : 1.0F;
        std::span{lanes.each}[channel] = {.property = lane.property, .lane = lane.lane, .scale = scale, .bias = ranged ? -lane.least * scale : 0.0F};
    });
    const bool lit = stated.light != nullptr && stated.light->emitter.spectrum != lamp_spectrum_color;
    lanes.light = lit ? shading_lamp_viewed(*stated.light) : lamp_rendering{};
    lanes.lit = std::ranges::fold_left(std::views::enumerate(channels()), 0U, [&](std::uint32_t held, const auto& entry) {
        const auto& [channel, lane] = entry;
        const bool reflects =
            lane.property != material_property_emission && lane.property != material_property_fluorescence
            && std::ranges::any_of(library.catalog->channels, [&](const material_channel& known) { return known.property == static_cast<material_property>(lane.property) && known.color != 0U; });
        return held | static_cast<std::uint32_t>(lit && reflects) << static_cast<std::uint32_t>(channel);
    });
}

auto Plane::rows() const -> std::uint64_t {
    const auto beside = (lanes.missing != 0U ? material_property_rows(material_property_coverage) : 0U) | (lanes.lit != 0U ? material_property_rows(material_property_metamerism) : 0U);
    return std::ranges::fold_left(
        channels(), beside, [](std::uint64_t held, const Delivery_lane& lane) static { return held | material_property_rows(static_cast<material_property>(lane.property)); });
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
        .planes =
            data::outcomes::borrowed(stated.planes, stated.plane_count) | std::views::transform([&](const material_plane& plane) { return Plane{library, plane}; }) | std::ranges::to<std::vector>(),
        .base = {.x = stated.first.x, .y = stated.first.y},
        .rows = borrowed(stated.rows),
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

// --- [ROWS]

auto Delivery::write_rows(const Tile& tile, id<MTLBuffer> state, id<MTLTexture> texture, std::uint64_t mask, bool whole, metal_grid_origin source, std::uint32_t reduction) -> void {
    const auto& bounds = recorder.domain.bounds;
    auto settings = recorder.domain.region(tile, stages.side, source);
    settings.rows = mask;
    settings.whole = whole ? 1U : 0U;
    settings.words = reduction;
    const auto samples = reduction * reduction;
    const auto step = stages.side / reduction;
    const id<MTLBuffer> partials = samples > material_reduction_texels ? stages.scratch_buffer("reduced area " + std::to_string(reduction), sizeof(Reduced_area) * step * step) : nil;
    std::ranges::for_each(std::views::indices((samples + material_reduction_texels - 1U) / material_reduction_texels), [&](std::uint32_t index) {
        auto window = settings;
        window.word = index * material_reduction_texels;
        auto writing = stages.at_points(
            Recorder::pass({.name = reduction > 1U ? "material_reduce" : "material_rows"}, tile, {texture, borrowed(bounds.positions), borrowed(bounds.slots)}, {{3U, state}, {4U, partials}}, window));
        writing.weight = static_cast<double>(std::min<std::uint32_t>(material_reduction_texels, samples - window.word));
        recorder.enqueue(writing);
    });
}

auto Delivery::row_tile(std::uint64_t mask, std::uint32_t step) -> id<MTLTexture> {
    const std::pair key{mask, step};
    const auto found = tiles_.find(key);
    const auto made = [&] { return recorder.storing.image({.format = MTLPixelFormatRGBA32Float, .extent = MTLSizeMake(step, step, 1U), .slices = static_cast<std::size_t>(std::popcount(mask))}); };
    return found != tiles_.end() ? found->second : tiles_.emplace(key, made()).first->second;
}

auto Delivery::note(const Tile& tile, id<MTLBuffer> state, id<MTLBuffer> range) -> void {
    const auto& bounds = recorder.domain.bounds;
    recorder.enqueue(stages.at_points(
        Recorder::pass({.name = "material_rows_measured"}, tile, {borrowed(bounds.positions), borrowed(bounds.slots)}, {{0U, range}, {3U, state}}, recorder.domain.region(tile, stages.side))));
}

auto Delivery::measure(const Window& part, id<MTLBuffer> range) -> void {
    const auto count = stages.program->surfaces.nodes.size();
    std::ranges::for_each(tiles_in(part, recorder.domain.extent, stages.side), [&](const Tile& tile) { note(tile, seams.form(tile, count), range); });
}

// --- [PLANES]

auto Delivery::export_plane(const Tile& tile, const Plane& plane, id<MTLTexture> rows, std::uint64_t mask) -> void {
    auto settings = recorder.domain.region(tile, stages.side);
    settings.rows = mask;
    auto writing = stages.at_points(Recorder::pass({.name = plane_kernel("material_export", plane.texture.pixelFormat)}, tile, {plane.texture, rows}, {}, settings));
    writing.arguments.push_back({.slot = 0U, .value = bytes(plane.lanes)});
    recorder.enqueue(writing);
}

auto Delivery::write(const Output& output, id<MTLBuffer> state, const Tile& rows, const Tile& planes, metal_grid_origin source) -> void {
    const auto mask = std::ranges::fold_left(output.planes, std::uint64_t{0U}, [](std::uint64_t held, const Plane& plane) static { return held | plane.rows(); });
    std::ranges::for_each(filled(output.rows), [&](id<MTLTexture> held) { write_rows(rows, state, held, output.row_mask, true, source, output.reduction); });
    std::ranges::for_each(filled(mask != 0U ? row_tile(mask, stages.side / output.reduction) : nil), [&](id<MTLTexture> held) {
        write_rows(planes, state, held, mask, false, source, output.reduction);
        std::ranges::for_each(output.planes, [&](const Plane& plane) { export_plane(planes, plane, held, mask); });
    });
}

auto Delivery::form(const Output& output, const Window& part, std::size_t count) -> void {
    const std::int64_t reduction = output.reduction;
    std::ranges::for_each(tiles_in(part, recorder.domain.extent, stages.side / reduction * reduction), [&](const Tile& source) {
        const auto placed = [&](Texels base) {
            const auto place = (source.lattice - base) / reduction;
            return Tile{
                .first = {.x = static_cast<std::uint32_t>(place.x), .y = static_cast<std::uint32_t>(place.y)}, .width = source.width / output.reduction, .height = source.height / output.reduction
            };
        };
        write(output, seams.form(source, count), placed(output.window.first), placed(output.base), source.first);
    });
}

// --- [PADDING]

auto Delivery::pads(const Output& output) const -> bool {
    const auto extends = [](const Plane& plane) static { return static_cast<std::uint32_t>(std::popcount(plane.kept())) < plane.lanes.count; };
    return recorder.domain.bounds.padding > 0U && !recorder.domain.covers_all() && std::ranges::any_of(output.planes, extends);
}

auto Delivery::widened(const Output& output) const -> Window {
    const auto& [first, size] = output.window;
    const auto end = output.window.end();
    const std::int64_t reduction = output.reduction;
    const std::int64_t padding = recorder.domain.bounds.padding;
    const auto room = [&](std::int64_t texels) { return std::min(padding, texels / reduction) * reduction; };
    const Texels before{.x = room(first.x), .y = room(first.y)};
    const Texels after{.x = room(recorder.domain.extent.x - end.x), .y = room(recorder.domain.extent.y - end.y)};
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
        const auto target = [&](MTLPixelFormat format) { return recorder.image(format, size); };
        Output formed = output;
        formed.base = whole.first;
        formed.planes = output.planes | std::views::transform([&](const Plane& plane) { return blank(plane, target(plane.texture.pixelFormat)); }) | std::ranges::to<std::vector>();
        Plane coverage{*stages.program->library, {.texture = (__bridge void*)target(MTLPixelFormatR32Float), .lanes = {{.property = material_property_coverage}}}};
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
    const auto alike = [&](std::size_t one, std::size_t other) { return one / relief_planes == other / relief_planes && numbers_of(output.planes[one]) == numbers_of(output.planes[other]); };
    std::ranges::for_each(std::views::indices(output.planes.size()) | std::views::chunk_by(alike), [&](const auto& run) {
        imaging_padding asked{
            .reach = recorder.domain.bounds.padding,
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
        recorder.run<imaging_padding_plan>(asked, output.size(), given, wanted);
    });
}

// --- [MEASURES]

auto unmeasured() -> Texel_range {
    Texel_range range{};
    std::ranges::fill(range.least, std::numeric_limits<std::uint32_t>::max());
    return range;
}

auto measured(const Texel_range& range) -> material_measure {
    constexpr auto sign = 1U << 31U;
    constexpr std::size_t row = sizeof(simd_float4) / sizeof(float);
    const auto valued = [](std::span<const std::uint32_t, material_texel_lanes> ranks) static {
        std::array<float, material_texel_lanes> values{};
        std::ranges::transform(ranks, values.begin(), [](std::uint32_t rank) static { return std::bit_cast<float>((rank & sign) != 0U ? rank ^ sign : ~rank); });
        return std::bit_cast<material_texel>(values);
    };
    const std::span least{range.least};
    const std::span most{range.most};
    const auto varies = [&](std::size_t lane) { return least[lane] < most[lane]; };
    const auto varying = std::ranges::fold_left(std::views::indices(std::size_t{material_texel_lanes}) | std::views::filter(varies),
        std::uint64_t{0U},
        [](std::uint64_t held, std::size_t lane) static { return held | std::uint64_t{1U} << (lane / row); });
    return least.front() > most.front() ? material_measure{} : material_measure{.least = valued(least), .most = valued(most), .varying = varying};
}

}
