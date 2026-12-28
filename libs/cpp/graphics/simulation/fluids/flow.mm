#include "flow.hpp"

#import <Metal/Metal.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <iterator>
#include <limits>
#include <memory>
#include <numbers>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/simulation/domain.hpp"

namespace {

using data::outcomes::borrowed;
using graphics::scheduling::Bound;
using graphics::scheduling::Cause;
using graphics::scheduling::Failure;
using graphics::scheduling::failure;
using graphics::scheduling::reported;
using graphics::scheduling::required;
using graphics::scheduling::valid;
using graphics::simulation::Fluid;
using graphics::simulation::Kept_fields;
using graphics::simulation::Moment;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto even_share = 0.01F;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto drives(const simulation_fluid_scene& scene, float frame, auto content) -> std::vector<Fluid::Drive> {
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
            source.push > 0.0F ? length(source.velocity) : 0.0F,
            length(source.force),
            given(matter.temperature - (toward ? air.temperature : 0.0F), rates.temperature),
            given(matter.smoke, rates.smoke) * spread,
            std::min(fuel, 1.0F) * simulation_fuel_lightness(scene.fuel));
    };
    const auto moved = [&](const simulation_body& body) {
        return weighed(always, length(body.velocity) + length(body.spin) * length(body.shape.extent), 0.0F, body.warming > 0.0F ? body.temperature - air.temperature : 0.0F, 0.0F);
    };
    std::vector made{Fluid::Drive{.active = always, .speed = length(fluid.wind), .uneven = 0.0F}};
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

auto Fluid::Scene::whole() const -> simulation_fluid_scene {
    auto scene = stated;
    scene.sources = {.first = sources.data(), .count = static_cast<std::uint32_t>(sources.size())};
    scene.bodies = {.first = bodies.data(), .count = static_cast<std::uint32_t>(bodies.size())};
    scene.follows = follows->stated();
    return scene;
}

auto Fluid::scene(const simulation_fluid_scene& given, double frame) const -> std::expected<Scene, Failure> {
    const auto content = [this](const simulation_shape& shape) {
        const std::array sides{2.0F * shape.extent.x, 2.0F * shape.extent.y, 2.0F * shape.extent.z};
        const auto side = [&](std::size_t axis) { return cells_[axis] > 1U ? std::fmax(sides[axis], spacing(axis)) : spacing(axis); };
        return std::numbers::pi_v<float> / 6.0F * side(0U) * side(1U) * side(2U);
    };
    return Kept_fields::of(given.follows).and_then([&](const std::shared_ptr<const Kept_fields>& follows) {
        Scene made{
            .stated = given,
            .sources = borrowed(given.sources.first, given.sources.count) | std::ranges::to<std::vector>(),
            .bodies = borrowed(given.bodies.first, given.bodies.count) | std::ranges::to<std::vector>(),
            .follows = follows,
            .drives = drives(given, static_cast<float>(frame), content),
            .needs = {.named = named(*follows), .passing = given.passing != 0U}
        };
        const auto begun = std::ranges::fold_left(made.sources, frame, [&](double held, const simulation_fluid_source& source) {
            const auto start = static_cast<double>(source.active.x) + frame;
            return std::isfinite(start) ? std::fmax(held, start) : held;
        });
        const auto whole = made.whole();
        auto step = stated(whole, 0.0, begun);
        const auto accepted = Plan::accepted(step, {});
        step.even = 1U;
        const auto direct = Plan::accepted(step, {});
        made.direct = direct.has_value();
        return (resolution_.solver == simulation_solver_transform ? direct : accepted).transform([&] { return std::move(made); });
    });
}

// --- [STATES]

auto Fluid::State::texture(simulation_fluid_role role) const -> id<MTLTexture> _Nullable {
    const auto kept = frames.resource(role);
    return static_cast<id<MTLTexture>>(kept != nil ? kept : results[role]);
}

auto Fluid::State::measured(simulation_measure measure) const -> float {
    const auto held = static_cast<id<MTLBuffer>>(results[simulation_fluid_role_measures]);
    return borrowed(static_cast<const float*>(held.contents), simulation_measures)[measure];
}

auto Fluid::stated(const simulation_fluid_scene& scene, double time, double interval) const -> simulation_fluid_step {
    return {
        .scene = &scene,
        .domain = domain_,
        .cells = {cells_[0], cells_[1], cells_[2]},
        .refinement = resolution_.refinement,
        .steps = 1U,
        .parts = 1U,
        .cycles = resolution_.cycles,
        .time = time,
        .interval = interval
    };
}

auto Fluid::divided(const Scene& scene, const State& before, const Moment& moment, simulation_fluid_step frame) const -> simulation_fluid_step {
    const auto infinite = std::numeric_limits<float>::infinity();
    const auto narrowest = std::ranges::min(std::views::indices(3UZ) | std::views::transform([&](std::size_t axis) { return cells_[axis] > 1U ? spacing(axis) : infinite; }));
    const auto speed = std::fmax(before.measured(simulation_measure_crossed), driven(scene.drives, moment, &Drive::speed) / narrowest);
    const auto uneven = std::fmax(before.measured(simulation_measure_uneven), driven(scene.drives, moment, &Drive::uneven));
    const auto crossed = speed * static_cast<float>(moment.interval);
    const auto counted = [](float wanted, std::uint32_t most) static { return static_cast<std::uint32_t>(std::fmin(std::fmax(std::ceil(wanted), 1.0F), static_cast<float>(most))); };
    frame.steps = counted(crossed / resolution_.courant, resolution_.steps);
    frame.parts = counted(crossed * static_cast<float>(resolution_.refinement) / static_cast<float>(frame.steps), simulation_most_parts);
    frame.even = resolution_.solver == simulation_solver_transform || (resolution_.solver == simulation_solver_automatic && uneven <= even_share && scene.direct) ? 1U : 0U;
    frame.air = before.fields[simulation_quantity_temperature].volume.offset;
    return frame;
}

auto Fluid::solved(Step& step, const Scene& scene, const State& before, const simulation_fluid_step& frame) const -> std::expected<State, Failure> {
    const auto wants = [](simulation_fluid_role role, bool wanted = true) static { return wanted ? std::uint64_t{1} << static_cast<unsigned>(role) : std::uint64_t{}; };
    const auto tracks = [&](simulation_quantity quantity) { return (scene.stated.tracked >> static_cast<unsigned>(quantity) & 1U) != 0U; };
    const bool moves = tracks(simulation_quantity_motion) || tracks(simulation_quantity_divergence);
    const auto wanted = wants(simulation_fluid_role_walls)
                        | wants(simulation_fluid_role_burning)
                        | wants(simulation_fluid_role_measures)
                        | wants(simulation_fluid_role_motion, moves)
                        | wants(simulation_fluid_role_picture, moves && cells_[2] == 1U)
                        | wants(simulation_fluid_role_vorticity, tracks(simulation_quantity_vorticity));
    std::array<field_picture_slot, simulation_fluid_picture_limit> slots{};
    const auto read = simulation_fluid_pictures_read(&frame, slots.data(), slots.size());
    std::array<Bound, std::size_t{simulation_fluid_role_pictures} + std::size_t{simulation_fluid_picture_limit}> resources{};
    std::ranges::transform(slots | std::views::take(read), std::next(resources.begin(), simulation_fluid_role_pictures), [](const field_picture_slot& slot) static {
        return Bound{.resource = (__bridge id<MTLTexture>)slot.texture};
    });
    Fresh fresh{step.pool};
    const auto measures = fresh.room<float>(simulation_measures, MTLResourceStorageModeShared);
    resources[simulation_fluid_role_measures].resource = measures;
    State next{.frames = before.frames};
    return fresh.lease().and_then([&](std::shared_ptr<const Lease> own) {
        next.leases.push_back(std::move(own));
        std::ranges::fill(borrowed(static_cast<float*>(measures.contents), simulation_measures), 0.0F);
        return step.run(Plan::operation(frame, resources, wanted, &next.frames)).transform([&](const std::shared_ptr<const Lease>& lease) {
            next.leases.push_back(lease);
            std::ranges::transform(resources | std::views::take(next.results.size()), next.results.begin(), &Bound::resource);
            std::ranges::for_each(std::views::enumerate(next.fields), [&](const auto& entry) {
                const auto& [index, placed] = entry;
                placed.role = simulation_fluid_field_place(&frame, static_cast<simulation_quantity>(index), &placed.volume);
            });
            return std::move(next);
        });
    });
}

auto Fluid::blank(Step& step, const Scene& scene) const -> std::expected<State, Failure> {
    const auto whole = scene.whole();
    return solved(step, scene, {}, stated(whole, step.moment.end(), 0.0));
}

auto Fluid::stepped(Step& step, const Scene& scene, const State& before) const -> std::expected<State, Failure> {
    const auto whole = scene.whole();
    return solved(step, scene, before, divided(scene, before, step.moment, stated(whole, step.moment.start(), step.moment.interval)));
}

auto Fluid::checked(const State& state) const -> std::expected<void, Failure> {
    return std::isfinite(state.measured(simulation_measure_crossed)) ? std::expected<void, Failure>{} : failure(Cause::diverged, "the flow grew without bound");
}

// --- [FIELDS]

auto Fluid::field(const State& state, simulation_quantity quantity, double time, std::uint32_t slot) const -> std::expected<field_picture, Failure> {
    const auto read = [&] {
        const auto& [role, volume] = state.fields[quantity];
        return required(state.texture(role), "the scene of this fluid does not keep that quantity", Cause::missing).transform([&](id<MTLTexture> held) {
            auto placed = volume;
            placed.picture.texture = (__bridge void*)held;
            placed.picture.slot = slot;
            placed.time = static_cast<float>(time);
            return placed;
        });
    };
    return valid({{.holds = quantity < simulation_quantities, .reason = "a quantity is one simulation_quantity lists"}}).and_then(read);
}

auto Fluid::motion(const State& state) const -> std::expected<motion_field, Failure> {
    return required(state.texture(simulation_fluid_role_picture), "a flow one cell deep that tracks simulation_quantity_motion has a picture of it", Cause::missing).transform([&](id<MTLTexture>) {
        return motion_field{.across = {1.0F / spacing(0U), 0.0F}, .down = {0.0F, -1.0F / spacing(1U)}, .span = 1.0F, .moment = 0.0F, .confident = 0U, .fit = picture_fit_stretched};
    });
}

// --- [OPENING]

Fluid::Fluid(const simulation_domain& domain, const simulation_resolution& resolution)
    : domain_{domain}, resolution_{resolution} {
    simulation_domain_cells_read(&domain, resolution.cell, cells_.data());
}

auto Fluid::spacing(std::size_t axis) const -> float { return dimensions(domain_)[axis] / static_cast<float>(cells_[axis]); }

auto Fluid::open(const simulation_domain& domain, const simulation_resolution& resolution) -> std::expected<Fluid, Failure> {
    return valid({
                     bounded(domain),
                     {.holds = resolution.cell > 0.0F && resolution.courant > 0.0F, .reason = "the cell and Courant number are above zero"},
                     {.holds = within(resolution.steps, simulation_most_steps), .reason = std::format("a frame takes 1 to {} steps", +simulation_most_steps)},
                     {.holds = resolution.solver <= simulation_solver_transform, .reason = "a resolution names a solver simulation_solver lists"},
                 })
        .transform([&] { return Fluid{domain, resolution}; });
}

}

// --- [INTERFACE]

auto simulation_fluid_create(
    simulation_world* world, const simulation_domain* domain, const simulation_resolution* resolution, const simulation_fluid_scene* scene, simulation_fluid** fluid, void** error) noexcept
    -> scheduling_status {
    return reported(error, [&] { return Fluid::open(*domain, *resolution).and_then([&](Fluid solver) { return created(*world, std::move(solver), *scene, fluid); }); });
}

auto simulation_fluid_edit(simulation_fluid* fluid, const simulation_fluid_scene* scene, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return fluid->held.edit(*scene); });
}

auto simulation_fluid_field_read(const simulation_fluid* fluid, const simulation_frame* frame, simulation_quantity quantity, field_picture* volume, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return fluid->held.read(*frame, quantity, *volume); });
}

auto simulation_fluid_motion_read(const simulation_fluid* fluid, const simulation_frame* frame, motion_field* motion, METAL_OBJECT(MTLTexture) _Nullable* picture, void** error) noexcept
    -> scheduling_status {
    return reported(error, [&] {
        return fluid->held.state(*frame).and_then([&](const Fluid::State& state) {
            return fluid->held.track->solver().motion(state).transform([&](const motion_field& held) {
                *motion = held;
                *picture = state.texture(simulation_fluid_role_picture);
            });
        });
    });
}

auto simulation_fluid_destroy(simulation_fluid* _Nullable fluid) noexcept -> void { std::default_delete<simulation_fluid>{}(fluid); }
