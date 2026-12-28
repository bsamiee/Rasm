#include "scene.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::effects {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reads;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Sheet {
    const char* function;
    float weight;
    std::vector<Record> records;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COST]

template <typename Geometry>
auto taps(const effect_transition_scene& scene) -> std::uint32_t {
    return std::clamp<std::uint32_t>(scene.frame.taps, Geometry::least_taps, effect_transition_limit_taps);
}

template <typename Geometry>
auto weight(const effect_transition_scene& scene) -> float {
    const std::array delays{scene.timing.delay.x, scene.timing.delay.y, scene.timing.delay.z};
    const auto channels = std::ranges::max(delays) > std::ranges::min(delays) ? 3U : 1U;
    const auto fronted = scene.front_count > 0U ? static_cast<float>(effect_transition_scene::visits) / static_cast<float>(Geometry::visits) : 0.0F;
    return (1.0F + fronted) * static_cast<float>(channels * taps<Geometry>(scene)) / static_cast<float>(Geometry::least_taps);
}

auto marched(const effect_transition_camera& camera) -> float {
    const auto depths = 2U * (std::min<std::uint32_t>(camera.steps, effect_transition_limit_steps) + 1U);
    return camera.parallax.x == 0.0F && camera.parallax.y == 0.0F ? 1.0F : 1.0F + static_cast<float>(depths) / static_cast<float>(effect_transition_scene::visits);
}

// --- [SHEETS]

auto turned(const effect_transition& transition, const scheduling_request& request) -> effect_transition_prisms {
    const auto& window = transition.scene.frame.window;
    const auto whole = window.z <= 0.0F;
    auto prisms = transition.prisms;
    prisms.extent = {static_cast<float>(request.width) * (whole ? 1.0F : window.z), static_cast<float>(request.height) * (whole ? 1.0F : window.w)};
    prisms.count = effect_transition_counted(prisms.count, prisms.extent);
    return prisms;
}

auto sheet(const effect_transition& transition, const scheduling_request& request) -> std::expected<Sheet, scheduling_refusal> {
    const auto& scene = transition.scene;
    const auto stated = [&]<typename Geometry>(
                            const char* function, const Geometry& geometry) { return Sheet{.function = function, .weight = weight<Geometry>(scene), .records = {Record{scene}, Record{geometry}}}; };
    const auto refused = [&] { return within("geometry", transition.geometry, effect_transition_geometry_flat, effect_transition_geometry_morph).transform([] { return Sheet{}; }); };
    switch (transition.geometry) {
    case effect_transition_geometry_flat:
        return Sheet{.function = "effect_transition_flat", .weight = weight<effect_transition_scene>(scene) * marched(scene.camera), .records = {Record{scene}}};
    case effect_transition_geometry_prisms:
        return stated("effect_prism_picture", turned(transition, request));
    case effect_transition_geometry_panels:
        return stated("effect_transition_panels", transition.panels);
    case effect_transition_geometry_page:
        return stated("effect_transition_page", transition.page);
    case effect_transition_geometry_curtain:
        return stated("effect_transition_curtain", transition.curtain);
    case effect_transition_geometry_melt:
        return stated("effect_transition_melt", transition.melt);
    case effect_transition_geometry_genie:
        return stated("effect_transition_genie", transition.genie);
    case effect_transition_geometry_container:
        return stated("effect_transition_container", transition.container);
    case effect_transition_geometry_morph:
        return stated("effect_transition_morph", transition.morph);
    case effect_transition_geometry_shatter:
        return refused();
    }
    return refused();
}

// --- [PLAN]

auto delayed(Plan& plan, const effect_transition& transition, const scheduling_request& request, const Reads& reads) -> Resource {
    const auto& timing = transition.scene.timing;
    const auto prisms = turned(transition, request);
    const auto counted = [](float count) static { return static_cast<std::uint32_t>(std::clamp(count, 1.0F, static_cast<float>(effect_transition_limit_prisms))); };
    return timing.stagger > 0.0F && timing.progress > 0.0F && timing.progress < 1.0F
               ? plan.run({.function = "effect_prism_delays"}, plane(scheduling_format_r32_float, counted(prisms.count.x), counted(prisms.count.y)), reads)
               : Resource::none;
}

auto planned(const effect_transition& transition, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return sheet(transition, request).transform([&](const Sheet& drawn) {
        Plan plan{request, effect_transition_role_picture};
        const auto image = plan.picture(scheduling_format_any);
        const auto picture = as_role(effect_transition_role_picture, image);
        const auto states = [&scene = transition.scene](std::uint32_t role) {
            return role == effect_transition_role_motion ? scene.motion.span != 0.0F : role == effect_transition_role_returning ? scene.returning.span != 0.0F : true;
        };
        Reads reads{
            .resources = std::views::iota(std::uint32_t{effect_transition_role_first}, std::uint32_t{effect_transition_role_picture}) | std::views::transform([&](std::uint32_t role) {
                return states(role) ? plan.supplied(role, image) : Resource::none;
            }) | std::ranges::to<std::vector>(),
            .records = drawn.records
        };
        plan.output({.function = "effect_transition_arrival"},
            as_role(effect_transition_role_arrival, plan.picture(scheduling_format_rgba32_float)),
            {.resources = reads.resources, .records = {Record{transition.scene}}});
        const auto grouped = [&] {
            const auto lanes = std::uint32_t{effect_transition_limit_lanes};
            const auto block = lanes / std::bit_ceil(std::min(taps<effect_transition_prisms>(transition.scene), lanes));
            reads.resources.push_back(delayed(plan, transition, request, reads));
            return scheduling_pass{.grid = {(request.width + block - 1U) / block, request.height, 1U}, .unit = scheduling_unit_groups, .group = {lanes, 1U, 1U}, .cut = scheduling_axis_flags_all};
        };
        auto pass = transition.geometry == effect_transition_geometry_prisms ? grouped() : scheduling_pass{};
        pass.function = drawn.function;
        pass.weight = drawn.weight;
        plan.output(pass, picture, reads);
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto effect_transition_plan(const effect_transition* transition, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::effects::planned(*transition, *request); }, storage, size, refusal);
}
