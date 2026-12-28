#include "placement.hpp"

#include <simd/simd.h>

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstddef>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/imaging/relief/outlines.h"
#include "regions.hpp"

using graphics::scheduling::Argument;
using graphics::scheduling::bytes;
using graphics::scheduling::Range;

namespace graphics::materials {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr Relief_relaxation usual_relaxation{.relaxation = 0.8F, .passes = 8U};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto integrate_normals(Recorder& recorder, id<MTLTexture> normals, const Relief_relaxation& settings) -> id<MTLTexture> {
    const auto raster = recorder.domain.raster;
    std::vector rises{recorder.relief("relief_rises", {recorder.image(MTLPixelFormatRG32Float, raster), normals})};
    std::ranges::for_each(std::views::indices(std::bit_width(std::max(raster.width, raster.height) - 1U)), [&](auto) {
        const id<MTLTexture> finer = rises.back();
        rises.push_back(recorder.relief("relief_rises", {recorder.image(MTLPixelFormatRG32Float, MTLSizeMake((finer.width + 1U) / 2U, (finer.height + 1U) / 2U, 1U)), nil, finer}));
    });
    const auto solved = std::ranges::fold_left(rises | std::views::reverse, id<MTLTexture>{nil}, [&](id<MTLTexture> _Nullable coarse, id<MTLTexture> rise) {
        return recorder.relief("relief_heights", {recorder.image(MTLPixelFormatR32Float, MTLSizeMake(rise.width, rise.height, 1U)), rise, coarse});
    });
    return std::ranges::fold_left(std::views::indices(settings.passes), solved, [&](id<MTLTexture> held, auto) {
        return recorder.relief("relief_relaxation", {recorder.image(MTLPixelFormatR32Float, raster), rises.front(), held}, settings);
    });
}

auto leaves_of(const field_tree& tree) -> std::span<const field_tree_leaf> {
    const auto* const nodes = static_cast<const field_tree_node*>(__builtin_assume_aligned(&tree + 1, alignof(field_tree_node)));
    return {static_cast<const field_tree_leaf*>(__builtin_assume_aligned(nodes + tree.node_count, alignof(field_tree_leaf))), tree.leaf_count};
}

auto map_mask(Recorder& recorder, const material_outline& outline) -> Placement_maps {
    const auto raster = recorder.domain.raster;
    const auto level = outline.level > 0.0F ? outline.level : 0.5F;
    const auto texels = raster.width * raster.height;
    const id<MTLTexture> mask = borrowed(outline.mask);
    const id<MTLTexture> distances = recorder.image(MTLPixelFormatRGBA32Float, raster);
    auto& storing = recorder.storing;
    const std::vector<Argument> arguments{
        {.slot = 0U, .value = bytes(Relief_boundary{.level = level, .channel = outline.channel})},
        {.slot = 2U, .value = Range{.buffer = storing.room<std::uint16_t>(texels * 2U)}},
        {.slot = 3U, .value = Range{.buffer = storing.room<std::uint32_t>(recorder.domain.relief.down == metal_wrap_mode_code_periodic ? texels * 2U : texels)}},
        {.slot = 4U, .value = Range{.buffer = storing.room<std::uint32_t>(texels)}}
    };
    const auto run = [&](const char* kernel, MTLSize grid, double weight = 1.0) { recorder.dispatch(kernel, grid, {mask, distances}, arguments, weight); };
    run("boundary_edges", raster);
    run("boundary_rows", MTLSizeMake(raster.height, 2U, 1U), static_cast<double>(raster.width));
    run("boundary_distances", MTLSizeMake(raster.width, 1U, 1U), static_cast<double>(raster.height));
    const auto groups = label_regions(recorder, mask, {.low = level, .high = INFINITY, .channel = outline.channel, .diagonal = outline.diagonal, .capacity = outline.capacity});
    return {
        .distances = distances,
        .units = number_regions(recorder, groups, MTLPixelFormatRGBA32Uint),
        .rows = lay_regions(recorder, groups),
        .stock = storing.copy(std::span{&outline.stock, 1UZ}),
    };
}

}

auto Environment::samples() const -> std::array<id<MTLTexture> _Nullable, 10U> {
    return {
        borrowed(given.relief),
        borrowed(given.normals),
        borrowed(given.sky),
        borrowed(given.curvature),
        borrowed(given.ground),
        borrowed(given.runoff),
        borrowed(given.hardness),
        borrowed(given.supply),
        borrowed(given.mesh),
        borrowed(outline ? outline->mask : nullptr)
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
                  : given.normals != nullptr ? integrate_normals(recorder, borrowed(given.normals), environment.relaxation.value_or(usual_relaxation))
                                             : nil;
    return maps;
}

auto placement_bytes(const Domain& domain, const Environment& environment) -> Held_bytes {
    constexpr auto pyramid_share = 4.0 / 3.0;
    constexpr auto drawn = sizeof(simd_float4) + sizeof(simd_uint4);
    constexpr auto integrating = pyramid_share * (sizeof(simd_float2) + sizeof(float)) + sizeof(float);
    constexpr auto labeling = 5.0 * sizeof(std::uint32_t);
    const auto texels = domain.all().texels();
    const bool pictured = environment.outline && environment.outlines == nil;
    const bool raised = environment.given.relief == nullptr && environment.given.normals != nullptr;
    return {
        .kept = texels * ((pictured ? drawn + region_bytes() : 0.0) + (raised ? sizeof(float) : 0.0)) + static_cast<double>(environment.outlines.length + environment.units.length),
        .working = texels * std::max(pictured ? labeling : 0.0, raised ? integrating : 0.0)
    };
}

}
