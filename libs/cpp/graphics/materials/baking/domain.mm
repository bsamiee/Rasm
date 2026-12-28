#include "domain.hpp"

#include <simd/simd.h>

#include <cmath>
#include <functional>
#include <ranges>
#include <span>
#include <utility>

#include "graphics/imaging/relief/padding.h"
#include "graphics/materials/layouts/drawn.h"
#include "graphics/materials/layouts/unit_list.h"
#include "graphics/materials/library.hpp"
#include "steps.hpp"

using graphics::scheduling::Range;

namespace graphics::materials {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto texels_per_region = 16UZ;
constexpr Relief_relaxation usual_relaxation{.relaxation = 0.8F, .passes = 8U};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WINDOWS]

auto remainder_of(std::int64_t value, std::int64_t divisor) -> std::int64_t { return (value % divisor + divisor) % divisor; }

auto segments_of(std::int64_t first, std::int64_t size, std::int64_t length, std::int64_t step) -> std::vector<std::pair<std::int64_t, std::int64_t>> {
    const auto start = floor_of(first, length);
    return std::views::indices(static_cast<std::size_t>((first + size - start + length - 1) / length))
           | std::views::transform([=](std::size_t repeat) {
                 const auto near = std::max(first, start + static_cast<std::int64_t>(repeat) * length);
                 const auto far = std::min(first + size, start + (static_cast<std::int64_t>(repeat) + 1) * length);
                 return std::views::indices(static_cast<std::size_t>((far - near + step - 1) / step)) | std::views::transform([=](std::size_t index) {
                     const auto from = near + static_cast<std::int64_t>(index) * step;
                     return std::pair{from, std::min(step, far - from)};
                 });
             })
           | std::views::join
           | std::ranges::to<std::vector>();
}

// --- [START]

auto leaves_of(const field_tree& tree) -> std::span<const field_tree_leaf> {
    const auto* const nodes = static_cast<const field_tree_node*>(__builtin_assume_aligned(&tree + 1, alignof(field_tree_node)));
    return {static_cast<const field_tree_leaf*>(__builtin_assume_aligned(nodes + tree.node_count, alignof(field_tree_leaf))), tree.leaf_count};
}

auto covering_mask(Recorder& recorder, const material_outline& outline) -> id<MTLTexture> {
    const MTLTextureSwizzleChannels channels{.red = static_cast<MTLTextureSwizzle>(MTLTextureSwizzleRed + outline.channel)};
    const auto painted = recorder.storing.kept([&] { return scheduling::required(levels_of(borrowed(outline.mask), 0U, 1U, channels), "the mask has no view of its channel"); });
    const auto past_charts = [&](id<MTLTexture> positions) {
        const auto raster = recorder.domain.raster;
        const id<MTLTexture> covering = recorder.image(MTLPixelFormatR16Float, raster);
        const imaging_padding asked{.channel = 3U, .reach = relief_side};
        recorder.run(imaging_padding_plan, asked, raster, {{imaging_padding_role_mask, positions}, {imaging_padding_role_planes, painted}}, {{imaging_padding_role_padded, covering}});
        return covering;
    };
    return scheduling::filled(borrowed(recorder.domain.bounds.positions)).transform(past_charts).value_or(painted);
}

auto map_mask(Recorder& recorder, const material_outline& outline) -> Placement_maps {
    const auto raster = recorder.domain.raster;
    const auto level = outline.level > 0.0F ? outline.level : 0.5F;
    const id<MTLTexture> mask = covering_mask(recorder, outline);
    const imaging_outline drawn{.domain = recorder.domain.relief, .boundary = {.level = level}};
    const auto edges = recorder.run(imaging_outline_plan, drawn, raster, {{imaging_outline_role_mask, mask}}, {{imaging_outline_role_distance, nil}});
    const auto search = region_search(recorder.domain, {.low = level, .high = INFINITY, .diagonal = outline.diagonal, .capacity = outline.capacity});
    const auto found = recorder.run(imaging_regions_plan, search, raster, {{imaging_region_role_values, mask}}, {{imaging_region_role_numbers, nil}, {imaging_region_role_regions, nil}});
    const id<MTLBuffer> regions = found.buffer(imaging_region_role_regions);
    const auto capacity = regions.length / sizeof(Region);
    const id<MTLBuffer> rows = recorder.storing.room<material_set_unit>(capacity);
    recorder.dispatch("material_region_units", MTLSizeMake(capacity, 1U, 1U), {}, {{.slot = 0U, .value = Range{.buffer = regions}}, {.slot = 3U, .value = Range{.buffer = rows}}});
    return {
        .distances = edges.texture(imaging_outline_role_distance),
        .units = found.texture(imaging_region_role_numbers),
        .rows = rows,
        .stock = recorder.storing.copy(std::span{&outline.stock, 1UZ}),
    };
}

auto heights_from(Recorder& recorder, id<MTLTexture> normals, const Relief_relaxation& relaxation) -> id<MTLTexture> {
    const auto& [texel, across, down] = recorder.domain.relief;
    const simd_float2 extent{static_cast<float>(normals.width), static_cast<float>(normals.height)};
    const imaging_relief asked{.domain = {.texel_size = recorder.domain.size() / extent, .across = across, .down = down}, .relaxation = relaxation};
    return recorder.run(imaging_relief_plan, asked, MTLSizeMake(normals.width, normals.height, 1U), {{imaging_relief_role_normals, normals}}, {{imaging_relief_role_heights, nil}})
        .texture(imaging_relief_role_heights);
}

}

// --- [WINDOWS]

auto floor_of(std::int64_t value, std::int64_t step) -> std::int64_t { return value - remainder_of(value, step); }

auto tiles_in(const Window& window, Texels extent, std::int64_t step) -> std::vector<Tile> {
    const auto columns = segments_of(window.first.x, window.size.x, extent.x, step);
    const auto rows = segments_of(window.first.y, window.size.y, extent.y, step);
    return std::views::indices(columns.size() * rows.size()) | std::views::transform([&](std::size_t index) {
        const auto [left, width] = columns[index % columns.size()];
        const auto [top, height] = rows[index / columns.size()];
        return Tile{
            .first = {.x = static_cast<std::uint32_t>(remainder_of(left, extent.x)), .y = static_cast<std::uint32_t>(remainder_of(top, extent.y))},
            .width = static_cast<std::uint32_t>(width),
            .height = static_cast<std::uint32_t>(height),
            .lattice = {.x = left, .y = top}
        };
    }) | std::ranges::to<std::vector>();
}

auto parts_of(const Window& window, Texels side) -> std::vector<Window> {
    const auto columns = segments_of(0, window.size.x, window.size.x, side.x);
    const auto rows = segments_of(0, window.size.y, window.size.y, side.y);
    return std::views::indices(columns.size() * rows.size()) | std::views::transform([&](std::size_t index) {
        const auto [left, width] = columns[index % columns.size()];
        const auto [top, height] = rows[index / columns.size()];
        return Window{.first = window.first + Texels{.x = left, .y = top}, .size = {.x = width, .y = height}};
    }) | std::ranges::to<std::vector>();
}

// --- [DOMAIN]

auto Domain::at_pitch(float pitch) const -> Domain {
    const auto whole = size();
    const auto texels = [=](float length) { return std::max(1U, static_cast<std::uint32_t>(std::ceil(length / pitch - 1.0e-3F))); };
    auto over = bounds;
    over.width = texels(whole.x);
    over.height = texels(whole.y);
    const simd_float2 step = whole / simd_float2{static_cast<float>(over.width), static_cast<float>(over.height)};
    over.placement.texel = simd_reduce_max(step);
    return {.bounds = over, .owner = owner, .relief = {.texel_size = step, .across = bounds.across, .down = bounds.down}};
}

auto Domain::over(const Window& window) const -> Relief_domain {
    const auto wrap = [&](int axis, metal_wrap_mode_code stated) { return window.spans(axis, extent) || stated != metal_wrap_mode_code_periodic ? stated : metal_wrap_mode_code_clamp; };
    return {.texel_size = relief.texel_size, .across = wrap(0, relief.across), .down = wrap(1, relief.down)};
}

auto Domain::origin_of(const Window& window) const -> metal_grid_origin {
    return {.x = static_cast<std::uint32_t>(remainder_of(window.first.x, extent.x)), .y = static_cast<std::uint32_t>(remainder_of(window.first.y, extent.y))};
}

auto Domain::interior(const Window& over, const Window& need) const -> Interior {
    const auto axis = [&](int at) {
        const bool whole = over.spans(at, extent);
        return std::pair{static_cast<std::size_t>(whole ? 0 : need.first[at] - over.first[at]), static_cast<std::size_t>(whole ? extent[at] : need.size[at])};
    };
    const auto [left, width] = axis(0);
    const auto [top, height] = axis(1);
    return {.origin = MTLSizeMake(left, top, 0U), .grid = MTLSizeMake(width, height, 1U)};
}

auto Domain::region(const Tile& tile, std::uint32_t stride, metal_grid_origin continued) const -> Material_region {
    const auto& place = bounds.placement;
    const auto& turn = place.turn;
    return {
        .turn = simd_length_squared(simd_float4{turn.x, turn.y, turn.z, turn.w}) > 0.0F ? turn : metal_packed_quaternion{0.0F, 0.0F, 0.0F, 1.0F},
        .origin = place.origin,
        .domain = relief,
        .extent = {.x = bounds.width, .y = bounds.height},
        .first = tile.first,
        .continued = continued,
        .stride = stride,
        .stretch = bounds.stretch,
        .slot = bounds.slot,
        .object = owner.object,
        .instance = owner.instance,
        .face = owner.face,
        .mapped = tile.first,
        .measured = relief,
    };
}

// --- [START]

auto Environment::samples() const -> std::array<id<MTLTexture> _Nullable, 9U> {
    return {
        borrowed(given.relief),
        borrowed(given.normals),
        borrowed(given.sky),
        borrowed(given.curvature),
        borrowed(given.ground),
        borrowed(given.runoff),
        borrowed(given.hardness),
        borrowed(given.supply),
        borrowed(given.mesh)
    };
}

auto Environment::hold(scheduling::Storing& storing) -> void {
    std::ranges::for_each(data::outcomes::borrowed(outline ? std::exchange(outline->drawing, nullptr) : nullptr), [&](const material_drawing& drawing) {
        outlines = storing.copy(std::span{static_cast<const std::byte*>(__builtin_assume_aligned(drawing.tree, alignof(field_tree))), field_outline_tree_size(drawing.tree->leaf_count)});
        units = storing.copy(std::span{drawing.units, drawing.unit_count});
    });
}

auto complete(const material_drawing& drawing) -> bool {
    return drawing.tree != nullptr && drawing.units != nullptr && drawing.tree->waypoint_count == 0U
           && std::ranges::all_of(leaves_of(*drawing.tree), [&](const field_tree_leaf& leaf) { return leaf.source == field_none || leaf.source < drawing.unit_count; });
}

auto place(Recorder& recorder, const Environment& environment) -> Placement_maps {
    const auto& given = environment.given;
    const auto drawn = [&](const material_outline& outline) {
        return environment.outlines == nil ? map_mask(recorder, outline)
                                           : Placement_maps{.rows = environment.units, .stock = recorder.storing.copy(std::span{&outline.stock, 1UZ}), .outlines = environment.outlines};
    };
    auto maps = environment.outline.transform(drawn).value_or(Placement_maps{});
    maps.relief = given.relief != nullptr    ? borrowed(given.relief)
                  : given.normals != nullptr ? heights_from(recorder, borrowed(given.normals), environment.relaxation.value_or(usual_relaxation))
                                             : nil;
    return maps;
}

auto placement_bytes(const Domain& domain, const Environment& environment) -> Held_bytes {
    constexpr auto pyramid_share = 4.0 / 3.0;
    constexpr auto drawn = sizeof(simd_float4) + sizeof(simd_uint4);
    constexpr auto integrating = pyramid_share * (sizeof(simd_float2) + sizeof(float)) + sizeof(float);
    constexpr auto labeling = 5.0 * sizeof(std::uint32_t);
    constexpr auto going_on = 4.0 * sizeof(std::uint16_t);
    const auto texels = domain.all().texels();
    const bool pictured = environment.outline && environment.outlines == nil;
    const bool raised = environment.given.relief == nullptr && environment.given.normals != nullptr;
    const auto painting = labeling + (domain.bounds.positions != nullptr ? going_on : 0.0);
    return {
        .kept = texels * ((pictured ? drawn + region_bytes() : 0.0) + (raised ? sizeof(float) : 0.0)) + static_cast<double>(environment.outlines.length + environment.units.length),
        .working = texels * std::max(pictured ? painting : 0.0, raised ? integrating : 0.0)
    };
}

// --- [REGIONS]

auto region_search(const Domain& domain, Region_rule rule) -> imaging_region_search {
    rule.step = rule.step > 0.0F ? rule.step : INFINITY;
    rule.capacity = rule.capacity > 0U ? std::min(rule.capacity, domain.bounds.width * domain.bounds.height) + 1U : 0U;
    return {.domain = domain.relief, .rule = rule, .stock = {}};
}

auto region_bytes() -> double { return static_cast<double>(sizeof(Region_piece) + sizeof(Region)) / static_cast<double>(texels_per_region); }

}
