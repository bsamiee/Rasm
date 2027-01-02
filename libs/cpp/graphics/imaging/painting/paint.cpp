#include "paint.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstdint>
#include <expected>
#include <functional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/imaging/analysis/pyramids.hxx"
#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/imaging/analysis/structure_tensor.hxx"
#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/imaging/filters/distance_transform.hxx"
#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/imaging/motion.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/kernel.h"

namespace graphics::imaging {

namespace {

using data::outcomes::borrowed;
using scheduling::any_size;
using scheduling::as_role;
using scheduling::each_row;
using scheduling::entry_within_limits;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::halved;
using scheduling::includes;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::plane;
using scheduling::planes;
using scheduling::Record;
using scheduling::Resource;
using scheduling::sized;
using scheduling::supplies;
using scheduling::within;
using scheduling::within_limits;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto brush_cells = std::uint32_t{shading_grid_longest_side} - 2U * imaging_paint_limit_margin;
constexpr imaging_pyramid averages{.reduction = imaging_pyramid_reduction_mean, .reading = imaging_pyramid_reading_picture};

// --- [TYPES] ---------------------------------------------------------------------------

struct Painting {
    Resource paint;
    Resource ground;
    float depth;
    std::uint32_t brushes;
    std::uint32_t medium;
};

struct Drawing {
    Resource deposit{};
    Resource contact{};
};

struct Scale {
    Resource paint;
    Resource passages;
    scheduling_resource content;
    Resource flowed{paint};
};

struct Studio {
    std::reference_wrapper<const imaging_paint_work> work;
    scheduling_resource flat;
    Resource picture;
    Resource levels;
    Resource labels;
    Resource numbers;
    Resource outlines;
    Resource form;
    Resource air;
    Resource motion;
    std::vector<scheduling_constant> constants;
};

struct Medium {
    scheduling_resource paint;
    Resource optics;
    Resource mixtures;
    imaging_paint_water water;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WATER]

auto run(Plan& plan, const Studio& inputs, const Medium& medium, const Scale& first, std::uint32_t count, double time, double lasting) -> Resource {
    const auto& water = medium.water;
    const auto pixel = inputs.work.get().sheet.pixel;
    const bool dries = lasting >= time;
    const auto loss = dries ? 1.0 - std::exp2(-0.5) : -std::expm1(std::log1p(-lasting / time) / count);
    const auto left = 1.0 - loss;
    const auto gather = [&](std::uint32_t scale, const Scale& finer) {
        const auto halve = [&] {
            const auto content = halved(finer.content);
            const std::array outputs{content, plane(inputs.flat.format, content.extent[0], content.extent[1])};
            const auto coarse = plan.run({.function = "imaging_paint_halve"}, outputs, {.resources = {finer.paint, finer.passages}});
            return Scale{.paint = coarse[0], .passages = coarse[1], .content = content};
        };
        return scale == 1U ? finer : halve();
    };
    const auto refined = [&](const Scale& fine, const Scale& wider, float cell) {
        const auto rough = plan.run({.function = "imaging_paint_refine"},
            fine.content,
            {.resources = {fine.paint, fine.passages, wider.paint, wider.flowed, wider.passages, medium.optics}, .records = {Record{water}, Record{cell}}});
        const auto shares = plan.run({.function = "imaging_paint_weigh"}, wider.content, {.resources = {rough, wider.flowed}});
        return plan.run({.function = "imaging_paint_balance"}, fine.content, {.resources = {rough, shares}});
    };
    constexpr auto share = 1.0 / static_cast<double>(imaging_paint_limit_rounds);
    const auto kept = static_cast<float>(std::pow(left, share));
    const auto join = [&](std::uint32_t scale, Scale level, const Scale& wider) {
        const auto cell = std::ldexp(pixel, static_cast<int>(std::max(scale, 1U) - 1U));
        const auto start = scale + 1U == count ? level.paint : scale == 0U ? wider.flowed : refined(level, wider, cell);
        const auto seconds = time * std::pow(left, static_cast<double>(count - 1U - scale)) * loss * share;
        level.flowed = std::ranges::fold_left(std::views::indices(std::uint32_t{imaging_paint_limit_rounds}), start, [&](Resource held, std::uint32_t turn) {
            const bool last = scale == 0U && turn + 1U == imaging_paint_limit_rounds;
            const imaging_paint_round round{
                .cell = cell, .seconds = static_cast<float>(std::min(seconds, greatest_finite)), .kept = last && dries ? 0.0F : kept, .stride = scale > 0U && turn % 2U == 0U ? 2U : 1U, .scale = scale
            };
            return plan.run({.function = "imaging_paint_run"}, level.content, {.resources = {held, level.passages, medium.optics, inputs.air}, .records = {Record{water}, Record{round}}});
        });
        return level;
    };
    return spread_levels(first, count, gather, join, Scale{}).flowed;
}

// --- [STEPS]

auto washed(Plan& plan, const Studio& inputs, Medium medium, const imaging_paint_wash& wash, float seconds, Resource deposit, Painting held) -> Painting {
    constexpr auto apart = 0x9E3779B9U;
    const auto& sheet = inputs.work.get().sheet;
    auto& water = medium.water;
    water.seed += apart * wash.seed;
    water.rim *= sheet.sizing;
    const auto depth = held.depth + wash.water;
    const auto time = double{water.drying} * double{depth} / double{imaging_paint_drying_depth};
    const auto lasting = std::min(double{seconds}, time);
    const auto speed = double{imaging_paint_water_weight} * double{depth} * double{depth} / (3.0 * double{water.viscosity});
    const auto reach = std::max(std::sqrt(speed * double{depth} * lasting), speed * std::sin(double{water.tilt}) * lasting) / (2.0 * double{sheet.pixel});
    const auto& [width, height, _] = inputs.flat.extent;
    const auto side = std::bit_width(std::max(std::min(width, height) / 4U, 1U));
    const auto limit = std::min(static_cast<std::uint32_t>(side), std::uint32_t{imaging_paint_limit_scales});
    const bool runs = reach > 0.0;
    const bool matches = deposit == Resource::none && (wash.water > 0.0F || wash.strength > 0.0F || wash.stirring > 0.0F || wash.blotting > 0.0F);
    const std::array outputs{medium.paint, runs ? inputs.flat : scheduling_resource{}};
    const auto laid = plan.run({.function = "imaging_paint_lay"},
        outputs,
        {.resources = {held.paint, deposit, matches ? inputs.picture : Resource::none, matches ? medium.mixtures : Resource::none, medium.optics, inputs.labels, inputs.numbers, inputs.outlines},
            .records = {Record{wash}, Record{sheet}, Record{water}}});
    const auto running = [&](float pull, float hanging) {
        constexpr auto most = float{imaging_paint_limit_lane_steps};
        constexpr auto rows_across = 24.0F;
        const auto pixel = sheet.pixel;
        const auto span_x = pixel * static_cast<float>(width);
        const auto span_y = pixel * static_cast<float>(height);
        const auto along = std::cos(water.fall);
        const auto down = std::sin(water.fall);
        const auto length = (std::abs(along) * span_x) + (std::abs(down) * span_y);
        const auto breadth = (std::abs(down) * span_x) + (std::abs(along) * span_y);
        const auto lane = std::max({water.running, 2.0F * pixel, breadth / most});
        const auto stride = std::max({lane / rows_across, pixel, length / most});
        const auto thick = std::max(water.run_depth, 1.0F) * hanging;
        const auto fall_speed = pull * thick * thick / (3.0F * water.viscosity);
        const imaging_paint_lanes lanes{
            .first = {std::min(along * span_x, 0.0F) + std::min(down * span_y, 0.0F), std::min(-down * span_x, 0.0F) + std::min(along * span_y, 0.0F)},
            .lane = lane,
            .stride = stride,
            .hanging = hanging,
            .farthest = static_cast<float>(std::clamp(double{fall_speed} * lasting, double{pixel}, greatest_finite)),
            .width = std::clamp(water.run_width, pixel, lane),
            .leaving = static_cast<float>(lasting / time)
        };
        const auto films = (medium.paint.extent[2] - 1U) / 2U;
        const auto counted = [&](float size, float cell) { return static_cast<std::uint32_t>(std::min(most, std::max(1.0F, std::ceil(size / cell)))); };
        const auto content = planes(scheduling_format_rgba32_float, counted(breadth, lane), counted(length, stride), 1U + films);
        const std::vector records{Record{water}, Record{sheet}, Record{lanes}};
        const auto gathered = plan.scratch(content);
        plan.update({.function = "imaging_paint_gathered", .grid = {content.extent[0], 1U, 1U}, .cut = scheduling_axis_flags_all, .weight = static_cast<float>(content.extent[1])},
            gathered,
            {.resources = {laid[0]}, .records = records},
            scheduling_access_written);
        return plan.run({.function = "imaging_paint_runs"}, medium.paint, {.resources = {laid[0], gathered, inputs.labels, inputs.numbers}, .records = records});
    };
    const auto rimmed = [&] {
        constexpr auto edge = 2U;
        const auto sites = Nearest_sites::of(plan, texels_above(edge, 0.5F), laid[1], width, height);
        return plan.run({.function = "imaging_paint_rim"}, inputs.flat, {.resources = {laid[1], sites.storage}, .records = {Record{sites.transform}, Record{water}, Record{sheet}}});
    };
    const auto flowed = [&] {
        const auto count = static_cast<std::uint32_t>(std::min(std::ceil(std::log2(std::max(1.0, reach))) + 1.0, static_cast<double>(limit)));
        const auto pull = imaging_paint_water_weight * std::sin(water.tilt);
        const auto hanging = pull > 0.0F && water.running > 0.0F ? std::cbrt(3.0F * water.viscosity * imaging_paint_drying_depth / water.drying * water.running / pull) : 0.0F;
        const auto wet = hanging > 0.0F && depth > hanging ? running(pull, hanging) : laid[0];
        const auto passages = water.rim != 0.0F ? rimmed() : laid[1];
        return run(plan, inputs, medium, {.paint = wet, .passages = passages, .content = medium.paint}, count, time, lasting);
    };
    held.paint = runs ? flowed() : laid[0];
    held.depth = static_cast<float>((time - lasting) * double{imaging_paint_drying_depth} / double{water.drying});
    return held;
}

auto placed(Plan& plan, const Studio& inputs, const Medium& medium, const imaging_paint_brush& brush, float side, const Painting& held) -> Resource {
    const auto& work = inputs.work.get();
    const auto& sheet = work.sheet;
    const auto measured = [&] {
        constexpr auto cells = 4.0F;
        const auto most = std::log2(std::min(inputs.flat.extent[0], inputs.flat.extent[1]));
        const auto halvings = static_cast<std::uint32_t>(std::clamp(std::log2(brush.width / (cells * sheet.pixel)), 0.0F, static_cast<float>(most)));
        const auto content = level_of(inputs.flat, halvings);
        const imaging_structure structure{.deviation = std::ldexp(brush.width / sheet.pixel, -static_cast<int>(halvings)), .faint = imaging_structure_faint};
        return form(plan, reduced(plan, inputs.picture, inputs.flat, halvings, averages), content, structure, inputs.outlines);
    };
    const auto across = [&](std::uint32_t pixels) {
        return static_cast<std::uint32_t>(std::min(float{brush_cells}, std::ceil(static_cast<float>(pixels) * sheet.pixel / side))) + 2U * imaging_paint_limit_margin;
    };
    const auto content = planes(scheduling_format_rgba32_float, across(inputs.flat.extent[0]), across(inputs.flat.extent[1]), medium.paint.extent[2] + 1U);
    const auto role = imaging_paint_role_drawings + (2U * imaging_paint_limit_drawings) + held.brushes;
    const bool stays = held.brushes < imaging_paint_limit_brushes;
    const auto laid = [&] {
        const auto strokes = stays ? plan.kept(as_role(role, content)) : scheduling::Kept{.previous = Resource::none, .next = plan.scratch(content)};
        const auto directions = inputs.form != Resource::none ? inputs.form : measured();
        plan.update({.function = "imaging_paint_place"},
            strokes.next,
            {.resources = {inputs.levels, directions, held.paint, held.ground, medium.mixtures, medium.optics, inputs.outlines, inputs.motion, strokes.previous},
                .records = {Record{brush}, Record{sheet}, Record{work.motion}, Record{side}, Record{work.interval}},
                .constants = inputs.constants},
            scheduling_access_written);
        return strokes.next;
    };
    return stays && plan.holds(role) ? plan.supplied(role, content) : laid();
}

auto misted(Plan& plan, const Studio& inputs, const imaging_paint_spray& spray, const Drawing& drawing) -> Resource {
    constexpr auto opacity = 3U;
    const auto share = plane(scheduling_format_r16_float, inputs.flat.extent[0], inputs.flat.extent[1]);
    const auto thinned = [&](Resource before, Resource guide, const imaging_distance_transform& transform, float reach) {
        const auto laid = [&] {
            const auto sites = Nearest_sites::of(plan, transform, guide, share.extent[0], share.extent[1]);
            const imaging_paint_mist mist{.reach = reach, .pixel = inputs.work.get().sheet.pixel};
            return plan.run({.function = "imaging_paint_mist_laid"}, share, {.resources = {before, sites.storage}, .records = {Record{sites.transform}, Record{mist}}});
        };
        return guide != Resource::none ? laid() : before;
    };
    auto stencil = texels_above(0U, 0.5F);
    stencil.second = stencil.first;
    stencil.complement = 1U;
    return thinned(thinned(Resource::none, drawing.deposit, texels_above(opacity, 0.5F), spray.mist), drawing.contact, stencil, spray.standoff);
}

auto workable(const imaging_paint_palette& below, const imaging_paint_palette& palette) -> bool {
    return std::ranges::equal(std::as_bytes(std::span{&below, 1UZ}), std::as_bytes(std::span{&palette, 1UZ}));
}

// --- [REFUSALS]

auto carried(const imaging_paint_work& work, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto holds = [&](std::uint32_t role) { return includes(request.held, role); };
    const auto mixed = [&](const imaging_paint_medium& medium, std::uint32_t row) {
        const auto ground = [&](const imaging_paint_pigment& pigment) { return entry_within_limits<&imaging_paint_palette::pigments>(pigment, row); };
        const auto& water = medium.water;
        return every(within("media.palette.count", medium.palette.count, 1.0, imaging_paint_limit_pigments, row),
            entry_within_limits<&imaging_paint_work::media>(
                medium, row, medium.palette, water.viscosity, water.drying, water.rim, water.spreading, water.straying, water.tilt, water.fall, water.running, water.run_width, water.run_depth),
            water.rim > 0.0F ? entry_within_limits<&imaging_paint_work::media>(medium, row, water.rim_width) : std::expected<void, scheduling_refusal>{})
            .and_then([&] { return data::outcomes::each(std::span{medium.palette.pigments}.first(medium.palette.count), ground); });
    };
    const auto done = [&](const imaging_paint_step& step, std::uint32_t row) {
        const bool paints = step.kind == imaging_paint_step_kind_brush;
        const auto role = imaging_paint_role_drawings + (2U * (std::clamp(step.drawing, 1U, std::uint32_t{imaging_paint_limit_drawings}) - 1U));
        const bool drawn = step.drawing == 0U || holds(role) || holds(role + 1U);
        const auto limits = [&](const auto&... fields) { return entry_within_limits<&imaging_paint_work::steps>(step, row, fields...); };
        return every(within("steps.drawing", step.drawing, paints && !holds(imaging_paint_role_picture) ? 1.0 : 0.0, drawn ? double{imaging_paint_limit_drawings} : 0.0, row),
            within("steps.medium", step.medium, 0.0, work.medium_count, row),
            limits(step.seconds))
            .and_then([&] -> std::expected<void, scheduling_refusal> {
                switch (step.kind) {
                case imaging_paint_step_kind_wash: {
                    const auto& wash = step.wash;
                    return every(limits(wash.mix, wash.strength, wash.water, wash.unevenness, wash.bare, wash.stirring, wash.blotting),
                        wash.unevenness > 0.0F ? limits(wash.pooling) : std::expected<void, scheduling_refusal>{},
                        holds(imaging_paint_role_picture) && (step.drawing == 0U || !holds(role)) ? limits(wash.ending) : std::expected<void, scheduling_refusal>{});
                }
                case imaging_paint_step_kind_brush: {
                    const auto& brush = step.brush;
                    return step.drawing == 0U ? limits(brush)
                                              : limits(brush.mix,
                                                    brush.second,
                                                    brush.second_mix,
                                                    brush.parting,
                                                    brush.width,
                                                    brush.film,
                                                    brush.pigment,
                                                    brush.spending,
                                                    brush.bristle,
                                                    brush.furrow,
                                                    brush.bead,
                                                    brush.lip,
                                                    brush.streaking,
                                                    brush.rounding,
                                                    brush.lifting,
                                                    brush.pickup,
                                                    brush.mingling,
                                                    brush.carrying,
                                                    brush.stacking,
                                                    brush.length);
                }
                case imaging_paint_step_kind_spray:
                    return every(limits(step.spray), within("steps.spray.finest", step.spray.finest, 0.0, step.spray.coarsest, row));
                case imaging_paint_step_kind_rub:
                    return limits(step.rub);
                case imaging_paint_step_kind_glaze:
                    return {};
                }
                return within("steps.kind", step.kind, imaging_paint_step_kind_wash, imaging_paint_step_kind_rub, row);
            });
    };
    return every(sized(request),
        within("medium_count", work.medium_count, 1.0, includes(request.held | request.wanted, imaging_paint_role_mixtures) ? 1.0 : double{imaging_paint_limit_media}),
        within("media", borrowed(work.media, work.medium_count).size(), work.medium_count, work.medium_count),
        within("steps", borrowed(work.steps, work.step_count).size(), work.step_count, work.step_count),
        within("before", work.before, 0.0, work.medium_count),
        supplies(request, imaging_paint_role_painted_before, "painted_before", holds(imaging_paint_role_ground_before)),
        supplies(request, imaging_paint_role_ground_before, "ground_before", holds(imaging_paint_role_painted_before)),
        within("sheet.pixel", work.sheet.pixel, least_normal, greatest_finite),
        within("map", work.map, imaging_paint_map_relief, imaging_paint_map_middle),
        within_limits(work, work.sheet.sizing, work.sheet.grain, work.sheet.tooth.height, work.light, work.depth),
        work.sheet.tooth.height > 0.0F ? within_limits(work, work.sheet.tooth) : std::expected<void, scheduling_refusal>{},
        motion_span(work.motion, holds(imaging_paint_role_motion)))
        .and_then([&] { return each_row(borrowed(work.media, work.medium_count), mixed); })
        .and_then([&] { return each_row(borrowed(work.steps, work.step_count), done); });
}

// --- [PLAN]

auto planned(const imaging_paint_work& work, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_paint_role_shown};
    return carried(work, request).transform([&] {
        const auto flat = plan.picture(scheduling_format_rgba16_float);
        const auto media = borrowed(work.media, work.medium_count);
        const bool flakes = std::ranges::any_of(media, [](const imaging_paint_medium& medium) static {
            return std::ranges::any_of(std::span{medium.palette.pigments}.first(medium.palette.count), [](const imaging_paint_pigment& pigment) static { return pigment.metal.cover > 0.0F; });
        });
        const auto extra = flakes ? std::uint32_t{imaging_paint_table_flakes} : 0U;
        const auto bands = planes(flat.format, request.width, request.height, 2U + extra);
        const auto picture = plan.supplied(imaging_paint_role_picture);
        const auto map = plane(scheduling_format_any, 0U, 0U);
        const Studio inputs{
            .work = work,
            .flat = flat,
            .picture = picture,
            .levels = picture == Resource::none ? Resource::none : leveled(plan, picture, flat, imaging_paint_limit_levels, averages),
            .labels = plan.supplied(imaging_paint_role_labels),
            .numbers = plan.supplied(imaging_paint_role_numbers),
            .outlines = plan.supplied(imaging_paint_role_outlines),
            .form = plan.supplied(imaging_paint_role_form, map),
            .air = plan.supplied(imaging_paint_role_air, map),
            .motion = plan.supplied(imaging_paint_role_motion, map),
            .constants = {scheduling::constant(imaging_paint_constant_flakes, flakes)}
        };
        const auto prepared = [&](const imaging_paint_medium& medium) {
            const auto films = (medium.palette.count + 3U) / 4U;
            const auto optics_in = [&](Plan& into) {
                return into.run({.function = "imaging_paint_optics"},
                    plane(scheduling_format_rgba32_float, imaging_paint_table_columns + extra, imaging_paint_table_rows),
                    {.records = {Record{medium.palette}}, .constants = inputs.constants});
            };
            const auto optics = optics_in(plan);
            const auto mixed = [&] {
                const auto table = planes(flat.format, imaging_paint_table_side * imaging_paint_table_side, imaging_paint_table_side, films);
                return plan.prepared(imaging_paint_role_mixtures, table, [&](Plan& apart) {
                    return apart.run({.function = "imaging_paint_mixtures"},
                        as_role(imaging_paint_role_mixtures, table),
                        {.resources = {&apart == &plan ? optics : optics_in(apart)}, .records = {Record{work.sheet.color}}, .constants = inputs.constants});
                });
            };
            return Medium{
                .paint = planes(flat.format, request.width, request.height, (2U * films) + 1U),
                .optics = optics,
                .mixtures = picture != Resource::none || plan.wants(imaging_paint_role_mixtures) ? mixed() : Resource::none,
                .water = medium.water
            };
        };
        const auto by_medium = media | std::views::transform(prepared) | std::ranges::to<std::vector>();

        const auto bare = [&] {
            const std::array outputs{by_medium.front().paint, bands};
            const auto sheet = plan.run({.function = "imaging_paint_prepare"},
                outputs,
                {.resources = {plan.supplied(imaging_paint_role_relief)}, .records = {Record{work.sheet}, Record{media.front().palette.roughness}}, .constants = inputs.constants});
            return Painting{.paint = sheet[0], .ground = sheet[1], .depth = 0.0F, .brushes = 0U, .medium = 0U};
        };
        const auto before = [&] {
            const auto medium = std::max(work.before, 1U) - 1U;
            return Painting{
                .paint = plan.supplied(imaging_paint_role_painted_before, any_size(by_medium[medium].paint)),
                .ground = plan.supplied(imaging_paint_role_ground_before, any_size(bands)),
                .depth = work.depth,
                .brushes = 0U,
                .medium = medium
            };
        };
        const auto painted = [&](const Painting& previous, const imaging_paint_step& step) {
            const auto index = step.medium != 0U ? step.medium - 1U : previous.medium;
            const auto& medium = by_medium[index];
            const std::array outputs{medium.paint, bands};
            const auto layer = [&](Resource paint, Resource ground, float depth, bool brushed = false) {
                return Painting{.paint = paint, .ground = ground, .depth = depth, .brushes = previous.brushes + std::uint32_t{brushed}, .medium = index};
            };
            const auto glaze = [&] {
                const auto dry = plan.run({.function = "imaging_paint_glaze"},
                    outputs,
                    {.resources = {previous.paint, previous.ground, by_medium[previous.medium].optics}, .records = {Record{work.sheet}}, .constants = inputs.constants});
                return layer(dry[0], dry[1], 0.0F);
            };
            const bool dries = step.kind == imaging_paint_step_kind_glaze || (index != previous.medium && !workable(media[previous.medium].palette, media[index].palette));
            const auto under = dries ? glaze() : layer(previous.paint, previous.ground, previous.depth);
            const auto drawn = [&] {
                const auto role = imaging_paint_role_drawings + 2U * (step.drawing - 1U);
                return Drawing{.deposit = plan.supplied(role), .contact = plan.supplied(role + 1U)};
            };
            const bool follows = step.drawing != 0U;
            const auto drawing = follows ? drawn() : Drawing{};
            const auto settled = [&](Painting applied, std::uint32_t seed = 0U) {
                return step.seconds > 0.0F ? washed(plan, inputs, medium, {.ending = 1.0F, .seed = seed}, step.seconds, Resource::none, applied) : applied;
            };
            switch (step.kind) {
            case imaging_paint_step_kind_wash:
                return washed(plan, inputs, medium, step.wash, step.seconds, drawing.deposit, under);
            case imaging_paint_step_kind_brush: {
                const auto& brush = step.brush;
                const auto spacing = brush.width * std::max(0.5F * brush.spacing, std::hypot(brush.length, 1.0F) / (2.0F * static_cast<float>(imaging_paint_limit_reach)));
                const auto side = std::max(spacing, work.sheet.pixel * (static_cast<float>(std::max(request.width, request.height)) / float{brush_cells}));
                const auto strokes = follows ? Resource::none : placed(plan, inputs, medium, brush, side, under);
                const auto marked = plan.run({.function = "imaging_paint_mark"},
                    outputs,
                    {.resources = {under.paint, under.ground, strokes, drawing.deposit, drawing.contact, medium.optics, inputs.labels, inputs.numbers},
                        .records = {Record{brush}, Record{work.sheet}, Record{side}, Record{medium.water}},
                        .constants = inputs.constants});
                return settled(layer(marked[0], marked[1], std::max(under.depth, brush.film), !follows), brush.seed);
            }
            case imaging_paint_step_kind_spray: {
                const auto& spray = step.spray;
                const auto landed = plan.run({.function = "imaging_paint_sprayed"},
                    outputs,
                    {.resources = {under.paint, under.ground, misted(plan, inputs, spray, drawing), medium.optics, inputs.labels, inputs.numbers},
                        .records = {Record{spray}, Record{work.sheet}},
                        .constants = inputs.constants});
                const auto depth = under.depth + std::max(spray.film, spray.flatness * spray.coarsest);
                return settled(layer(landed[0], landed[1], depth), spray.seed);
            }
            case imaging_paint_step_kind_rub: {
                const auto rubbed = plan.run({.function = "imaging_paint_rubbed"},
                    medium.paint,
                    {.resources = {under.paint, drawing.deposit, drawing.contact, inputs.labels, inputs.numbers}, .records = {Record{step.rub}, Record{work.sheet.pixel}}});
                return settled(layer(rubbed, under.ground, under.depth));
            }
            case imaging_paint_step_kind_glaze:
                return Painting{under};
            }
            __builtin_verbose_trap("imaging", "A step of a painting has one of five kinds");
        };
        const auto finished = std::ranges::fold_left(borrowed(work.steps, work.step_count), plan.holds(imaging_paint_role_painted_before) ? before() : bare(), painted);
        const auto wanted = [&](imaging_paint_role role, scheduling_format format) { return plan.wants(role) ? as_role(role, plan.picture(format)) : scheduling_resource{}; };
        const std::array pictures{wanted(imaging_paint_role_shown, scheduling_format_any), wanted(imaging_paint_role_surface, scheduling_format_rgba32_float)};
        plan.output({.function = "imaging_paint_show"},
            pictures,
            {.resources =
                    {plan.delivered(imaging_paint_role_painting, finished.paint),
                        plan.delivered(imaging_paint_role_ground, finished.ground),
                        by_medium[finished.medium].optics,
                        plan.wants(imaging_paint_role_shown) ? picture : Resource::none},
                .records = {Record{work.light}, Record{work.sheet}, Record{work.map}},
                .constants = inputs.constants});
        return std::move(plan);
    });
}

}

SCHEDULING_PLAN(imaging_paint, imaging_paint_work, work)

}
