#include "defocus.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <vector>

#include "graphics/imaging/filters/downsampling.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "lens.h"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::every;
using scheduling::Field_chain;
using scheduling::greatest_finite;
using scheduling::halved;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr float hidden_weight = 0x1p-8F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Blurred {
    scheduling_resource image;
    Resource light;
    Resource radius;
};

struct Scene {
    const imaging_defocus& defocus;
    imaging_defocus_level level;
    Blurred finest;
    Resource glass;
};

struct Side {
    std::vector<Resource> reaches = std::vector<Resource>(imaging_defocus_level_limit);
    std::vector<Resource> light = std::vector<Resource>(imaging_defocus_level_limit);
    std::vector<Resource> share = std::vector<Resource>(imaging_defocus_level_limit);
    Resource shapes{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LEVELS]

auto farthest(const imaging_defocus& defocus) -> float {
    const auto& scale = defocus.channel_scale;
    return lens_reach(defocus.lens.pupil) * std::max({scale.x, scale.y, scale.z, scale.w});
}

auto finest_level(const imaging_defocus& defocus, float widest, bool hides, const Plan& plan, const scheduling_request& request) -> imaging_defocus_level {
    const auto height = static_cast<float>(request.height);
    const auto spread = farthest(defocus);
    const auto most = std::min(std::floor(std::log2(static_cast<float>(std::min(request.width, request.height)))), float{imaging_defocus_level_limit - 1});
    const auto last = std::clamp(std::ceil(std::log2(height * widest * spread / defocus.detail) + 1.0F / 3.0F), 0.0F, most);
    return {
        .texels = 1.0F,
        .limit = std::min(height * widest, std::exp2(last) * defocus.detail / spread),
        .spread = spread,
        .radius = height * defocus.radius,
        .side = 1.0F,
        .hidden = hides ? hidden_weight : 0.0F,
        .level = 0.0F,
        .last = last,
        .layered = plan.holds(imaging_defocus_role_behind) ? 1U : 0U
    };
}

auto records_at(const Scene& scene, const scheduling_resource& image, std::size_t level, float side) -> std::vector<Record> {
    auto held = scene.level;
    held.texels = static_cast<float>(image.extent[1]) / static_cast<float>(scene.finest.image.extent[1]);
    held.level = static_cast<float>(level);
    held.side = side;
    held.hidden = side < 0.0F ? 0.0F : held.hidden;
    return {Record{scene.defocus}, Record{held}};
}

auto reads(const imaging_defocus& defocus) -> float {
    const auto across = 2.0F * defocus.detail + 1.0F;
    return across * across;
}

// --- [SIDES]

auto reduced(Plan& plan, const Scene& scene, float side) -> std::vector<Blurred> {
    return std::ranges::fold_left(std::views::indices(static_cast<std::size_t>(scene.level.last)), std::vector{scene.finest}, [&](std::vector<Blurred> levels, std::size_t level) {
        const auto finer = levels.back();
        auto image = halved(finer.image);
        auto blur = image;
        blur.format = scheduling_format_rg16_float;
        const auto made = plan.run({.function = "imaging_defocus_reduce"}, std::array{image, blur}, {.resources = {finer.light, finer.radius}, .records = records_at(scene, finer.image, level, side)});
        levels.push_back({.image = image, .light = made[0], .radius = made[1]});
        return levels;
    });
}

auto reach_of(Plan& plan, const Scene& scene, const Blurred& level, std::size_t index, float side) -> Resource {
    const auto tiles = [](std::uint32_t texels) static { return (texels + imaging_defocus_tile - 1U) / imaging_defocus_tile; };
    const auto image = plane(scheduling_format_r16_float, tiles(level.image.extent[0]), tiles(level.image.extent[1]));
    const auto records = records_at(scene, level.image, index, side);
    const auto widest =
        plan.run({.function = "imaging_defocus_tiles", .weight = float{imaging_defocus_tile * imaging_defocus_tile}}, image, {.resources = {level.light, level.radius}, .records = records});
    return plan.run({.function = "imaging_defocus_reach"}, image, {.resources = {widest}, .records = records});
}

auto gathered(Plan& plan, const Scene& scene, float side) -> Side {
    const auto levels = reduced(plan, scene, side);
    const bool shaped = scene.defocus.highlight_detail > scene.defocus.detail;
    return std::ranges::fold_left(std::views::indices(levels.size()) | std::views::reverse, Side{}, [&](Side held, std::size_t index) {
        const auto& level = levels[index];
        held.reaches[index] = reach_of(plan, scene, level, index, side);
        const auto arrived = [&] {
            const std::array own{level.light, level.radius, scene.glass, held.reaches[index], held.shapes};
            return plan.run({.function = "imaging_defocus_gather", .weight = reads(scene.defocus)},
                std::array{level.image, level.image, shaped ? level.image : scheduling_resource{}},
                {.resources = std::views::concat(own, held.share) | std::ranges::to<std::vector>(), .records = records_at(scene, level.image, index, side)});
        };
        const auto made = index > 0U ? arrived() : std::vector{Resource::none, Resource::none, held.shapes};
        held.light[index] = made[0];
        held.share[index] = made[1];
        held.shapes = made[2];
        return held;
    });
}

// --- [OPENING]

auto prepared_opening(Plan& plan, const Lens_pupil& pupil, const Lens_glass& glass) -> Resource {
    auto content = plane(scheduling_format_rgba16_float, lens_opening_side, lens_opening_side);
    content.levels = most_levels(content);
    const auto picture = plan.supplied(imaging_defocus_role_aperture, plane(scheduling_format_any, 0U, 0U));
    const auto pass = scheduling_pass{
        .function = "imaging_lens_opening",
        .grid = {1U, 1U, 1U},
        .unit = scheduling_unit_groups,
        .group = {lens_opening_group, lens_opening_group, 1U},
    };
    const auto drawn = [&](Plan& made, Resource shape) {
        const auto finest = made.scratch(level_of(content, 0U));
        made.update(pass, finest, {.resources = {shape}, .records = {Record{pupil}, Record{glass}}}, scheduling_access_written);
        return made.delivered(imaging_defocus_role_opening, downsampled(made, finest, content, content.levels));
    };
    return picture != Resource::none ? drawn(plan, picture)
           : lens_glass_clear(glass) ? plan.supplied(imaging_defocus_role_opening, content)
                                     : plan.prepared(imaging_defocus_role_opening, content, [&](Plan& made) { return drawn(made, Resource::none); });
}

// --- [RADIUS]

auto measured_radius(Plan& plan, const imaging_defocus_shot& shot) -> Resource {
    const auto made = plan.picture(scheduling_format_r16_float);
    const auto depth = plan.supplied(imaging_defocus_role_depth);
    const auto radius = plan.supplied(imaging_defocus_role_radius);
    const auto share = plan.supplied(imaging_defocus_role_share, plane(scheduling_format_any, 0U, 0U));
    const auto chain = Field_chain::of(shot.fields);
    const auto measured = [&] {
        return plan.run({.function = "imaging_defocus_radii", .constants = &chain.form, .constant_count = 1U},
            radius == Resource::none ? as_role(imaging_defocus_role_radius, made) : made,
            {.resources = {depth, radius, share}, .records = {Record{shot.defocus}, Record{chain.bytes}}, .handles = chain.handles(plan, imaging_defocus_role_followed, 1U)});
    };
    return radius != Resource::none && share == Resource::none ? radius : measured();
}

// --- [REFUSALS]

auto accepted(const imaging_defocus_shot& shot, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr double longest = std::numeric_limits<std::uint16_t>::max();
    constexpr double most_pictures = std::numeric_limits<std::uint64_t>::digits - imaging_defocus_role_followed;
    const auto& defocus = shot.defocus;
    const auto& focus = defocus.lens.focus;
    const Plan plan{request, imaging_defocus_role_picture};
    const bool measured = plan.holds(imaging_defocus_role_depth) && !plan.holds(imaging_defocus_role_radius);
    return every(within("width", request.width, 1.0, longest),
        within("height", request.height, 1.0, longest),
        within("scene", plan.holds(imaging_defocus_role_scene) ? 1.0 : 0.0, plan.wants(imaging_defocus_role_picture) ? 1.0 : 0.0, 1.0),
        within("fields", Field_chain::of(shot.fields).pictures, 0.0, most_pictures),
        within("defocus.detail", defocus.detail, 4.0, imaging_defocus_detail_limit),
        within("defocus.highlight_detail", defocus.highlight_detail, 0.0, imaging_defocus_detail_limit),
        within("defocus.limit", defocus.limit, 0.0, 1.0),
        within("defocus.lens.pupil", farthest(defocus), least_normal, greatest_finite))
        .and_then([&] {
            return measured ? every(within("defocus.lens.focus.distance", focus.distance, std::nextafter(double{focus.focal_length}, greatest_finite), greatest_finite),
                                  within("defocus.lens.focus", lens_spread(focus), least_normal, greatest_finite))
                            : std::expected<void, scheduling_refusal>{};
        });
}

// --- [PICTURE]

auto defocused(const imaging_defocus_shot& shot, const scheduling_request& request) -> Plan {
    Plan plan{request, imaging_defocus_role_picture};
    const auto& defocus = shot.defocus;
    const bool stated = shot.fields != nullptr || plan.holds(imaging_defocus_role_radius) || plan.holds(imaging_defocus_role_depth);
    const bool even = !stated && !plan.holds(imaging_defocus_role_share);
    const bool in_front = stated ? shot.fields != nullptr || plan.holds(imaging_defocus_role_radius) || defocus.strength.x > 0.0F : defocus.radius < 0.0F;
    const auto light = plan.supplied(imaging_defocus_role_scene);
    const auto radius = even ? Resource::none : measured_radius(plan, shot);
    const Scene scene{
        .defocus = defocus,
        .level = finest_level(defocus, stated ? defocus.limit : std::min(std::abs(defocus.radius), defocus.limit), !even && in_front && !plan.holds(imaging_defocus_role_behind), plan, request),
        .finest = {.image = plan.picture(scheduling_format_rgba16_float), .light = light, .radius = radius},
        .glass = prepared_opening(plan, defocus.lens.pupil, defocus.glass)
    };
    const auto front = in_front ? gathered(plan, scene, -1.0F) : Side{};
    const auto back = even && in_front ? Side{} : gathered(plan, scene, 1.0F);
    const std::array own{light, radius, scene.glass, plan.supplied(imaging_defocus_role_behind), plan.supplied(imaging_defocus_role_grain), front.shapes, back.shapes};
    plan.update({.function = "imaging_defocus_resolve", .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all, .weight = reads(defocus)},
        plan.result(imaging_defocus_role_picture, plan.picture(scheduling_format_any)),
        {.resources = std::views::concat(own, front.reaches, front.light, front.share, back.reaches, back.light, back.share) | std::ranges::to<std::vector>(),
            .records = {Record{defocus}, Record{scene.level}}},
        scheduling_access_written);
    return plan;
}

// --- [SHAPES]

auto shaped(const imaging_defocus_shapes& shapes, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(within("columns", shapes.columns, 1.0, request.width), within("rows", shapes.rows, 1.0, request.height)).transform([&] {
        Plan plan{request, imaging_defocus_role_picture};
        plan.output({.function = "imaging_defocus_shapes"},
            as_role(imaging_defocus_role_picture, plan.picture(scheduling_format_any)),
            {.resources = {prepared_opening(plan, shapes.pupil, shapes.glass)}, .records = {Record{shapes}}});
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_defocus_plan(const imaging_defocus_shot* shot, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::accepted(*shot, *request).transform([&] { return graphics::imaging::defocused(*shot, *request); }); }, storage, size, refusal);
}

extern "C" auto imaging_defocus_shapes_plan(const imaging_defocus_shapes* shapes, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::shaped(*shapes, *request); }, storage, size, refusal);
}
