#pragma once

// IWYU pragma: begin_exports
#include <array>
#include <cstddef>
#include <cstdint>
#include <optional>

#include "graphics/scheduling/objects.hxx"
#include "graphics/shading/kernel.h"

#include "domain.hxx"
#include "stages.hxx"
#include "steps.hxx"
// IWYU pragma: end_exports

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

    explicit Seams(Stages& formed [[clang::lifetimebound]])
        : stages{formed} {}

    Seams(const Seams&) = delete;

    Stages& stages;
    std::array<Tile_seam, 2U> cuts{};
    bool found{};

    auto strip(std::uint32_t axis) const -> float;

    auto pitch() const -> float;

    auto extents() const -> std::array<shading_kernel_origin, 2U>;

    MEANING("Bytes of the lines it finds, and of the search for one") auto held_bytes() const -> Held_bytes;

    MEANING("Times a tile is formed, once for each repeat a cut of the whole tile may lay over it") auto copies(const Tile& tile) const -> std::uint32_t;

    auto find(std::uint32_t axis, shading_kernel_origin cut) -> void;

    MEANING("One surface over a tile, closed along its cuts. Omit the surface to keep the finished tile") auto form(const Tile& tile, std::optional<std::size_t> surface = std::nullopt)
        -> id<MTLBuffer> _Nullable;

    auto stays(const Program& earlier, std::size_t unchanged) const -> bool;

private:
    auto feather(std::uint32_t axis) const -> float;
    auto blended(const Tile& tile, std::uint32_t axis, std::uint32_t row, const auto& make) -> id<MTLBuffer> _Nullable;
    auto across(const Tile& tile, std::uint32_t row, std::optional<std::size_t> surface) -> id<MTLBuffer> _Nullable;
};

}

#pragma clang assume_nonnull end
