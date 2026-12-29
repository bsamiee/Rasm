#include "paint.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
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
#include "graphics/shading/primitives.h"

namespace graphics::imaging {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto dried_film = 1.0e-4F;
constexpr imaging_pyramid averages{.reduction = imaging_pyramid_reduction_mean, .reading = imaging_pyramid_reading_picture};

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
using scheduling::Record;
using scheduling::Resource;
using scheduling::sized;
using scheduling::supplies;
using scheduling::within;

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
};

struct Medium_resources {
    std::reference_wrapper<const imaging_paint_work> work;
    std::reference_wrapper<const imaging_paint_medium> medium;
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
    std::reference_wrapper<const std::vector<scheduling_constant>> constants;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planes(scheduling_format format, std::uint32_t width, std::uint32_t height, std::uint32_t count) -> scheduling_resource {
    return {.kind = scheduling_resource_kind_planes, .format = format, .extent = {width, height, count}};
}

// --- [WATER]

auto drying_time(const imaging_paint_water& water, float depth) -> float { return water.drying * depth / dried_film; }

auto scales(const Medium_resources& inputs, float depth, float seconds) -> std::uint32_t {
    constexpr auto weight = 1000.0F * shading_standard_gravity;
    const auto& water = inputs.medium.get().water;
    const auto time = std::min(seconds, drying_time(water, depth));
    const auto speed = weight * depth * depth / (3.0F * water.viscosity);
    const auto reach = std::max(std::sqrt(speed * depth * time), speed * std::sin(water.tilt) * time) / (2.0F * inputs.work.get().sheet.pixel);
    const auto side = std::bit_width(std::max(std::min(inputs.paint.extent[0], inputs.paint.extent[1]) / 4U, 1U));
    const auto wanted = reach > 1.0F ? static_cast<std::uint32_t>(std::ceil(std::log2(reach))) + 1U : 1U;
    return reach > 0.0F ? std::min({wanted, static_cast<std::uint32_t>(side), std::uint32_t{imaging_paint_limit_scales}}) : 0U;
}

auto rimmed(Plan& plan, const Medium_resources& inputs, const imaging_paint_water& water, const Resource passages) -> Resource {
    constexpr auto edge = 2U;
    const auto sites = Nearest_sites::of(plan, texels_above(edge, 0.5F), passages, inputs.flat.extent[0], inputs.flat.extent[1]);
    return plan.run({.function = "imaging_paint_rim"}, inputs.flat, {.resources = {passages, sites.storage}, .records = {Record{sites.transform}, Record{water}, Record{inputs.work.get().sheet}}});
}

auto run(Plan& plan, const Medium_resources& inputs, const imaging_paint_water& water, const Resource wet, const Resource passages, float depth, float seconds) -> Resource {
    const auto pixel = inputs.work.get().sheet.pixel;
    const auto count = scales(inputs, depth, seconds);
    const auto time = drying_time(water, depth);
    const bool dries = seconds >= time;
    const auto left = dries ? std::exp2(-0.5F) : std::pow(1.0F - (seconds / time), 1.0F / static_cast<float>(count));
    std::vector<Scale> levels{{.paint = wet, .passages = rimmed(plan, inputs, water, passages), .content = inputs.paint}};
    std::ranges::for_each(std::views::indices(std::max(count, 2U) - 2U), [&](std::uint32_t) {
        const auto& finer = levels.back();
        const auto content = halved(finer.content);
        const std::array outputs{content, plane(inputs.flat.format, content.extent[0], content.extent[1])};
        const auto coarse = plan.run({.function = "imaging_paint_halve"}, outputs, {.resources = {finer.paint, finer.passages}});
        levels.push_back({.paint = coarse[0], .passages = coarse[1], .content = content});
    });
    const auto refined = [&](std::uint32_t level, Resource coarse) {
        const auto& fine = levels[level];
        const auto& wider = levels[level + 1U];
        const auto cell = std::ldexp(pixel, static_cast<int>(level));
        const auto rough = plan.run({.function = "imaging_paint_refine"},
            fine.content,
            {.resources = {fine.paint, fine.passages, wider.paint, coarse, wider.passages, inputs.optics}, .records = {Record{water}, Record{cell}}});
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
            return plan.run({.function = "imaging_paint_run"}, level.content, {.resources = {held, level.passages, inputs.optics, inputs.air}, .records = {Record{water}, Record{round}}});
        });
    };
    return std::ranges::fold_left(std::views::indices(count) | std::views::reverse, levels.back().paint, [&](Resource held, std::uint32_t scale) {
        const bool widened = scale > 0U && scale + 1U < count;
        return settled(scale, widened ? refined(scale - 1U, held) : held);
    });
}

auto hanging_film(const imaging_paint_water& water) -> float {
    const auto pull = 1000.0F * shading_standard_gravity * std::sin(water.tilt);
    return pull > 0.0F && water.running > 0.0F ? std::cbrt(3.0F * water.viscosity * dried_film / water.drying * water.running / pull) : 0.0F;
}

auto running(Plan& plan, const Medium_resources& inputs, const imaging_paint_water& water, Resource wet, float depth, float seconds) -> Resource {
    constexpr auto most = 4096.0F;
    constexpr auto rows_across = 24.0F;
    const auto pixel = inputs.work.get().sheet.pixel;
    const auto width = pixel * static_cast<float>(inputs.flat.extent[0]);
    const auto height = pixel * static_cast<float>(inputs.flat.extent[1]);
    const auto along = std::cos(water.fall);
    const auto down = std::sin(water.fall);
    const auto length = (std::abs(along) * width) + (std::abs(down) * height);
    const auto breadth = (std::abs(down) * width) + (std::abs(along) * height);
    const auto hanging = hanging_film(water);
    const auto lane = std::max({water.running, 2.0F * pixel, breadth / most});
    const auto stride = std::max({lane / rows_across, pixel, length / most});
    const auto thick = std::max(water.run_depth, 1.0F) * hanging;
    const auto speed = 1000.0F * shading_standard_gravity * std::sin(water.tilt) * thick * thick / (3.0F * water.viscosity);
    const auto dries = drying_time(water, depth);
    const auto lasting = std::min(seconds, dries);
    const imaging_paint_lanes lanes{
        .first = {std::min(along * width, 0.0F) + std::min(down * height, 0.0F), std::min(-down * width, 0.0F) + std::min(along * height, 0.0F)},
        .lane = lane,
        .stride = stride,
        .hanging = hanging,
        .farthest = std::max(speed * lasting, pixel),
        .width = std::clamp(water.run_width, pixel, lane),
        .leaving = lasting / dries
    };
    const auto films = (inputs.paint.extent[2] - 1U) / 2U;
    const auto counted = [&](float size, float cell) { return static_cast<std::uint32_t>(std::clamp(std::ceil(size / cell), 1.0F, most)); };
    const auto content = planes(scheduling_format_rgba32_float, counted(breadth, lane), counted(length, stride), 1U + films);
    const std::vector records{Record{water}, Record{inputs.work.get().sheet}, Record{lanes}};
    const auto gathered = plan.scratch(content);
    plan.update({.function = "imaging_paint_gathered", .grid = {content.extent[0], 1U, 1U}, .cut = scheduling_axis_flags_all, .weight = static_cast<float>(content.extent[1])},
        gathered,
        {.resources = {wet}, .records = records},
        scheduling_access_written);
    return plan.run({.function = "imaging_paint_runs"}, inputs.paint, {.resources = {wet, gathered, inputs.labels, inputs.numbers}, .records = records});
}

// --- [STEPS]

auto washed(Plan& plan, const Medium_resources& inputs, const imaging_paint_step& step, const Drawing& drawing, const Painting& held) -> Painting {
    constexpr auto apart = 0x9E3779B9U;
    const auto depth = held.depth + step.wash.water;
    auto water = inputs.medium.get().water;
    water.seed += apart * step.wash.seed;
    const bool runs = scales(inputs, depth, step.seconds) > 0U;
    const std::array outputs{inputs.paint, runs ? inputs.flat : scheduling_resource{}};
    const auto laid = plan.run({.function = "imaging_paint_lay"},
        outputs,
        {.resources = {held.paint, drawing.deposit, inputs.picture, inputs.mixtures, inputs.optics, inputs.labels, inputs.numbers, inputs.outlines},
            .records = {Record{step.wash}, Record{inputs.work.get().sheet}, Record{water}}});
    const auto left = std::max(depth - (step.seconds / water.drying * dried_film), 0.0F);
    const auto hanging = hanging_film(water);
    const auto hung = runs && hanging > 0.0F && depth > hanging ? running(plan, inputs, water, laid[0], depth, step.seconds) : laid[0];
    return {.paint = runs ? run(plan, inputs, water, hung, laid[1], depth, step.seconds) : hung, .ground = held.ground, .depth = left, .brushes = held.brushes, .medium = held.medium};
}

auto placed(Plan& plan, const Medium_resources& inputs, const imaging_paint_brush& brush, float side, const Painting& held) -> Resource {
    const auto& sheet = inputs.work.get().sheet;
    const auto measured = [&] {
        constexpr auto cells = 4.0F;
        const auto most = std::log2(std::min(inputs.flat.extent[0], inputs.flat.extent[1]));
        const auto halvings = static_cast<std::uint32_t>(std::clamp(std::log2(brush.width / (cells * sheet.pixel)), 0.0F, static_cast<float>(most)));
        const auto content = level_of(inputs.flat, halvings);
        const imaging_structure structure{.deviation = std::ldexp(brush.width / sheet.pixel, -static_cast<int>(halvings)), .faint = imaging_structure_faint};
        return form(plan, {{.picture = reduced(plan, inputs.picture, inputs.flat, halvings, averages)}}, content, structure, inputs.outlines);
    };
    const auto across = [&](std::uint32_t pixels) { return static_cast<std::uint32_t>(std::ceil(static_cast<float>(pixels) * sheet.pixel / side)) + (2U * imaging_paint_limit_margin); };
    const auto films = (inputs.paint.extent[2] - 1U) / 2U;
    const auto content = planes(scheduling_format_rgba32_float, across(inputs.paint.extent[0]), across(inputs.paint.extent[1]), 2U + (2U * films));
    const auto role = imaging_paint_role_drawings + (2U * imaging_paint_limit_drawings) + held.brushes;
    const bool stays = held.brushes < imaging_paint_limit_brushes;
    const auto laid = [&] {
        const auto strokes = stays ? plan.kept(role, as_role(role, content)) : scheduling::Kept{.previous = Resource::none, .next = plan.scratch(content)};
        const auto directions = inputs.form != Resource::none ? inputs.form : measured();
        plan.update({.function = "imaging_paint_place", .grid = {content.extent[0], content.extent[1], 1U}, .cut = scheduling_axis_flags_all},
            strokes.next,
            {.resources = {inputs.levels, directions, held.paint, held.ground, inputs.mixtures, inputs.optics, inputs.outlines, inputs.motion, strokes.previous},
                .records = {Record{brush}, Record{sheet}, Record{inputs.work.get().motion}, Record{side}, Record{inputs.work.get().interval}},
                .constants = inputs.constants.get()},
            scheduling_access_written);
        return strokes.next;
    };
    return stays && plan.holds(role) ? plan.supplied(role, content) : laid();
}

auto brushed(Plan& plan, const Medium_resources& inputs, const imaging_paint_step& step, const Drawing& drawing, const Painting& held) -> Painting {
    const auto& brush = step.brush;
    const auto side = brush.width * std::max(0.5F * brush.spacing, std::hypot(brush.length, 1.0F) / (2.0F * static_cast<float>(imaging_paint_limit_reach)));
    const bool follows = step.drawing != 0U;
    const std::array outputs{inputs.paint, inputs.ground};
    const auto marked = plan.run({.function = "imaging_paint_mark"},
        outputs,
        {.resources = {held.paint, held.ground, follows ? Resource::none : placed(plan, inputs, brush, side, held), drawing.deposit, drawing.contact, inputs.optics, inputs.labels, inputs.numbers},
            .records = {Record{brush}, Record{inputs.work.get().sheet}, Record{side}, Record{inputs.medium.get().water}},
            .constants = inputs.constants.get()});
    const Painting painted{.paint = marked[0], .ground = marked[1], .depth = std::max(held.depth, brush.film), .brushes = held.brushes + (follows ? 0U : 1U), .medium = held.medium};
    return step.seconds > 0.0F ? washed(plan, inputs, {.seconds = step.seconds, .wash = {.ending = 1.0F, .seed = brush.seed}}, {}, painted) : painted;
}

auto sprayed(Plan& plan, const Medium_resources& inputs, const imaging_paint_step& step, const Drawing& drawing, const Painting& held) -> Painting {
    constexpr auto opacity = 3U;
    const auto& spray = step.spray;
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
    const auto mist = thinned(thinned(Resource::none, drawing.deposit, texels_above(opacity, 0.5F), spray.mist), drawing.contact, stencil, spray.standoff);
    const std::array outputs{inputs.paint, inputs.ground};
    const auto landed = plan.run({.function = "imaging_paint_sprayed"},
        outputs,
        {.resources = {held.paint, held.ground, mist, inputs.optics, inputs.labels, inputs.numbers}, .records = {Record{spray}, Record{inputs.work.get().sheet}}, .constants = inputs.constants.get()});
    const Painting painted{.paint = landed[0], .ground = landed[1], .depth = held.depth + std::max(spray.film, spray.flatness * spray.coarsest), .brushes = held.brushes, .medium = held.medium};
    return step.seconds > 0.0F ? washed(plan, inputs, {.seconds = step.seconds, .wash = {.ending = 1.0F, .seed = spray.seed}}, {}, painted) : painted;
}

auto rubbed(Plan& plan, const Medium_resources& inputs, const imaging_paint_step& step, const Drawing& drawing, Painting held) -> Painting {
    held.paint = plan.run({.function = "imaging_paint_rubbed"},
        inputs.paint,
        {.resources = {held.paint, drawing.deposit, drawing.contact, inputs.labels, inputs.numbers}, .records = {Record{step.rub}, Record{inputs.work.get().sheet.pixel}}});
    return step.seconds > 0.0F ? washed(plan, inputs, {.seconds = step.seconds, .wash = {.ending = 1.0F}}, {}, held) : held;
}

auto glazed(Plan& plan, const Medium_resources& below, const Medium_resources& inputs, const Painting& held) -> Painting {
    const std::array outputs{inputs.paint, inputs.ground};
    const auto dry = plan.run(
        {.function = "imaging_paint_glaze"}, outputs, {.resources = {held.paint, held.ground, below.optics}, .records = {Record{inputs.work.get().sheet}}, .constants = inputs.constants.get()});
    return {.paint = dry[0], .ground = dry[1], .depth = 0.0F, .brushes = held.brushes, .medium = held.medium};
}

auto workable(const imaging_paint_palette& below, const imaging_paint_palette& palette) -> bool {
    return std::ranges::equal(std::as_bytes(std::span{&below, 1UZ}), std::as_bytes(std::span{&palette, 1UZ}));
}

// --- [REFUSALS]

auto carried(const imaging_paint_work& work, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto holds = [&](std::uint32_t role) { return includes(request.held, role); };
    const auto mixed = [&](const imaging_paint_medium& medium, std::uint32_t row) {
        const auto ground = [&](const imaging_paint_pigment& pigment) { return entry_within_limits<&imaging_paint_palette::pigments>(pigment, row, pigment.grain, pigment.metal); };
        return every(within("media.palette.count", medium.palette.count, 1.0, imaging_paint_limit_pigments, row),
            entry_within_limits<&imaging_paint_work::media>(medium, row, medium.water.viscosity, medium.water.drying))
            .and_then([&] { return data::outcomes::each(std::span{medium.palette.pigments}.first(medium.palette.count), ground); });
    };
    const auto done = [&](const imaging_paint_step& step, std::uint32_t row) {
        const bool paints = step.kind == imaging_paint_step_kind_brush;
        const bool sprays = step.kind == imaging_paint_step_kind_spray;
        const auto role = imaging_paint_role_drawings + (2U * (std::clamp(step.drawing, 1U, std::uint32_t{imaging_paint_limit_drawings}) - 1U));
        const bool drawn = step.drawing == 0U || holds(role) || holds(role + 1U);
        return every(within("steps.drawing", step.drawing, paints && !holds(imaging_paint_role_picture) ? 1.0 : 0.0, drawn ? double{imaging_paint_limit_drawings} : 0.0, row),
            within("steps.medium", step.medium, 0.0, work.medium_count, row),
            entry_within_limits<&imaging_paint_work::steps>(step, row, step.seconds),
            step.kind == imaging_paint_step_kind_rub ? entry_within_limits<&imaging_paint_work::steps>(step, row, step.rub) : std::expected<void, scheduling_refusal>{},
            sprays ? every(entry_within_limits<&imaging_paint_work::steps>(step, row, step.spray), within("steps.spray.finest", step.spray.finest, 0.0, step.spray.coarsest, row))
                   : std::expected<void, scheduling_refusal>{},
            within("steps.brush.width", paints ? step.brush.width : 1.0F, least_normal, greatest_finite, row),
            within("steps.brush.length", paints ? step.brush.length : 1.0F, 1.0, 16.0, row));
    };
    return every(sized(request),
        within("medium_count", work.medium_count, 1.0, includes(request.held | request.wanted, imaging_paint_role_mixtures) ? 1.0 : double{imaging_paint_limit_media}),
        within("media", borrowed(work.media, work.medium_count).size(), work.medium_count, work.medium_count),
        within("steps", borrowed(work.steps, work.step_count).size(), work.step_count, work.step_count),
        within("before", work.before, 0.0, work.medium_count),
        supplies(request, imaging_paint_role_painted_before, "painted_before", holds(imaging_paint_role_ground_before)),
        supplies(request, imaging_paint_role_ground_before, "ground_before", holds(imaging_paint_role_painted_before)),
        within("sheet.pixel", work.sheet.pixel, least_normal, greatest_finite),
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
        const std::vector constants{scheduling::constant(imaging_paint_constant_flakes, flakes)};
        const auto extra = flakes ? std::uint32_t{imaging_paint_table_flakes} : 0U;
        const auto bands = planes(flat.format, request.width, request.height, 2U + extra);
        const auto supplied = [&](auto... roles) { return std::array{plan.supplied(roles)...}; };
        const auto [picture, labels, numbers, outlines, form, air, motion] = supplied(
            imaging_paint_role_picture, imaging_paint_role_labels, imaging_paint_role_numbers, imaging_paint_role_outlines, imaging_paint_role_form, imaging_paint_role_air, imaging_paint_role_motion);
        const auto levels = leveled(plan, picture, flat, imaging_paint_limit_levels, averages);
        std::vector<Medium_resources> by_medium{};
        std::ranges::transform(media, std::back_inserter(by_medium), [&](const imaging_paint_medium& medium) {
            const auto films = (medium.palette.count + 3U) / 4U;
            const auto optics_in = [&](Plan& into) {
                return into.run({.function = "imaging_paint_optics"},
                    plane(scheduling_format_rgba32_float, imaging_paint_table_columns + extra, imaging_paint_table_rows),
                    {.records = {Record{medium.palette}}, .constants = constants});
            };
            const auto mixed = [&] {
                const auto table = planes(flat.format, imaging_paint_table_side * imaging_paint_table_side, imaging_paint_table_side, films);
                return plan.prepared(imaging_paint_role_mixtures, table, [&](Plan& apart) {
                    return apart.run({.function = "imaging_paint_mixtures"},
                        as_role(imaging_paint_role_mixtures, table),
                        {.resources = {optics_in(apart)}, .records = {Record{medium.palette}, Record{work.sheet}}, .constants = constants});
                });
            };
            return Medium_resources{
                .work = work,
                .medium = medium,
                .paint = planes(flat.format, request.width, request.height, (2U * films) + 1U),
                .ground = bands,
                .flat = flat,
                .picture = picture,
                .levels = levels,
                .labels = labels,
                .numbers = numbers,
                .outlines = outlines,
                .form = form,
                .air = air,
                .motion = motion,
                .optics = optics_in(plan),
                .mixtures = picture == Resource::none ? Resource::none : mixed(),
                .constants = constants
            };
        });

        const auto bare = [&] {
            const std::array outputs{by_medium.front().paint, bands};
            const auto sheet = plan.run({.function = "imaging_paint_prepare"},
                outputs,
                {.resources = {plan.supplied(imaging_paint_role_relief), by_medium.front().optics}, .records = {Record{work.sheet}}, .constants = constants});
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
        const auto painted = [&](const Painting& held, const imaging_paint_step& step) {
            const auto medium = step.medium != 0U ? step.medium - 1U : held.medium;
            const auto& below = by_medium[held.medium];
            const auto& inputs = by_medium[medium];
            const auto role = imaging_paint_role_drawings + (2U * (std::max(step.drawing, 1U) - 1U));
            const auto drawing = step.drawing != 0U ? Drawing{.deposit = plan.supplied(role), .contact = plan.supplied(role + 1U)} : Drawing{};
            const bool dry = step.kind == imaging_paint_step_kind_glaze || !workable(below.medium.get().palette, inputs.medium.get().palette);
            auto under = dry ? glazed(plan, below, inputs, held) : held;
            under.medium = medium;
            switch (step.kind) {
            case imaging_paint_step_kind_wash:
                return washed(plan, inputs, step, drawing, under);
            case imaging_paint_step_kind_brush:
                return brushed(plan, inputs, step, drawing, under);
            case imaging_paint_step_kind_spray:
                return sprayed(plan, inputs, step, drawing, under);
            case imaging_paint_step_kind_rub:
                return rubbed(plan, inputs, step, drawing, under);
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
            {.resources = {plan.delivered(imaging_paint_role_painting, finished.paint), plan.delivered(imaging_paint_role_ground, finished.ground), by_medium[finished.medium].optics, picture},
                .records = {Record{work.light}, Record{work.sheet}, Record{work.map}},
                .constants = constants});
        return std::move(plan);
    });
}

}

// --- [INTERFACE]

extern "C" auto imaging_paint_plan(const imaging_paint_work* work, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*work, *request); }, storage, size, refusal);
}

}
