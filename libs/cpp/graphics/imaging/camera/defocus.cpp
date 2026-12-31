#include "defocus.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <utility>
#include <vector>

#include "graphics/imaging/filters/downsampling.hxx"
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
using scheduling::Field_view;
using scheduling::fields_of;
using scheduling::greatest_finite;
using scheduling::halved;
using scheduling::includes;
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

struct Scene {
    float detail{};
    float highlight_detail{};
    shading_texture_wrap border{};
    Record blur;
    imaging_defocus_level level{};
    Blurred finest{};
    Resource glass{Resource::none};
    std::uint32_t halvings{};
    std::uint32_t levels{};
    std::uint16_t stretch{};

    auto image(std::uint32_t at) const -> scheduling_resource { return halved(at < level.standing ? finest.image : standing_whole(plane(finest.image.format, level.whole.x, level.whole.y)), at); }

    auto texels_at(std::uint32_t at) const -> float { return static_cast<float>(halved(plane(scheduling_format_any, level.whole.x, level.whole.y), at).extent[1]) / static_cast<float>(level.whole.y); }

    auto records(std::uint32_t at, float side) const -> std::vector<Record> {
        auto held = level;
        held.texels = texels_at(at);
        held.level = static_cast<float>(at);
        held.side = side;
        held.hidden = side < 0.0F ? 0.0F : held.hidden;
        return {blur, Record{held}};
    }

    auto landing(std::uint32_t at, std::size_t count) const -> std::vector<Reach> {
        const auto enlarging = static_cast<std::uint16_t>(2U + stretch);
        const auto blurred = texels(std::min(level.spread * level.limit * texels_at(at), std::max(detail, highlight_detail)));
        std::vector rows(border == shading_texture_wrap_periodic ? 0UZ : count, around(enlarging));
        std::ranges::fill(rows | std::views::take(2), around(blurred));
        return rows;
    }

    auto reads() const -> float {
        const auto across = 2.0F * detail + 1.0F;
        return across * across;
    }
};

struct Side {
    std::array<Resource, imaging_defocus_level_limit> reaches{};
    std::array<Resource, imaging_defocus_level_limit> light{};
    std::array<Resource, imaging_defocus_level_limit> share{};
    Resource shapes{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RADIUS]

auto measured_radius(Plan& plan, const Field_view& fields, const Record& blur, const imaging_defocus_level& finest) -> Resource {
    const auto radius = plan.supplied(imaging_defocus_role_radius);
    const auto share = plan.supplied(imaging_defocus_role_share, plane(scheduling_format_any, 0U, 0U));
    const auto measured = [&] {
        const auto made = plan.picture(scheduling_format_r16_float);
        return plan.run({.function = "imaging_defocus_radii"},
            radius == Resource::none ? as_role(imaging_defocus_role_radius, made) : made,
            fields.reads(plan, imaging_defocus_role_followed, {.resources = {plan.supplied(imaging_defocus_role_depth), radius, share}, .records = {blur}, .reach = {Reach{}}}, finest));
    };
    return radius != Resource::none && share == Resource::none ? radius : measured();
}

// --- [SIDES]

auto gathered(Plan& plan, const Scene& scene, float side) -> Side {
    const auto [light_role, radius_role] =
        side < 0.0F ? std::array{imaging_defocus_role_front, imaging_defocus_role_front_radius} : std::array{imaging_defocus_role_back, imaging_defocus_role_back_radius};
    const auto reduce = [&](std::uint32_t next, const Blurred& finer) {
        const auto image = scene.image(next);
        auto blur = image;
        blur.format = scheduling_format_rg16_float;
        const auto reduced = [&] {
            const auto output = [&](std::uint32_t role, const scheduling_resource& content) { return next == scene.halvings ? as_role(role, content) : content; };
            const auto beside = around(scene.stretch);
            const auto made = plan.run({.function = "imaging_defocus_reduce"},
                std::array{output(light_role, image), output(radius_role, blur)},
                {.resources = {finer.light, finer.radius}, .records = scene.records(next - 1U, side), .reach = {beside, beside}});
            return Blurred{.image = image, .light = made[0], .radius = made[1]};
        };
        return next == scene.level.standing ? Blurred{.image = image, .light = plan.supplied(light_role, image), .radius = plan.supplied(radius_role, blur)} : reduced();
    };
    const auto join = [&](std::uint32_t index, const Blurred& level, Side held) {
        const auto records = scene.records(index, side);
        const auto tiles = [](std::uint32_t side_texels) static { return (side_texels + imaging_defocus_tile - 1U) / imaging_defocus_tile; };
        auto grid = plane(scheduling_format_r16_float, tiles(level.image.extent[0]), tiles(level.image.extent[1]));
        grid.step = level.image.step == stands_whole ? stands_whole : 0U;
        const auto widest = plan.run({.function = "imaging_defocus_tiles", .weight = float{imaging_defocus_tile * imaging_defocus_tile}},
            grid,
            {.resources = {level.light, level.radius}, .records = records, .reach = {Reach{}}});
        held.reaches[index] = plan.run({.function = "imaging_defocus_reach"}, grid, {.resources = {widest}, .records = records, .reach = {Reach{}}});
        const auto arrived = [&] {
            const std::array own{level.light, level.radius, scene.glass, held.reaches[index], held.shapes};
            const auto made = plan.run({.function = "imaging_defocus_gather", .weight = scene.reads()},
                std::array{level.image, level.image, scene.highlight_detail > scene.detail ? level.image : scheduling_resource{}},
                {.resources = std::views::concat(own, held.share) | std::ranges::to<std::vector>(), .records = records, .reach = scene.landing(index, own.size() + held.share.size())});
            held.light[index] = made[0];
            held.share[index] = made[1];
            held.shapes = made[2];
            return held;
        };
        return index == 0U ? held : arrived();
    };
    return spread_levels(scene.finest, scene.levels + 1U, reduce, join, Side{});
}

// --- [PICTURE]

auto defocused(const imaging_defocus_shot& shot, const scheduling_request& request, shading_kernel_origin whole) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_defocus_role_picture};
    const auto& defocus = shot.defocus;
    const auto fields = fields_of(shot.fields);
    const auto spread = imaging_defocus_spread(defocus.lens.pupil, defocus.channel_scale);
    const bool depth = plan.holds(imaging_defocus_role_depth);
    const bool radius = plan.holds(imaging_defocus_role_radius);
    const bool supplied = shot.fields != nullptr || radius;
    const bool stated = supplied || depth;
    const bool even = !stated && !plan.holds(imaging_defocus_role_share);
    const bool in_front = supplied || (depth ? defocus.strength.x > 0.0F : defocus.radius < 0.0F);
    const bool behind = !even || !in_front;
    constexpr auto far = scheduling::role_mask(imaging_defocus_role_front, imaging_defocus_role_front_radius, imaging_defocus_role_back, imaging_defocus_role_back_radius);
    const auto& focus = defocus.lens.focus;
    const bool measured = depth && !radius;
    const bool held = (request.held & far) != 0U;
    const bool given = (request.wanted & far) != 0U;
    return every(sized(request, std::numeric_limits<std::uint16_t>::max()),
        supplies(request, imaging_defocus_role_scene, "scene", plan.wants(imaging_defocus_role_picture) || given),
        within("halvings", shot.halvings, held || given ? 1.0 : 0.0, imaging_defocus_level_limit - 1),
        supplies(request, imaging_defocus_role_front, "front", held && in_front),
        supplies(request, imaging_defocus_role_front_radius, "front_radius", held && in_front),
        supplies(request, imaging_defocus_role_back, "back", held && behind),
        supplies(request, imaging_defocus_role_back_radius, "back_radius", held && behind),
        inside_whole(shot, request),
        fields.fits(imaging_defocus_role_followed),
        within_limits(shot, defocus.detail, defocus.highlight_detail, defocus.limit),
        within("defocus.lens.pupil", spread, least_normal, greatest_finite))
        .and_then([&] {
            return measured ? every(within("defocus.lens.focus.distance", focus.distance, std::nextafter(double{focus.focal_length}, greatest_finite), greatest_finite),
                                  within("defocus.lens.focus", imaging_lens_spread(focus), least_normal, greatest_finite))
                            : std::expected<void, scheduling_refusal>{};
        })
        .transform([&] {
            const auto widest = stated ? defocus.limit : std::min(std::abs(defocus.radius), defocus.limit);
            const bool layered = plan.holds(imaging_defocus_role_behind);
            const auto height = static_cast<float>(whole.y);
            const auto most = static_cast<float>(std::min(std::bit_width(std::min(whole.x, whole.y)), int{imaging_defocus_level_limit}) - 1);
            const auto last = std::clamp(std::ceil(std::log2(height * widest * spread / defocus.detail) + 1.0F / 3.0F), 0.0F, most);
            const imaging_defocus_level level{
                .texels = 1.0F,
                .limit = std::min(height * widest, std::exp2(last) * defocus.detail / spread),
                .spread = spread,
                .radius = height * defocus.radius,
                .side = 1.0F,
                .hidden = !even && in_front && !layered ? hidden_weight : 0.0F,
                .level = 0.0F,
                .last = last,
                .layered = layered ? 1U : 0U,
                .standing = held && static_cast<float>(shot.halvings) <= last ? shot.halvings : imaging_defocus_level_limit,
                .origin = shot.origin,
                .whole = whole
            };
            Record blur{defocus};
            const auto light = plan.supplied(imaging_defocus_role_scene);
            const auto radii = even ? Resource::none : measured_radius(plan, fields, blur, level);
            const auto levels = std::max(static_cast<std::uint32_t>(level.last), given ? shot.halvings : 0U);
            const auto coarsest = 1U << (std::min(level.standing, levels + 1U) - 1U);
            const Scene scene{
                .detail = defocus.detail,
                .highlight_detail = defocus.highlight_detail,
                .border = defocus.border,
                .blur = std::move(blur),
                .level = level,
                .finest = {.image = plan.picture(scheduling_format_rgba16_float), .light = light, .radius = radii},
                .glass = prepared_opening(plan, defocus.lens, imaging_defocus_role_aperture, imaging_defocus_role_opening),
                .halvings = shot.halvings,
                .levels = levels,
                .stretch = static_cast<std::uint16_t>(whole.x % coarsest != 0U || whole.y % coarsest != 0U ? 1U : 0U)
            };
            const auto front = in_front ? gathered(plan, scene, -1.0F) : Side{};
            const auto back = behind ? gathered(plan, scene, 1.0F) : Side{};
            const std::array own{light, radii, scene.glass, plan.supplied(imaging_defocus_role_behind), plan.supplied(imaging_defocus_role_grain), front.shapes, back.shapes};
            const auto resources = std::views::concat(own, front.reaches, front.light, front.share, back.reaches, back.light, back.share);
            plan.output({.function = "imaging_defocus_resolve", .weight = scene.reads()},
                as_role(imaging_defocus_role_picture, plan.picture()),
                {.resources = resources | std::ranges::to<std::vector>(), .records = scene.records(0U, 1.0F), .reach = scene.landing(0U, resources.size())});
            return std::move(plan);
        });
}

// --- [SHAPES]

auto shaped(const imaging_defocus_shot& shot, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(within("shapes.columns", shot.shapes.columns, 1.0, request.width), within("shapes.rows", shot.shapes.rows, 1.0, request.height)).transform([&] {
        Plan plan{request, imaging_defocus_role_shapes};
        plan.output({.function = "imaging_defocus_shapes"},
            as_role(imaging_defocus_role_shapes, plan.picture()),
            {.resources = {prepared_opening(plan, shot.defocus.lens, imaging_defocus_role_aperture, imaging_defocus_role_opening)}, .records = {Record{shot.defocus}, Record{shot.shapes}}});
        return plan;
    });
}

// --- [PLANS]

auto planned(imaging_defocus_shot shot, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto whole = whole_of(shot, request);
    shot.defocus.lens = imaging_lens_stopped(shot.defocus.lens, whole.x, whole.y);
    return includes(request.wanted, imaging_defocus_role_shapes) ? shaped(shot, request) : defocused(shot, request, whole);
}

}

// --- [INTERFACE]

SCHEDULING_PLAN(imaging_defocus, imaging_defocus_shot, shot)

}
