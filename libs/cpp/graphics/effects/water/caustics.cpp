#include "caustics.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <numbers>
#include <ranges>
#include <vector>

#include "graphics/effects/effect.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/textures.h"
#include "graphics/shading/vectors.h"

namespace graphics::effects {

namespace {

using scheduling::as_role;
using scheduling::every;
using scheduling::Plan;
using scheduling::Reach;
using scheduling::Record;
using scheduling::supplies;
using scheduling::within_limits;

// --- [TYPES] ---------------------------------------------------------------------------

struct Wave {
    float ratio;
    float turn;
    double rate;
    float apart;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto thrown(const effect_light_net& net, double seconds, float side) -> effect_caustics {
    constexpr std::array waves{
        Wave{.ratio = 1.0F, .turn = 0.0F, .rate = 1.0, .apart = 1.0F},
        Wave{.ratio = 1.4F, .turn = 0.43F, .rate = 1.27, .apart = 1.37F},
        Wave{.ratio = 1.96F, .turn = 0.83F, .rate = 0.74, .apart = 2.83F},
        Wave{.ratio = 2.744F, .turn = 1.48F, .rate = 1.52, .apart = 5.51F}
    };
    constexpr auto least = 0x1p-20F;
    constexpr auto golden = 0x9E3779B9U;
    const auto share = std::max(net.bending, least) * side / static_cast<float>(waves.size());
    const auto drawn = static_cast<float>(net.seed * golden) * 0x1p-32F;
    const auto crests = [&](const Wave& wave) { return std::min(2.0F * net.lines * wave.ratio / side, 1.0F); };
    const auto steepest = std::numbers::pi_v<float> * share * std::ranges::fold_left(waves | std::views::transform(crests), 0.0F, std::plus{});
    effect_caustics record{
        .across = {},
        .down = {},
        .phase = {},
        .distance = {},
        .focusing = steepest > 0.0F ? net.gain / (1.0F + net.gain) / steepest : 0.0F,
        .turbulence = net.turbulence,
        .dispersion = net.dispersion,
        .seed = net.seed
    };
    std::ranges::for_each(std::views::enumerate(waves), [&](const auto& row) {
        const auto& [place, wave] = row;
        const auto run = crests(wave);
        const auto angle = net.heading + (std::numbers::pi_v<float> * wave.turn);
        const auto turns = wave.rate * double{net.speed} * seconds / (2.0 * std::numbers::pi);
        record.across[place] = run * std::cos(angle);
        record.down[place] = run * std::sin(angle);
        record.phase[place] = static_cast<float>(2.0 * (turns - std::floor(turns))) + (drawn * wave.apart);
        record.distance[place] = run > 0.0F ? share / run : 0.0F;
    });
    return record;
}

auto planned(const effect_light_net_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(supplies(request, effect_light_net_role_scene, "scene"), within_limits(scene.net)).transform([&] {
        const auto& margin = scene.margin;
        const auto side = std::max(std::min(static_cast<float>(request.width) - margin.x - margin.z, static_cast<float>(request.height) - margin.y - margin.w), 1.0F);
        const auto reach = static_cast<std::uint16_t>(std::ceil(scene.net.bending * side) + 1.0F);
        const auto& tint = scene.net.tint;
        const effect_placement placement{
            .mix = 1.0F, .reads = 1U, .blending = {.white = 1.0F}, .margin = margin, .pixel = 1.0F, .encoding = scene.encoding, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp
        };
        const std::vector colors{simd_half4{static_cast<_Float16>(tint.x), static_cast<_Float16>(tint.y), static_cast<_Float16>(tint.z), 1.0F16}};
        Plan plan{request, effect_light_net_role_picture};
        plan.output({.function = "effect_caustics", .weight = 4.0F},
            as_role(effect_light_net_role_picture, plan.picture(scheduling_format_any)),
            {.resources = {plan.supplied(effect_light_net_role_scene), scheduling::Resource::none},
                .records = {Record{placement}, Record{thrown(scene.net, scene.seconds, side)}, Record{colors}, Record{std::vector<std::uint64_t>{}}},
                .reach = {Reach{.across = reach, .down = reach}}});
        return plan;
    });
}

}

// --- [INTERFACE]

extern "C" auto effect_light_net_plan(const effect_light_net_scene* scene, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*scene, *request); }, storage, size, refusal);
}

}
