#pragma once

// IWYU pragma: begin_exports
#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "graphics/materials/baking/delivery.hxx"
#include "graphics/materials/baking/domain.hxx"
#include "graphics/materials/baking/seams.hxx"
#include "graphics/materials/baking/stages.hxx"
#include "graphics/materials/baking/steps.hxx"
#include "graphics/materials/baking/surveys.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/objects.hxx"
#include "graphics/scheduling/pace.h"
#include "graphics/scheduling/queue.h"

#include "bake.h"
#include "design.hxx"
#include "library.hxx"
// IWYU pragma: end_exports

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Unchanged {
    std::vector<Relief_survey> earlier{};
    bool closes MEANING("The cuts of the tile stand"){};
    std::vector<std::optional<std::size_t>> surveys MEANING("For each survey of the new program, the earlier one that still answers it"){};
};

struct Formation {
    Formation(Recorder& into [[clang::lifetimebound]], std::shared_ptr<const Program> stated, Domain over, Environment around);

    Formation(const Formation&) = delete;

    Recorder& recorder;
    Domain domain;
    Environment environment;
    Surveys surveys MEANING("What is measured of the relief, and over what"){recorder, domain, environment};
    Stages stages MEANING("Which stage runs in which order, and which surfaces and heights are kept"){recorder, domain, environment, surveys};
    Seams seams{stages};
    Delivery delivery{stages};

    auto count() const -> std::size_t { return stages.program->surfaces.nodes.size(); }

    auto work_over(double texels, std::size_t surface) const -> double { return texels * static_cast<double>(stages.plans[surface].steps.size()); }

    auto inputs() const -> std::vector<id<MTLTexture>>;

    auto request(Wanted_measures more, std::invocable<const Surveys&> auto... replan) -> void {
        auto& wanted = surveys.wanted;
        const Wanted_measures joined{.sky = wanted.sky || more.sky, .shape = wanted.shape || more.shape};
        const bool changed = std::exchange(wanted, joined) != joined;
        auto affected = surveys.held | std::views::take(changed ? surveys.held.size() : 0UZ) | std::views::filter(&Relief_survey::external);
        std::ranges::for_each(affected, [this](Relief_survey& survey) {
            survey.forget();
            stages.drop(survey.source);
        });
        std::ranges::for_each(affected | std::views::take(1), [&](const Relief_survey&) { (replan(surveys), ...); });
    }

    MEANING("Fields, guides and what lies on the domain before the first stage, where they are not there yet") auto laying_tasks() -> std::vector<Task>;

    MEANING("Runs the tasks added so far, in batches the size of a few tiles. Their commands keep the program, and the other one the tasks read") auto run(
        Progress progress, std::shared_ptr<const Program> other = {}) const -> std::expected<void, scheduling::Failure>;

    auto change(std::shared_ptr<const Program> stated, Host_object owner, std::optional<Environment> around) -> Unchanged;

private:
    auto open(std::shared_ptr<const Program> stated, std::size_t unchanged = 0U) -> void;
};

struct Memory_plan {
    Texels part{};
    double peak{};
    double least{};
    double kept{};
};

struct MEANING("What an instance makes of a program, resolved before anything is compiled for it") Instanced {
    std::shared_ptr<const Program> program;
    material_instance stated MEANING("Lent for one call");
    std::vector<id<MTLTexture>> images MEANING("Its pictures in the order of the graph"){};
    std::optional<Built> composed MEANING("Graph with the records it gives, absent where it gives none"){};

    MEANING("Whether the same program made this one of an instance that gives records as well, or none as well") auto repeats(const Program& earlier) const -> bool;

    auto made() && -> std::expected<std::shared_ptr<const Program>, scheduling::Failure>;
};

class Bake : public Formation {
public:
    Bake(Recorder& into, std::shared_ptr<const Program> stated, Domain over, Environment around, double bytes, bool crosses = true);

    static auto make(std::shared_ptr<const Program> stated, Domain over, Environment around, float memory, scheduling_pace pace, std::vector<id<MTLTexture>> replaced = {})
        -> std::expected<std::unique_ptr<material_bake>, scheduling::Failure>;

    static auto create(const material_program& program,
        std::optional<const material_instance&> instance,
        const material_domain& over,
        std::optional<const material_environment&> outside,
        float memory,
        scheduling_pace pace) -> std::expected<std::unique_ptr<material_bake>, scheduling::Failure>;

    auto edit(const material_program& program, std::optional<const material_instance&> instance, std::optional<const material_environment&> around = std::nullopt)
        -> std::expected<void, scheduling::Failure>;

    MEANING("Goes on with a compiled program, and with surroundings measured anew where given") auto take(
        std::shared_ptr<const Program> stated, Host_object owner, const std::optional<Environment>& around = std::nullopt, std::vector<id<MTLTexture>> replaced = {})
        -> std::expected<void, scheduling::Failure>;

    auto measure(std::uint64_t rows, Progress progress = {}) -> std::expected<std::optional<material_measure>, scheduling::Failure>;

    auto write(const material_window& window, Progress progress = {}, std::optional<scheduling_commands> commands = {}) -> std::expected<void, scheduling::Failure>;

    auto compare(const material_program& program, std::optional<const material_instance&> instance, const material_threshold& least, id<MTLTexture> _Nullable difference, Progress progress = {})
        -> std::expected<material_difference, scheduling::Failure>;

    auto cost() const -> material_cost;

    MEANING("Plans the parts of the domain within the memory it may hold") auto fitted(std::uint32_t reduction = 1U, double beside = 0.0) -> std::expected<void, scheduling::Failure>;

    MEANING("All that a window needs of the whole domain: its fields, a coarse look at it, the cuts of a tile and what crosses it") auto preparing_tasks() -> std::vector<Task>;

    MEANING("One measure of the relief around a window, after the surface it reads is formed there") auto survey_tasks(std::size_t index, const Window& need) -> std::vector<Task>;

    auto rest() -> void;

private:
    auto record(scheduling_commands commands) -> std::expected<void, scheduling::Failure>;

    auto measuring_work(const Window& window, std::optional<std::size_t> reader = std::nullopt) const -> double;
    auto measuring_tasks(const Window& window, std::optional<std::size_t> reader = std::nullopt) -> std::vector<Task>;

    MEANING("Forms the last surface over a window, or the one a survey is taken of, part by part") auto window_tasks(
        const Window& window, std::shared_ptr<const Output> output, std::optional<std::size_t> survey = std::nullopt) -> std::vector<Task>;

    auto plan_overview(bool surrounded) -> void;
    auto close(const std::array<Tile_seam, 2U>& cuts) -> void;
    auto adopt(std::shared_ptr<const Program> stated, Host_object owner, const std::optional<Environment>& around) -> void;

    MEANING("Bytes of what lies on the domain before the first stage") auto laid_bytes() const -> Held_bytes;
    auto planned(double budget, std::uint32_t reduction) const -> Memory_plan;
    auto fit(std::uint32_t reduction, double beside) -> void;

    MEANING("Prices the whole domain again with all the memory it may hold") auto refitted() -> std::expected<void, scheduling::Failure>;

    MEANING("Keeps the tiles of a window for the next call, as many as the plan leaves room for") auto keep(const Window& window, std::uint32_t reduction, Texels part, std::uint32_t side) -> void;
    auto begin(const Output& wanted) -> std::expected<void, scheduling::Failure>;
    auto advance(Progress progress, std::shared_ptr<const Program> other = {}) -> std::expected<void, scheduling::Failure>;

    MEANING("Ends the window and all work it shares with its overviews") auto abandon(bool discard = false) -> void;
    auto undone(const scheduling::Failure& cause) -> std::expected<void, scheduling::Failure>;

    double budget_;
    std::vector<id<MTLTexture>> displaced_ MEANING("Original pictures and unused substitutions that a comparison must not overwrite"){};
    Memory_plan plan_{};
    std::optional<Output> request_{};
    std::unique_ptr<Bake> overview_{};
    bool crosses_;
    mutable std::mutex guard_{};
    material_cost cost_{};
};

}

struct material_bake {
    graphics::materials::Recorder recorder;
    graphics::materials::Bake work;

    material_bake(std::shared_ptr<const graphics::materials::Program> program, graphics::materials::Domain domain, graphics::materials::Environment environment, double bytes, scheduling_pace pace)
        : recorder{program->library->queue, pace}, work{recorder, std::move(program), std::move(domain), std::move(environment), bytes} {}
};

namespace graphics::materials {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto owner_of(std::optional<const material_instance&> instance) -> Host_object;

auto instanced(const std::shared_ptr<const Program>& program, std::optional<const material_instance&> instance) -> std::expected<Instanced, scheduling::Failure>;

auto holds_guide(const Definition& definition) -> bool;

auto validate_program(const Program& program, const material_domain& domain) -> std::expected<void, scheduling::Failure>;

auto validate_domain(const Library& library, const material_domain& domain, const material_environment& environment, bool sampled = false) -> std::expected<void, scheduling::Failure>;

}

#pragma clang assume_nonnull end
