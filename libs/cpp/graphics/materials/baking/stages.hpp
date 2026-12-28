#pragma once

#include <Metal/Metal.h>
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
#include "graphics/scheduling/queue.hpp"
#include "steps.hpp"
#include "surveys.hpp"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Dispatch {
    scheduling::Kernel kernel;
    std::uint64_t workload{};
};

struct Kept_tile {
    std::map<std::size_t, id<MTLBuffer>> states{};
    std::array<id<MTLBuffer> _Nullable, 3U> history{};
};

struct Surface_cut {
    std::vector<Forming_step> begun{};
    std::map<std::array<std::uint32_t, 6U>, Kept_tile> tiles{};
};

struct Stage_points {
    std::vector<scheduling::Argument> arguments;
    std::uint32_t closing;
};

struct Stages {
    Stages(Recorder& into, const Environment& around, const Surveys& measured)
        : recorder{into}, environment{around}, surveys{measured} {}

    Stages(const Stages&) = delete;

    Recorder& recorder;
    const Environment& environment;
    const Surveys& surveys;
    Evaluations evaluations{recorder};
    std::shared_ptr<const Program> program{};
    std::vector<std::uint64_t> workloads{};
    std::optional<Placement_maps> placement{};
    std::optional<Stage_points> points{};
    std::uint32_t side{};
    std::uint32_t parts{1U};
    bool keeping{};

    auto open(std::shared_ptr<const Program> stated) -> void;

    auto resize(std::uint32_t across) -> void;

    auto formings() const -> std::span<const Forming_plan> { return plans_; }

    auto dispatches_of(const Forming_plan& plan, const Forming_step& step) const -> std::vector<Dispatch>;

    auto at_points(scheduling::Pass pass) const -> scheduling::Pass;

    auto tile_texels() const -> std::size_t { return std::size_t{side} * side; }

    auto tile_bytes() const -> std::size_t;

    auto scratch_buffer(const std::string& name, std::size_t size) -> id<MTLBuffer>;

    auto form(const Tile& tile, metal_grid_origin continued, std::size_t count) -> id<MTLBuffer>;

    auto forget() -> void;

    auto rest() -> void { scratch_.clear(); }

    auto keep(const Window& source, std::uint32_t reduction, double room) -> void;

    auto sheltered(std::size_t surface) const -> bool;

    auto keep_before(std::size_t unchanged) -> void;

    auto finish_keeping() -> void;

    auto samples() const -> bool;

    auto sample() -> void;

    auto learn() -> void;

    auto follow(const Stages& first, std::size_t unchanged) -> void;

    auto settle() -> void { fresh_.clear(); }

    auto revert() -> void;

private:
    struct Tile_run;

    auto evaluating(const Forming_step& step, std::size_t evaluation) const -> Dispatch;
    auto forming(const Forming_step& step) const -> Dispatch;
    auto supplied(scheduling::Pass pass) const -> scheduling::Pass;
    auto restates(const Forming_step& step) const -> bool;
    auto region_within(const Tile& tile, metal_grid_origin continued, const Relief_survey& survey) const -> Material_region;
    auto most(std::size_t Forming_plan::* part) const -> std::size_t;
    auto history_bytes(std::size_t depths, std::size_t losses, std::size_t places) const -> std::array<std::size_t, 3U>;
    auto holds(const Kept_tile& kept, std::size_t begun) const -> bool;
    auto shorten(std::size_t unchanged) -> void;
    auto inherit(std::vector<float> depths, std::size_t unchanged) -> void;

    std::vector<Stage_inputs> inputs_{};
    std::vector<Forming_plan> plans_{};
    std::vector<id<MTLBuffer> _Nullable> readings_{};
    std::vector<std::uint64_t> field_workloads_{};
    std::size_t place_size_{};
    bool losing_{};
    bool sampled_{};
    std::vector<float> sunk_{};
    id<MTLBuffer> _Nullable depths_{};
    std::unordered_map<std::string, id<MTLBuffer>> scratch_{};
    std::vector<Surface_cut> kept_{};
    std::vector<std::pair<std::size_t, std::array<std::uint32_t, 6U>>> fresh_{};
    std::array<std::int64_t, 5U> kept_place_{};
};

}

#pragma clang assume_nonnull end
