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
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"
#include "lens.h"
#include "lens.hxx"

namespace graphics::imaging {

namespace {

using scheduling::around;
using scheduling::as_role;
using scheduling::every;
using scheduling::fields_of;
using scheduling::greatest_finite;
using scheduling::halved;
using scheduling::inside_whole;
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
using scheduling::whole_of;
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
    imaging_defocus defocus;
    imaging_defocus_level level;
    Blurred finest;
    Resource glass;
    std::uint32_t halvings;
    std::uint32_t levels;

    auto image(std::uint32_t at) const -> scheduling_resource { return halved(at < level.standing ? finest.image : standing_whole(plane(finest.image.format, level.whole.x, level.whole.y)), at); }

    auto stretch() const -> std::uint16_t {
        const auto coarsest = 1U << (std::min(level.standing, levels + 1U) - 1U);
        return level.whole.x % coarsest != 0U || level.whole.y % coarsest != 0U ? 1U : 0U;
    }
};

struct Side {
    std::array<Resource, imaging_defocus_level_limit> reaches{};
    std::array<Resource, imaging_defocus_level_limit> light{};
    std::array<Resource, imaging_defocus_level_limit> share{};
    Resource shapes{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PLACES]

auto focused(const imaging_defocus_shot& shot, const Plan& plan) -> Focused {
    const auto& defocus = shot.defocus;
    const bool supplied = shot.fields != nullptr || plan.holds(imaging_defocus_role_radius);
    const bool stated = supplied || plan.holds(imaging_defocus_role_depth);
    const bool even = !stated && !plan.holds(imaging_defocus_role_share);
    const bool in_front = supplied || (stated ? defocus.strength.x > 0.0F : defocus.radius < 0.0F);
    return {.stated = stated, .even = even, .in_front = in_front, .behind = !even || !in_front};
}

auto names_far(std::uint64_t roles) -> bool {
    return (roles & scheduling::role_mask(imaging_defocus_role_front, imaging_defocus_role_front_radius, imaging_defocus_role_back, imaging_defocus_role_back_radius)) != 0U;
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
    std::vector rows(defocus.border == shading_texture_wrap_periodic ? 0UZ : reads, around(enlarging));
    std::ranges::fill(rows | std::views::take(2), around(blurred));
    return rows;
}

auto reads(const imaging_defocus& defocus) -> float {
    const auto across = 2.0F * defocus.detail + 1.0F;
    return across * across;
}

// --- [SIDES]

auto gathered(Plan& plan, const Scene& scene, float side, const Blurred& level, std::uint32_t index) -> Side {
    const auto records = records_at(scene, index, side);
    const auto coarser = [&] {
        const auto next = index + 1U;
        const auto image = scene.image(next);
        auto blur = image;
        blur.format = scheduling_format_rg16_float;
        const auto [light, radius] = side < 0.0F ? std::array{imaging_defocus_role_front, imaging_defocus_role_front_radius} : std::array{imaging_defocus_role_back, imaging_defocus_role_back_radius};
        const auto reduced = [&] {
            const auto output = [&](std::uint32_t role, const scheduling_resource& content) { return next == scene.halvings ? as_role(role, content) : content; };
            const auto beside = around(scene.stretch());
            return plan.run({.function = "imaging_defocus_reduce"},
                std::array{output(light, image), output(radius, blur)},
                {.resources = {level.light, level.radius}, .records = records, .reach = {beside, beside}});
        };
        const auto halves = next == scene.level.standing ? std::vector{plan.supplied(light, image), plan.supplied(radius, blur)} : reduced();
        return gathered(plan, scene, side, {.image = image, .light = halves[0], .radius = halves[1]}, next);
    };
    auto held = index < scene.levels ? coarser() : Side{};
    const auto tiles = [](std::uint32_t side_texels) static { return (side_texels + imaging_defocus_tile - 1U) / imaging_defocus_tile; };
    auto image = plane(scheduling_format_r16_float, tiles(level.image.extent[0]), tiles(level.image.extent[1]));
    image.step = level.image.step == stands_whole ? stands_whole : 0U;
    const auto widest = plan.run({.function = "imaging_defocus_tiles", .weight = float{imaging_defocus_tile * imaging_defocus_tile}},
        image,
        {.resources = {level.light, level.radius}, .records = records, .reach = {Reach{}, Reach{}}});
    held.reaches[index] = plan.run({.function = "imaging_defocus_reach"}, image, {.resources = {widest}, .records = records, .reach = {Reach{}}});
    const auto arrived = [&] {
        const std::array own{level.light, level.radius, scene.glass, held.reaches[index], held.shapes};
        const auto shaped = scene.defocus.highlight_detail > scene.defocus.detail;
        const auto made = plan.run({.function = "imaging_defocus_gather", .weight = reads(scene.defocus)},
            std::array{level.image, level.image, shaped ? level.image : scheduling_resource{}},
            {.resources = std::views::concat(own, held.share) | std::ranges::to<std::vector>(), .records = records, .reach = landing(scene, index, own.size() + held.share.size())});
        held.light[index] = made[0];
        held.share[index] = made[1];
        held.shapes = made[2];
        return held;
    };
    return index == 0U ? held : arrived();
}

// --- [RADIUS]

auto measured_radius(Plan& plan, const imaging_defocus_shot& shot, const imaging_defocus_level& finest) -> Resource {
    const auto made = plan.picture(scheduling_format_r16_float);
    const auto depth = plan.supplied(imaging_defocus_role_depth);
    const auto radius = plan.supplied(imaging_defocus_role_radius);
    const auto share = plan.supplied(imaging_defocus_role_share, plane(scheduling_format_any, 0U, 0U));
    const auto measured = [&] {
        const auto fields = fields_of(shot.fields);
        return plan.run({.function = "imaging_defocus_radii"},
            radius == Resource::none ? as_role(imaging_defocus_role_radius, made) : made,
            {.resources = {depth, radius, share},
                .records = {Record{shot.defocus}, Record{fields}, Record{finest}},
                .constants = {fields.form(), fields.kinds()},
                .handles = fields.handles(plan, imaging_defocus_role_followed, 1U),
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
        inside_whole(shot, request),
        within("fields", fields_of(shot.fields).header.pictures, 0.0, most_pictures),
        within_limits(shot, defocus.detail, defocus.highlight_detail, defocus.limit),
        within("defocus.lens.pupil", farthest(defocus), least_normal, greatest_finite))
        .and_then([&] {
            return measured ? every(within("defocus.lens.focus.distance", focus.distance, std::nextafter(double{focus.focal_length}, greatest_finite), greatest_finite),
                                  within("defocus.lens.focus", imaging_lens_spread(focus), least_normal, greatest_finite))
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
    const auto front = focus.in_front ? gathered(plan, scene, -1.0F, scene.finest, 0U) : Side{};
    const auto back = focus.behind ? gathered(plan, scene, 1.0F, scene.finest, 0U) : Side{};
    const std::array own{light, radius, scene.glass, plan.supplied(imaging_defocus_role_behind), plan.supplied(imaging_defocus_role_grain), front.shapes, back.shapes};
    const auto resources = std::views::concat(own, front.reaches, front.light, front.share, back.reaches, back.light, back.share) | std::ranges::to<std::vector>();
    plan.output({.function = "imaging_defocus_resolve", .weight = reads(defocus)},
        as_role(imaging_defocus_role_picture, plan.picture(scheduling_format_any)),
        {.resources = resources, .records = {Record{defocus}, Record{level}}, .reach = landing(scene, 0U, resources.size())});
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
    const auto whole = whole_of(shot, request);
    shot.defocus.lens = imaging_lens_stopped(shot.defocus.lens, whole.x, whole.y);
    return Plan{request, imaging_defocus_role_picture}.wants(imaging_defocus_role_shapes) ? shaped(shot, request) : accepted(shot, request).transform([&] { return defocused(shot, request); });
}

}

// --- [INTERFACE]

SCHEDULING_PLAN(imaging_defocus, imaging_defocus_shot, shot)

}
