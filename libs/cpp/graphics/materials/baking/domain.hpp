#pragma once

#import <Metal/MTLPixelFormat.h>
#import <Metal/MTLTexture.h>
#import <Metal/MTLTypes.h>
#include <objc/objc.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <map>
#include <memory>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "graphics/imaging/relief/domain.h"
#include "graphics/materials/library.hpp"
#include "graphics/scheduling/operations.hpp"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/queue.hpp"
#include "graphics/scheduling/schedule.hpp"
#include "graphics/scheduling/transients.hpp"
#include "windows.hpp"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Interior {
    MTLSize origin;
    MTLSize grid;
};

struct Held_bytes {
    double kept{};
    double working{};

    auto beside(Held_bytes other) const -> Held_bytes { return {.kept = kept + other.kept, .working = std::max(working, other.working)}; }
};

struct Host_object {
    std::uint32_t object{};
    std::uint32_t instance{};
    std::uint32_t face{};

    auto operator==(const Host_object&) const -> bool = default;
};

struct Domain {
    material_domain bounds;
    float footprint{};
    Host_object owner{};
    Relief_domain relief{.texel_size = bounds.placement.texel, .across = bounds.across, .down = bounds.down};
    Texels extent{.x = bounds.width, .y = bounds.height};
    MTLSize raster{MTLSizeMake(bounds.width, bounds.height, 1U)};

    auto covers_all() const -> bool { return bounds.positions == nullptr && bounds.slots == nullptr; }

    auto all() const -> Window { return {.size = extent}; }

    auto texel() const -> float { return footprint > 0.0F ? footprint : bounds.placement.texel; }

    auto over(const Window& window) const -> Relief_domain;

    auto origin_of(const Window& window) const -> metal_grid_origin;

    auto interior(const Window& over, const Window& need) const -> Interior;

    auto region(const Tile& tile, std::uint32_t stride, metal_grid_origin continued = {}) const -> Material_region;
};

struct Recorder {
    const Domain& domain;
    std::shared_ptr<scheduling::Queue> queue;
    scheduling::Storing storing;
    std::function<std::expected<void, scheduling::Failure>(std::span<const scheduling::Step>)> send{};

    static auto pass(
        scheduling::Kernel kernel, const Tile& tile, std::vector<id<MTLTexture> _Nullable> textures, const std::map<std::size_t, id<MTLBuffer> _Nullable>& buffers, const Material_region& constants)
        -> scheduling::Pass;

    auto enqueue(const scheduling::Pass& pass) -> void;

    auto run(scheduling::Operation operation) -> void;

    auto dispatch(std::string kernel, MTLSize grid, std::vector<id<MTLTexture> _Nullable> textures, std::vector<scheduling::Argument> arguments, double weight = 1.0, MTLSize origin = {}) -> void;

    auto relief(std::string kernel, std::vector<id<MTLTexture> _Nullable> textures, const auto&... settings) -> id<MTLTexture> {
        const id<MTLTexture> output = textures.front();
        std::vector<scheduling::Argument> arguments{};
        (arguments.push_back({.slot = arguments.size(), .value = scheduling::bytes(settings)}), ...);
        dispatch(std::move(kernel), MTLSizeMake(output.width, output.height, 1U), std::move(textures), std::move(arguments));
        return output;
    }

    auto image(MTLPixelFormat format, MTLSize extent) -> id<MTLTexture>;

    auto image(MTLPixelFormat format, Texels size) -> id<MTLTexture>;
};

}

#pragma clang assume_nonnull end
