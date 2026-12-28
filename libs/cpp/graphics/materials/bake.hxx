#pragma once

#include <Metal/Metal.h>
#include <objc/objc.h>

#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <vector>

#include "bake.h"
#include "baking/delivery.hxx"
#include "baking/domain.hxx"
#include "baking/seams.hxx"
#include "baking/stages.hxx"
#include "baking/steps.hxx"
#include "baking/surveys.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/pace.h"
#include "library.hxx"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Unchanged {
    std::vector<Relief_survey> earlier{};
    bool closes MEANING("The cuts of the tile stand"){};
    std::vector<std::optional<std::size_t>> surveys MEANING("For each survey of the new program, the earlier one that still answers it"){};
};

struct Formation {
    Formation(std::shared_ptr<Recorder> into, std::shared_ptr<const Program> stated, const Domain& over, Environment around);

    Formation(const Formation&) = delete;

    std::shared_ptr<Recorder> recorder;
    Domain domain;
    Environment environment;
    Surveys surveys MEANING("What is measured of the relief, and over what"){*recorder, domain, environment};
    Stages stages MEANING("Which stage runs in which order, and which surfaces and heights are kept"){*recorder, domain, environment, surveys};
    Seams seams{stages};
    Delivery delivery{stages};

    auto count() const -> std::size_t { return stages.program->surfaces.nodes.size(); }

    auto work_over(double texels, std::size_t surface) const -> double { return texels * static_cast<double>(stages.plans[surface].steps.size()); }

    auto inputs() const -> std::vector<id<MTLTexture>>;

    MEANING("Fields, guides and what lies on the domain before the first stage, where they are not there yet") auto laying_tasks() -> std::vector<Task>;

    MEANING("Runs the tasks added so far, in batches the size of a few tiles") auto run(Progress progress) -> std::expected<void, scheduling::Failure>;

    MEANING("Has more of the relief measured from now on, and lets go of what was formed without it. Answers whether it measured less before") auto ask(Wanted_measures more) -> bool;

    auto change(std::shared_ptr<const Program> stated, Host_object owner, std::optional<Environment> around) -> Unchanged;

private:
    auto open(std::shared_ptr<const Program> stated) -> void;
};

struct Memory_plan {
    Texels part{};
    double peak{};
    double least{};
    double kept{};
};

class Bake : public Formation {
public:
    Bake(std::shared_ptr<Recorder> into, std::shared_ptr<const Program> stated, const Domain& over, Environment around, double bytes, bool crosses = true);

    static auto create(const material_program& program,
        std::optional<const material_instance&> instance,
        const material_domain& domain,
        std::optional<const material_environment&> environment,
        float memory,
        scheduling_pace pace) -> std::expected<std::unique_ptr<material_bake, std::constant_wrapper<material_bake_destroy>>, scheduling::Failure>;

    auto edit(const material_program& program, std::optional<const material_instance&> instance, std::optional<const material_environment&> around = std::nullopt)
        -> std::expected<void, scheduling::Failure>;

    auto measure(std::uint64_t rows, Progress progress = {}) -> std::expected<std::optional<material_measure>, scheduling::Failure>;

    auto write(const material_window& window, Progress progress = {}) -> std::expected<void, scheduling::Failure>;

    auto record(const material_window& window, id<NSObject> commands) -> std::expected<void, scheduling::Failure>;

    auto compare(const material_program& program, std::optional<const material_instance&> instance, const material_threshold& least, id<MTLTexture> _Nullable difference, Progress progress = {})
        -> std::expected<material_difference, scheduling::Failure>;

    auto cost() const -> material_cost;

    // --- [TASKS]

    MEANING("Plans the parts of the domain within the memory it may hold") auto fitted(std::uint32_t reduction = 1U, double beside = 0.0) -> std::expected<void, scheduling::Failure>;

    MEANING("All that a window needs of the whole domain: its fields, a coarse look at it, the cuts of a tile and what crosses it") auto preparing_tasks() -> std::vector<Task>;

    MEANING("One measure of the relief around a window, after the surface it reads is formed there") auto survey_tasks(std::size_t index, const Window& need) -> std::vector<Task>;

    auto rest() -> void;

private:
    auto continues(const Output& wanted) const -> bool { return request_ == wanted && !recorder->tasks.empty(); }

    auto measuring_work(const Window& window, std::optional<std::size_t> reader = std::nullopt) const -> double;
    auto measuring_tasks(const Window& window, std::optional<std::size_t> reader = std::nullopt) -> std::vector<Task>;

    MEANING("Forms the last surface over a window, or the one a survey is taken of, part by part") auto window_tasks(
        const Window& window, std::optional<std::size_t> survey, const std::function<Output()>& into, bool keeps) -> std::vector<Task>;

    auto plan_overview(bool surrounded) -> void;
    auto close(const std::array<Tile_seam, 2U>& cuts) -> void;
    auto adopt(std::shared_ptr<const Program> stated, Host_object owner, const std::optional<Environment>& around) -> void;

    MEANING("Bytes of what lies on the domain before the first stage") auto laid_bytes() const -> Held_bytes;
    auto planned(double budget, std::uint32_t reduction) const -> Memory_plan;
    auto fit(std::uint32_t reduction, double beside) -> void;

    MEANING("Keeps the tiles of a window for the next call, as many as the plan leaves room for") auto keep(const Window& window, std::uint32_t reduction, Texels part, std::uint32_t side) -> void;
    auto begin(const Output& wanted) -> std::expected<void, scheduling::Failure>;
    auto advance(Progress progress) -> std::expected<void, scheduling::Failure>;

    MEANING("Ends an unfinished window, with all its surveys had formed") auto abandon() -> void;
    auto undone(const scheduling::Failure& cause) -> std::expected<void, scheduling::Failure>;
    auto forget() -> void;

    double budget_;
    Memory_plan plan_{};
    std::optional<Output> request_{};
    std::unique_ptr<Bake> overview_{};
    bool crosses_;
    mutable std::mutex guard_{};
    material_cost cost_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto owner_of(std::optional<const material_instance&> instance) -> Host_object;

auto instanced(const std::shared_ptr<const Program>& program, std::optional<const material_instance&> instance) -> std::expected<std::shared_ptr<const Program>, scheduling::Failure>;

auto holds_guide(const Definition& definition) -> bool;

auto validate_program(const Program& program, const material_domain& domain) -> std::expected<void, scheduling::Failure>;

auto validate_domain(const Library& library, const material_domain& domain, const material_environment& environment, bool sampled = false) -> std::expected<void, scheduling::Failure>;

}

struct material_bake : graphics::materials::Bake {
    using Bake::Bake;
};

#pragma clang assume_nonnull end
