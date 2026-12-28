#include "seams.hpp"

#include <optional>
#include <ranges>

#include "graphics/shading/kernel.h"

namespace graphics::materials {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto Seams::extents() const -> std::array<metal_grid_origin, 2U> {
    const auto& bounds = recorder.domain.bounds;
    const auto narrowest = 2U * static_cast<std::uint32_t>(std::ceil(feather_)) + clearance;
    const auto columns = [&](metal_wrap_mode_code wrap, std::uint32_t length) {
        const auto most = std::min<std::uint32_t>(material_cut_columns, length / 2U);
        const auto stated = bounds.overlap / bounds.placement.texel;
        const bool closes = wrap == metal_wrap_mode_code_periodic && stated > 0.0F && bounds.positions == nullptr && most >= narrowest;
        return closes ? std::max(narrowest, static_cast<std::uint32_t>(std::min(stated, static_cast<float>(most)))) : 0U;
    };
    const auto height = columns(bounds.down, bounds.height);
    return {metal_grid_origin{.x = columns(bounds.across, bounds.width), .y = bounds.height + height}, metal_grid_origin{.x = height, .y = bounds.width}};
}

auto Seams::blended(const Tile& tile, std::uint32_t axis, std::uint32_t row, const std::function<id<MTLBuffer>(const Tile&, std::uint32_t)>& make) -> id<MTLBuffer> {
    const id<MTLBuffer> own = make(tile, 0U);
    const auto& seam = cuts_[axis];
    const auto first = axis == 0U ? tile.first.x : tile.first.y;
    const auto end = std::min(first + (axis == 0U ? tile.width : tile.height), seam.extent.x);
    const auto strip = [&] { return Tile{.first = tile.first, .width = axis == 0U ? end - first : tile.width, .height = axis == 0U ? tile.height : end - first, .lattice = tile.lattice}; };
    std::ranges::for_each(seam.path != nil && first < end ? std::optional{strip()} : std::nullopt, [&](const Tile& closed) {
        auto settings = recorder.domain.region(closed, stages.side, {.x = 0U, .y = row});
        settings.axis = axis;
        settings.cut = seam.extent;
        settings.feather = feather_;
        recorder.enqueue(Recorder::pass({.name = "material_closed"}, closed, {}, {{0U, seam.path}, {4U, own}, {5U, make(closed, 1U)}}, settings));
    });
    return own;
}

auto Seams::across(const Tile& tile, std::uint32_t row, std::size_t count) -> id<MTLBuffer> {
    return blended(tile, 0U, row, [&](const Tile& strip, std::uint32_t column) { return stages.form(strip, {.x = column, .y = row}, count); });
}

auto Seams::form(const Tile& tile, std::size_t count) -> id<MTLBuffer> {
    return blended(tile, 1U, 0U, [&](const Tile& strip, std::uint32_t row) { return across(strip, row, count); });
}

auto Seams::find(std::uint32_t axis, metal_grid_origin cut) -> void { cuts_[axis] = finer != nullptr ? coarsened(*finer, axis, cut) : searched(axis, cut); }

auto Seams::coarsened(const Seams& first, std::uint32_t axis, metal_grid_origin cut) -> Tile_seam {
    const auto& [path, extent] = first.cuts_[axis];
    const id<MTLBuffer> made = recorder.storing.room<float>(cut.y);
    auto settings = recorder.domain.region({}, stages.side);
    settings.extent.y = extent.y;
    settings.words = static_cast<std::uint32_t>(first.recorder.domain.extent.x / recorder.domain.extent.x);
    recorder.enqueue(Recorder::pass({.name = "material_cut_coarsened"}, {.width = cut.y, .height = 1U}, {}, {{0U, made}, {3U, path}}, settings));
    return {.path = made, .extent = cut};
}

auto Seams::searched(std::uint32_t axis, metal_grid_origin cut) -> Tile_seam {
    auto& storing = recorder.storing;
    const auto count = std::size_t{cut.x} * cut.y;
    const Texels strip{.x = axis == 0U ? cut.x : cut.y, .y = axis == 0U ? cut.y : cut.x};
    const id<MTLBuffer> costs = storing.room<float>(count);
    const id<MTLBuffer> moves = storing.room<std::byte>(count);
    const id<MTLBuffer> path = storing.room<float>(cut.y);
    auto settings = recorder.domain.region({}, stages.side);
    settings.axis = axis;
    settings.cut = cut;
    settings.margin = static_cast<std::uint32_t>(std::ceil(feather_));
    settings.feather = feather_;
    std::ranges::for_each(tiles_in(Window{.size = strip}, strip, stages.side), [&](const Tile& tile) {
        const auto every = stages.program->surfaces.nodes.size();
        const id<MTLBuffer> own = across(tile, 0U, every);
        const id<MTLBuffer> continuation = axis == 0U ? stages.form(tile, {.x = 1U}, every) : across(tile, 1U, every);
        auto placed = settings;
        placed.first = tile.first;
        recorder.enqueue(Recorder::pass({.name = "material_difference"}, tile, {}, {{3U, own}, {4U, continuation}, {5U, costs}}, placed));
    });
    const auto stepped = [&](const char* kernel, std::uint32_t threads, id<MTLBuffer> held) {
        std::ranges::for_each(std::views::indices((cut.y + material_cut_rows - 1U) / material_cut_rows), [&](std::uint32_t step) {
            auto window = settings;
            window.first.y = step * material_cut_rows;
            window.extent.y = std::min<std::uint32_t>(material_cut_rows, cut.y - window.first.y);
            auto traced = Recorder::pass({.name = kernel}, {.width = threads, .height = 1U}, {}, {{0U, path}, {3U, held}, {4U, moves}, {5U, costs}}, window);
            traced.group = MTLSizeMake(threads, 1U, 1U);
            traced.partition = scheduling::Collective{};
            recorder.enqueue(traced);
        });
    };
    stepped("material_cut", cut.x, storing.room<float>(2UZ * cut.x));
    stepped("material_cut_traced", 1U, storing.room<std::uint32_t>(1U));
    return {.path = path, .extent = cut};
}

}
