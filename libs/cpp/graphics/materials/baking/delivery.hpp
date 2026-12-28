#pragma once

#import <Metal/MTLBuffer.h>
#import <Metal/MTLPixelFormat.h>
#import <Metal/MTLTexture.h>
#import <Metal/MTLTypes.h>
#include <objc/objc.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <map>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "delivery.h"
#include "domain.hpp"
#include "seams.hpp"
#include "stages.hpp"
#include "surveys.hpp"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Plane {
    Plane(const Library& library, const material_plane& stated);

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
    Texels base{};
    id<MTLTexture> _Nullable rows{};
    std::uint64_t row_mask{};
    Window window{};
    std::uint32_t reduction{1U};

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
    explicit Delivery(Seams& closed)
        : recorder{closed.recorder}, stages{closed.stages}, seams{closed} {}

    Recorder& recorder;
    Stages& stages;
    Seams& seams;

    auto form(const Output& output, const Window& part, std::size_t count) -> void;

    auto write(const Output& output, id<MTLBuffer> state, const Tile& rows, const Tile& planes, metal_grid_origin source) -> void;

    auto measure(const Window& part, id<MTLBuffer> range) -> void;

    auto note(const Tile& tile, id<MTLBuffer> state, id<MTLBuffer> range) -> void;

    auto padded(const Output& output) -> std::optional<Padded_output>;

    auto padding_bytes(const Output& output) const -> double;

    auto pad(const Output& output, const Padded_output& padded) -> void;

    auto forget() -> void { tiles_.clear(); }

private:
    auto pads(const Output& output) const -> bool;
    auto widened(const Output& output) const -> Window;
    auto row_tile(std::uint64_t mask, std::uint32_t step) -> id<MTLTexture>;
    auto write_rows(const Tile& tile, id<MTLBuffer> state, id<MTLTexture> texture, std::uint64_t mask, bool whole, metal_grid_origin source, std::uint32_t reduction) -> void;
    auto export_plane(const Tile& tile, const Plane& plane, id<MTLTexture> rows, std::uint64_t mask) -> void;

    std::map<std::pair<std::uint64_t, std::uint32_t>, id<MTLTexture>> tiles_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto states_lanes(const Library& library, const material_plane& plane) -> bool;

auto plane_kernel(std::string name, MTLPixelFormat format) -> std::string;

auto unmeasured() -> Texel_range;

auto measured(const Texel_range& range) -> material_measure;

}

#pragma clang assume_nonnull end
