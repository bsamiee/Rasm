#include "paint.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/imaging/analysis/pyramids.hpp"
#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/imaging/filters/distance_transform.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "region_mask.h"

namespace graphics::imaging {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto dried_film = 1.0e-4F;

using scheduling::as_role;
using scheduling::halved;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Painting {
    Resource paint;
    Resource ground;
    float depth;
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
    scheduling_resource passages;
    Resource picture;
    Resource levels;
    Resource regions;
    Resource form;
    Resource air;
    Resource optics;
    Resource mixtures;
};

struct Finish {
    scheduling_resource paint;
    scheduling_resource ground;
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

auto hastened(Plan& plan, const Studio& studio, const Resource passages) -> Resource {
    const imaging_distance_transform edges{.threshold = 0.5F, .first = 1U << 2U, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp, .texel_size = {.x = 1.0F, .y = 1.0F}};
    const auto sites = Nearest_sites::of(plan, edges, passages, studio.passages.extent[0], studio.passages.extent[1]);
    return plan.run(
        {.function = "imaging_paint_hasten"}, studio.passages, {.resources = {passages, sites.storage}, .records = {Record{sites.transform}, Record{studio.work.water}, Record{studio.work.sheet}}});
}

auto run(Plan& plan, const Studio& studio, const Resource wet, const Resource passages, float depth, float seconds, const scheduling_resource& finished) -> Resource {
    const auto& water = studio.work.water;
    const auto pixel = studio.work.sheet.pixel;
    const auto count = scales(studio, depth, seconds);
    const auto time = drying_time(water, depth);
    const bool dries = seconds >= time;
    const auto left = dries ? std::exp2(-0.5F) : std::pow(1.0F - (seconds / time), 1.0F / static_cast<float>(count));
    std::vector<Scale> levels{{.paint = wet, .passages = hastened(plan, studio, passages), .content = studio.paint}};
    std::ranges::for_each(std::views::indices(std::max(count, 2U) - 2U), [&](std::uint32_t) {
        const auto& finer = levels.back();
        const auto content = halved(finer.content);
        const std::array outputs{content, plane(studio.passages.format, content.extent[0], content.extent[1])};
        const auto coarse = plan.run({.function = "imaging_paint_halve"}, outputs, {.resources = {finer.paint, finer.passages}});
        levels.push_back({.paint = coarse[0], .passages = coarse[1], .content = content});
    });
    const auto refined = [&](std::uint32_t level, Resource coarse) {
        const auto& fine = levels[level];
        const auto& wider = levels[level + 1U];
        const auto cell = std::ldexp(pixel, static_cast<int>(level));
        const auto rough =
            plan.run({.function = "imaging_paint_refine"}, fine.content, {.resources = {fine.paint, fine.passages, wider.paint, coarse, wider.passages}, .records = {Record{water}, Record{cell}}});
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
            return plan.run(
                {.function = "imaging_paint_run"}, last ? finished : level.content, {.resources = {held, level.passages, studio.optics, studio.air}, .records = {Record{water}, Record{round}}});
        });
    };
    return std::ranges::fold_left(std::views::indices(count) | std::views::reverse, levels.back().paint, [&](Resource held, std::uint32_t scale) {
        const bool widened = scale > 0U && scale + 1U < count;
        return settled(scale, widened ? refined(scale - 1U, held) : held);
    });
}

// --- [STEPS]

auto washed(Plan& plan, const Studio& studio, const imaging_paint_step& step, const Resource drawing, const Painting& held, const Finish& finish) -> Painting {
    const auto depth = held.depth + step.wash.water;
    const bool runs = scales(studio, depth, step.seconds) > 0U;
    const auto kind = [&](std::uint32_t index, bool holds) {
        return scheduling_constant{.index = index, .value = studio.regions != Resource::none && holds ? 1U : 0U, .type = scheduling_constant_type_uint};
    };
    const std::array constants{kind(region_constant_numbers, studio.work.labeled == 0U), kind(region_constant_labels, studio.work.labeled != 0U)};
    const std::array outputs{runs ? studio.paint : finish.paint, runs ? studio.passages : scheduling_resource{}};
    const auto laid = plan.run({.function = "imaging_paint_lay", .constants = constants.data(), .constant_count = constants.size()},
        outputs,
        {.resources = {held.paint, drawing, studio.picture, studio.mixtures, studio.optics, studio.regions}, .records = {Record{step.wash}, Record{studio.work.sheet}}});
    const auto left = std::max(depth - (step.seconds / studio.work.water.drying * dried_film), 0.0F);
    return {.paint = runs ? run(plan, studio, laid[0], laid[1], depth, step.seconds, finish.paint) : laid[0], .ground = held.ground, .depth = left};
}

auto brushed(Plan& plan, const Studio& studio, const imaging_paint_step& step, const Resource drawing, const Resource contact, const Painting& held, const Finish& finish) -> Painting {
    const auto& brush = step.brush;
    const auto& sheet = studio.work.sheet;
    const auto pitch = brush.width * std::max(brush.spacing, std::hypot(brush.length, 1.0F) / (2.0F * static_cast<float>(imaging_paint_brush_limit_reach)));
    const auto placed = [&] {
        const auto across = [&](std::uint32_t pixels) { return static_cast<std::uint32_t>(std::ceil(static_cast<float>(pixels) * sheet.pixel / pitch)) + (2U * imaging_paint_brush_limit_margin); };
        const auto films = (studio.paint.extent[2] - 1U) / 2U;
        return plan.run({.function = "imaging_paint_place"},
            planes(scheduling_format_rgba32_float, across(studio.paint.extent[0]), across(studio.paint.extent[1]), 2U + films),
            {.resources = {studio.levels, studio.form, held.paint, held.ground, studio.mixtures, studio.optics},
                .records = {Record{brush}, Record{sheet}, Record{studio.work.palette}, Record{pitch}}});
    };
    const auto strokes = step.drawing == 0U ? placed() : Resource::none;
    const std::array outputs{finish.paint, finish.ground};
    const auto painted = plan.run(
        {.function = "imaging_paint_mark"}, outputs, {.resources = {held.paint, held.ground, strokes, drawing, contact, studio.optics}, .records = {Record{brush}, Record{sheet}, Record{pitch}}});
    return {.paint = painted[0], .ground = painted[1], .depth = std::max(held.depth, brush.film)};
}

auto glazed(Plan& plan, const Studio& studio, const Painting& held, const Finish& finish) -> Painting {
    const std::array outputs{finish.paint, finish.ground};
    const auto dry = plan.run({.function = "imaging_paint_glaze"}, outputs, {.resources = {held.paint, held.ground, studio.optics}});
    return {.paint = dry[0], .ground = dry[1], .depth = 0.0F};
}

// --- [REFUSALS]

auto carried(const imaging_paint_step& step, bool pictured) -> std::expected<void, scheduling_refusal> {
    constexpr auto least = std::numeric_limits<float>::min();
    constexpr auto unbounded = std::numeric_limits<double>::infinity();
    const bool paints = step.kind == imaging_paint_step_kind_brush;
    return within("steps.drawing", step.drawing, paints && !pictured ? 1.0 : 0.0, imaging_paint_limit_drawings)
        .and_then([&] { return within("steps.seconds", step.seconds, 0.0, unbounded); })
        .and_then([&] { return within("steps.brush.width", paints ? step.brush.width : 1.0F, least, std::numeric_limits<float>::max()); })
        .and_then([&] { return within("steps.brush.length", paints ? step.brush.length : 1.0F, 1.0, 16.0); });
}

auto carried(const imaging_paint_work& work, std::span<const imaging_paint_step> steps, bool pictured) -> std::expected<void, scheduling_refusal> {
    constexpr auto least = std::numeric_limits<float>::min();
    constexpr auto unbounded = std::numeric_limits<float>::max();
    const auto opened = within("palette.count", work.palette.count, 1.0, imaging_paint_limit_pigments)
                            .and_then([&] { return within("sheet.pixel", work.sheet.pixel, least, unbounded); })
                            .and_then([&] { return within("water.viscosity", work.water.viscosity, least, unbounded); })
                            .and_then([&] { return within("water.drying", work.water.drying, least, unbounded); });
    return std::ranges::fold_left(steps, opened, [&](const auto& held, const imaging_paint_step& step) { return held.and_then([&] { return carried(step, pictured); }); });
}

// --- [PLAN]

auto planned(const imaging_paint_work& work, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
#pragma clang unsafe_buffer_usage begin
    const std::span<const imaging_paint_step> steps{work.steps, work.step_count};
#pragma clang unsafe_buffer_usage end
    Plan plan{request, imaging_paint_role_shown};
    return carried(work, steps, plan.holds(imaging_paint_role_picture)).transform([&] {
        const auto supplied = [&](std::uint32_t role) { return plan.supplied(role, plane(scheduling_format_any, request.width, request.height)); };
        const auto films = (work.palette.count + 3U) / 4U;
        const auto state = planes(scheduling_format_rgba16_float, request.width, request.height, (2U * films) + 1U);
        const auto bands = planes(scheduling_format_rgba16_float, request.width, request.height, 2U);
        const auto picture = supplied(imaging_paint_role_picture);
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
        const bool places_strokes = std::ranges::any_of(steps, [](const imaging_paint_step& step) static { return step.kind == imaging_paint_step_kind_brush && step.drawing == 0U; });
        const auto reduced = [&] {
            const auto content = plane(scheduling_format_rgba16_float, request.width, request.height);
            return leveled(plan, picture, content, imaging_paint_limit_levels, {.reduction = pyramid_reduction_mean, .reading = pyramid_reading_picture, .restraint = 0.0F});
        };
        const Studio studio{
            .work = work,
            .paint = state,
            .ground = bands,
            .passages = plane(scheduling_format_rgba16_float, request.width, request.height),
            .picture = picture,
            .levels = places_strokes ? reduced() : Resource::none,
            .regions = supplied(imaging_paint_role_regions),
            .form = supplied(imaging_paint_role_form),
            .air = supplied(imaging_paint_role_air),
            .optics = optics,
            .mixtures = picture == Resource::none ? Resource::none : mixed()
        };

        const auto lays_ground = [](const imaging_paint_step& step) static { return step.kind != imaging_paint_step_kind_wash; };
        const auto last_ground = std::ranges::distance(steps.begin(), std::ranges::find_last_if(steps, lays_ground).begin());
        const auto finish_of = [&](std::ptrdiff_t index) {
            return Finish{
                .paint = index + 1 == std::ssize(steps) ? as_role(imaging_paint_role_painting, state) : state, .ground = index == last_ground ? as_role(imaging_paint_role_ground, bands) : bands
            };
        };
        const auto bare = [&] {
            const std::array outputs{steps.empty() ? as_role(imaging_paint_role_painting, state) : state, last_ground == std::ssize(steps) ? as_role(imaging_paint_role_ground, bands) : bands};
            const auto sheet = plan.run({.function = "imaging_paint_prepare"}, outputs, {.resources = {supplied(imaging_paint_role_relief)}, .records = {Record{work.sheet}, Record{work.palette}}});
            return Painting{.paint = sheet[0], .ground = sheet[1], .depth = 0.0F};
        };
        const bool goes_on = plan.holds(imaging_paint_role_painted_before) && plan.holds(imaging_paint_role_ground_before);
        const auto start =
            goes_on ? Painting{.paint = plan.supplied(imaging_paint_role_painted_before, state), .ground = plan.supplied(imaging_paint_role_ground_before, bands), .depth = work.depth} : bare();
        const auto finished = std::ranges::fold_left(std::views::indices(std::ssize(steps)), start, [&](const Painting& held, std::ptrdiff_t index) {
            const auto& step = steps[static_cast<std::size_t>(index)];
            const auto finish = finish_of(index);
            const auto drawn = [&](std::uint32_t place) { return step.drawing > 0U ? supplied(imaging_paint_role_drawings + (2U * (step.drawing - 1U)) + place) : Resource::none; };
            switch (step.kind) {
            case imaging_paint_step_kind_wash:
                return washed(plan, studio, step, drawn(0U), held, finish);
            case imaging_paint_step_kind_brush:
                return brushed(plan, studio, step, drawn(0U), drawn(1U), held, finish);
            case imaging_paint_step_kind_glaze:
                return glazed(plan, studio, held, finish);
            }
            return held;
        });
        const std::array pictures{
            as_role(imaging_paint_role_shown, plane(scheduling_format_any, request.width, request.height)),
            plan.wants(imaging_paint_role_surface) ? as_role(imaging_paint_role_surface, plane(scheduling_format_rgba32_float, request.width, request.height)) : scheduling_resource{}
        };
        plan.run({.function = "imaging_paint_show"},
            pictures,
            {.resources = {finished.paint, finished.ground, optics, picture},
                .records = {Record{imaging_paint_view{.light = work.light, .pixel = work.sheet.pixel, .binder = work.palette.binder, .roughness = work.palette.roughness}}}});
        return std::move(plan);
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_paint_plan(const imaging_paint_work* work, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*work, *request); }, storage, size, refusal);
}
