#include "waves.h"

#include <memory>
#include <optional>
#include <utility>
#include <vector>

#include "domain.hpp"
#include "world.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

namespace graphics::simulation {

class Waves {
public:
    struct Scene {
        float speed;
        float damping;
        float absorption;
        Shapes bodies;
        id<MTLTexture> _Nullable forcing;
        id<MTLTexture> _Nullable speeds;
        id<MTLTexture> _Nullable raised;
        Needs needs;
    };

    struct State {
        scheduling::Stream frames{};
        id<MTLTexture> _Nullable surface{};
        id<MTLTexture> _Nullable openness{};
        std::shared_ptr<const Lease> enclosed{};
        std::vector<std::shared_ptr<const Lease>> leases{};
    };

    static auto open(const simulation_domain& domain, float cell) -> std::expected<Waves, scheduling::Failure>;

    auto scene(const simulation_wave_scene& stated, double frame) const -> std::expected<Scene, scheduling::Failure>;
    auto field(const State& state, simulation_wave_quantity quantity, double time, std::uint32_t slot) const -> std::expected<field_volume, scheduling::Failure>;

    auto blank(Step& step, const Scene& scene) const -> std::expected<State, scheduling::Failure> { return solved(step, scene, {}, 0.0); }

    auto stepped(Step& step, const Scene& scene, const State& before) const -> std::expected<State, scheduling::Failure> { return solved(step, scene, before, step.moment.interval); }

    auto joined(const Scene& held, const Scene& next) const -> Scene;

private:
    struct Call {
        simulation_wave_step record;
        std::array<scheduling::Bound, simulation_wave_role_openness + 1U> resources{};

        auto operation() -> scheduling::Operation;
    };

    Waves(const simulation_domain& domain, MTLSize cells)
        : domain_{domain}, cells_{cells} {}

    auto called(const Scene& scene, double interval) const -> Call;
    auto solved(Step& step, const Scene& scene, const State& before, double interval) const -> std::expected<State, scheduling::Failure>;

    simulation_domain domain_;
    MTLSize cells_;
};

}

struct simulation_waves {
    graphics::simulation::Handle<graphics::simulation::Waves> held;
};

namespace {

using graphics::scheduling::Cause;
using graphics::scheduling::Failure;
using graphics::scheduling::filled;
using graphics::scheduling::Operation;
using graphics::scheduling::refused;
using graphics::scheduling::reported;
using graphics::scheduling::required;
using graphics::scheduling::viewed;
using graphics::simulation::Shapes;
using graphics::simulation::Waves;

}

namespace graphics::simulation {

// --- [SCENE] ---------------------------------------------------------------------------

auto Waves::open(const simulation_domain& domain, float cell) -> std::expected<Waves, Failure> {
    return valid({bounded(domain), {.holds = cell > 0.0F, .reason = "a cell is above zero"}}).and_then([&] { return allocatable(resolved(domain, cell)); }).transform([&](MTLSize cells) {
        return Waves{domain, cells};
    });
}

auto Waves::scene(const simulation_wave_scene& stated, double frame) const -> std::expected<Scene, Failure> {
    return shapes(viewed(stated.bodies, stated.body_count)).and_then([&](Shapes bodies) {
        Scene made{
            .speed = stated.speed, .damping = stated.damping, .absorption = stated.absorption, .bodies = std::move(bodies), .forcing = stated.forcing, .speeds = stated.speeds, .raised = stated.raised
        };
        made.needs = {.named = made.bodies.fields, .passing = stated.passing != 0U};
        std::ranges::for_each(std::array{made.forcing, made.speeds, made.raised}, [&](id<MTLTexture> _Nullable held) { made.needs.named.append_range(filled(held)); });
        auto call = called(made, frame);
        scheduling_refusal refusal{};
        const bool planned = simulation_waves_plan(&call.record, &call.operation().request, nullptr, 0U, &refusal) > 0U;
        return planned ? std::expected<Scene, Failure>{std::move(made)} : refused(refusal);
    });
}

auto Waves::joined(const Scene& held, const Scene& next) const -> Scene {
    const bool raised_before = next.raised == nil && held.raised != nil;
    auto both = next;
    both.raised = raised_before ? held.raised : next.raised;
    both.needs.named.append_range(filled(raised_before ? held.raised : nil));
    both.needs.passing = next.needs.passing || (raised_before && held.needs.passing);
    return both;
}

// --- [STEPS] ---------------------------------------------------------------------------

auto Waves::Call::operation() -> Operation {
    const auto held = std::ranges::fold_left(std::views::enumerate(resources), std::uint64_t{}, [](std::uint64_t bits, const auto& row) static {
        const auto& [role, bound] = row;
        return bits | (bound.resource != nil ? std::uint64_t{1} << role : 0U);
    });
    return {.planner = reinterpret_cast<scheduling_planner>(simulation_waves_plan), .record = &record, .request = {.held = held}, .resources = resources};
}

auto Waves::called(const Scene& scene, double interval) const -> Call {
    Call call{
        .record = {
            .domain = domain_,
            .cells = {static_cast<std::uint32_t>(cells_.width), static_cast<std::uint32_t>(cells_.height), static_cast<std::uint32_t>(cells_.depth)},
            .speed = scene.speed,
            .damping = scene.damping,
            .absorption = scene.absorption,
            .interval = static_cast<float>(interval)
        }
    };
    call.resources[simulation_wave_role_forcing].resource = scene.forcing;
    call.resources[simulation_wave_role_speeds].resource = scene.speeds;
    return call;
}

auto Waves::solved(Step& step, const Scene& scene, const State& before, double interval) const -> std::expected<State, Failure> {
    Fresh fresh{step.pool};
    Fresh standing{step.pool};
    auto next = step.begins ? State{.frames = before.frames} : before;
    next.leases.clear();
    const bool walls = step.begins && scene.bodies.count > 0U;
    next.openness = walls ? standing.image(volume(MTLPixelFormatRGBA16Float, cells_)) : next.openness;
    return standing.lease()
        .and_then([&](const std::shared_ptr<const Lease>& lease) {
            next.enclosed = walls ? lease : next.enclosed;
            next.leases.append_range(walls ? std::optional{lease} : std::nullopt);
            return walls ? step.schedule.run(walled(domain_, scene.bodies, {.faces = next.openness})) : std::expected<void, Failure>{};
        })
        .and_then([&] {
            auto call = called(scene, interval);
            call.resources[simulation_wave_role_openness].resource = next.openness;
            call.resources[simulation_wave_role_raised].resource = step.begins ? scene.raised : nil;
            auto operation = call.operation();
            operation.stream = &next.frames;
            return step.run(std::move(operation), fresh).transform([&] { next.surface = static_cast<id<MTLTexture>>(call.resources[simulation_wave_role_surface].resource); });
        })
        .and_then([&] { return fresh.lease(); })
        .transform([&](const std::shared_ptr<const Lease>& lease) {
            next.leases.push_back(lease);
            return std::move(next);
        });
}

// --- [FIELDS] --------------------------------------------------------------------------

auto Waves::field(const State& state, simulation_wave_quantity quantity, double time, std::uint32_t slot) const -> std::expected<field_volume, Failure> {
    struct Row {
        id<MTLTexture> _Nullable texture;
        parameter_unit unit;
        std::uint32_t first;
        std::uint32_t lanes{1U};
    };

    const auto read = [&] {
        const auto motion = static_cast<id<MTLTexture>>(state.frames.resource(simulation_wave_role_state));
        const std::array<Row, simulation_wave_quantities> rows{{
            {.texture = motion, .unit = parameter_unit_meter, .first = 0U},
            {.texture = motion, .unit = parameter_unit_meter_per_second, .first = 1U},
            {.texture = state.surface, .unit = parameter_unit_one, .first = 1U, .lanes = 3U},
            {.texture = state.openness, .unit = parameter_unit_one, .first = 3U},
        }};
        const auto& [texture, unit, first, lanes] = rows[quantity];
        return required(texture, nil, "nothing stands in these waves", Cause::missing).transform([&](id<MTLTexture> held) {
            auto volume = field_of(held, domain_, slot, time);
            volume.unit = unit;
            volume.first = first;
            volume.lanes = lanes;
            return volume;
        });
    };
    return valid({{.holds = quantity < simulation_wave_quantities, .reason = "a quantity is one simulation_wave_quantity lists"}}).and_then(read);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_waves_create(simulation_world* world, const simulation_domain* domain, float cell, const simulation_wave_scene* scene, simulation_waves** waves, void** error) noexcept
    -> scheduling_status {
    return reported(error, [&] {
        return Waves::open(*domain, cell).and_then([&](Waves solver) {
            return solver.scene(*scene, world->held->clock()->frame).transform([&](Waves::Scene first) { *waves = new simulation_waves{.held = {world->held, std::move(solver), std::move(first)}}; });
        });
    });
}

auto simulation_waves_edit(simulation_waves* waves, const simulation_wave_scene* scene, void** error) noexcept -> scheduling_status {
    return reported(error, [&] {
        const auto& [world, track] = waves->held;
        return track->solver().scene(*scene, world->clock()->frame).transform([&](Waves::Scene next) { waves->held.edit(std::move(next)); });
    });
}

auto simulation_waves_field_read(const simulation_waves* waves, const simulation_frame* frame, simulation_wave_quantity quantity, field_volume* volume, void** error) noexcept -> scheduling_status {
    return reported(error, [&] {
        return waves->held.state(*frame)
            .and_then([&](const Waves::State& state) { return waves->held.track->solver().field(state, quantity, frame->held->time(), volume->volume.slot); })
            .transform([&](const field_volume& held) { *volume = held; });
    });
}

auto simulation_waves_destroy(simulation_waves* _Nullable waves) noexcept -> void { std::default_delete<simulation_waves>{}(waves); }
