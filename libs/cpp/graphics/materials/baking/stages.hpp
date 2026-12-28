#pragma once

#import <Metal/MTLBuffer.h>
#include <objc/objc.h>

#include <array>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <map>
#include <memory>
#include <optional>
#include <span>
#include <string>
#include <unordered_map>
#include <vector>

#include "domain.hpp"
#include "graphics/shading/kernel.h"
#include "placement.hpp"
#include "surveys.hpp"
#include "windows.hpp"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Stage_buffers {
    id<MTLBuffer> record;
    id<MTLBuffer> _Nullable controls{};
    const Relief_field_map* _Nullable fields{};
};

struct Surface_cut {
    std::size_t at;
    std::map<std::array<std::uint32_t, 6U>, std::map<std::size_t, id<MTLBuffer>>> tiles{};
};

struct Stages {
    Stages(Recorder& into, const Environment& around, const Surveys& measured)
        : recorder{into}, environment{around}, surveys{measured} {}

    Recorder& recorder;
    const Environment& environment;
    const Surveys& surveys;
    std::shared_ptr<const Program> program{};
    std::vector<std::uint64_t> workloads{};
    std::optional<Placement_maps> placement{};
    std::uint32_t side{};
    bool keeping{};

    auto open(std::shared_ptr<const Program> stated) -> void;

    auto resize(std::uint32_t across) -> void;

    auto tile_texels() const -> std::size_t { return std::size_t{side} * side; }

    auto tile_bytes() const -> std::size_t;

    auto scratch_buffer(const std::string& name, std::size_t size) -> id<MTLBuffer>;

    auto form(const Tile& tile, metal_grid_origin continued, std::size_t count) -> id<MTLBuffer>;

    auto forget_controls() -> void;

    auto forget() -> void;

    auto keep(const Window& source, std::uint32_t reduction, double room) -> void;

    auto keep_before(std::size_t unchanged) -> void;

    auto finish_keeping() -> void;

private:
    auto live_at(std::size_t cut) const -> std::vector<std::size_t>;
    auto region_within(const Tile& tile, const Relief_survey& survey) const -> Material_region;
    auto encode(const Tile& tile, std::size_t index, id<MTLBuffer> before, id<MTLBuffer> _Nullable second, id<MTLBuffer> after, std::optional<const Relief_survey&> measured) -> void;

    std::size_t value_size_{};
    std::vector<Stage_buffers> buffers_{};
    std::unordered_map<std::string, id<MTLBuffer>> scratch_{};
    std::vector<Surface_cut> kept_{};
    std::array<std::int64_t, 5U> kept_place_{};
};

}

#pragma clang assume_nonnull end
