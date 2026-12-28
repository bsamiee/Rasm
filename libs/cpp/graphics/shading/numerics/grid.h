#pragma once

#ifdef __METAL_VERSION__
#include "iteration.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler grid_linear(metal::coord::normalized, metal::address::repeat, metal::filter::linear);

// --- [TYPES] ---------------------------------------------------------------------------

struct Grid {
    int3 cells;
    float3 origin;
    float3 spacing;
    bool3 open_below;
    bool3 open_above;
    bool3 joined;

    template <typename Texture>
    static auto extent(const Texture field) -> uint3 {
        return {field.get_width(), field.get_height(), field.get_depth()};
    }

    auto narrowest() const -> float {
        const float3 along = metal::select(float3(INFINITY), spacing, cells > 1);
        return metal::any(cells > 1) ? metal::min3(along.x, along.y, along.z) : metal::min3(spacing.x, spacing.y, spacing.z);
    }

    auto steepness() const -> float3 { return metal::select(float3(0.0F), 1.0F / (spacing * spacing), cells > 1); }

    auto diffusing(const float rate, const float interval) const -> float { return metal::min(rate, 0.5F / (interval * metal::dot(steepness(), 1.0F))); }

    auto holds(const int3 cell) const -> bool { return metal::all(cell >= 0 && cell < cells); }

    auto wrapped(const int3 cell) const -> int3 { return metal::select(cell, cell - cells * int3(metal::floor((float3(cell) + 0.5F) / float3(cells))), joined); }

    auto around(const int3 cell) const -> int3 { return metal::select(cell, cell + metal::select(int3(0), cells, cell < 0) - metal::select(int3(0), cells, cell >= cells), joined); }

    template <typename Value, typename Read>
    [[gnu::always_inline]] auto beside(const int3 cell, const int3 step, const Value otherwise, const Read read) const -> Value {
        const int3 next = around(cell + step);
        return holds(next) ? read(next) : otherwise;
    }

    auto point(const float3 place) const -> float3 { return metal::fma(place, spacing, origin); }

    auto place(const float3 point) const -> float3 { return (point - origin) / spacing; }

    auto center(const int3 cell) const -> float3 { return point(float3(cell) + 0.5F); }

    auto coordinate(const float3 place) const -> float3 {
        const float3 size = float3(cells);
        return metal::select(metal::clamp(place, 0.5F, size - 0.5F), place, joined) / size;
    }

    auto fallen(const float3 place) const -> float {
        const float3 near = metal::saturate(2.0F * metal::min(metal::select(float3(1.0F), place, open_below), metal::select(float3(1.0F), float3(cells) - place, open_above)));
        return near.x * near.y * near.z;
    }

    auto enclosed(const float3 place) const -> float {
        const float3 beyond = metal::max(metal::select(float3(0.0F), -place, open_below), metal::select(float3(0.0F), place - float3(cells), open_above));
        return metal::saturate(1.0F - metal::max3(beyond.x, beyond.y, beyond.z));
    }
};

struct Blocks {
    uint3 ratio;
    uint3 span;

    template <typename Fine, typename Coarse>
    static auto between(const Fine fine, const Coarse coarse) -> Blocks {
        const uint3 ratio = Grid::extent(fine) / Grid::extent(coarse);
        return {ratio, ratio};
    }

    auto face(const uint axis) const -> Blocks { return {ratio, metal::select(span, uint3(1U), uint3(0U, 1U, 2U) == axis)}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CELLS]

static inline auto cell_of(const uint order, const uint3 size) -> uint3 { return {order % size.x, order / size.x % size.y, order / (size.x * size.y)}; }

template <uint Most, typename Read>
static inline auto block_mean(const Blocks blocks, const uint3 block, const Read read) {
    const uint3 taps = metal::min(blocks.span, Most);
    const Steps<Most * Most * Most> steps(taps.x * taps.y * taps.z);
    return fold(steps, decltype(read(block))(0.0F), [&](const uint at, const auto held) { return held + read(block * blocks.ratio + cell_of(at, taps) * blocks.span / taps); }) / float(steps.count);
}

// --- [DERIVATIVES]

static inline auto axis_unit(const uint axis) -> int3 { return int3(axis == 0U, axis == 1U, axis == 2U); }

static inline auto side_step(const uint side) -> int3 { return ((side & 1U) != 0U ? 1 : -1) * axis_unit(side >> 1U); }

template <typename Value>
[[gnu::always_inline]] static inline auto along_axes(const Value value) -> metal::vec<decltype(value(0U)), 3> {
    return {value(0U), value(1U), value(2U)};
}

template <typename Read>
static inline auto volume_slope(const float3 spacing, const Read read) -> float3 {
    return along_axes([&](const uint axis) { return read(axis_unit(axis)) - read(-axis_unit(axis)); }) / (2.0F * spacing);
}

template <typename Read>
static inline auto laplacian(const Grid grid, const Read read) {
    const auto center = read(int3(0));
    const float3 steepness = grid.steepness();
    const auto along = [&](const uint axis) { return steepness[axis] * (read(axis_unit(axis)) + read(-axis_unit(axis)) - 2.0F * center); };
    return along(0U) + along(1U) + along(2U);
}

#endif
