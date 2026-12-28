#include "memory.hpp"

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstdint>
#include <limits>
#include <optional>
#include <ranges>
#include <vector>

using graphics::scheduling::Kernel;
using graphics::scheduling::Pipeline;

namespace graphics::materials {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto largest_tile = 256U;
constexpr auto surface_share = 0.25;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto centered(const Domain& domain, Texels size) -> Window { return {.first = (domain.extent - size) / 2, .size = size}; }

auto seconds_of(const Stages& stages, const Memory_plan& plan) -> double {
    const auto& surveys = stages.surveys;
    const auto& program = *stages.program;
    const auto& domain = stages.recorder.domain;
    auto& pipelines = program.library->machine->pipelines();
    const auto count = parts_of(domain.all(), plan.part).size();
    const auto estimate = [&](const Kernel& kernel, std::uint64_t workload, double texels) {
        return pipelines.known(kernel).transform([&](const Pipeline& pipeline) { return pipeline.timing(workload)->read().estimate(texels); }).value_or(std::numeric_limits<double>::infinity());
    };
    const auto formed = [&](std::size_t surface, double texels) {
        return std::ranges::fold_left(program.upstream[surface], estimate({.name = "material_placed"}, 0U, texels), [&](double held, std::size_t index) {
            const auto& node = program.surfaces.nodes[index];
            return held + estimate(stage_kernel(node.stage, !node.made.controls.empty()), stages.workloads[index], texels);
        });
    };
    return std::ranges::fold_left(surveys.held, formed(program.surfaces.nodes.size(), domain.all().texels()), [&](double held, const Relief_survey& survey) {
        const auto texels = surveys.whole(survey) ? domain.all().texels() : static_cast<double>(count) * surveys.window_over(survey, centered(domain, plan.part)).texels();
        return held + formed(survey.source, texels);
    });
}

}

// --- [PARTS]

auto side_for(const Stages& stages, double budget, std::uint32_t reduction) -> std::uint32_t {
    const auto& bounds = stages.recorder.domain.bounds;
    const auto room = std::min(surface_share * budget, static_cast<double>(stages.recorder.storing.device.maxBufferLength));
    const auto available = std::sqrt(room / static_cast<double>(stages.tile_bytes()));
    const auto requested = std::max(reduction, std::bit_ceil(std::min(largest_tile, std::max(bounds.width, bounds.height))));
    const auto permitted = static_cast<std::uint32_t>(std::clamp(available, 1.0, static_cast<double>(requested)));
    return std::min(permitted, std::max(reduction, std::bit_floor(permitted)));
}

auto plan_memory(const Stages& stages, double budget) -> Memory_plan {
    const auto& surveys = stages.surveys;
    const auto& program = *stages.program;
    const auto& domain = stages.recorder.domain;
    const auto locals = [&](Texels size) {
        return std::ranges::fold_left(surveys.needs_of(program, centered(domain, size), program.surfaces.nodes.size()), Held_bytes{}, [&](Held_bytes held, const auto& entry) {
            const auto& survey = surveys.held[entry.first];
            return surveys.whole(survey) ? held : held.beside(surveys.bytes_over(survey, surveys.window_over(survey, entry.second)));
        });
    };
    const auto entire = std::ranges::fold_left(surveys.held, placement_bytes(domain, stages.environment), [&](Held_bytes held, const Relief_survey& survey) {
        return surveys.whole(survey) ? held.beside(surveys.bytes_over(survey, domain.all())) : held;
    });
    const auto tile = static_cast<double>(stages.tile_texels()) * static_cast<double>(stages.tile_bytes() + sizeof(material_texel));
    const auto total = [&](Texels size) {
        const auto held = entire.beside(locals(size));
        return tile + held.kept + held.working;
    };
    const auto sides = std::ranges::fold_left(std::views::indices(std::numeric_limits<std::uint32_t>::digits), std::vector{domain.extent}, [](std::vector<Texels> held, auto) static {
        const auto last = held.back();
        const auto halved = last.x >= last.y ? Texels{.x = (last.x + 1) / 2, .y = last.y} : Texels{.x = last.x, .y = (last.y + 1) / 2};
        held.insert(held.end(), last.longest() > std::int64_t{largest_tile} ? 1U : 0U, halved);
        return held;
    });
    const auto needed = sides | std::views::transform(total) | std::ranges::to<std::vector>();
    const auto least = std::ranges::min_element(needed);
    const auto fitting = std::ranges::find_if(needed, [=](double size) { return size <= budget; });
    const auto chosen = fitting != needed.end() ? fitting : least;
    return {.part = sides[static_cast<std::size_t>(chosen - needed.begin())], .peak = *chosen, .least = *least};
}

// --- [TIME]

auto cost_of(const Stages& stages, const Memory_plan& plan, Texels piece, float share) -> Plan_cost {
    const auto& surveys = stages.surveys;
    const auto& domain = stages.recorder.domain;
    const auto parts = static_cast<double>(parts_of(domain.all(), plan.part).size());
    const auto texels = std::ranges::fold_left(surveys.held, domain.all().texels(), [&](double held, const Relief_survey& survey) {
        return held + (surveys.whole(survey) ? domain.all().texels() : parts * surveys.window_over(survey, centered(domain, plan.part)).texels());
    });
    const auto seconds = seconds_of(stages, plan) / static_cast<double>(share);
    return {
        .seconds = std::isfinite(seconds) ? seconds : std::numeric_limits<double>::quiet_NaN(), .parts = static_cast<std::uint32_t>(std::max(parts, std::ceil(texels / Window{.size = piece}.texels())))
    };
}

}
