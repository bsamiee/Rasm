#include "poured.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>

#include "data/parameters/vectors.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

namespace graphics::effects {

namespace {

using scheduling::as_role;
using scheduling::buffer;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto step_of(const effect_poured_scene& scene, const scheduling_request& request) -> effect_poured_step {
    const packed_float2 extent{static_cast<float>(request.width), static_cast<float>(request.height)};
    const auto side = std::min(extent.x, extent.y);
    const auto length = scene.span / (side * scene.pixel);
    const auto cell = std::clamp(scene.cell / scene.pixel, 1.0F, std::max(extent.x, extent.y));
    const auto cells = [&](float width) { return static_cast<std::uint32_t>(std::ceil(width / cell)); };
    auto liquid = scene.liquid;
    liquid.gravity = packed_float2{liquid.gravity.x * length, liquid.gravity.y * length};
    liquid.pressure *= length * length;
    liquid.fastest *= length;
    return {.liquid = liquid, .spawn = scene.spawn, .cells = {cells(extent.x), cells(extent.y)}, .cell = cell / side, .interval = 0.0F, .pixel = scene.pixel, .seed = scene.seed, .extent = extent};
}

auto planned(const effect_poured_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return scheduling::every(scheduling::sized(request),
        scheduling::within_limits(scene),
        within("spawn.width", scene.spawn.z, scheduling::least_normal, scheduling::greatest_finite),
        within("spawn.height", scene.spawn.w, scheduling::least_normal, scheduling::greatest_finite))
        .transform([&] {
            Plan plan{request, effect_poured_role_outline};
            const auto step = step_of(scene, request);
            const auto particles = buffer(std::uint64_t{scene.count} * sizeof(packed_float4));
            const auto over = [&](const char* function) { return scheduling_pass{.function = function, .grid = {scene.count, 1U, 1U}, .cut = scheduling_axis_flags_x}; };
            const auto at = [&](float interval) {
                auto frame = step;
                frame.interval = interval;
                return Record{frame};
            };
            const auto gathered = [&](Resource points, float before) {
                const auto [width, height] = step.cells;
                const auto mass = plan.scratch(buffer(std::uint64_t{width} * height * 3U * sizeof(std::int32_t), true));
                plan.update(over("effect_poured_scatter"), mass, {.resources = {points}, .records = {at(before)}});
                return plan.run({.function = "effect_poured_density"}, scheduling::plane(scheduling_format_rgba32_float, width, height), {.resources = {mass}, .records = {Record{step}}});
            };
            const auto advanced = [&] {
                const auto pair = plan.kept(effect_poured_role_particles, as_role(effect_poured_role_particles, particles));
                const auto seed = [&] {
                    plan.update(over("effect_poured_seed"), pair.next, {.records = {Record{step}}}, scheduling_access_written);
                    return pair.next;
                };
                const auto move = [&] {
                    const auto walls = plan.supplied(effect_poured_role_container);
                    const auto record = at(std::min(scene.interval / static_cast<float>(scene.substeps), step.cell / step.liquid.fastest));
                    const auto after = [&](std::uint32_t index) { return index + 1U == scene.substeps ? pair.next : plan.scratch(particles); };
                    return std::ranges::fold_left(std::views::indices(scene.substeps), pair.previous, [&](Resource previous, std::uint32_t index) {
                        const auto next = after(index);
                        plan.update(over("effect_poured_move"), next, {.resources = {previous, gathered(previous, 0.0F), walls}, .records = {record}}, scheduling_access_written);
                        return next;
                    });
                };
                return pair.previous == Resource::none ? seed() : move();
            };
            const auto held = plan.supplied(effect_poured_role_particles, particles);
            const auto points = held == Resource::none ? advanced() : held;
            std::ranges::for_each(std::views::repeat(points, plan.wants(effect_poured_role_outline) ? 1 : 0), [&](Resource shown) {
                plan.output({.function = "effect_poured_outline"},
                    as_role(effect_poured_role_outline, plan.picture(scheduling_format_r16_float)),
                    {.resources = {gathered(shown, scene.before)}, .records = {Record{step}}});
            });
            return plan;
        });
}

}

// --- [INTERFACE]

extern "C" auto effect_poured_plan(const effect_poured_scene* scene, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*scene, *request); }, storage, size, refusal);
}

}
