#include "delivery.hpp"

#include <bit>
#include <ranges>
#include <string>

#include "graphics/imaging/filters/distance_transform.h"

using graphics::scheduling::Argument;
using graphics::scheduling::bytes;
using graphics::scheduling::filled;
using graphics::scheduling::Range;
using graphics::scheduling::required;

namespace graphics::materials {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto plane_kernel(std::string name, MTLPixelFormat format) -> std::string {
    const auto type = pixel_type(format);
    return type == MTLDataTypeUInt ? name + "_counts" : type == MTLDataTypeInt ? name + "_integer" : name;
}

auto colored(const material_plane& plane) -> bool { return plane.property != material_property_coverage; }

}

// --- [OUTPUTS]

auto Output::retained(std::span<const material_plane> planes, id<MTLTexture> _Nullable rows) -> std::vector<id<MTLTexture>> {
    return std::views::concat(planes | std::views::transform(&material_plane::texture) | std::views::transform(borrowed), std::views::single(rows))
           | std::views::filter([](id<MTLTexture> _Nullable texture) static { return texture != nil; })
           | std::ranges::to<std::vector<id<MTLTexture>>>();
}

auto Output::size() const -> MTLSize {
    const auto target = rows != nil || planes.empty() ? rows : borrowed(planes.front().texture);
    return MTLSizeMake(target.width, target.height, 1U);
}

auto Output::source() const -> Window {
    const auto extent = size();
    const Texels target{.x = static_cast<std::int64_t>(extent.width), .y = static_cast<std::int64_t>(extent.height)};
    return {.first = {.x = first.x, .y = first.y}, .size = target * reduction};
}

// --- [ROWS]

auto Delivery::write_rows(const Tile& tile, id<MTLBuffer> state, const Row_target& target, metal_grid_origin source, std::uint32_t reduction) -> void {
    auto settings = recorder.domain.region(tile, stages.side, source);
    settings.rows = target.mask;
    settings.whole = target.whole ? 1U : 0U;
    settings.words = reduction;
    const auto samples = reduction * reduction;
    const auto step = stages.side / reduction;
    const id<MTLBuffer> partials = samples > material_reduction_texels ? stages.scratch_buffer("reduced area " + std::to_string(reduction), sizeof(Material_area) * step * step) : nil;
    std::ranges::for_each(std::views::indices((samples + material_reduction_texels - 1U) / material_reduction_texels), [&](std::uint32_t index) {
        auto window = settings;
        window.word = index * material_reduction_texels;
        auto writing =
            Recorder::pass({.name = reduction > 1U ? "material_reduce" : "material_rows"}, tile, {target.texture, borrowed(recorder.domain.bounds.positions)}, {{3U, state}, {4U, partials}}, window);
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

// --- [PLANES]

auto Delivery::export_plane(const Tile& tile, const material_plane& plane, id<MTLTexture> _Nullable rows, std::uint64_t mask) -> void {
    const id<MTLTexture> output = borrowed(plane.texture);
    const float span = std::is_neq(plane.least <=> plane.most) ? plane.most - plane.least : 1.0F;
    auto settings = recorder.domain.region(tile, stages.side);
    settings.rows = mask;
    settings.property = plane.property;
    settings.lanes = stages.program->library->lanes(plane.property);
    settings.scale = 1.0F / span;
    settings.bias = std::is_neq(plane.least <=> plane.most) ? -plane.least / span : 0.0F;
    recorder.enqueue(Recorder::pass({.name = plane_kernel("material_export", output.pixelFormat)}, tile, {output, rows}, {}, settings));
}

auto Delivery::form(const Output& output, Texels base, const Window& part, std::size_t count) -> void {
    const auto mask = std::ranges::fold_left(output.planes, std::uint64_t{0U}, [](std::uint64_t held, const material_plane& plane) static { return held | material_property_rows(plane.property); });
    const auto reduction = output.reduction;
    const auto step = stages.side / reduction;
    const id<MTLTexture> rows = mask != 0U ? row_tile(mask, step) : nil;
    std::ranges::for_each(tiles_in(part, recorder.domain.extent, std::int64_t{step} * reduction), [&](const Tile& source) {
        const auto place = (source.lattice - base) / reduction;
        const Tile tile{.first = {.x = static_cast<std::uint32_t>(place.x), .y = static_cast<std::uint32_t>(place.y)}, .width = source.width / reduction, .height = source.height / reduction};
        const id<MTLBuffer> state = seams.form(source, count);
        std::ranges::for_each(filled(output.rows), [&](id<MTLTexture> held) { write_rows(tile, state, {.texture = held, .mask = output.row_mask, .whole = true}, source.first, reduction); });
        std::ranges::for_each(filled(rows), [&](id<MTLTexture> held) { write_rows(tile, state, {.texture = held, .mask = mask}, source.first, reduction); });
        std::ranges::for_each(output.planes, [&](const material_plane& plane) { export_plane(tile, plane, rows, mask); });
    });
}

// --- [PADDING]

auto Delivery::padded(const Output& output) -> Padded_output {
    const auto& domain = recorder.domain;
    const auto target = output.size();
    const bool pads = domain.bounds.padding > 0U && domain.bounds.positions != nullptr && std::ranges::any_of(output.planes, colored);
    const bool window = target.width != domain.raster.width || target.height != domain.raster.height;
    const auto made = [&] {
        Padded_output padded{.formed = output, .coverage = window ? recorder.image(MTLPixelFormatR32Float, target) : nil, .exports = {}, .pads = true};
        std::ranges::for_each(padded.formed.planes, [&](material_plane& plane) {
            const id<MTLTexture> own = borrowed(plane.texture);
            const id<MTLTexture> export_to = colored(plane) ? recorder.image(own.pixelFormat, target) : own;
            padded.exports.push_back(export_to);
            plane.texture = (__bridge void*)export_to;
        });
        std::ranges::for_each(filled(padded.coverage), [&](id<MTLTexture> mask) { padded.formed.planes.push_back({.texture = (__bridge void*)mask, .property = material_property_coverage}); });
        return padded;
    };
    return pads ? made() : Padded_output{.formed = output};
}

auto Delivery::pad_charts(id<MTLTexture> donors, std::span<const material_plane> planes, std::span<const id<MTLTexture>> exports) -> void {
    auto& storing = recorder.storing;
    const auto padding = recorder.domain.bounds.padding;
    const auto target = MTLSizeMake(donors.width, donors.height, 1U);
    const imaging_distance_transform transform{
        .threshold = 0.0F, .first = 1U << 3U, .second = 0U, .complement = 0U, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp, .texel_size = {1.0F, 1.0F}
    };
    const Range nearest{.buffer = storing.room<std::byte>(imaging_distance_bytes(transform, static_cast<std::uint32_t>(target.width), static_cast<std::uint32_t>(target.height)))};
    const std::vector<Argument> searched{{.slot = 0U, .value = nearest}, {.slot = 1U, .value = bytes(transform)}};
    const std::vector<Argument> arguments{{.slot = 0U, .value = nearest}, {.slot = 1U, .value = bytes(padding * padding)}};
    recorder.dispatch("imaging_distance_rows", MTLSizeMake(target.height, 1U, 1U), {donors}, searched, static_cast<double>(target.width));
    recorder.dispatch("imaging_distance_columns", MTLSizeMake(target.width, 1U, 1U), {donors}, searched, static_cast<double>(target.height));
    std::ranges::for_each(std::views::zip(planes, exports) | std::views::filter([](const auto& pair) static { return colored(std::get<0>(pair)); }), [&](const auto& pair) {
        const auto& [plane, made] = pair;
        std::vector<id<MTLTexture> _Nullable> textures(relief_planes + 1U, nil);
        textures.front() = borrowed(plane.texture);
        textures.back() = made;
        recorder.dispatch(plane_kernel("chart_padding", made.pixelFormat), target, std::move(textures), arguments);
    });
}

auto Delivery::pad(const Output& output, const Padded_output& padded) -> void {
    const auto covered = [&] {
        constexpr MTLTextureSwizzleChannels channels{.alpha = MTLTextureSwizzleRed};
        return required(levels_of(padded.coverage, 0U, 1U, channels), nil, "the output window has no view of its chart coverage");
    };
    const auto donors = [&] { return padded.coverage != nil ? recorder.storing.kept(covered) : borrowed(recorder.domain.bounds.positions); };
    std::ranges::for_each(padded.pads ? filled(donors()) : std::nullopt, [&](id<MTLTexture> positions) { pad_charts(positions, output.planes, padded.exports); });
}

}
