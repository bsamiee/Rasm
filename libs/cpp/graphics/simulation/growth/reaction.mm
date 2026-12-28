#include "reaction.h"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <iterator>
#include <memory>
#include <ranges>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/simulation/domain.hpp"
#include "graphics/simulation/world.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

namespace graphics::simulation {

class Reaction {
public:
    struct Scene {
        simulation_reaction_parameters parameters;
        Bodies bodies;
        std::array<id<MTLTexture> _Nullable, 4> pictures;
        Needs needs;
    };

    struct State {
        scheduling::Stream frames{};
        Standing standing{};
        id<MTLTexture> _Nullable raised{};
        float height{};
        std::vector<std::shared_ptr<const Lease>> leases{};
    };

    static auto open(const simulation_domain& domain, float cell) -> std::expected<Reaction, scheduling::Failure>;

    auto scene(const simulation_reaction_scene& stated, double frame) const -> std::expected<Scene, scheduling::Failure>;
    auto field(const State& state, simulation_reaction_quantity quantity, double time, std::uint32_t slot) const -> std::expected<field_picture, scheduling::Failure>;

    auto blank(Step& step, const Scene& scene) const -> std::expected<State, scheduling::Failure> { return solved(step, scene, {}, 0.0); }

    auto stepped(Step& step, const Scene& scene, const State& before) const -> std::expected<State, scheduling::Failure> { return solved(step, scene, before, step.moment.interval); }

    auto joined(const Scene&, const Scene& next) const -> Scene { return next; }

private:
    struct Plan : Planner<simulation_reaction_step, simulation_reaction_plan> {};

    struct Call {
        simulation_reaction_step record;
        std::array<scheduling::Bound, simulation_reaction_role_openness + 1U> resources{};
    };

    Reaction(const simulation_domain& domain, MTLSize cells)
        : domain_{domain}, cells_{cells} {}

    auto called(const Scene& scene, double time, double interval) const -> Call;
    auto solved(Step& step, const Scene& scene, const State& before, double interval) const -> std::expected<State, scheduling::Failure>;

    simulation_domain domain_;
    MTLSize cells_;
};

}

struct simulation_reaction {
    graphics::simulation::Handle<graphics::simulation::Reaction> held;
};

namespace {

using data::outcomes::borrowed;
using graphics::scheduling::Cause;
using graphics::scheduling::Failure;
using graphics::scheduling::filled;
using graphics::scheduling::reported;
using graphics::scheduling::required;
using graphics::simulation::Bodies;
using graphics::simulation::Kept_fields;
using graphics::simulation::Reaction;

}

namespace graphics::simulation {

// --- [SCENE] ---------------------------------------------------------------------------

auto Reaction::open(const simulation_domain& domain, float cell) -> std::expected<Reaction, Failure> {
    return valid({bounded(domain), {.holds = cell > 0.0F, .reason = "a cell is above zero"}}).and_then([&] { return allocatable(resolved(domain, cell)); }).transform([&](MTLSize cells) {
        return Reaction{domain, cells};
    });
}

auto Reaction::scene(const simulation_reaction_scene& stated, double frame) const -> std::expected<Scene, Failure> {
    constexpr auto list = offsetof(simulation_reaction_scene, bodies) + 1U;
    return Kept_fields::of(stated.follows)
        .and_then([&](std::shared_ptr<const Kept_fields> follows) { return Bodies::of(borrowed(stated.bodies, stated.body_count), std::move(follows), list); })
        .and_then([&](Bodies bodies) {
            Scene made{.parameters = stated.parameters, .bodies = std::move(bodies), .pictures = {stated.raised, stated.rates, stated.pace, stated.grain}};
            made.needs = {.named = named(*made.bodies.follows), .passing = stated.passing != 0U};
            std::ranges::for_each(made.pictures, [&](id<MTLTexture> _Nullable held) { made.needs.named.append_range(filled(held)); });
            auto call = called(made, frame, frame);
            return Plan::accepted(call.record, Plan::operation(call.record, call.resources).request).transform([&] { return std::move(made); });
        });
}

// --- [STEPS] ---------------------------------------------------------------------------

auto Reaction::called(const Scene& scene, double time, double interval) const -> Call {
    Call call{
        .record = {
            .domain = domain_,
            .cells = {static_cast<std::uint32_t>(cells_.width), static_cast<std::uint32_t>(cells_.height), static_cast<std::uint32_t>(cells_.depth)},
            .parameters = scene.parameters,
            .time = static_cast<float>(time),
            .interval = static_cast<float>(interval)
        }
    };
    std::ranges::transform(
        scene.pictures, std::next(call.resources.begin(), simulation_reaction_role_raised), [](id<MTLTexture> _Nullable held) static { return scheduling::Bound{.resource = held}; });
    return call;
}

auto Reaction::solved(Step& step, const Scene& scene, const State& before, double interval) const -> std::expected<State, Failure> {
    State next{.frames = before.frames, .raised = scene.pictures.front(), .height = scene.parameters.height};
    return stood(step, domain_, scene.bodies, cells_, Skins::none, before.standing, next.leases).and_then([&](const Standing& standing) {
        next.standing = standing;
        auto call = called(scene, step.moment.end(), interval);
        call.record.begins = next.raised != before.raised ? 1U : 0U;
        call.resources[simulation_reaction_role_openness].resource = standing.enclosure.faces;
        return step.run(Plan::operation(call.record, call.resources, 0U, &next.frames)).transform([&](const std::shared_ptr<const Lease>& lease) {
            next.leases.push_back(lease);
            return std::move(next);
        });
    });
}

// --- [FIELDS] --------------------------------------------------------------------------

auto Reaction::field(const State& state, simulation_reaction_quantity quantity, double time, std::uint32_t slot) const -> std::expected<field_picture, Failure> {
    struct Row {
        std::uint32_t first;
        parameter_unit unit;
        float scale{1.0F};
        float offset{};
    };

    const std::array<Row, simulation_reaction_quantities> rows{{
        {.first = 0U, .unit = parameter_unit_one},
        {.first = 1U, .unit = parameter_unit_one},
        {.first = 0U, .unit = parameter_unit_meter, .scale = state.height},
        {.first = 2U, .unit = parameter_unit_second},
        {.first = 2U, .unit = parameter_unit_second, .scale = -1.0F, .offset = static_cast<float>(time)},
        {.first = 3U, .unit = parameter_unit_meter},
    }};
    return valid({{.holds = quantity < simulation_reaction_quantities, .reason = "a quantity is one simulation_reaction_quantity lists"}})
        .and_then([&] { return required(static_cast<id<MTLTexture>>(state.frames.resource(simulation_reaction_role_state)), nil, "nothing has grown yet", Cause::missing); })
        .transform([&](id<MTLTexture> held) {
            const auto& [first, unit, scale, offset] = rows[quantity];
            auto volume = field_of(held, domain_, slot, time);
            volume.unit = unit;
            volume.first = first;
            volume.scale = scale;
            volume.offset = offset;
            return volume;
        });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_reaction_create(simulation_world* world, const simulation_domain* domain, float cell, const simulation_reaction_scene* scene, simulation_reaction** reaction, void** error) noexcept
    -> scheduling_status {
    return reported(error, [&] { return Reaction::open(*domain, cell).and_then([&](Reaction solver) { return created(*world, std::move(solver), *scene, reaction); }); });
}

auto simulation_reaction_edit(simulation_reaction* reaction, const simulation_reaction_scene* scene, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return reaction->held.edit(*scene); });
}

auto simulation_reaction_field_read(const simulation_reaction* reaction, const simulation_frame* frame, simulation_reaction_quantity quantity, field_picture* volume, void** error) noexcept
    -> scheduling_status {
    return reported(error, [&] { return reaction->held.read(*frame, quantity, *volume); });
}

auto simulation_reaction_destroy(simulation_reaction* _Nullable reaction) noexcept -> void { std::default_delete<simulation_reaction>{}(reaction); }
