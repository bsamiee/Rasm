#include "paint.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/imaging/analysis/pyramids.hpp"
#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/imaging/analysis/structure_tensor.hpp"
#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/imaging/filters/distance_transform.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::imaging {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto dried_film = 1.0e-4F;
constexpr Imaging_pyramid averages{.reduction = pyramid_reduction_mean, .reading = pyramid_reading_picture};

using data::outcomes::borrowed;
using scheduling::any_size;
using scheduling::as_role;
using scheduling::each_row;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::halved;
using scheduling::includes;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::sized;
using scheduling::unlimited;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Painting {
    Resource paint;
    Resource ground;
    float depth;
    std::uint32_t brushes;
};

struct Drawing {
    Resource deposit{};
    Resource contact{};
};

struct Scale {
    Resource paint;
    Resource passages;
    scheduling_resource content;
};

struct Studio {
    const imaging_paint_work& work;
    scheduling_resource paint;
    scheduling_resource ground;
    scheduling_resource flat;
    Resource picture;
    Resource levels;
    Resource labels;
    Resource numbers;
    Resource outlines;
    Resource form;
    Resource air;
    Resource motion;
    Resource optics;
    Resource mixtures;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planes(scheduling_format format, std::uint32_t width, std::uint32_t height, std::uint32_t count) -> scheduling_resource {
    return {.kind = scheduling_resource_kind_planes, .format = format, .extent = {width, height, count}};
}

// --- [WATER]

auto drying_time(const imaging_paint_water& water, float depth) -> float { return water.drying * depth / dried_film; }

auto scales(const Studio& studio, float depth, float seconds) -> std::uint32_t {
    constexpr auto weight = 9810.0F;
    const auto& water = studio.work.water;
    const auto time = std::min(seconds, drying_time(water, depth));
    const auto speed = weight * depth * depth / (3.0F * water.viscosity);
    const auto reach = std::max(std::sqrt(speed * depth * time), speed * std::sin(water.tilt) * time) / (2.0F * studio.work.sheet.pixel);
    const auto side = std::bit_width(std::max(std::min(studio.paint.extent[0], studio.paint.extent[1]) / 4U, 1U));
    const auto wanted = reach > 1.0F ? static_cast<std::uint32_t>(std::ceil(std::log2(reach))) + 1U : 1U;
    return reach > 0.0F ? std::min({wanted, static_cast<std::uint32_t>(side), std::uint32_t{imaging_paint_limit_scales}}) : 0U;
}

auto rimmed(Plan& plan, const Studio& studio, const Resource passages) -> Resource {
    const imaging_distance_transform edges{.threshold = 0.5F, .first = 1U << 2U, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp, .texel_size = {1.0F, 1.0F}};
    const auto sites = Nearest_sites::of(plan, edges, passages, studio.flat.extent[0], studio.flat.extent[1]);
    return plan.run(
        {.function = "imaging_paint_rim"}, studio.flat, {.resources = {passages, sites.storage}, .records = {Record{sites.transform}, Record{studio.work.water}, Record{studio.work.sheet}}});
}

auto run(Plan& plan, const Studio& studio, const Resource wet, const Resource passages, float depth, float seconds) -> Resource {
    const auto& water = studio.work.water;
    const auto pixel = studio.work.sheet.pixel;
    const auto count = scales(studio, depth, seconds);
    const auto time = drying_time(water, depth);
    const bool dries = seconds >= time;
    const auto left = dries ? std::exp2(-0.5F) : std::pow(1.0F - (seconds / time), 1.0F / static_cast<float>(count));
    std::vector<Scale> levels{{.paint = wet, .passages = rimmed(plan, studio, passages), .content = studio.paint}};
    std::ranges::for_each(std::views::indices(std::max(count, 2U) - 2U), [&](std::uint32_t) {
        const auto& finer = levels.back();
        const auto content = halved(finer.content);
        const std::array outputs{content, plane(studio.flat.format, content.extent[0], content.extent[1])};
        const auto coarse = plan.run({.function = "imaging_paint_halve"}, outputs, {.resources = {finer.paint, finer.passages}});
        levels.push_back({.paint = coarse[0], .passages = coarse[1], .content = content});
    });
    const auto refined = [&](std::uint32_t level, Resource coarse) {
        const auto& fine = levels[level];
        const auto& wider = levels[level + 1U];
        const auto cell = std::ldexp(pixel, static_cast<int>(level));
        const auto rough = plan.run({.function = "imaging_paint_refine"},
            fine.content,
            {.resources = {fine.paint, fine.passages, wider.paint, coarse, wider.passages, studio.optics}, .records = {Record{water}, Record{cell}}});
        const auto shares = plan.run({.function = "imaging_paint_weigh"}, wider.content, {.resources = {rough, coarse}});
        return plan.run({.function = "imaging_paint_balance"}, fine.content, {.resources = {rough, shares}});
    };
    const auto settled = [&](std::uint32_t scale, Resource start) {
        constexpr auto share = 1.0F / static_cast<float>(imaging_paint_limit_rounds);
        const auto& level = levels[std::max(scale, 1U) - 1U];
        const auto widest = scale > 0U ? 2U : 1U;
        const auto lasting = time * std::pow(left, static_cast<float>(count - 1U - scale)) * (1.0F - left) * share;
        return std::ranges::fold_left(std::views::indices(std::uint32_t{imaging_paint_limit_rounds}), start, [&](Resource held, std::uint32_t index) {
            const bool last = scale == 0U && index + 1U == imaging_paint_limit_rounds;
            const imaging_paint_round round{
                .cell = std::ldexp(pixel, static_cast<int>(scale + 1U - widest)),
                .seconds = lasting,
                .kept = last && dries ? 0.0F : std::pow(left, share),
                .stride = std::max(widest >> (index % 2U), 1U),
                .scale = scale
            };
            return plan.run({.function = "imaging_paint_run"}, level.content, {.resources = {held, level.passages, studio.optics, studio.air}, .records = {Record{water}, Record{round}}});
        });
    };
    return std::ranges::fold_left(std::views::indices(count) | std::views::reverse, levels.back().paint, [&](Resource held, std::uint32_t scale) {
        const bool widened = scale > 0U && scale + 1U < count;
        return settled(scale, widened ? refined(scale - 1U, held) : held);
    });
}

// --- [STEPS]

auto washed(Plan& plan, const Studio& studio, const imaging_paint_step& step, const Drawing& drawing, const Painting& held) -> Painting {
    const auto depth = held.depth + step.wash.water;
    const bool runs = scales(studio, depth, step.seconds) > 0U;
    const std::array outputs{studio.paint, runs ? studio.flat : scheduling_resource{}};
    const auto laid = plan.run({.function = "imaging_paint_lay"},
        outputs,
        {.resources = {held.paint, drawing.deposit, studio.picture, studio.mixtures, studio.optics, studio.labels, studio.numbers, studio.outlines},
            .records = {Record{step.wash}, Record{studio.work.sheet}, Record{studio.work.water}}});
    const auto left = std::max(depth - (step.seconds / studio.work.water.drying * dried_film), 0.0F);
    return {.paint = runs ? run(plan, studio, laid[0], laid[1], depth, step.seconds) : laid[0], .ground = held.ground, .depth = left, .brushes = held.brushes};
}

auto placed(Plan& plan, const Studio& studio, const imaging_paint_brush& brush, float side, const Painting& held) -> Resource {
    const auto& sheet = studio.work.sheet;
    const auto measured = [&] {
        constexpr auto cells = 4.0F;
        const auto most = std::log2(std::min(studio.flat.extent[0], studio.flat.extent[1]));
        const auto halvings = static_cast<std::uint32_t>(std::clamp(std::log2(brush.width / (cells * sheet.pixel)), 0.0F, static_cast<float>(most)));
        const auto content = plane(studio.flat.format, pyramid_level_side(studio.flat.extent[0], halvings), pyramid_level_side(studio.flat.extent[1], halvings));
        const imaging_structure structure{.deviation = std::ldexp(brush.width / sheet.pixel, -static_cast<int>(halvings)), .faint = imaging_structure_faint};
        return form(plan, {{.picture = reduced(plan, studio.picture, studio.flat, halvings, averages)}}, content, structure, studio.outlines);
    };
    const auto across = [&](std::uint32_t pixels) { return static_cast<std::uint32_t>(std::ceil(static_cast<float>(pixels) * sheet.pixel / side)) + (2U * imaging_paint_limit_margin); };
    const auto films = (studio.paint.extent[2] - 1U) / 2U;
    const auto content = planes(scheduling_format_rgba32_float, across(studio.paint.extent[0]), across(studio.paint.extent[1]), 2U + (2U * films));
    const auto role = imaging_paint_role_drawings + (2U * imaging_paint_limit_drawings) + held.brushes;
    const bool stays = held.brushes < imaging_paint_limit_brushes;
    const auto laid = [&] {
        const auto strokes = stays ? plan.kept(role, as_role(role, content)) : scheduling::Kept{.previous = Resource::none, .next = plan.scratch(content)};
        const auto directions = studio.form != Resource::none ? studio.form : measured();
        plan.update({.function = "imaging_paint_place", .grid = {content.extent[0], content.extent[1], 1U}, .cut = scheduling_axis_flags_all},
            strokes.next,
            {.resources = {studio.levels, directions, held.paint, held.ground, studio.mixtures, studio.optics, studio.outlines, studio.motion, strokes.previous},
                .records = {Record{brush}, Record{sheet}, Record{studio.work.motion}, Record{side}, Record{studio.work.interval}}},
            scheduling_access_written);
        return strokes.next;
    };
    return stays && plan.holds(role) ? plan.supplied(role, content) : laid();
}

auto brushed(Plan& plan, const Studio& studio, const imaging_paint_step& step, const Drawing& drawing, const Painting& held) -> Painting {
    const auto& brush = step.brush;
    const auto side = brush.width * std::max(0.5F * brush.spacing, std::hypot(brush.length, 1.0F) / (2.0F * static_cast<float>(imaging_paint_limit_reach)));
    const bool follows = step.drawing != 0U;
    const std::array outputs{studio.paint, studio.ground};
    const auto marked = plan.run({.function = "imaging_paint_mark"},
        outputs,
        {.resources = {held.paint, held.ground, follows ? Resource::none : placed(plan, studio, brush, side, held), drawing.deposit, drawing.contact, studio.optics, studio.labels, studio.numbers},
            .records = {Record{brush}, Record{studio.work.sheet}, Record{side}}});
    const Painting painted{.paint = marked[0], .ground = marked[1], .depth = std::max(held.depth, brush.film), .brushes = held.brushes + (follows ? 0U : 1U)};
    return step.seconds > 0.0F ? washed(plan, studio, {.seconds = step.seconds, .wash = {.ending = 1.0F}}, {}, painted) : painted;
}

auto glazed(Plan& plan, const Studio& studio, const Painting& held) -> Painting {
    const std::array outputs{studio.paint, studio.ground};
    const auto dry = plan.run({.function = "imaging_paint_glaze"}, outputs, {.resources = {held.paint, held.ground, studio.optics}});
    return {.paint = dry[0], .ground = dry[1], .depth = 0.0F, .brushes = held.brushes};
}

// --- [REFUSALS]

auto carried(const imaging_paint_work& work, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto holds = [&](std::uint32_t role) { return includes(request.held, role); };
    const auto done = [&](const imaging_paint_step& step, std::uint32_t row) {
        const bool paints = step.kind == imaging_paint_step_kind_brush;
        const auto role = imaging_paint_role_drawings + (2U * (std::clamp(step.drawing, 1U, std::uint32_t{imaging_paint_limit_drawings}) - 1U));
        const bool drawn = step.drawing == 0U || holds(role) || holds(role + 1U);
        return every(within("steps.drawing", step.drawing, paints && !holds(imaging_paint_role_picture) ? 1.0 : 0.0, drawn ? double{imaging_paint_limit_drawings} : 0.0, row),
            within("steps.seconds", step.seconds, 0.0, unlimited, row),
            within("steps.brush.width", paints ? step.brush.width : 1.0F, least_normal, greatest_finite, row),
            within("steps.brush.length", paints ? step.brush.length : 1.0F, 1.0, 16.0, row));
    };
    return every(sized(request),
        within("palette.count", work.palette.count, 1.0, imaging_paint_limit_pigments),
        within("sheet.pixel", work.sheet.pixel, least_normal, greatest_finite),
        within("water.viscosity", work.water.viscosity, least_normal, greatest_finite),
        within("water.drying", work.water.drying, least_normal, greatest_finite),
        within("motion.span", holds(imaging_paint_role_motion) ? std::abs(double{work.motion.span}) : 1.0, least_normal, greatest_finite))
        .and_then([&] { return each_row(borrowed(work.steps, work.step_count), done); });
}

// --- [PLAN]

auto planned(const imaging_paint_work& work, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_paint_role_shown};
    return carried(work, request).transform([&] {
        const auto films = (work.palette.count + 3U) / 4U;
        const auto state = planes(scheduling_format_rgba16_float, request.width, request.height, (2U * films) + 1U);
        const auto bands = planes(scheduling_format_rgba16_float, request.width, request.height, 2U);
        const auto picture = plan.supplied(imaging_paint_role_picture);
        const auto optics_in = [&](Plan& into) {
            return into.run({.function = "imaging_paint_optics"}, plane(scheduling_format_rgba32_float, imaging_paint_table_columns, imaging_paint_table_rows), {.records = {Record{work.palette}}});
        };
        const auto mixed = [&] {
            const auto table = planes(scheduling_format_rgba16_float, imaging_paint_table_side * imaging_paint_table_side, imaging_paint_table_side, films);
            return plan.prepared(imaging_paint_role_mixtures, table, [&](Plan& apart) {
                return apart.run(
                    {.function = "imaging_paint_mixtures"}, as_role(imaging_paint_role_mixtures, table), {.resources = {optics_in(apart)}, .records = {Record{work.palette}, Record{work.sheet}}});
            });
        };
        const auto optics = optics_in(plan);
        const Studio studio{
            .work = work,
            .paint = state,
            .ground = bands,
            .flat = plan.picture(scheduling_format_rgba16_float),
            .picture = picture,
            .levels = leveled(plan, picture, plan.picture(scheduling_format_rgba16_float), imaging_paint_limit_levels, averages),
            .labels = plan.supplied(imaging_paint_role_labels),
            .numbers = plan.supplied(imaging_paint_role_numbers),
            .outlines = plan.supplied(imaging_paint_role_outlines),
            .form = plan.supplied(imaging_paint_role_form),
            .air = plan.supplied(imaging_paint_role_air),
            .motion = plan.supplied(imaging_paint_role_motion),
            .optics = optics,
            .mixtures = picture == Resource::none ? Resource::none : mixed()
        };

        const auto bare = [&] {
            const std::array outputs{state, bands};
            const auto sheet = plan.run({.function = "imaging_paint_prepare"}, outputs, {.resources = {plan.supplied(imaging_paint_role_relief), optics}, .records = {Record{work.sheet}}});
            return Painting{.paint = sheet[0], .ground = sheet[1], .depth = 0.0F, .brushes = 0U};
        };
        const bool goes_on = plan.holds(imaging_paint_role_painted_before) && plan.holds(imaging_paint_role_ground_before);
        const auto before = [&] {
            return Painting{
                .paint = plan.supplied(imaging_paint_role_painted_before, any_size(state)), .ground = plan.supplied(imaging_paint_role_ground_before, bands), .depth = work.depth, .brushes = 0U
            };
        };
        const auto finished = std::ranges::fold_left(borrowed(work.steps, work.step_count), goes_on ? before() : bare(), [&](const Painting& held, const imaging_paint_step& step) {
            const auto role = imaging_paint_role_drawings + (2U * (std::max(step.drawing, 1U) - 1U));
            const auto drawing = step.drawing != 0U ? Drawing{.deposit = plan.supplied(role), .contact = plan.supplied(role + 1U)} : Drawing{};
            switch (step.kind) {
            case imaging_paint_step_kind_wash:
                return washed(plan, studio, step, drawing, held);
            case imaging_paint_step_kind_brush:
                return brushed(plan, studio, step, drawing, held);
            case imaging_paint_step_kind_glaze:
                return glazed(plan, studio, held);
            }
            return held;
        });
        const auto wanted = [&](imaging_paint_role role, scheduling_format format) { return plan.wants(role) ? as_role(role, plan.picture(format)) : scheduling_resource{}; };
        const std::array pictures{wanted(imaging_paint_role_shown, scheduling_format_any), wanted(imaging_paint_role_surface, scheduling_format_rgba32_float)};
        plan.output({.function = "imaging_paint_show"},
            pictures,
            {.resources = {plan.delivered(imaging_paint_role_painting, finished.paint), plan.delivered(imaging_paint_role_ground, finished.ground), optics, picture},
                .records = {Record{work.light}, Record{work.sheet}}});
        return std::move(plan);
    });
}

}

// --- [INTERFACE]

extern "C" auto imaging_paint_plan(const imaging_paint_work* work, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*work, *request); }, storage, size, refusal);
}

}
