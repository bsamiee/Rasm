#pragma once

#import <Metal/MTLBuffer.h>
#import <Metal/MTLCommandBuffer.h>
#include <objc/objc.h>

#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <variant>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "delivery.hpp"
#include "domain.hpp"
#include "graphics/materials/bake.h"
#include "graphics/materials/comparison.h"
#include "graphics/materials/library.hpp"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/pace.h"
#include "memory.hpp"
#include "seams.hpp"
#include "stages.hpp"
#include "steps.hpp"
#include "surveys.hpp"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Range_request {
    std::uint64_t rows;

    auto operator==(const Range_request&) const -> bool = default;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto owner_of(std::optional<const material_instance&> instance) -> Host_object;

auto instanced(const std::shared_ptr<const Program>& program, std::optional<const material_instance&> instance) -> std::expected<std::shared_ptr<const Program>, scheduling::Failure>;

auto holds_guide(const Definition& definition) -> bool;

auto unchanged_stages(const Program& earlier, const Program& later) -> std::size_t;

auto validate_program(const Program& program, const material_domain& domain, float footprint) -> std::expected<void, scheduling::Failure>;

auto validate_domain(const Library& library, const material_domain& domain, const material_environment& environment) -> std::expected<void, scheduling::Failure>;

}

struct material_bake {
    material_bake(std::shared_ptr<const graphics::materials::Program> stated,
        const graphics::materials::Domain& over,
        graphics::materials::Environment around,
        double bytes,
        scheduling_pace paced,
        bool crosses = true);

    material_bake(material_bake&&) = delete;

    static auto create(const material_program& program,
        std::optional<const material_instance&> instance,
        const material_domain& domain,
        std::optional<const material_environment&> environment,
        float memory,
        scheduling_pace pace,
        float footprint = 0.0F) -> std::expected<std::unique_ptr<material_bake, std::constant_wrapper<material_bake_destroy>>, graphics::scheduling::Failure>;

    auto edit(const material_program& program, std::optional<const material_instance&> instance) -> std::expected<void, graphics::scheduling::Failure>;

    auto look(graphics::materials::Progress progress = {}) -> std::expected<bool, graphics::scheduling::Failure>;

    auto survey(const graphics::materials::Window& window, graphics::materials::Progress progress = {}) -> std::expected<void, graphics::scheduling::Failure>;

    auto measure(std::uint64_t rows, graphics::materials::Progress progress = {}) -> std::expected<std::optional<material_measure>, graphics::scheduling::Failure>;

    auto write(const material_window& window, graphics::materials::Progress progress = {}) -> std::expected<void, graphics::scheduling::Failure>;

    auto compare(const material_program& program,
        std::optional<const material_instance&> instance,
        const material_threshold& least,
        id<MTLTexture> _Nullable difference,
        graphics::materials::Progress progress = {}) -> std::expected<material_difference, graphics::scheduling::Failure>;

    auto record(const material_window& window, id<MTLCommandBuffer> commands) -> std::expected<void, graphics::scheduling::Failure>;

    auto cost() const -> material_cost;

    auto finished() const -> bool { return steps_.empty(); }

    auto inputs() const -> const std::vector<id<MTLTexture>>&;

    graphics::materials::Domain domain;
    graphics::materials::Environment environment;
    graphics::materials::Recorder recorder;
    graphics::materials::Surveys surveys{.recorder = recorder, .environment = environment};
    graphics::materials::Stages stages{recorder, environment, surveys};
    graphics::materials::Seams seams{stages};
    graphics::materials::Delivery delivery{seams};

private:
    auto count() const -> std::size_t { return stages.program->surfaces.nodes.size(); }

    auto room() const -> double { return budget_ - static_cast<double>(cost_.bytes); }

    auto work_over(const graphics::materials::Window& window, std::size_t surface) const -> double;
    auto surveys_over(const graphics::materials::Window& window, std::size_t surface) const -> double;
    auto part_steps(const graphics::materials::Window& window, std::size_t surface, bool lasts, const std::function<void(const graphics::materials::Window&)>& work)
        -> std::vector<graphics::materials::Forming_task>;
    auto survey_steps(std::size_t index, const graphics::materials::Window& need) -> std::vector<graphics::materials::Forming_task>;
    auto measuring_steps(const graphics::materials::Window& window, std::size_t surface) -> std::vector<graphics::materials::Forming_task>;
    auto preparing_steps(bool returns = true) -> std::vector<graphics::materials::Forming_task>;
    auto comparing_steps(material_bake& other, const std::function<void(const graphics::materials::Window&)>& compared) -> std::vector<graphics::materials::Forming_task>;

    auto plan_overview() -> void;
    auto follow(const std::array<graphics::materials::Tile_seam, 2U>& cuts) -> void;
    auto looked() const -> bool;
    auto overview_step(bool returns) -> graphics::materials::Forming_task;
    auto adopt(std::shared_ptr<const graphics::materials::Program> stated, graphics::materials::Host_object owner) -> void;
    auto unsurveyed() const -> std::vector<std::size_t>;
    auto fit(std::uint32_t reduction, double beside = 0.0) -> void;
    auto fitted(std::uint32_t reduction, double beside = 0.0) -> std::expected<void, graphics::scheduling::Failure>;
    auto begin_writing(const material_window& window, bool returns = true) -> std::expected<void, graphics::scheduling::Failure>;
    auto advance(graphics::materials::Progress progress) -> std::expected<void, graphics::scheduling::Failure>;
    auto stop() -> void;
    auto forget() -> void;

    scheduling_pace pace_;
    double budget_;
    graphics::materials::Memory_plan plan_{};
    std::vector<id<MTLTexture>> supplied_;
    std::variant<std::monostate, graphics::materials::Output, graphics::materials::Range_request, graphics::materials::Window> request_{};
    graphics::materials::Forming_queue steps_;
    std::unique_ptr<material_bake> overview_{};
    bool crosses_;
    id<MTLBuffer> _Nullable range_{};
    mutable std::mutex guard_{};
    material_cost cost_{};
};

#pragma clang assume_nonnull end
