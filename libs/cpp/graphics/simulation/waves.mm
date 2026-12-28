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
        Bodies bodies;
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
    auto field(const State& state, simulation_wave_quantity quantity, double time, std::uint32_t slot) const -> std::expected<field_picture, scheduling::Failure>;

    auto blank(Step& step, const Scene& scene) const -> std::expected<State, scheduling::Failure> { return solved(step, scene, {}, 0.0); }

    auto stepped(Step& step, const Scene& scene, const State& before) const -> std::expected<State, scheduling::Failure> { return solved(step, scene, before, step.moment.interval); }

    auto joined(const Scene& held, const Scene& next) const -> Scene;

private:
    struct Plan : Planner<simulation_wave_step, simulation_waves_plan> {};

    struct Call {
        simulation_wave_step record;
        std::array<scheduling::Bound, simulation_wave_role_openness + 1U> resources{};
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
using graphics::scheduling::reported;
using graphics::scheduling::required;
using graphics::scheduling::viewed;
using graphics::simulation::Bodies;
using graphics::simulation::Kept_fields;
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
    constexpr auto list = offsetof(simulation_wave_scene, bodies) + 1U;
    return Kept_fields::of(stated.follows)
        .and_then([&](std::shared_ptr<const Kept_fields> follows) { return Bodies::of(viewed(stated.bodies, stated.body_count), std::move(follows), list); })
        .and_then([&](Bodies bodies) {
            Scene made{
                .speed = stated.speed,
                .damping = stated.damping,
                .absorption = stated.absorption,
                .bodies = std::move(bodies),
                .forcing = stated.forcing,
                .speeds = stated.speeds,
                .raised = stated.raised
            };
            made.needs = {.named = named(*made.bodies.follows), .passing = stated.passing != 0U};
            std::ranges::for_each(std::array{made.forcing, made.speeds, made.raised}, [&](id<MTLTexture> _Nullable held) { made.needs.named.append_range(filled(held)); });
            auto call = called(made, frame);
            return Plan::accepted(call.record, Plan::operation(call.record, call.resources).request).transform([&] { return std::move(made); });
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
    Fresh standing{step.pool};
    auto next = step.begins ? State{.frames = before.frames} : before;
    next.leases.clear();
    const bool walls = (step.begins || scene.bodies.moving) && !scene.bodies.held.empty();
    next.openness = walls ? standing.image(volume(MTLPixelFormatRGBA16Float, cells_)) : next.openness;
    return standing.lease()
        .and_then([&](const std::shared_ptr<const Lease>& lease) {
            next.enclosed = walls ? lease : next.enclosed;
            next.leases.append_range(walls ? std::optional{lease} : std::nullopt);
            const auto enclosed = [&] {
                return walled(domain_, scene.bodies, {.faces = next.openness}, {.time = step.moment.start(), .interval = step.moment.interval}).and_then([&](const scheduling::Pass& pass) {
                    return step.schedule.run(pass);
                });
            };
            return walls ? enclosed() : std::expected<void, Failure>{};
        })
        .and_then([&] {
            auto call = called(scene, interval);
            call.resources[simulation_wave_role_openness].resource = next.openness;
            call.resources[simulation_wave_role_raised].resource = step.begins ? scene.raised : nil;
            return step.run(Plan::operation(call.record, call.resources, 0U, &next.frames)).transform([&](const std::shared_ptr<const Lease>& lease) {
                next.surface = static_cast<id<MTLTexture>>(call.resources[simulation_wave_role_surface].resource);
                next.leases.push_back(lease);
                return std::move(next);
            });
        });
}

// --- [FIELDS] --------------------------------------------------------------------------

auto Waves::field(const State& state, simulation_wave_quantity quantity, double time, std::uint32_t slot) const -> std::expected<field_picture, Failure> {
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
    return reported(error, [&] { return Waves::open(*domain, cell).and_then([&](Waves solver) { return created(*world, std::move(solver), *scene, waves); }); });
}

auto simulation_waves_edit(simulation_waves* waves, const simulation_wave_scene* scene, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return waves->held.edit(*scene); });
}

auto simulation_waves_field_read(const simulation_waves* waves, const simulation_frame* frame, simulation_wave_quantity quantity, field_picture* volume, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return waves->held.read(*frame, quantity, *volume); });
}

auto simulation_waves_destroy(simulation_waves* _Nullable waves) noexcept -> void { std::default_delete<simulation_waves>{}(waves); }
