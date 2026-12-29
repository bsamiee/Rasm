#include "differences.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <numbers>
#include <ranges>
#include <vector>

#include "data/parameters/vectors.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "pyramids.hxx"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;

struct Response {
    simd_float4 color;
    simd_float4 features;
};

struct Impression {
    Resource color;
    Resource features;
};

using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto sensitivity(float density) -> std::vector<Response> {
    constexpr auto broad = 0.04F;
    constexpr auto narrow = 0.025F;
    const auto radius = static_cast<int>(std::ceil(3.0F * std::sqrt(broad / 2.0F) * density / std::numbers::pi_v<float>));
    const auto deviation = 0.041F * density;
    const auto response = [&](int index) {
        const auto at = static_cast<float>(index);
        const auto angle = std::numbers::pi_v<float> * at / std::max(density, 0.001F);
        const auto weight = [angle](float scale) { return std::exp(-angle * angle / scale); };
        const auto x = at / std::max(deviation, 0.001F);
        const auto bell = std::abs(at) <= std::ceil(3.0F * deviation) ? std::exp(-0.5F * x * x) : 0.0F;
        const auto point = (x * x - 1.0F) * bell;
        return Response{
            .color =
                {weight(0.0047F),
                    weight(0.0053F),
                    std::sqrt(34.1F * std::sqrt(std::numbers::pi_v<float> / broad)) * weight(broad),
                    std::sqrt(13.5F * std::sqrt(std::numbers::pi_v<float> / narrow)) * weight(narrow)},
            .features = {bell, -at * bell, std::max(point, 0.0F), std::min(point, 0.0F)}
        };
    };
    const auto taps = std::views::iota(-radius, radius + 1) | std::views::transform(response) | std::ranges::to<std::vector>();
    const auto sums = std::ranges::fold_left(
        taps, Response{}, [](const Response& sum, const Response& tap) static { return Response{.color = sum.color + tap.color, .features = sum.features + simd_abs(tap.features)}; });
    const auto blue = std::hypot(sums.color.z, sums.color.w);
    const auto parts = sums.features;
    return taps | std::views::transform([&](const Response& tap) {
        const auto feature = tap.features;
        const auto point = parts.z > 0.0F ? feature.z / parts.z + feature.w / parts.w : 0.0F;
        return Response{.color = tap.color / simd_float4{sums.color.x, sums.color.y, blue, blue}, .features = {feature.x / parts.x, parts.y > 0.0F ? 2.0F * feature.y / parts.y : 0.0F, point, 0.0F}};
    }) | std::ranges::to<std::vector>();
}

auto planned(const imaging_difference& difference, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return within_limits(difference, difference.reach, difference.pixels_per_degree).transform([&] {
        Plan plan{request, imaging_difference_role_picture};
        const auto any = scheduling::any_size(plan.picture(scheduling_format_any));
        const auto selection = plan.supplied(imaging_difference_role_selection, any);
        const auto filter = difference.pixels_per_degree > 0.0F ? sensitivity(difference.pixels_per_degree) : std::vector<Response>{};
        const auto radius = static_cast<std::uint16_t>(filter.size() / 2U);
        const auto content = plan.picture(scheduling_format_rgba16_float);
        const auto seen = [&](imaging_difference_role role, const imaging_difference& settings) {
            const auto motion = role == imaging_difference_role_second ? plan.supplied(imaging_difference_role_motion, any) : scheduling::Resource::none;
            const auto aligned = plan.run({.function = "imaging_difference_seen"},
                plan.picture(scheduling_format_rgba16_float),
                {.resources = {plan.required(role, any), selection, motion}, .records = {Record{settings}}, .reached = scheduling::everywhere});
            const auto filtered = [&] {
                const auto weight = static_cast<float>(filter.size());
                const auto horizontal = plan.run({.function = "imaging_difference_across", .weight = weight},
                    std::array{content, content},
                    {.resources = {aligned}, .records = {Record{filter}, Record{std::uint32_t{radius}}}, .reached = scheduling::Reach{.across = radius}});
                const auto vertical = plan.run({.function = "imaging_difference_down", .weight = weight},
                    std::array{content, plan.picture(scheduling_format_rg16_float)},
                    {.resources = {horizontal.front(), horizontal.back(), aligned}, .records = {Record{filter}, Record{std::uint32_t{radius}}}, .reached = scheduling::Reach{.down = radius}});
                return Impression{.color = vertical.front(), .features = vertical.back()};
            };
            return radius > 0U ? filtered() : Impression{.color = aligned, .features = Resource::none};
        };
        auto moved = difference;
        moved.region = region_of(difference.region, request.width, request.height);
        auto still = moved;
        still.alignment = {.rows = {{1.0F, 0.0F}, {0.0F, 1.0F}, {0.0F, 0.0F}}};
        const auto first = seen(imaging_difference_role_first, still);
        const auto second = seen(imaging_difference_role_second, moved);
        const auto reach = 2U * difference.reach + 1U;
        plan.output({.function = "imaging_difference", .weight = static_cast<float>(2U * reach * reach)},
            as_role(imaging_difference_role_picture, plan.picture(scheduling_format_rgba16_float)),
            {.resources = {first.color, second.color, first.features, second.features}, .records = {Record{moved}}, .reached = scheduling::around(static_cast<std::uint16_t>(difference.reach))});
        return plan;
    });
}

}

extern "C" auto imaging_difference_plan(const imaging_difference* difference, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*difference, *request); }, storage, size, refusal);
}

}
