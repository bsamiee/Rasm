#include "domain.hpp"

#include <simd/simd.h>

#include <algorithm>
#include <ranges>

using graphics::scheduling::Argument;
using graphics::scheduling::bytes;
using graphics::scheduling::Executor;
using graphics::scheduling::Kernel;
using graphics::scheduling::Operation;
using graphics::scheduling::Pass;
using graphics::scheduling::Range;
using graphics::scheduling::Recording;
using graphics::scheduling::Step;

namespace graphics::materials {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto idle_bytes = std::uint64_t{1U};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DOMAIN]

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
        .texel = place.texel,
        .domain = relief,
        .extent = {.x = bounds.width, .y = bounds.height},
        .first = tile.first,
        .continued = continued,
        .stride = stride,
        .stretch = bounds.stretch,
        .footprint = footprint,
        .slot = bounds.slot,
        .object = owner.object,
        .instance = owner.instance,
        .face = owner.face,
        .mapped = tile.first,
        .measured = relief,
    };
}

// --- [PASSES]

auto Recorder::pass(Kernel kernel, const Tile& tile, std::vector<id<MTLTexture> _Nullable> textures, const std::map<std::size_t, id<MTLBuffer> _Nullable>& buffers, const Material_region& constants)
    -> Pass {
    std::vector<Argument> arguments{{.slot = 2U, .value = bytes(constants)}};
    std::ranges::for_each(buffers, [&](const auto& bound) { arguments.insert(arguments.end(), bound.second != nil ? 1U : 0U, Argument{.slot = bound.first, .value = Range{.buffer = bound.second}}); });
    return {
        .kernel = std::move(kernel),
        .grid = MTLSizeMake(tile.width, tile.height, 1U),
        .origin = MTLSizeMake(tile.first.x, tile.first.y, 0U),
        .textures = std::move(textures),
        .arguments = std::move(arguments),
    };
}

auto Recorder::enqueue(const Pass& pass) -> void {
    const Step step{pass};
    storing.outcome = storing.outcome.and_then([&] { return send(std::span{&step, 1UZ}); });
}

auto Recorder::run(Operation operation) -> void {
    const auto filled = [](std::uint64_t roles, const auto& entry) static {
        const auto& [role, bound] = entry;
        return roles | (bound.resource != nil ? std::uint64_t{1U} << role : 0U);
    };
    operation.request.held = std::ranges::fold_left(std::views::enumerate(operation.resources), std::uint64_t{}, filled);
    storing.outcome =
        storing.outcome.and_then([&] { return Executor{queue, idle_bytes}.steps(std::span{&operation, 1UZ}); }).and_then([&](const Recording& recording) { return send(recording.steps); });
}

auto Recorder::dispatch(std::string kernel, MTLSize grid, std::vector<id<MTLTexture> _Nullable> textures, std::vector<Argument> arguments, double weight, MTLSize origin) -> void {
    arguments.insert(arguments.end(), std::ranges::contains(arguments, 1U, &Argument::slot) ? 0U : 1U, Argument{.slot = 1U, .value = bytes(domain.relief)});
    enqueue({.kernel = {.name = std::move(kernel)}, .grid = grid, .origin = origin, .textures = std::move(textures), .arguments = std::move(arguments), .weight = weight});
}

auto Recorder::image(MTLPixelFormat format, MTLSize extent) -> id<MTLTexture> { return storing.image({.format = format, .extent = extent}); }

auto Recorder::image(MTLPixelFormat format, Texels size) -> id<MTLTexture> { return image(format, MTLSizeMake(static_cast<std::size_t>(size.x), static_cast<std::size_t>(size.y), 1U)); }

}
