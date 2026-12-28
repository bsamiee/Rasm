#pragma once

#import <Metal/MTLBuffer.h>
#include <objc/objc.h>

#include <array>
#include <cstddef>
#include <cstdint>
#include <map>
#include <memory>
#include <optional>
#include <span>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

#include "domain.hpp"
#include "evaluations.hpp"
#include "formings.hpp"
#include "graphics/materials/library.hpp"
#include "graphics/scheduling/pipelines.hpp"
#include "graphics/scheduling/schedule.hpp"
#include "placement.hpp"
#include "surveys.hpp"
#include "windows.hpp"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Dispatch {
    scheduling::Kernel kernel;
    std::uint64_t workload{};
};

struct Kept_tile {
    std::map<std::size_t, id<MTLBuffer>> states{};
    id<MTLBuffer> _Nullable depths{};
    id<MTLBuffer> _Nullable losses{};
    id<MTLBuffer> _Nullable places{};
};

struct Surface_cut {
    std::vector<Forming_step> begun{};
    std::map<std::array<std::uint32_t, 6U>, Kept_tile> tiles{};
};

struct Stage_points {
    std::string kernel;
    std::vector<id<MTLTexture> _Nullable> textures{};
    std::vector<scheduling::Argument> arguments{};
    std::vector<scheduling::Argument> around{};
};

struct Stages {
    Stages(Recorder& into, const Environment& around, const Surveys& measured)
        : recorder{into}, environment{around}, surveys{measured} {}

    Stages(const Stages& first, const Surveys& measured, std::shared_ptr<const Program> stated, std::size_t unchanged)
        : recorder{first.recorder}, environment{first.environment}, surveys{measured}, placement{first.placement}, side{first.side}, kept_{first.kept_}, kept_place_{first.kept_place_} {
        open(std::move(stated));
        keep_before(unchanged);
    }

    Recorder& recorder;
    const Environment& environment;
    const Surveys& surveys;
    Evaluations evaluations{recorder};
    std::shared_ptr<const Program> program{};
    std::vector<std::uint64_t> workloads{};
    std::optional<Placement_maps> placement{};
    std::optional<Stage_points> points{};
    std::uint32_t side{};
    bool keeping{};

    auto open(std::shared_ptr<const Program> stated) -> void;

    auto resize(std::uint32_t across) -> void;

    auto formings() const -> std::span<const Forming_plan> { return plans_; }

    auto dispatches_of(const Forming_step& step) const -> std::vector<Dispatch>;

    auto tile_texels() const -> std::size_t { return std::size_t{side} * side; }

    auto tile_bytes() const -> std::size_t;

    auto scratch_buffer(const std::string& name, std::size_t size) -> id<MTLBuffer>;

    auto form(const Tile& tile, metal_grid_origin continued, std::size_t count) -> id<MTLBuffer>;

    auto forget() -> void;

    auto keep(const Window& source, std::uint32_t reduction, double room) -> void;

    auto keep_before(std::size_t unchanged) -> void;

    auto finish_keeping() -> void;

    auto settle() -> void { fresh_.clear(); }

    auto revert() -> void;

private:
    struct Tile_run;

    auto evaluating(const Forming_step& step, std::size_t evaluation) const -> Dispatch;
    auto forming(const Forming_step& step) const -> Dispatch;
    auto region_within(const Tile& tile, metal_grid_origin continued, const Relief_survey& survey) const -> Material_region;
    auto most(std::size_t Forming_plan::* part) const -> std::size_t;
    auto most_readings() const -> std::size_t;

    std::vector<Stage_inputs> inputs_{};
    std::vector<Forming_plan> plans_{};
    std::vector<id<MTLBuffer> _Nullable> readings_{};
    std::vector<std::uint64_t> field_workloads_{};
    std::size_t place_size_{};
    bool losing_{};
    std::unordered_map<std::string, id<MTLBuffer>> scratch_{};
    std::vector<Surface_cut> kept_{};
    std::vector<std::pair<std::size_t, std::array<std::uint32_t, 6U>>> fresh_{};
    std::array<std::int64_t, 5U> kept_place_{};
};

}

#pragma clang assume_nonnull end
