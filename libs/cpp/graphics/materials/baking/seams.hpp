#pragma once

#include <Metal/Metal.h>
#include <objc/objc.h>

#include <array>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <optional>

#include "domain.hpp"
#include "graphics/shading/kernel.h"
#include "stages.hpp"
#include "steps.hpp"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Tile_seam {
    id<MTLBuffer> _Nullable path{};
    std::uint32_t places{};
    float spacing{};
    float width{};
    float feather{};
};

struct Seams {
    static constexpr auto clearance = 3U;
    static constexpr auto least_side = 2U * (2U + clearance);

    explicit Seams(Stages& formed)
        : stages{formed} {}

    Seams(const Seams&) = delete;

    Stages& stages;
    std::array<Tile_seam, 2U> cuts{};
    bool found{};

    auto strip(std::uint32_t axis) const -> float;

    auto pitch() const -> float;

    auto extents() const -> std::array<shading_kernel_origin, 2U>;

    MEANING("Bytes of the lines it finds, and of the search for one") auto held_bytes() const -> Held_bytes;

    MEANING("Times a tile is formed, once for each repeat a cut of the whole tile may lay over it") auto copies(const Tile& tile) const -> std::ptrdiff_t;

    auto find(std::uint32_t axis, shading_kernel_origin cut) -> void;

    MEANING("One surface of the program over a tile, closed along the cuts it reaches") auto form(const Tile& tile, std::size_t count) -> id<MTLBuffer>;

    auto stays(const Program& earlier, std::size_t unchanged) const -> bool;

private:
    auto feather(std::uint32_t axis) const -> float;
    auto closed(const Tile& tile, std::uint32_t axis) const -> std::optional<Tile>;
    auto blended(const Tile& tile, std::uint32_t axis, std::uint32_t row, const std::function<id<MTLBuffer>(const Tile&, std::uint32_t)>& make) -> id<MTLBuffer>;
    auto across(const Tile& tile, std::uint32_t row, std::size_t count) -> id<MTLBuffer>;
};

}

#pragma clang assume_nonnull end
