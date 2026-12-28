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

#include "bake.h"
#include "baking/delivery.hpp"
#include "baking/domain.hpp"
#include "baking/memory.hpp"
#include "baking/seams.hpp"
#include "baking/stages.hpp"
#include "baking/steps.hpp"
#include "baking/surveys.hpp"
#include "data/outcomes/borrowed.hpp"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/pace.h"
#include "library.hpp"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Range_request {
    std::uint64_t rows;

    auto operator==(const Range_request&) const -> bool = default;
};

class Bake {
public:
    Bake(std::shared_ptr<const Program> stated, const Domain& over, Environment around, double bytes, scheduling_pace paced, bool crosses = true);

    Bake(Bake&&) = delete;

    static auto create(const material_program& program,
        std::optional<const material_instance&> instance,
        const material_domain& domain,
        std::optional<const material_environment&> environment,
        float memory,
        scheduling_pace pace) -> std::expected<std::unique_ptr<material_bake, std::constant_wrapper<material_bake_destroy>>, scheduling::Failure>;

    auto edit(const material_program& program, std::optional<const material_instance&> instance, std::optional<const material_environment&> around = std::nullopt)
        -> std::expected<void, scheduling::Failure>;

    auto look(Progress progress = {}) -> std::expected<bool, scheduling::Failure>;

    auto survey(const Window& window, Progress progress = {}) -> std::expected<void, scheduling::Failure>;

    auto measure(std::uint64_t rows, Progress progress = {}) -> std::expected<std::optional<material_measure>, scheduling::Failure>;

    auto write(const material_window& window, Progress progress = {}) -> std::expected<void, scheduling::Failure>;

    auto compare(const material_program& program, std::optional<const material_instance&> instance, const material_threshold& least, id<MTLTexture> _Nullable difference, Progress progress = {})
        -> std::expected<material_difference, scheduling::Failure>;

    auto record(const material_window& window, id<MTLCommandBuffer> commands) -> std::expected<void, scheduling::Failure>;

    auto cost() const -> material_cost;

    auto finished() const -> bool { return steps_.empty(); }

    auto inputs() const -> const std::vector<id<MTLTexture>>&;

    Domain domain;
    Environment environment;
    Recorder recorder;
    Surveys surveys{.recorder = recorder, .environment = environment};
    Stages stages{recorder, environment, surveys};
    Seams seams{stages};
    Delivery delivery{seams};

private:
    auto count() const -> std::size_t { return stages.program->surfaces.nodes.size(); }

    auto room() const -> double { return budget_ - static_cast<double>(cost_.bytes); }

    auto work_over(const Window& window, std::size_t surface) const -> double;
    auto surveys_over(const Window& window, std::size_t surface) const -> double;
    auto part_steps(const Window& window, std::size_t surface, bool lasts, const std::function<void(const Window&)>& work) -> std::vector<Forming_task>;
    auto survey_steps(std::size_t index, const Window& need) -> std::vector<Forming_task>;
    auto measuring_steps(const Window& window, std::size_t surface) -> std::vector<Forming_task>;
    auto preparing_steps(bool returns = true) -> std::vector<Forming_task>;
    auto comparing_steps(Bake& other, const std::function<void(const Window&)>& compared) -> std::vector<Forming_task>;

    auto plan_overview(const std::optional<Environment>& around) -> void;
    auto follow(const std::array<Tile_seam, 2U>& cuts) -> void;
    auto looked() const -> bool;
    auto rest() -> void;
    auto overview_step(bool returns) -> Forming_task;
    auto adopt(std::shared_ptr<const Program> stated, Host_object owner, const std::optional<Environment>& around) -> void;
    auto unsurveyed() const -> std::vector<std::size_t>;
    auto fit(std::uint32_t reduction, double beside = 0.0) -> void;
    auto fitted(std::uint32_t reduction, double beside = 0.0) -> std::expected<void, scheduling::Failure>;
    auto begin_writing(const material_window& window, bool returns = true) -> std::expected<void, scheduling::Failure>;
    auto advance(Progress progress) -> std::expected<void, scheduling::Failure>;
    auto stop() -> void;
    auto forget() -> void;

    scheduling_pace pace_;
    double budget_;
    Memory_plan plan_{};
    std::vector<id<MTLTexture>> supplied_;
    std::variant<std::monostate, Output, Range_request, Window> request_{};
    Forming_queue steps_;
    std::unique_ptr<Bake> overview_{};
    bool crosses_;
    id<MTLBuffer> _Nullable range_{};
    mutable std::mutex guard_{};
    material_cost cost_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto owner_of(std::optional<const material_instance&> instance) -> Host_object;

auto instanced(const std::shared_ptr<const Program>& program, std::optional<const material_instance&> instance) -> std::expected<std::shared_ptr<const Program>, scheduling::Failure>;

auto holds_guide(const Definition& definition) -> bool;

auto unchanged_stages(const Program& earlier, const Program& later) -> std::size_t;

auto validate_program(const Program& program, const material_domain& domain) -> std::expected<void, scheduling::Failure>;

auto validate_domain(const Library& library, const material_domain& domain, const material_environment& environment) -> std::expected<void, scheduling::Failure>;

}

struct material_bake : graphics::materials::Bake {
    using Bake::Bake;
};

#pragma clang assume_nonnull end
