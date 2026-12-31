#include "seams.hxx"

#include <algorithm>
#include <cmath>
#include <limits>
#include <numeric>
#include <ranges>
#include <utility>

namespace graphics::materials {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STRIPS]

auto Seams::strip(std::uint32_t axis) const -> float {
    const auto& bounds = stages.domain.bounds;
    const bool repeats = (axis == 0U ? bounds.across : bounds.down) == shading_texture_wrap_periodic && bounds.positions == nullptr;
    return repeats ? std::min(bounds.overlap, 0.5F * stages.domain.size()[axis]) : 0.0F;
}

auto Seams::pitch() const -> float {
    constexpr auto columns = 128.0F;
    constexpr auto narrower = [](float held, float width) static { return width > 0.0F ? std::min(held, width) : held; };
    return std::ranges::fold_left(std::array{strip(0U), strip(1U)}, std::numeric_limits<float>::infinity(), narrower) / columns;
}

auto Seams::feather(std::uint32_t axis) const -> float {
    const auto& bounds = stages.domain.bounds;
    const auto texel = stages.domain.relief.texel_size[axis];
    const auto widest = static_cast<float>(std::min({std::uint32_t{material_cut_columns}, bounds.width / 2U, bounds.height / 2U}));
    return std::max(texel, std::min(bounds.feather, texel * std::floor(0.5F * (widest - float{clearance}))));
}

auto Seams::extents() const -> std::array<shading_kernel_origin, 2U> {
    const auto& bounds = stages.domain.bounds;
    const auto columns = [&](std::uint32_t axis, std::uint32_t length) {
        const auto width = strip(axis);
        const auto most = std::min<std::uint32_t>(material_cut_columns, length / 2U);
        const auto fitted = [&] {
            const auto texel = stages.domain.relief.texel_size[axis];
            const auto narrowest = 2U * static_cast<std::uint32_t>(std::ceil(feather(axis) / texel)) + clearance;
            return most >= narrowest ? std::clamp(static_cast<std::uint32_t>(width / texel), narrowest, most) : 0U;
        };
        return width > 0.0F && length >= least_side ? fitted() : 0U;
    };
    const auto height = columns(1U, bounds.height);
    return {shading_kernel_origin{.x = columns(0U, bounds.width), .y = bounds.height + height}, shading_kernel_origin{.x = height, .y = bounds.width}};
}

auto Seams::held_bytes() const -> Held_bytes {
    return std::ranges::fold_left(extents() | std::views::filter([](shading_kernel_origin cut) static { return cut.x > 0U; }), Held_bytes{}, [](Held_bytes held, shading_kernel_origin cut) static {
        return held.beside({.kept = static_cast<double>(cut.y) * sizeof(float), .working = static_cast<double>(cut.x) * cut.y * (sizeof(float) + sizeof(std::byte))});
    });
}

auto Seams::copies(const Tile& tile) const -> std::uint32_t {
    const auto& texel = stages.domain.relief.texel_size;
    const auto twice = [&](std::uint32_t axis, std::uint32_t first) { return static_cast<float>(first) * texel[axis] < strip(axis) ? 2U : 1U; };
    return twice(0U, tile.first.x) * twice(1U, tile.first.y);
}

auto Seams::stays(const Program& earlier, std::size_t unchanged) const -> bool {
    const auto formed = stages.program->surfaces.graph.formed;
    return !std::isfinite(pitch()) || (earlier.surfaces.graph.formed == formed && unchanged >= formed);
}

// --- [CLOSING]

auto Seams::blended(const Tile& tile, std::uint32_t axis, std::uint32_t row, const auto& make) -> id<MTLBuffer> _Nullable {
    const id<MTLBuffer> _Nullable own = make(tile, 0U);
    const auto& seam = cuts[axis];
    const auto length = axis == 0U ? tile.width : tile.height;
    const auto overlap = [&] {
        const auto first = axis == 0U ? tile.first.x : tile.first.y;
        const auto columns = static_cast<std::uint32_t>(std::ceil(seam.width / stages.domain.relief.texel_size[axis]));
        return std::min(length, std::saturating_sub(columns, first));
    };
    const auto blend = [&](std::uint32_t count, id<MTLBuffer> into) {
        auto strip = tile;
        (axis == 0U ? strip.width : strip.height) = count;
        auto settings = stages.domain.region(strip, stages.side, {.x = 0U, .y = row});
        settings.axis = axis;
        settings.cut = {.x = 0U, .y = seam.places};
        settings.spacing = seam.spacing;
        settings.feather = seam.feather;
        stages.recorder.enqueue(strip.placed(Recorder::pass({.name = "material_closed"}, strip, {}, {{0U, seam.path}, {4U, into}, {5U, make(strip, 1U)}}, settings)));
        return into;
    };
    const bool closes = own != nil && seam.path != nil && (!tile.points || (tile.points->closing >> axis & 1U) != 0U);
    const auto count = closes && !tile.points ? overlap() : length;
    return closes && count > 0U ? blend(count, own) : own;
}

auto Seams::across(const Tile& tile, std::uint32_t row, std::optional<std::size_t> surface) -> id<MTLBuffer> _Nullable {
    return blended(tile, 0U, row, [&](const Tile& strip, std::uint32_t column) { return stages.form(strip, {.x = column, .y = row}, surface); });
}

auto Seams::form(const Tile& tile, std::optional<std::size_t> surface) -> id<MTLBuffer> _Nullable {
    return blended(tile, 1U, 0U, [&](const Tile& strip, std::uint32_t row) { return across(strip, row, surface); });
}

// --- [SEARCHING]

auto Seams::find(std::uint32_t axis, shading_kernel_origin cut) -> void {
    cuts[axis] = {};
    auto& storing = stages.recorder.storing();
    const auto count = std::size_t{cut.x} * cut.y;
    const Texels strip{.x = axis == 0U ? cut.x : cut.y, .y = axis == 0U ? cut.y : cut.x};
    const id<MTLBuffer> costs = storing.room<float>(count);
    const id<MTLBuffer> moves = storing.room<std::byte>(count);
    const id<MTLBuffer> path = storing.room<float>(cut.y);
    const auto& texel = stages.domain.relief.texel_size;
    auto settings = stages.domain.region({}, stages.side);
    settings.axis = axis;
    settings.cut = cut;
    settings.feather = feather(axis);
    settings.margin = static_cast<std::uint32_t>(std::ceil(settings.feather / texel[axis]));
    stages.bare = true;
    std::ranges::for_each(tiles_in(Window{.size = strip}, strip, stages.side), [&](const Tile& tile) {
        const auto formed = stages.program->surfaces.graph.formed;
        const id<MTLBuffer> _Nullable own = across(tile, 0U, formed);
        const id<MTLBuffer> _Nullable continuation = axis == 0U ? stages.form(tile, {.x = 1U}, formed) : across(tile, 1U, formed);
        auto placed = settings;
        placed.first = tile.first;
        stages.recorder.enqueue(Recorder::pass({.name = "material_difference"}, tile, {}, {{3U, own}, {4U, continuation}, {5U, costs}}, placed));
    });
    stages.bare = false;
    const auto stepped = [&](const char* kernel, std::uint32_t threads, id<MTLBuffer> held) {
        std::ranges::for_each(std::views::indices((cut.y + material_cut_rows - 1U) / material_cut_rows), [&](std::uint32_t step) {
            auto window = settings;
            window.first.y = step * material_cut_rows;
            window.extent.y = std::min<std::uint32_t>(material_cut_rows, cut.y - window.first.y);
            auto traced = Recorder::pass({.name = kernel}, {.width = threads, .height = 1U}, {}, {{0U, path}, {3U, held}, {4U, moves}, {5U, costs}}, window);
            traced.group = traced.grid;
            traced.cut = scheduling_axis_flags_none;
            stages.recorder.enqueue(std::move(traced));
        });
    };
    stepped("material_cut", cut.x, storing.room<float>(2UZ * cut.x));
    stepped("material_cut_traced", 1U, storing.room<std::uint32_t>(1U));
    cuts[axis] = {.path = path, .places = cut.y, .spacing = texel[1U - axis], .width = static_cast<float>(cut.x) * texel[axis], .feather = settings.feather};
}

}
