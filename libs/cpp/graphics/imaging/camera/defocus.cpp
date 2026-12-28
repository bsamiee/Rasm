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

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"
#include "lens.h"
#include "lens.hpp"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::chain_of;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::halved;
using scheduling::includes;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::sized;
using scheduling::standing_whole;
using scheduling::stands_whole;
using scheduling::supplies;
using scheduling::texels;
using scheduling::within;
using scheduling::within_limits;

// --- [VALUES] --------------------------------------------------------------------------

constexpr float hidden_weight = 0x1p-8F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Blurred {
    scheduling_resource image;
    Resource light;
    Resource radius;
};

struct Focused {
    bool stated;
    bool even;
    bool in_front;
    bool behind;
};

struct Scene {
    const imaging_defocus& defocus;
    imaging_defocus_level level;
    Blurred finest;
    Resource glass;
    std::uint32_t halvings;
    std::uint32_t levels;

    auto image(std::uint32_t at) const -> scheduling_resource {
        return halved(at < level.standing ? finest.image : standing_whole(plane(finest.image.format, level.whole.x, level.whole.y)), at);
    }

    auto stretch() const -> std::uint16_t {
        const auto coarsest = 1U << (std::min(level.standing, levels + 1U) - 1U);
        return level.whole.x % coarsest != 0U || level.whole.y % coarsest != 0U ? 1U : 0U;
    }
};

struct Side {
    std::vector<Resource> reaches = std::vector<Resource>(imaging_defocus_level_limit);
    std::vector<Resource> light = std::vector<Resource>(imaging_defocus_level_limit);
    std::vector<Resource> share = std::vector<Resource>(imaging_defocus_level_limit);
    Resource shapes{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PLACES]

auto whole_of(const imaging_defocus_shot& shot, const scheduling_request& request) -> metal_grid_origin {
    return shot.whole.x > 0U && shot.whole.y > 0U ? shot.whole : metal_grid_origin{.x = request.width, .y = request.height};
}

auto focused(const imaging_defocus_shot& shot, const Plan& plan) -> Focused {
    const auto& defocus = shot.defocus;
    const bool stated = shot.fields != nullptr || plan.holds(imaging_defocus_role_radius) || plan.holds(imaging_defocus_role_depth);
    const bool even = !stated && !plan.holds(imaging_defocus_role_share);
    const bool in_front = stated ? shot.fields != nullptr || plan.holds(imaging_defocus_role_radius) || defocus.strength.x > 0.0F : defocus.radius < 0.0F;
    return {.stated = stated, .even = even, .in_front = in_front, .behind = !even || !in_front};
}

auto far_roles(float side) -> std::array<std::uint32_t, 2> {
    return side < 0.0F ? std::array<std::uint32_t, 2>{imaging_defocus_role_front, imaging_defocus_role_front_radius}
                       : std::array<std::uint32_t, 2>{imaging_defocus_role_back, imaging_defocus_role_back_radius};
}

auto names_far(std::uint64_t roles) -> bool {
    return std::ranges::any_of(std::views::concat(far_roles(-1.0F), far_roles(1.0F)), [roles](std::uint32_t role) { return includes(roles, role); });
}

// --- [LEVELS]

auto farthest(const imaging_defocus& defocus) -> float { return imaging_defocus_spread(defocus.lens.pupil, defocus.channel_scale); }

auto finest_level(const imaging_defocus_shot& shot, const Focused& focus, const Plan& plan, const scheduling_request& request) -> imaging_defocus_level {
    const auto& defocus = shot.defocus;
    const auto whole = whole_of(shot, request);
    const auto widest = focus.stated ? defocus.limit : std::min(std::abs(defocus.radius), defocus.limit);
    const bool hides = !focus.even && focus.in_front && !plan.holds(imaging_defocus_role_behind);
    const auto height = static_cast<float>(whole.y);
    const auto spread = farthest(defocus);
    const auto most = std::min(std::floor(std::log2(static_cast<float>(std::min(whole.x, whole.y)))), float{imaging_defocus_level_limit - 1});
    const auto last = std::clamp(std::ceil(std::log2(height * widest * spread / defocus.detail) + 1.0F / 3.0F), 0.0F, most);
    const bool stands = names_far(request.held) && static_cast<float>(shot.halvings) <= last;
    return {
        .texels = 1.0F,
        .limit = std::min(height * widest, std::exp2(last) * defocus.detail / spread),
        .spread = spread,
        .radius = height * defocus.radius,
        .side = 1.0F,
        .hidden = hides ? hidden_weight : 0.0F,
        .level = 0.0F,
        .last = last,
        .layered = plan.holds(imaging_defocus_role_behind) ? 1U : 0U,
        .standing = stands ? shot.halvings : imaging_defocus_level_limit,
        .origin = shot.origin,
        .whole = whole
    };
}

auto texels_at(const Scene& scene, std::uint32_t level) -> float {
    return static_cast<float>(halved(plane(scheduling_format_any, 1U, scene.level.whole.y), level).extent[1]) / static_cast<float>(scene.level.whole.y);
}

auto records_at(const Scene& scene, std::uint32_t level, float side) -> std::vector<Record> {
    auto held = scene.level;
    held.texels = texels_at(scene, level);
    held.level = static_cast<float>(level);
    held.side = side;
    held.hidden = side < 0.0F ? 0.0F : held.hidden;
    return {Record{scene.defocus}, Record{held}};
}

auto landing(const Scene& scene, std::uint32_t level, std::size_t reads) -> std::vector<Reach> {
    const auto& defocus = scene.defocus;
    const auto enlarging = static_cast<std::uint16_t>(2U + scene.stretch());
    const auto blurred = texels(std::min(scene.level.spread * scene.level.limit * texels_at(scene, level), std::max(defocus.detail, defocus.highlight_detail)));
    std::vector rows(defocus.border == metal_wrap_mode_code_periodic ? 0UZ : reads, Reach{.across = enlarging, .down = enlarging});
    std::ranges::fill(rows | std::views::take(2), Reach{.across = blurred, .down = blurred});
    return rows;
}

auto reads(const imaging_defocus& defocus) -> float {
    const auto across = 2.0F * defocus.detail + 1.0F;
    return across * across;
}

// --- [SIDES]

auto reduced(Plan& plan, const Scene& scene, float side) -> std::vector<Blurred> {
    const Reach beside{.across = scene.stretch(), .down = scene.stretch()};
    const auto [light, radius] = far_roles(side);
    return std::ranges::fold_left(std::views::indices(scene.levels), std::vector{scene.finest}, [&](std::vector<Blurred> levels, std::uint32_t finer) {
        const auto image = scene.image(finer + 1U);
        auto blur = image;
        blur.format = scheduling_format_rg16_float;
        const bool far = finer + 1U == scene.halvings;
        const auto made = [&] {
            return plan.run({.function = "imaging_defocus_reduce"},
                std::array{far ? as_role(light, image) : image, far ? as_role(radius, blur) : blur},
                {.resources = {levels.back().light, levels.back().radius}, .records = records_at(scene, finer, side), .reach = {beside, beside}});
        };
        const auto halves = finer + 1U == scene.level.standing ? std::vector{plan.supplied(light, image), plan.supplied(radius, blur)} : made();
        levels.push_back({.image = image, .light = halves[0], .radius = halves[1]});
        return levels;
    });
}

auto reach_of(Plan& plan, const Scene& scene, const Blurred& level, std::uint32_t index, float side) -> Resource {
    const auto tiles = [](std::uint32_t side_texels) static { return (side_texels + imaging_defocus_tile - 1U) / imaging_defocus_tile; };
    auto image = plane(scheduling_format_r16_float, tiles(level.image.extent[0]), tiles(level.image.extent[1]));
    image.step = level.image.step == stands_whole ? stands_whole : 0U;
    const auto records = records_at(scene, index, side);
    const auto widest = plan.run({.function = "imaging_defocus_tiles", .weight = float{imaging_defocus_tile * imaging_defocus_tile}},
        image,
        {.resources = {level.light, level.radius}, .records = records, .reach = {Reach{}, Reach{}}});
    return plan.run({.function = "imaging_defocus_reach"}, image, {.resources = {widest}, .records = records, .reach = {Reach{}}});
}

auto gathered(Plan& plan, const Scene& scene, float side) -> Side {
    const auto levels = reduced(plan, scene, side);
    const bool shaped = scene.defocus.highlight_detail > scene.defocus.detail;
    return std::ranges::fold_left(std::views::indices(scene.levels + 1U) | std::views::reverse, Side{}, [&](Side held, std::uint32_t index) {
        const auto& level = levels[index];
        held.reaches[index] = reach_of(plan, scene, level, index, side);
        const auto arrived = [&] {
            const std::array own{level.light, level.radius, scene.glass, held.reaches[index], held.shapes};
            const auto resources = std::views::concat(own, held.share) | std::ranges::to<std::vector>();
            return plan.run({.function = "imaging_defocus_gather", .weight = reads(scene.defocus)},
                std::array{level.image, level.image, shaped ? level.image : scheduling_resource{}},
                {.resources = resources, .records = records_at(scene, index, side), .reach = landing(scene, index, resources.size())});
        };
        const auto made = index > 0U ? arrived() : std::vector{Resource::none, Resource::none, held.shapes};
        held.light[index] = made[0];
        held.share[index] = made[1];
        held.shapes = made[2];
        return held;
    });
}

// --- [RADIUS]

auto measured_radius(Plan& plan, const imaging_defocus_shot& shot, const imaging_defocus_level& finest) -> Resource {
    const auto made = plan.picture(scheduling_format_r16_float);
    const auto depth = plan.supplied(imaging_defocus_role_depth);
    const auto radius = plan.supplied(imaging_defocus_role_radius);
    const auto share = plan.supplied(imaging_defocus_role_share, plane(scheduling_format_any, 0U, 0U));
    const auto chain = chain_of(shot.fields);
    const auto measured = [&] {
        return plan.run({.function = "imaging_defocus_radii"},
            radius == Resource::none ? as_role(imaging_defocus_role_radius, made) : made,
            {.resources = {depth, radius, share},
                .records = {Record{shot.defocus}, Record{chain.bytes}, Record{finest}},
                .constants = {chain.form},
                .handles = chain.handles(plan, imaging_defocus_role_followed, 1U),
                .reach = {Reach{}, Reach{}, Reach{}}});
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
    const auto whole = whole_of(shot, request);
    const auto sides = focused(shot, plan);
    const bool measured = plan.holds(imaging_defocus_role_depth) && !plan.holds(imaging_defocus_role_radius);
    const bool held = names_far(request.held);
    const bool given = names_far(request.wanted);
    return every(sized(request, longest),
        supplies(request, imaging_defocus_role_scene, "scene", plan.wants(imaging_defocus_role_picture) || given),
        within("halvings", shot.halvings, held || given ? 1.0 : 0.0, imaging_defocus_level_limit - 1),
        supplies(request, imaging_defocus_role_front, "front", held && sides.in_front),
        supplies(request, imaging_defocus_role_front_radius, "front_radius", held && sides.in_front),
        supplies(request, imaging_defocus_role_back, "back", held && sides.behind),
        supplies(request, imaging_defocus_role_back_radius, "back_radius", held && sides.behind),
        within("origin.x", shot.origin.x, 0.0, static_cast<double>(whole.x) - request.width),
        within("origin.y", shot.origin.y, 0.0, static_cast<double>(whole.y) - request.height),
        within("fields", chain_of(shot.fields).pictures, 0.0, most_pictures),
        within_limits(shot, defocus.detail, defocus.highlight_detail, defocus.limit),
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
    const auto focus = focused(shot, plan);
    const auto level = finest_level(shot, focus, plan, request);
    const auto light = plan.supplied(imaging_defocus_role_scene);
    const auto radius = focus.even ? Resource::none : measured_radius(plan, shot, level);
    const Scene scene{
        .defocus = defocus,
        .level = level,
        .finest = {.image = plan.picture(scheduling_format_rgba16_float), .light = light, .radius = radius},
        .glass = prepared_opening(plan, defocus.lens.pupil.iris, defocus.lens.glass, imaging_defocus_role_aperture, imaging_defocus_role_opening),
        .halvings = shot.halvings,
        .levels = std::max(static_cast<std::uint32_t>(level.last), names_far(request.wanted) ? shot.halvings : 0U)
    };
    const auto front = focus.in_front ? gathered(plan, scene, -1.0F) : Side{};
    const auto back = focus.behind ? gathered(plan, scene, 1.0F) : Side{};
    const std::array own{light, radius, scene.glass, plan.supplied(imaging_defocus_role_behind), plan.supplied(imaging_defocus_role_grain), front.shapes, back.shapes};
    const auto resources = std::views::concat(own, front.reaches, front.light, front.share, back.reaches, back.light, back.share) | std::ranges::to<std::vector>();
    plan.update({.function = "imaging_defocus_resolve", .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all, .weight = reads(defocus)},
        plan.result(imaging_defocus_role_picture, plan.picture(scheduling_format_any)),
        {.resources = resources, .records = {Record{defocus}, Record{level}}, .reach = landing(scene, 0U, resources.size())},
        scheduling_access_written);
    return plan;
}

// --- [SHAPES]

auto shaped(const imaging_defocus_shot& shot, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(within("shapes.columns", shot.shapes.columns, 1.0, request.width), within("shapes.rows", shot.shapes.rows, 1.0, request.height)).transform([&] {
        const auto& lens = shot.defocus.lens;
        Plan plan{request, imaging_defocus_role_shapes};
        plan.output({.function = "imaging_defocus_shapes"},
            as_role(imaging_defocus_role_shapes, plan.picture(scheduling_format_any)),
            {.resources = {prepared_opening(plan, lens.pupil.iris, lens.glass, imaging_defocus_role_aperture, imaging_defocus_role_opening)}, .records = {Record{shot.defocus}, Record{shot.shapes}}});
        return plan;
    });
}

auto planned(imaging_defocus_shot shot, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    shot.defocus.lens.pupil.iris = opened(shot.defocus.lens.pupil.iris);
    return Plan{request, imaging_defocus_role_picture}.wants(imaging_defocus_role_shapes) ? shaped(shot, request) : accepted(shot, request).transform([&] { return defocused(shot, request); });
}

}

// --- [INTERFACE]

extern "C" auto imaging_defocus_plan(const imaging_defocus_shot* shot, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*shot, *request); }, storage, size, refusal);
}

}
