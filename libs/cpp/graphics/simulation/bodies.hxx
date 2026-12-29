#pragma once

#include "data/parameters/parameter.h"
#include "domain.h"
#ifndef __METAL_VERSION__
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>

#include "data/outcomes/borrowed.hxx"
#include "fields.h"
#include "fields.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/lowering.h"
#endif
#ifdef __OBJC__
#import <Metal/Metal.h>
#include <objc/objc.h>

#include <algorithm>
#include <iterator>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string_view>
#include <utility>
#include <vector>

#include "domain.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/queue.h"
#include "graphics/scheduling/queue.hxx"
#include "graphics/shading/fields/pictures.h"
#include "world.hxx"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

#ifndef __METAL_VERSION__
extern "C" {
#endif

typedef struct simulation_standing {
    simulation_domain domain;
    uint32_t bodies MEANING("Bodies bound beside the record");
    float time MEANING("Time fields are read at");
    float interval MEANING("Time over which they are averaged");
} simulation_standing;

static_assert(sizeof(simulation_standing) == 60U && alignof(simulation_standing) == 4U && __builtin_offsetof(simulation_standing, bodies) == 48U);

#ifndef __METAL_VERSION__
}

#pragma clang assume_nonnull begin

namespace graphics::simulation {

struct Body_cells {
    simulation_domain domain{};
    std::array<std::uint32_t, 3> cells{};
    Field_moment moment{};
    Rows bodies{};
};

struct Walls {
    scheduling::Resource faces{};
    scheduling::Resource moving{};
    scheduling::Resource skins{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Scene>
auto bodies_at(const Scene& scene, Field_moment moment) -> std::expected<Rows, field_lowered> {
    return followed(Rows{}, scene.follows, offsetof(Scene, bodies) + 1U, data::outcomes::borrowed(scene.bodies.first, scene.bodies.count), moment);
}

auto stand(scheduling::Plan& plan, const Body_cells& standing, const Bound_pictures& pictures, const Walls& walls) -> void;

extern "C" auto faces_plan(const Body_cells* standing, const scheduling_request* request, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept -> std::size_t;

#ifdef __OBJC__

// --- [PICTURES]

inline auto named(std::span<void* const> textures, std::string_view member) -> std::vector<Named> {
    return textures | std::views::transform([member](void* texture) { return Named{.allocation = (__bridge id<MTLTexture>)texture, .member = member}; }) | std::ranges::to<std::vector>();
}

inline auto bound_after(std::size_t roles, std::span<const field_picture_slot> pictures) -> std::vector<scheduling::Bound> {
    std::vector<scheduling::Bound> resources(roles + pictures.size());
    std::ranges::transform(pictures, std::next(resources.begin(), static_cast<std::ptrdiff_t>(roles)), [](const field_picture_slot& slot) static {
        return scheduling::Bound{.resource = (__bridge id<MTLTexture>)slot.texture};
    });
    return resources;
}

inline auto refusing(const field_lowered& lowered) -> scheduling::Failure { return scheduling::refused(refusal_of("follows.fields", lowered)).error(); }

inline auto pictured(id<MTLTexture> _Nullable held, field_picture volume) -> std::expected<field_picture, scheduling::Failure> {
    return scheduling::required(held, "the scene of this solver keeps no such quantity", scheduling::Cause::missing).transform([&](id<MTLTexture> texture) {
        volume.picture.texture = (__bridge void*)texture;
        return volume;
    });
}

inline auto growth_quantities(std::uint32_t role, Quantity height, double time) {
    return std::array{
        Quantity{.role = role},
        Quantity{.role = role, .first = 1U},
        height,
        Quantity{.role = role, .unit = parameter_unit_second, .first = 2U},
        Quantity{.role = role, .unit = parameter_unit_second, .scale = -1.0F, .offset = static_cast<float>(time), .first = 2U},
        Quantity{.role = role, .unit = parameter_unit_meter, .first = 3U},
    };
}

// --- [SOLVERS]

struct Given {
    id<MTLTexture> _Nullable texture;
    std::string_view member;
    std::uint32_t role{};
    bool starts{};
};

template <auto... Lists>
struct Grid_problem {
    static auto held(auto scene, const simulation_fields& follows, Held_lists& lists) {
        scene.follows = follows;
        scene.bodies = lists.list(scene.bodies);
        ((scene.*Lists = lists.list(scene.*Lists)), ...);
        return scene;
    }

    static auto pictures(const auto&) -> std::span<const field_picture_slot> { return {}; }

    auto kept(this auto problem, const auto&) { return problem; }
};

template <typename Problem, typename Stated, auto Plan>
class Grid_solver {
    static constexpr auto surfaces = (1U << Problem::walls.size()) - 1U;

public:
    struct Scene {
        Stated stated;
        std::shared_ptr<const Held_lists> lists;
        bool moving{};
        Needs needs{};

        auto joined(const Scene& next) const -> Scene
            requires requires { Problem::keeps_raised; }
        {
            const id<MTLTexture> _Nullable before = next.stated.raised == nil ? stated.raised : nil;
            auto both = next;
            both.stated.raised = before != nil ? before : next.stated.raised;
            both.needs.named.append_range(needs.named | std::views::filter([before](const Named& row) { return before != nil && row.allocation == before; }));
            both.needs.passing = next.needs.passing || (before != nil && needs.passing);
            return both;
        }
    };

    struct State {
        Results grid{};
        Results standing{};
        [[no_unique_address]] Problem problem{};
    };

    Grid_solver(const simulation_domain& domain, float cell)
        : domain_{domain}, cell_{cell}, cells_{resolved(domain, cell)} {}

    auto domain() const -> simulation_domain { return domain_; }

    auto scene(const Stated& given, double frame) const -> std::expected<Scene, scheduling::Failure> {
        const auto lists = std::make_shared<Held_lists>();
        const auto divided = scheduling::valid({{.holds = cell_ > 0.0F, .reason = "is above zero", .control = "cell"}});
        return divided.and_then([&] { return lists->followed(given.follows); }).and_then([&](const simulation_fields& follows) {
            Scene made{.stated = Problem::held(given, follows, *lists), .lists = lists, .needs = {.named = named(lists->textures(), "follows"), .passing = given.passing != 0U}};
            made.needs.named.append_range(Problem::given(given) | std::views::filter([](const Given& row) static { return row.texture != nil; }) | std::views::transform([](const Given& row) static {
                return Named{.allocation = row.texture, .member = row.member};
            }));
            const auto stood = [&](Rows rows) {
                made.moving = rows.moving;
                const Body_cells standing{.domain = domain_, .cells = cells_, .bodies = std::move(rows)};
                return plan_size(operation_of<faces_plan>(standing, {}, surfaces));
            };
            const auto solved = [&](std::size_t) {
                const auto record = Problem{}.record(made.stated, domain_, cells_, {.time = frame, .interval = frame});
                auto resources = resources_of(made, false, record);
                return memory_of(operation_of<Plan>(record, resources));
            };
            return bodies_at(made.stated, {}).transform_error(refusing).and_then(stood).and_then(solved).transform([&](std::optional<std::int64_t> memory) {
                made.needs.memory = memory;
                return std::move(made);
            });
        });
    }

    auto blank(Step& step, const Scene& scene) const -> std::expected<State, scheduling::Failure> { return solved(step, scene, {}, 0.0); }

    auto stepped(Step& step, const Scene& scene, const State& before) const -> std::expected<State, scheduling::Failure> { return solved(step, scene, before, step.moment.interval); }

    auto field(const State& state, std::uint32_t quantity, double time) const -> std::expected<field_picture, scheduling::Failure> {
        const auto rows = state.problem.quantities(time);
        return scheduling::valid({{.holds = quantity < rows.size(), .reason = "is one its enumeration lists", .control = "quantity"}}).and_then([&] {
            const auto& row = rows[quantity];
            return pictured(row.role == Problem::walls.front() ? state.standing.at(0U) : state.grid.at(row.role), field_of(domain_, cells_, row, time));
        });
    }

private:
    static auto resources_of(const Scene& scene, bool begins, const auto& record) -> std::vector<scheduling::Bound> {
        auto resources = bound_after(Problem::walls.front() + 1U, Problem::pictures(record));
        std::ranges::for_each(Problem::given(scene.stated), [&](const Given& row) { resources[row.role].resource = begins || !row.starts ? row.texture : nil; });
        return resources;
    }

    auto stood(Step& step, const Scene& scene, const Results& before) const -> std::expected<Results, scheduling::Failure> {
        const Field_moment moment{.time = step.moment.start(), .interval = step.moment.interval};
        const auto placed = [&](Rows rows) {
            const Body_cells standing{.domain = domain_, .cells = cells_, .moment = moment, .bodies = std::move(rows)};
            auto resources = bound_after(Problem::walls.size(), pictures_in(standing.bodies));
            return step.run(operation_of<faces_plan>(standing, resources, surfaces));
        };
        const bool stays = !step.begins && !scene.moving;
        return !stays && scene.stated.bodies.count > 0U ? bodies_at(scene.stated, moment).transform_error(refusing).and_then(placed)
                                                        : std::expected<Results, scheduling::Failure>{stays ? before : Results{}};
    }

    auto solved(Step& step, const Scene& scene, const State& before, double interval) const -> std::expected<State, scheduling::Failure> {
        return stood(step, scene, before.standing).and_then([&](Results standing) {
            const auto record = before.problem.record(scene.stated, domain_, cells_, {.time = step.moment.end(), .interval = interval});
            auto resources = resources_of(scene, step.begins, record);
            std::ranges::for_each(std::views::zip(std::views::iota(0U), Problem::walls), [&](const auto& row) {
                const auto& [slot, role] = row;
                resources[role].resource = standing.at(slot);
            });
            return step.run(operation_of<Plan>(record, resources), before.grid.frames).transform([&](Results grid) {
                return State{.grid = std::move(grid), .standing = std::move(standing), .problem = before.problem.kept(scene.stated)};
            });
        });
    }

    simulation_domain domain_;
    float cell_;
    std::array<std::uint32_t, 3> cells_;
};

// --- [ENTRY_POINTS]

#define SIMULATION_GRID(name, solver, problem, scene_type, quantity_type) \
    extern "C" struct simulation_##name { \
        graphics::simulation::Handle<graphics::simulation::Grid_solver<graphics::simulation::problem, scene_type, simulation_##name##_plan>> held; \
    }; \
    auto simulation_##name##_create(simulation_world* world, const simulation_domain* domain, float cell, const scene_type* scene, simulation_##name**(solver), void** error) noexcept \
        -> scheduling_status { \
        return graphics::simulation::created(*world, *scene, solver, error, *domain, cell); \
    } \
    auto simulation_##name##_edit(simulation_##name*(solver), const scene_type* scene, void** error) noexcept -> scheduling_status { \
        return graphics::scheduling::reported(error, [&] { return (solver)->held.edit(*scene); }); \
    } \
    auto simulation_##name##_field_read(const simulation_##name*(solver), const simulation_frame* frame, quantity_type quantity, field_picture* volume, void** error) noexcept -> scheduling_status { \
        return graphics::scheduling::reported(error, [&] { return (solver)->held.read(*frame, quantity, *volume); }); \
    } \
    auto simulation_##name##_destroy(simulation_##name* _Nullable(solver)) noexcept -> void { std::default_delete<simulation_##name>{}(solver); }

#endif

}

#pragma clang assume_nonnull end

#endif
