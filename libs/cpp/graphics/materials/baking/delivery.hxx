#pragma once

#include <Metal/Metal.h>
#include <objc/objc.h>

#include <algorithm>
#include <cstdint>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "delivery.h"
#include "domain.hxx"
#include "stages.hxx"
#include "surveys.hxx"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Plane {
    Plane(const Library& library, id<MTLTexture> into, std::span<const material_lane> held, std::optional<const shading_viewing_lamp&> lamp = std::nullopt);

    static auto of(const Library& library, const material_plane& stated) -> Plane;

    id<MTLTexture> texture;
    material_delivery_lanes lanes{};

    auto channels() const -> std::span<const material_delivery_lane> { return std::span{lanes.each}.first(lanes.count); }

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
        : stages_{formed} {}

    Delivery(const Delivery&) = delete;

    auto fit(double budget, std::uint32_t reduction, std::uint64_t rows = 0U) -> void;

    auto begin(const Output& output) -> void;

    MEANING("Writes one formed tile into all an output holds") auto write(const Output& output, id<MTLBuffer> state, const Tile& tile) -> void;

    auto measured() const -> material_measure;

    auto padded(const Output& output) -> std::optional<Padded_output>;

    auto padding_bytes(const Output& output) const -> double;

    auto pad(const Output& output, const Padded_output& padded) -> void;

    auto forget() -> void { held_rows_ = nil; }

private:
    Stages& stages_;
    id<MTLBuffer> _Nullable range_{};
    id<MTLTexture> _Nullable held_rows_ MEANING("Rows of one tile on their way into planes, as many as any output has read"){};
    std::uint64_t read_{};

    auto pads(const Output& output) const -> bool;
    auto widened(const Output& output) const -> Window;
    auto row_tile(std::uint64_t mask, std::uint32_t step) -> id<MTLTexture> _Nullable;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto states_lanes(const Library& library, const material_plane& plane) -> bool;

}

#pragma clang assume_nonnull end
