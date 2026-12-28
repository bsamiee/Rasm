#pragma once

#include <cmath>
#include <cstdint>
#include <expected>
#include <limits>
#include <optional>

#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/imaging/analysis/pyramids.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/camera.h"

namespace graphics::effects {

// --- [TYPES] ---------------------------------------------------------------------------

struct Scene_roles {
    std::uint32_t scene;
    std::uint32_t depth;
    std::uint32_t whole;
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

inline auto given_whole(scheduling::Plan& plan, std::uint32_t role) -> scheduling::Resource { return plan.supplied(role, scheduling::standing_whole(plan.picture(scheduling_format_any))); }

inline auto seen_light(scheduling::Plan& plan, scheduling::Resource picture, std::uint32_t whole, bool wide) -> scheduling::Resource {
    const auto softened = [&] {
        return imaging::leveled(plan,
            picture,
            plan.picture(scheduling_format_rgba16_float),
            std::numeric_limits<std::uint32_t>::max(),
            {.reduction = pyramid_reduction_mean, .reading = pyramid_reading_picture, .restraint = 0.0F});
    };
    return wide ? given_whole(plan, whole) : picture != scheduling::Resource::none ? softened() : scheduling::Resource::none;
}

inline auto seen_scene(scheduling::Plan& plan, const shading_camera_view& stated, const shading_camera_view& whole, const scheduling_request& request, const Scene_roles& roles, bool mirrors)
    -> Seen_scene {
    const auto view = shading_camera_part(stated, {}, request.width, request.height);
    const auto entire = whole.camera.lens.width != 0U ? whole : stated;
    const bool wide = plan.holds(roles.whole) && (!roles.whole_depth || plan.holds(*roles.whole_depth) || !plan.holds(roles.depth));
    const auto picture = plan.supplied(roles.scene);
    const auto depth = plan.supplied(roles.depth);
    return {
        .view = view,
        .whole = entire,
        .seen = wide ? entire : view,
        .picture = picture,
        .depth = depth,
        .light = mirrors ? seen_light(plan, picture, roles.whole, wide) : scheduling::Resource::none,
        .beyond = !mirrors            ? scheduling::Resource::none
                  : !wide             ? depth
                  : roles.whole_depth ? given_whole(plan, *roles.whole_depth)
                                      : scheduling::Resource::none
    };
}

inline auto placed_in(const shading_camera_lens& whole, const shading_camera_lens& tile) -> packed_float4 {
    const auto across = tile.size.x / whole.size.x;
    const auto down = tile.size.y / whole.size.y;
    return {(0.5F * (1.0F - across)) + ((tile.center.x - whole.center.x) / whole.size.x), (0.5F * (1.0F - down)) - ((tile.center.y - whole.center.y) / whole.size.y), across, down};
}

inline auto accepted(const shading_camera_view& view) -> std::expected<void, scheduling_refusal> {
    return scheduling::every(scheduling::within("view.camera.lens.width", view.camera.lens.width, 1U, scheduling::greatest_finite),
        scheduling::within("view.camera.lens.height", view.camera.lens.height, 1U, scheduling::greatest_finite));
}

inline auto wrapped(double time, double cycle) -> float { return static_cast<float>(time - (cycle * std::floor(time / cycle))); }

}
