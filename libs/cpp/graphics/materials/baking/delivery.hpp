#pragma once

#include <Metal/Metal.h>
#include <objc/objc.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <map>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "delivery.h"
#include "domain.hpp"
#include "stages.hpp"
#include "surveys.hpp"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Plane {
    Plane(const Library& library, id<MTLTexture> into, std::span<const material_lane> held, std::optional<const Viewing_lamp&> lamp = std::nullopt);

    static auto of(const Library& library, const material_plane& stated) -> Plane;

    id<MTLTexture> texture;
    Delivery_lanes lanes{};

    auto channels() const -> std::span<const Delivery_lane> { return std::span{lanes.each}.first(lanes.count); }

    auto rows() const -> std::uint64_t;

    auto kept() const -> std::uint32_t;

    auto writable(const Library& library, MTLSize size) const -> bool;

    auto operator==(const Plane& other) const -> bool { return texture == other.texture && std::ranges::equal(std::as_bytes(std::span{&lanes, 1UZ}), std::as_bytes(std::span{&other.lanes, 1UZ})); }
};

struct Output {
    std::vector<Plane> planes{};
    Texels base MEANING("Texel of the domain the planes start at, where they reach past the window"){};
    id<MTLTexture> _Nullable rows{};
    std::uint64_t row_mask{};
    Window window{};
    std::uint32_t reduction{1U};
    bool ranged MEANING("Finds between which values every lane lies"){};

    static auto over(const Library& library, const material_window& stated) -> Output;

    auto size() const -> MTLSize;

    auto read() const -> std::uint64_t;

    auto measures() const -> Wanted_measures;

    auto operator==(const Output&) const -> bool = default;
};

struct Padded_output {
    Output formed;
    Plane coverage;
    std::vector<Window> borders{};
};

struct Delivery {
    explicit Delivery(Stages& formed)
        : stages{formed} {}

    Delivery(const Delivery&) = delete;

    Stages& stages;
    id<MTLBuffer> _Nullable range{};
    std::map<std::array<std::uint64_t, 2U>, id<MTLTexture>> row_tiles MEANING("By the mask of their rows and their side"){};

    auto begin(const Output& output) -> void;

    MEANING("Writes one formed tile into all an output holds") auto write(const Output& output, id<MTLBuffer> state, const Tile& tile) -> void;

    auto measured() const -> material_measure;

    auto padded(const Output& output) -> std::optional<Padded_output>;

    auto padding_bytes(const Output& output) const -> double;

    auto pad(const Output& output, const Padded_output& padded) -> void;

    auto forget() -> void { row_tiles.clear(); }

private:
    auto pads(const Output& output) const -> bool;
    auto widened(const Output& output) const -> Window;
    auto row_tile(std::uint64_t mask, std::uint32_t step) -> id<MTLTexture>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto states_lanes(const Library& library, const material_plane& plane) -> bool;

}

#pragma clang assume_nonnull end
