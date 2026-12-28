#pragma once

#import <Metal/MTLBuffer.h>
#include <objc/objc.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>

#include "domain.hpp"
#include "graphics/shading/kernel.h"
#include "stages.hpp"
#include "windows.hpp"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Tile_seam {
    id<MTLBuffer> _Nullable path{};
    metal_grid_origin extent{};
};

struct Seams {
    static constexpr auto clearance = 3U;
    static constexpr auto least_side = 2U * (2U + clearance);

    explicit Seams(Stages& formed)
        : recorder{formed.recorder}, stages{formed} {}

    Recorder& recorder;
    Stages& stages;
    const Seams* _Nullable finer{};
    bool found{};

    auto extents() const -> std::array<metal_grid_origin, 2U>;

    auto find(std::uint32_t axis, metal_grid_origin cut) -> void;

    auto form(const Tile& tile, std::size_t count) -> id<MTLBuffer>;

    auto follow(const Seams& first) -> void {
        cuts_ = first.cuts_;
        found = first.found;
    }

    auto forget() -> void {
        cuts_ = {};
        found = false;
    }

private:
    auto coarsened(const Seams& first, std::uint32_t axis, metal_grid_origin cut) -> Tile_seam;
    auto searched(std::uint32_t axis, metal_grid_origin cut) -> Tile_seam;
    auto blended(const Tile& tile, std::uint32_t axis, std::uint32_t row, const std::function<id<MTLBuffer>(const Tile&, std::uint32_t)>& make) -> id<MTLBuffer>;
    auto across(const Tile& tile, std::uint32_t row, std::size_t count) -> id<MTLBuffer>;

    std::array<Tile_seam, 2U> cuts_{};
    float feather_{[](const material_domain& bounds) static {
        const auto widest = static_cast<float>(std::min({std::uint32_t{material_cut_columns}, bounds.width / 2U, bounds.height / 2U}));
        return std::max(1.0F, std::min(bounds.feather / bounds.placement.texel, std::floor(0.5F * (widest - float{clearance}))));
    }(recorder.domain.bounds)};
};

}

#pragma clang assume_nonnull end
