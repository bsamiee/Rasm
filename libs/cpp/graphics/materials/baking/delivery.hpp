#pragma once

#import <Metal/MTLBuffer.h>
#import <Metal/MTLTexture.h>
#import <Metal/MTLTypes.h>
#include <objc/objc.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <map>
#include <span>
#include <utility>
#include <vector>

#include "domain.hpp"
#include "graphics/scheduling/outcome.hpp"
#include "seams.hpp"
#include "stages.hpp"
#include "windows.hpp"

struct material_window {
    const material_plane* _Nullable planes;
    std::size_t plane_count;
    void* _Nullable rows;
    std::uint64_t row_mask;
    metal_grid_origin first;
    std::uint32_t reduction;
};

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Output {
    std::vector<material_plane> planes{};
    std::vector<id<MTLTexture>> held{};
    id<MTLTexture> _Nullable rows{};
    std::uint64_t row_mask{};
    metal_grid_origin first{};
    std::uint32_t reduction{1U};

    explicit Output(std::vector<material_plane> wanted)
        : planes{std::move(wanted)}, held{retained(planes, nil)} {}

    explicit Output(const material_window& window)
        : planes{scheduling::viewed(window.planes, window.plane_count) | std::ranges::to<std::vector>()},
          rows{borrowed(window.rows)},
          row_mask{window.row_mask},
          first{window.first},
          reduction{std::max(1U, window.reduction)} {
        held.assign_range(retained(planes, rows));
    }

    auto size() const -> MTLSize;

    auto source() const -> Window;

private:
    static auto retained(std::span<const material_plane> planes, id<MTLTexture> _Nullable rows) -> std::vector<id<MTLTexture>>;
};

struct Padded_output {
    Output formed;
    id<MTLTexture> _Nullable coverage{};
    std::vector<id<MTLTexture>> exports{};
    bool pads{};
};

struct Row_target {
    id<MTLTexture> texture;
    std::uint64_t mask;
    bool whole{};
};

struct Delivery {
    explicit Delivery(Seams& closed)
        : recorder{closed.recorder}, stages{closed.stages}, seams{closed} {}

    Recorder& recorder;
    Stages& stages;
    Seams& seams;

    auto form(const Output& output, Texels base, const Window& part, std::size_t count) -> void;

    auto write_rows(const Tile& tile, id<MTLBuffer> state, const Row_target& target, metal_grid_origin source, std::uint32_t reduction = 1U) -> void;

    auto padded(const Output& output) -> Padded_output;

    auto pad(const Output& output, const Padded_output& padded) -> void;

    auto forget() -> void { tiles_.clear(); }

private:
    auto row_tile(std::uint64_t mask, std::uint32_t step) -> id<MTLTexture>;
    auto export_plane(const Tile& tile, const material_plane& plane, id<MTLTexture> _Nullable rows, std::uint64_t mask) -> void;
    auto pad_charts(id<MTLTexture> donors, std::span<const material_plane> planes, std::span<const id<MTLTexture>> exports) -> void;

    std::map<std::pair<std::uint64_t, std::uint32_t>, id<MTLTexture>> tiles_{};
};

}

#pragma clang assume_nonnull end
