#pragma once

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstdint>

#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/imaging/analysis/pyramids.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/camera.h"
#include "scene.h"

namespace graphics::effects {

// --- [TYPES] ---------------------------------------------------------------------------

struct Scene_roles {
    std::uint32_t scene;
    std::uint32_t depth;
    std::uint32_t whole;
    std::uint32_t whole_depth;
};

struct Seen_scene {
    effect_scene_part part;
    scheduling::Resource picture;
    scheduling::Resource depth;
    scheduling::Resource light;
    scheduling::Resource beyond;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto scene_part(const shading_camera_view& view, const packed_float4& part, const scheduling_request& request, bool whole = false) -> effect_scene_part {
    const packed_float4 entire{0.0F, 0.0F, static_cast<float>(view.camera.lens.width), static_cast<float>(view.camera.lens.height)};
    const auto& own = part.z > 0.0F && part.w > 0.0F ? part : entire;
    return {.view = view, .corner = {own.x, own.y}, .pitch = {own.z / static_cast<float>(request.width), own.w / static_cast<float>(request.height)}, .seen = whole ? entire : own};
}

inline auto seen_scene(scheduling::Plan& plan, const shading_camera_view& view, const packed_float4& part, const scheduling_request& request, const Scene_roles& roles, bool mirrors) -> Seen_scene {
    const auto supplied = [&](std::uint32_t role) { return plan.supplied(role, scheduling::plane(scheduling_format_any, request.width, request.height)); };
    const bool whole = plan.holds(roles.whole) && (plan.holds(roles.whole_depth) || !plan.holds(roles.depth));
    const auto picture = supplied(roles.scene);
    const auto depth = supplied(roles.depth);
    const auto levels = static_cast<std::uint32_t>(std::bit_width(std::max(request.width, request.height)));
    const auto softened = [&] {
        const auto light = scheduling::plane(scheduling_format_rgba16_float, request.width, request.height);
        return imaging::leveled(plan, picture, light, levels, {.reduction = pyramid_reduction_mean, .reading = pyramid_reading_picture, .restraint = 0.0F});
    };
    return {
        .part = scene_part(view, part, request, whole),
        .picture = picture,
        .depth = depth,
        .light = !mirrors                  ? scheduling::Resource::none
                 : whole                   ? supplied(roles.whole)
                 : plan.holds(roles.scene) ? softened()
                                           : scheduling::Resource::none,
        .beyond = whole ? supplied(roles.whole_depth) : depth
    };
}

inline auto wrapped(double time, double cycle) -> float { return static_cast<float>(time - (cycle * std::floor(time / cycle))); }

}
