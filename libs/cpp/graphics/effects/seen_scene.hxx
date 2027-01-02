#pragma once

#include <algorithm>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <numbers>
#include <optional>
#include <ranges>

#include "data/parameters/vectors.h"
#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/imaging/analysis/pyramids.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/camera.h"
#include "graphics/shading/vectors.hxx"

namespace graphics::effects {

// --- [TYPES] ---------------------------------------------------------------------------

struct Scene_roles {
    std::uint32_t scene{};
    std::uint32_t depth{};
    std::uint32_t whole{};
    std::optional<std::uint32_t> whole_depth{};
};

struct Seen_scene {
    shading_camera_view view;
    shading_camera_view whole;
    shading_camera_view seen;
    scheduling::Resource picture;
    scheduling::Resource depth;
    scheduling::Resource light;
    scheduling::Resource beyond;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto given_whole(scheduling::Plan& plan, std::uint32_t role) -> scheduling::Resource { return plan.supplied(role, scheduling::standing_whole(plan.picture())); }

inline auto seen_light(scheduling::Plan& plan, scheduling::Resource picture, const Scene_roles& roles, bool wide) -> scheduling::Resource {
    const auto softened = [&] {
        auto content = plan.picture();
        content.role = roles.scene;
        return imaging::leveled(
            plan, picture, content, std::numeric_limits<std::uint32_t>::max(), {.reduction = imaging_pyramid_reduction_mean, .reading = imaging_pyramid_reading_picture, .restraint = 0.0F});
    };
    return wide ? given_whole(plan, roles.whole) : picture != scheduling::Resource::none ? softened() : picture;
}

template <typename Frame>
auto surroundings(scheduling::Plan& plan, std::uint32_t role) -> scheduling::Handle {
    return {.record = 0U, .offset = offsetof(Frame, surroundings.radiance), .texture = given_whole(plan, role)};
}

inline auto seen_scene(scheduling::Plan& plan, const auto& scene, const scheduling_request& request, const Scene_roles& roles, bool mirrors) -> Seen_scene {
    const auto view = shading_camera_part(scene.view, {}, request.width, request.height);
    const auto& entire = scene.whole.camera.lens.width != 0U ? scene.whole : scene.view;
    const bool wide = plan.holds(roles.whole) && (!roles.whole_depth || plan.holds(*roles.whole_depth) || !plan.holds(roles.depth));
    const auto picture = plan.supplied(roles.scene);
    const auto depth = plan.supplied(roles.depth);
    return {
        .view = view,
        .whole = entire,
        .seen = wide ? entire : view,
        .picture = picture,
        .depth = depth,
        .light = mirrors ? seen_light(plan, picture, roles, wide) : scheduling::Resource::none,
        .beyond = !mirrors            ? scheduling::Resource::none
                  : !wide             ? depth
                  : roles.whole_depth ? given_whole(plan, *roles.whole_depth)
                                      : scheduling::Resource::none
    };
}

template <std::invocable<packed_float2, packed_float2> Stray>
auto strayed_reach(const shading_camera_lens& lens, const Stray& strayed) -> scheduling::Reach {
    constexpr auto places = 5U;
    constexpr auto ways = 8U;
    constexpr auto filter = 1.0F;
    const auto between = 1.0F / std::cos(std::numbers::pi_v<float> / static_cast<float>(ways));
    const auto along = [](std::uint32_t place, std::uint32_t pixels) static { return static_cast<float>(place) / static_cast<float>(places - 1U) * static_cast<float>(pixels); };
    const auto farthest = std::ranges::fold_left(std::views::indices(places * places * ways), packed_float2{}, [&](packed_float2 held, std::uint32_t index) {
        const packed_float2 pixel{along(index / ways % places, lens.width), along(index / (ways * places), lens.height)};
        const auto turn = 2.0F * std::numbers::pi_v<float> * static_cast<float>(index % ways) / static_cast<float>(ways);
        const packed_float2 found = std::invoke(strayed, pixel, packed_float2{std::cos(turn), std::sin(turn)});
        return packed_float2{std::fmax(held.x, std::abs(found.x - pixel.x)), std::fmax(held.y, std::abs(found.y - pixel.y))};
    });
    return {.across = scheduling::texels((between * farthest.x) + filter), .down = scheduling::texels((between * farthest.y) + filter)};
}

inline auto turned_reach(const shading_camera_lens& lens, float angle) -> scheduling::Reach {
    constexpr auto unbounded = std::numeric_limits<float>::infinity();
    const auto turn = std::min(double{angle}, std::numbers::pi);
    return strayed_reach(lens, [&](packed_float2 pixel, packed_float2 way) {
        const auto heading = graphics::shading::Vector3::of(shading_camera_direction(lens, pixel));
        const auto beside = heading.cross(std::abs(heading.y) < std::numbers::inv_sqrt3 ? graphics::shading::Vector3{.y = 1.0} : graphics::shading::Vector3{.x = 1.0});
        const auto aside = beside / beside.length();
        const auto turned = heading * std::cos(turn) + (aside * double{way.x} + heading.cross(aside) * double{way.y}) * std::sin(turn);
        const auto found = shading_camera_image_point(lens, turned.packed());
        return std::isfinite(heading.x) && !std::isfinite(found.x) ? packed_float2{unbounded, unbounded} : found;
    });
}

inline auto accepted(const shading_camera_view& view) -> std::expected<void, scheduling_refusal> {
    return scheduling::every(scheduling::within("view.camera.lens.width", view.camera.lens.width, 1U, scheduling::greatest_finite),
        scheduling::within("view.camera.lens.height", view.camera.lens.height, 1U, scheduling::greatest_finite));
}

inline auto wrapped(double time, double cycle) -> float { return static_cast<float>(time - (cycle * std::floor(time / cycle))); }

}
