#include "flow.hxx"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <memory>
#include <numbers>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#import <Metal/Metal.h>
#include <objc/objc.h>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/limits.hxx"
#include "graphics/scheduling/plan.hxx"
#include "graphics/scheduling/queue.h"
#include "graphics/scheduling/queue.hxx"
#include "graphics/shading/fields/pictures.h"
#include "graphics/shading/motion.h"
#include "graphics/simulation/bodies.hxx"
#include "graphics/simulation/domain.h"
#include "graphics/simulation/domain.hxx"
#include "graphics/simulation/world.h"
#include "graphics/simulation/world.hxx"

#include "combustion.h"
#include "flow.h"
#include "matter.h"

namespace {

using data::outcomes::borrowed;
using graphics::scheduling::Cause;
using graphics::scheduling::Failure;
using graphics::scheduling::failure;
using graphics::scheduling::reported;
using graphics::scheduling::required;
using graphics::scheduling::valid;
using graphics::simulation::created;
using graphics::simulation::Fluid;
using graphics::simulation::Moment;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto even_share = 0.01F;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto drives(const simulation_fluid_scene& scene, const simulation_air_column& outside, float frame, auto content) -> std::vector<Fluid::Drive> {
    const auto& fluid = scene.fluid;
    const auto& air = scene.air;
    const packed_float2 always{0.0F, std::numeric_limits<float>::infinity()};
    const auto length = [](packed_float3 way) static { return std::hypot(way.x, way.y, way.z); };
    const auto weighed = [&](packed_float2 active, float speed, float force, float excess, float smoke, float lighter = 0.0F) {
        const auto surplus = 1.0F / simulation_matter_volume(air, excess, lighter) - 1.0F + smoke / air.density;
        const auto pushed = (std::abs(fluid.buoyancy * surplus) * length(fluid.gravity) + force / air.density) / (1.0F + surplus);
        return Fluid::Drive{.active = active, .speed = speed + frame * pushed, .uneven = std::abs(surplus)};
    };
    const auto fed = [&](const simulation_fluid_source& source) {
        const auto& matter = source.matter;
        const auto& rates = source.rates;
        const bool toward = source.supply == simulation_supply_toward;
        const auto given = [&](float value, float rate) { return toward ? (rate > 0.0F ? value : 0.0F) : value * rate * frame; };
        const auto spread = source.supply == simulation_supply_total ? 1.0F / content(source.shape) : 1.0F;
        const auto fuel = given(matter.fuel, rates.fuel) * (source.supply == simulation_supply_total ? spread / air.density : 1.0F);
        return weighed(source.active,
            source.push > 0.0F ? length(source.velocity) * (1.0F + (2.0F * source.mouth.unsteadiness)) : 0.0F,
            length(source.force),
            given(matter.temperature - (toward ? air.temperature : 0.0F), rates.temperature),
            given(matter.smoke, rates.smoke) * spread,
            std::min(fuel, 1.0F) * simulation_fuel_lightness(scene.fuel));
    };
    const auto moved = [&](const simulation_body& body) {
        return weighed(always, length(body.velocity) + length(body.spin) * length(body.shape.extent), 0.0F, body.warming > 0.0F ? body.temperature - air.temperature : 0.0F, 0.0F);
    };
    const auto blowing = [&](packed_float4 step) {
        return Fluid::Drive{.active = always, .speed = length({step.x, step.y, step.z}), .uneven = std::abs(1.0F / simulation_matter_volume(air, step.w, 0.0F) - 1.0F)};
    };
    return std::views::concat(outside.steps | std::views::transform(blowing), borrowed(scene.sources) | std::views::transform(fed), borrowed(scene.bodies) | std::views::transform(moved))
           | std::ranges::to<std::vector>();
}

auto driven(std::span<const Fluid::Drive> drives, const Moment& moment, float Fluid::Drive::* measure) -> float {
    const auto met = [&](const Fluid::Drive& drive) {
        const bool active = static_cast<double>(drive.active.x) < moment.end() && moment.start() < static_cast<double>(drive.active.y);
        return active ? drive.*measure : 0.0F;
    };
    return std::ranges::fold_left(drives | std::views::transform(met), 0.0F, [](float held, float next) static { return std::fmax(held, next); });
}

}

namespace graphics::simulation {

// --- [SCENE]

auto Fluid::scene(const simulation_fluid_scene& given, double frame) const -> std::expected<Scene, Failure> {
    const auto content = [this](const simulation_shape& shape) {
        const std::array sides{2.0F * shape.extent.x, 2.0F * shape.extent.y, 2.0F * shape.extent.z};
        const auto spacing = spacing_of(domain_, cells_);
        const auto side = [&](std::size_t axis) { return cells_[axis] > 1U ? std::fmax(sides[axis], spacing[axis]) : spacing[axis]; };
        return std::numbers::pi_v<float> / 6.0F * side(0U) * side(1U) * side(2U);
    };
    const auto divided = scheduling::every(scheduling::within_limits(resolution_),
        scheduling::within("cell", resolution_.cell, scheduling::least_normal, scheduling::greatest_finite),
        scheduling::within("solver", resolution_.solver, +simulation_solver_automatic, +simulation_solver_transform));
    return divided.transform_error(refusing)
        .and_then([&] { return Grid_problem<&simulation_fluid_scene::sources, &simulation_fluid_scene::levels>::captured<Scene>(given); })
        .and_then([&](Scene made) {
            made.drives = drives(given, column_of(given, domain_), static_cast<float>(frame), content);
            const auto begun = std::ranges::fold_left(borrowed(given.sources), frame, [&](double held, const simulation_fluid_source& source) {
                const auto start = static_cast<double>(source.active.x) + frame;
                return std::isfinite(start) ? std::fmax(held, start) : held;
            });
            const auto plan = [&](bool even) {
                auto step = stated(made.stated, 0.0, begun);
                step.even = even ? 1U : 0U;
                return plan_size(operation_of<simulation_fluid_plan>(step));
            };
            const bool direct = resolution_.solver == simulation_solver_transform;
            return plan(direct).transform([&](std::size_t) {
                made.direct = direct || (resolution_.solver == simulation_solver_automatic && resolution_.sleep <= 0.0F && plan(true).has_value());
                return std::move(made);
            });
        });
}

// --- [STATES]

auto Fluid::stated(const simulation_fluid_scene& scene, double time, double interval) const -> simulation_fluid_step {
    return {
        .scene = &scene,
        .domain = domain_,
        .cells = {cells_[0], cells_[1], cells_[2]},
        .refinement = resolution_.refinement,
        .steps = 1U,
        .parts = 1U,
        .cycles = resolution_.cycles,
        .scheme = resolution_.scheme,
        .time = time,
        .interval = interval,
        .sleep = resolution_.sleep
    };
}

auto Fluid::divided(const Scene& scene, const State& before, const Moment& moment) const -> simulation_fluid_step {
    const auto speed = std::fmax(before.measured(simulation_measure_crossed), driven(scene.drives, moment, &Drive::speed) / narrowest(domain_, cells_));
    const auto even = [&] { return std::fmax(before.measured(simulation_measure_uneven), driven(scene.drives, moment, &Drive::uneven)) <= even_share; };
    const auto crossed = speed * static_cast<float>(moment.interval);
    const auto counted = [](float wanted, std::uint32_t most) static { return static_cast<std::uint32_t>(std::fmin(std::fmax(std::ceil(wanted), 1.0F), static_cast<float>(most))); };
    auto frame = stated(scene.stated, moment.start(), moment.interval);
    frame.steps = counted(crossed / resolution_.courant, resolution_.steps);
    frame.parts = counted(crossed * static_cast<float>(resolution_.refinement) / static_cast<float>(frame.steps), simulation_most_parts);
    const auto measurements = before.made.at<id<MTLBuffer>>(simulation_fluid_role_measures);
    const auto words = borrowed(static_cast<const std::uint32_t*>(measurements.contents), measurements.length / sizeof(std::uint32_t));
    frame.awake = words.size() > simulation_measure_count ? words.subspan(simulation_measure_count).data() : nullptr;
    frame.even = scene.direct && (resolution_.solver == simulation_solver_transform || even()) ? 1U : 0U;
    return frame;
}

auto Fluid::solved(Step& step, const State& before, const simulation_fluid_step& frame) -> std::expected<State, Failure> {
    return inputs_of(frame).transform_error(refusing).and_then([&](const Fluid_inputs& inputs) {
        auto resources = bound_after(simulation_fluid_role_pictures, inputs.pictures);
        return step.run(operation_of<simulation_fluid_plan>(frame, resources, scheduling::role_mask(simulation_fluid_role_measures)), before.made.frames).transform([&](Results made) {
            return State{.made = std::move(made), .record = inputs.record};
        });
    });
}

auto Fluid::blank(Step& step, const Scene& scene) const -> std::expected<State, Failure> { return solved(step, {}, stated(scene.stated, step.moment.end(), 0.0)); }

auto Fluid::stepped(Step& step, const Scene& scene, const State& before) const -> std::expected<State, Failure> { return solved(step, before, divided(scene, before, step.moment)); }

auto Fluid::State::checked() const -> std::expected<void, Failure> {
    return std::isfinite(measured(simulation_measure_crossed)) ? std::expected<void, Failure>{} : failure(Cause::diverged, "the flow grew without bound");
}

// --- [PLAYBACK]

auto Fluid::played(const scheduling::Queue& queue, const State& before, const State& after, double interval, double share, double rate) const -> std::expected<State, Failure> {
    struct Reading {
        simulation_fluid_blend blend;
        std::array<scheduling::Bound, simulation_blend_role_later_faces + 1U> resources{};
    };

    const float scale = pressure_scale(after.record);
    Reading common{
        .blend = {
            .domain = domain_,
            .cells = {cells_[0], cells_[1], cells_[2]},
            .refinement = resolution_.refinement,
            .interval = static_cast<float>(interval),
            .share = static_cast<float>(share),
            .rate = static_cast<float>(rate),
            .rebased = before.record.temperature - after.record.temperature,
            .pressure = scale > 0.0F ? pressure_scale(before.record) / scale : 0.0F
        }
    };
    common.resources[simulation_blend_role_forward].resource = before.made.at(simulation_fluid_role_velocity);
    common.resources[simulation_blend_role_backward].resource = after.made.at(simulation_fluid_role_velocity);
    common.resources[simulation_blend_role_earlier_faces].resource = before.made.at(simulation_fluid_role_faces);
    common.resources[simulation_blend_role_later_faces].resource = after.made.at(simulation_fluid_role_faces);
    const auto placed = [&](simulation_fluid_role role) {
        auto item = common;
        item.blend.role = role;
        const auto earlier = before.made.at(role);
        const auto later = after.made.at(role);
        item.resources[simulation_blend_role_before].resource = earlier != nil ? earlier : later;
        item.resources[simulation_blend_role_after].resource = later;
        return item;
    };
    std::array<Reading, fluid_layers.size()> readings{};
    std::ranges::transform(fluid_layers, readings.begin(), placed, &Fluid_layer::role);
    const auto wanted = [](const Reading& item) static {
        const auto role = item.blend.role;
        return role != simulation_fluid_role_air && role != simulation_fluid_role_picture && role != simulation_fluid_role_walls && item.resources[simulation_blend_role_after].resource != nil;
    };
    const auto plans = readings | std::views::filter(wanted) | std::views::transform([](Reading& item) static {
        const bool flat = item.blend.role == simulation_fluid_role_motion && item.blend.cells[2] == 1U;
        return operation_of<simulation_fluid_blend_plan>(
            item.blend, item.resources, scheduling::role_mask(simulation_blend_role_result) | (flat ? scheduling::role_mask(simulation_blend_role_picture) : 0U));
    }) | std::ranges::to<std::vector>();
    return queue.run(plans).transform([&] {
        auto layers = readings | std::views::transform([](const Reading& item) static { return item.resources[simulation_blend_role_result]; }) | std::ranges::to<std::vector>();
        layers[simulation_fluid_role_picture] = readings[simulation_fluid_role_motion].resources[simulation_blend_role_picture];
        return State{.made = {.made = std::move(layers)}, .record = after.record};
    });
}

// --- [FIELDS]

auto Fluid::field(const State& state, simulation_quantity quantity, double time) const -> std::expected<field_picture, Failure> {
    return valid({{.holds = quantity < +simulation_quantity_count, .reason = "is one simulation_quantity lists", .control = "quantity"}}).and_then([&] {
        const auto row = quantity_of(state.record, quantity);
        return pictured(state.made.at(row.role), field_of(domain_, cells_, row, time));
    });
}

auto Fluid::motion(const State& state) const -> std::expected<shading_motion_field, Failure> {
    return required(state.made.at(simulation_fluid_role_picture), "a flow one cell deep that tracks simulation_quantity_motion has a picture of it", Cause::missing).transform([&](id<MTLTexture>) {
        const auto [across, up, _] = spacing_of(domain_, cells_);
        return shading_motion_field_velocity(packed_float2{across, up});
    });
}

}

// --- [INTERFACE]

auto simulation_fluid_create(
    simulation_world* world, const simulation_domain* domain, const simulation_resolution* resolution, const simulation_fluid_scene* scene, simulation_fluid** fluid, void** error) noexcept
    -> scheduling_status {
    return created(*world, *scene, fluid, error, *domain, *resolution);
}

auto simulation_fluid_edit(simulation_fluid* fluid, const simulation_fluid_scene* scene, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return fluid->held.edit(*scene); });
}

auto simulation_fluid_play(
    const simulation_fluid* fluid, const simulation_frame* before, const simulation_frame* after, const simulation_play* play, double shot, simulation_frame** frame, void** error) noexcept
    -> scheduling_status {
    return reported(error, [&] {
        const auto& flow = fluid->held;
        const auto [time, rate] = simulation_play_at(play, shot);
        const auto first = before->held->seconds;
        const auto interval = after->held->seconds - first;
        const auto share = interval > 0.0 ? (time - first) / interval : 1.0;
        return valid({{.holds = first <= time && time <= after->held->seconds && std::isfinite(rate), .reason = "the frames enclose the time of the flow", .control = "shot"}})
            .and_then([&] {
                return flow.state(*before).and_then([&](const Fluid::State& earlier) {
                    return flow.state(*after).and_then([&](const Fluid::State& later) { return flow.track->solver().played(flow.world->queue(), earlier, later, interval, share, rate); });
                });
            })
            .transform([&](Fluid::State made) { *frame = flow.snapshot(time, std::move(made)).release(); });
    });
}

auto simulation_fluid_field_read(const simulation_fluid* fluid, const simulation_frame* frame, simulation_quantity quantity, field_picture* volume, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return fluid->held.read(*frame, quantity, *volume); });
}

auto simulation_fluid_motion_read(const simulation_fluid* fluid, const simulation_frame* frame, shading_motion_field* motion, METAL_OBJECT(MTLTexture) _Nullable* picture, void** error) noexcept
    -> scheduling_status {
    return reported(error, [&] {
        return fluid->held.state(*frame).and_then([&](const Fluid::State& state) {
            return fluid->held.track->solver().motion(state).transform([&](const shading_motion_field& held) {
                *motion = held;
                *picture = state.made.at(simulation_fluid_role_picture);
            });
        });
    });
}

auto simulation_fluid_destroy(simulation_fluid* _Nullable fluid) noexcept -> void { std::default_delete<simulation_fluid>{}(fluid); }
