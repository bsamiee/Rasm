#include "flow.hxx"

#import <Metal/Metal.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <memory>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/queue.h"
#include "graphics/scheduling/queue.hxx"
#include "graphics/shading/fields/pictures.h"
#include "graphics/shading/motion.h"
#include "graphics/simulation/bodies.hxx"
#include "graphics/simulation/domain.hxx"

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
    auto made = outside.steps | std::views::transform(blowing) | std::ranges::to<std::vector>();
    made.append_range(borrowed(scene.sources.first, scene.sources.count) | std::views::transform(fed));
    made.append_range(borrowed(scene.bodies.first, scene.bodies.count) | std::views::transform(moved));
    return made;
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
    const auto lists = std::make_shared<Held_lists>();
    return divided.transform_error([](const scheduling_refusal& refusal) static { return scheduling::refused(refusal).error(); })
        .and_then([&] { return lists->followed(given.follows); })
        .and_then([&](const simulation_fields& follows) {
            Scene made{
                .stated = given,
                .lists = lists,
                .drives = drives(given, column_of(given, domain_), static_cast<float>(frame), content),
                .needs = {.named = named(lists->textures(), "follows"), .passing = given.passing != 0U}
            };
            made.stated.sources = lists->list(given.sources);
            made.stated.bodies = lists->list(given.bodies);
            made.stated.levels = lists->list(given.levels);
            made.stated.follows = follows;
            const auto begun = std::ranges::fold_left(borrowed(given.sources.first, given.sources.count), frame, [&](double held, const simulation_fluid_source& source) {
                const auto start = static_cast<double>(source.active.x) + frame;
                return std::isfinite(start) ? std::fmax(held, start) : held;
            });
            auto step = stated(made.stated, 0.0, begun);
            const auto cycled = accepted(operation_of<simulation_fluid_plan>(step));
            step.even = 1U;
            const auto direct = accepted(operation_of<simulation_fluid_plan>(step));
            made.direct = direct.has_value();
            return (resolution_.solver == simulation_solver_transform ? direct : cycled).transform([&](std::optional<std::int64_t>) { return std::move(made); });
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

auto Fluid::stated(const State& state) const -> simulation_fluid_step {
    auto step = stated(state.scene, state.time, state.interval);
    step.steps = state.steps;
    return step;
}

auto Fluid::divided(const Scene& scene, const State& before, const Moment& moment) const -> simulation_fluid_step {
    const auto speed = std::fmax(before.measured(simulation_measure_crossed), driven(scene.drives, moment, &Drive::speed) / narrowest(domain_, cells_));
    const auto uneven = std::fmax(before.measured(simulation_measure_uneven), driven(scene.drives, moment, &Drive::uneven));
    const auto crossed = speed * static_cast<float>(moment.interval);
    const auto counted = [](float wanted, std::uint32_t most) static { return static_cast<std::uint32_t>(std::fmin(std::fmax(std::ceil(wanted), 1.0F), static_cast<float>(most))); };
    auto frame = stated(scene.stated, moment.start(), moment.interval);
    frame.steps = counted(crossed / resolution_.courant, resolution_.steps);
    frame.parts = counted(crossed * static_cast<float>(resolution_.refinement) / static_cast<float>(frame.steps), simulation_most_parts);
    const auto measurements = before.made.at<id<MTLBuffer>>(simulation_fluid_role_measures);
    const auto words = borrowed(static_cast<const std::uint32_t*>(measurements.contents), measurements.length / sizeof(std::uint32_t));
    frame.awake = words.size() > simulation_measure_count ? words.subspan(simulation_measure_count).data() : nullptr;
    frame.even = resolution_.solver == simulation_solver_transform || (resolution_.solver == simulation_solver_automatic && frame.sleep <= 0.0F && uneven <= even_share && scene.direct) ? 1U : 0U;
    return frame;
}

auto Fluid::solved(Step& step, const Scene& scene, const State& before, const simulation_fluid_step& frame) -> std::expected<State, Failure> {
    std::array<field_picture_slot, simulation_fluid_picture_limit> slots{};
    const auto read = simulation_fluid_pictures_read(&frame, slots.data(), slots.size());
    auto resources = bound_after(simulation_fluid_role_pictures, std::span{slots}.first(read));
    return step.run(operation_of<simulation_fluid_plan>(frame, resources, roles(simulation_fluid_role_measures)), before.made.frames).transform([&](Results made) {
        return State{.made = std::move(made), .scene = scene.stated, .lists = scene.lists, .time = frame.time, .interval = frame.interval, .steps = frame.steps};
    });
}

auto Fluid::blank(Step& step, const Scene& scene) const -> std::expected<State, Failure> { return solved(step, scene, {}, stated(scene.stated, step.moment.end(), 0.0)); }

auto Fluid::stepped(Step& step, const Scene& scene, const State& before) const -> std::expected<State, Failure> { return solved(step, scene, before, divided(scene, before, step.moment)); }

auto Fluid::State::checked() const -> std::expected<void, Failure> {
    return std::isfinite(measured(simulation_measure_crossed)) ? std::expected<void, Failure>{} : failure(Cause::diverged, "the flow grew without bound");
}

// --- [PLAYBACK]

auto Fluid::played(const scheduling::Queue& queue, const State& before, const State& after, double interval, double share, double rate) const -> std::expected<State, Failure> {
    struct Reading {
        simulation_fluid_blend blend;
        std::array<scheduling::Bound, simulation_blend_role_later_faces + 1U> resources{};
    };

    const auto from = conditions_of(stated(before));
    const auto to = conditions_of(stated(after));
    const float scale = pressure_scale(to);
    const auto wanted = [&](std::uint32_t role) {
        return role != simulation_fluid_role_air && role != simulation_fluid_role_picture && role != simulation_fluid_role_walls && after.made.at(role) != nil;
    };
    const auto placed = [&](std::uint32_t role) {
        Reading item{
            .blend = {
                .domain = domain_,
                .cells = {cells_[0], cells_[1], cells_[2]},
                .refinement = resolution_.refinement,
                .role = static_cast<simulation_fluid_role>(role),
                .interval = static_cast<float>(interval),
                .share = static_cast<float>(share),
                .rate = static_cast<float>(rate),
                .rebased = from.temperature - to.temperature,
                .pressure = scale > 0.0F ? pressure_scale(from) / scale : 0.0F
            }
        };
        const auto earlier = before.made.at(role);
        item.resources[simulation_blend_role_before].resource = earlier != nil ? earlier : after.made.at(role);
        item.resources[simulation_blend_role_after].resource = after.made.at(role);
        item.resources[simulation_blend_role_forward].resource = before.made.at(simulation_fluid_role_velocity);
        item.resources[simulation_blend_role_backward].resource = after.made.at(simulation_fluid_role_velocity);
        item.resources[simulation_blend_role_earlier_faces].resource = before.made.at(simulation_fluid_role_faces);
        item.resources[simulation_blend_role_later_faces].resource = after.made.at(simulation_fluid_role_faces);
        return item;
    };
    auto readings = std::views::indices(+simulation_fluid_role_measures) | std::views::filter(wanted) | std::views::transform(placed) | std::ranges::to<std::vector>();
    const auto plans = readings | std::views::transform([](Reading& item) static {
        const bool flat = item.blend.role == simulation_fluid_role_motion && item.blend.cells[2] == 1U;
        return operation_of<simulation_fluid_blend_plan>(item.blend, item.resources, roles(simulation_blend_role_result) | (flat ? roles(simulation_blend_role_picture) : 0U));
    }) | std::ranges::to<std::vector>();
    return queue.run(plans).transform([&] {
        State mixed{.scene = after.scene, .lists = after.lists, .time = after.time, .interval = after.interval, .steps = after.steps};
        mixed.made.made.resize(simulation_fluid_role_measures);
        std::ranges::for_each(readings, [&](const Reading& item) {
            mixed.made.made[item.blend.role] = item.resources[simulation_blend_role_result];
            mixed.made.made[simulation_fluid_role_picture] =
                item.blend.role == simulation_fluid_role_motion ? item.resources[simulation_blend_role_picture] : mixed.made.made[simulation_fluid_role_picture];
        });
        return mixed;
    });
}

// --- [FIELDS]

auto Fluid::field(const State& state, simulation_quantity quantity, double time) const -> std::expected<field_picture, Failure> {
    return valid({{.holds = quantity < +simulation_quantity_count, .reason = "is one simulation_quantity lists", .control = "quantity"}}).and_then([&] {
        const auto step = stated(state);
        field_picture volume{};
        const auto role = simulation_fluid_field_place(&step, quantity, &volume);
        volume.time = static_cast<float>(time);
        return pictured(state.made.at(role), volume);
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
        const auto first = before->held->time();
        const auto interval = after->held->time() - first;
        const auto share = interval > 0.0 ? (time - first) / interval : 1.0;
        return valid({{.holds = first <= time && time <= after->held->time() && std::isfinite(rate), .reason = "the frames enclose the time of the flow", .control = "shot"}})
            .and_then([&] {
                return flow.state(*before).and_then([&](const Fluid::State& earlier) {
                    return flow.state(*after).and_then([&](const Fluid::State& later) { return flow.track->solver().played(flow.world->queue(), earlier, later, interval, share, rate); });
                });
            })
            .transform([&](Fluid::State made) {
                using graphics::simulation::Frame;
                *frame = std::make_unique<simulation_frame>(
                    simulation_frame{
                        .held = std::make_shared<const Frame>(
                            Frame{.clock = flow.world->clock(), .seconds = time, .states = {{flow.track->order(), std::make_shared<const Fluid::State>(std::move(made))}}})
                    }).release();
            });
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
