#include "plans.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <compare>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <initializer_list>
#include <iterator>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/vectors.h"
#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/imaging/analysis/pyramids.hxx"
#include "graphics/imaging/analysis/scores.hxx"
#include "graphics/imaging/analysis/stripes.h"
#include "graphics/imaging/analysis/stripes.hxx"
#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/imaging/filters/distance_transform.hxx"
#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/scheduling/limits.hxx"
#include "graphics/scheduling/ordering.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/camera.h"
#include "graphics/shading/fields/strokes.h"
#include "graphics/shading/fields/strokes.hxx"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/vectors.hxx"
#include "graphics/shading/visibility.h"
#include "graphics/vector/chains.hxx"
#include "graphics/vector/ribbons.h"
#include "graphics/vector/rows.hxx"
#include "lines.h"
#include "marks.h"
#include "measures.h"
#include "model.h"
#include "terrain.h"
#include "textures.h"
#include "tones.h"
#include "view.h"
#include "visibility.h"

namespace graphics::viewport {

namespace {

using data::outcomes::borrowed;
using scheduling::as_role;
using scheduling::buffer;
using scheduling::constant;
using scheduling::Control_name;
using scheduling::each_row;
using scheduling::entry_within_limits;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::listed;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reads;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;
using scheduling::within_limits;
using shading::Vector3;
using vector::Rows;

// --- [TYPES] ---------------------------------------------------------------------------

struct Picture {
    std::uint32_t role{};
    bool required{};
    bool any_size{};
    scheduling_format format{scheduling_format_any};
};

struct Seat {
    viewport_plane frame{};
    std::array<simd_double2, 3> starts{};
};

struct Drawn {
    const char* vertex{"viewport_fullscreen_vertex"};
    const char* fragment{};
    std::array<std::uint32_t, 2> grid{3U, 1U};
    std::uint32_t first{};
    scheduling_access shown{scheduling_access_read};
    scheduling_access held{scheduling_access_read};
    scheduling_comparison comparison{scheduling_comparison_always};
};

struct Target {
    Resource picture{};
    bool held{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto flat(Control_name control, const shading_camera_view& camera) -> std::expected<void, scheduling_refusal> { return within(control, shading_camera_matrices_of(camera).exact, 1.0, 1.0); }

auto counted(Control_name control, std::uint32_t count, bool present, double most) -> std::expected<void, scheduling_refusal> { return within(control, count, 0.0, present ? most : 0.0); }

auto accepted(const auto& settings) -> std::expected<void, scheduling_refusal> { return every(flat("camera.camera.lens", settings.camera), within_limits(settings)); }

auto wanted_picture(const Plan& plan, std::uint32_t role, scheduling_format format) -> scheduling_resource { return plan.wants(role) ? as_role(role, plan.picture(format)) : scheduling_resource{}; }

auto surface_pictures(const Plan& plan, bool optional_identities = false) -> std::array<scheduling_resource, 3> {
    return {
        as_role(viewport_surface_role_positions, plan.picture(scheduling_format_rgba32_float)),
        as_role(viewport_surface_role_normals, plan.picture(scheduling_format_rgba16_float)),
        optional_identities ? wanted_picture(plan, viewport_surface_role_identities, scheduling_format_rg32_uint) : as_role(viewport_surface_role_identities, plan.picture(scheduling_format_rg32_uint))
    };
}

auto surface_of(Plan& plan) -> std::array<Resource, viewport_surface_roles> {
    const auto depths = plan.supplied(viewport_surface_role_depths);
    return {
        depths != Resource::none ? plan.supplied(viewport_surface_role_positions) : plan.required(viewport_surface_role_positions, plan.picture()),
        plan.supplied(viewport_surface_role_normals),
        plan.supplied(viewport_surface_role_identities, plan.picture(scheduling_format_rg32_uint)),
        depths
    };
}

auto beside(const std::array<Resource, viewport_surface_roles>& surface, std::initializer_list<Resource> extras = {}) -> std::vector<Resource> {
    return std::views::concat(surface, std::span{extras}) | std::ranges::to<std::vector>();
}

auto entire(const shading_camera_view& whole [[clang::lifetimebound]], const shading_camera_view& camera [[clang::lifetimebound]]) -> const shading_camera_view& {
    return whole.camera.lens.width != 0U ? whole : camera;
}

auto drawn(const scheduling_request& request, std::uint32_t result, const scheduling_pass& pass, std::initializer_list<Picture> pictures, std::vector<Record> records) -> Plan {
    Plan plan{request, result};
    auto resources = beside(surface_of(plan));
    std::ranges::transform(pictures, std::back_inserter(resources), [&](const Picture& picture) {
        const auto content = picture.any_size ? scheduling::any_size(plan.picture(picture.format)) : plan.picture(picture.format);
        return picture.required ? plan.required(picture.role, content) : plan.supplied(picture.role, content);
    });
    plan.output(pass, as_role(result, plan.picture()), {.resources = std::move(resources), .records = std::move(records)});
    return plan;
}

auto drawn(const auto& settings, const scheduling_request& request, std::uint32_t result, const scheduling_pass& pass, std::initializer_list<Picture> pictures = {})
    -> std::expected<Plan, scheduling_refusal> {
    return accepted(settings).transform([&] { return drawn(request, result, pass, pictures, {Record{settings}}); });
}

auto leveled_picture(std::uint32_t role, scheduling_resource content) -> scheduling_resource {
    content = as_role(role, content);
    content.levels = imaging::most_levels(content);
    return content;
}

auto prepared_levels(Plan& plan, const scheduling_resource& levels, imaging_pyramid_reduction reduction, const auto& read) -> Resource {
    return plan.prepared(levels.role, levels, [&](Plan& apart) { return imaging::leveled(apart, std::invoke(read, apart), levels, levels.levels, {.reduction = reduction}); });
}

// --- [MODEL]

auto batched(const viewport_model& model, Drawn step, viewport_batch_flags work, std::uint32_t vertices, std::uint32_t copies = 1U) {
    return borrowed(model.batches, copies > 0U ? model.batch_count : 0U)
           | std::views::filter([work](const viewport_batch& batch) { return (batch.work & work) != 0U; })
           | std::views::transform([=](const viewport_batch& batch) {
                 auto pass = step;
                 pass.grid = {vertices * batch.triangles, copies * batch.count};
                 pass.first = copies * batch.first;
                 return pass;
             });
}

template <std::size_t Count>
auto rendered(Plan plan, const viewport_model& model, const std::array<Target, Count>& outputs, auto steps, Resource depth = Resource::none, Reads reads = {}) -> Plan {
    const auto bodies = plan.required(viewport_model_role_bodies, buffer<viewport_body>(model.bodies));
    const auto shown = borrowed(model.shown, model.shown_count);
    const auto target = [](Resource picture, scheduling_access access, float clear = 0) static {
        return scheduling_target{.resource = std::to_underlying(picture), .access = access, .blend = scheduling_blend_replaced, .clear = {clear, 0, 0, 0}};
    };
    std::vector arguments{plan.binding(bodies, scheduling_access_read, 1U), plan.binding(bodies, scheduling_access_read, 1U, scheduling_stage_vertex)};
    arguments.append_range(std::views::zip_transform([](std::uint32_t slot, Resource held) static { return scheduling::texture(slot, held); }, std::views::iota(0U), reads.resources));
    reads.records.insert(reads.records.begin(), {Record{model.section}.read_by(scheduling_stage_main, scheduling_stage_vertex), Record{shown}.read_by(scheduling_stage_vertex)});
    reads.constants = {
        constant(viewport_section_constant_notched, model.section.cut.notched != 0U),
        constant(viewport_section_constant_colored, plan.wants(viewport_model_role_colors)),
        constant(viewport_section_constant_selected, !shown.empty())
    };
    std::array<scheduling_target, Count> targets{};
    auto present = outputs | std::views::filter([](const Target& into) static { return into.picture != Resource::none; });
    std::ranges::for_each(steps | std::views::enumerate, [&](const auto& row) {
        const auto& [index, step] = row;
        const auto visible = index == 0 && depth != Resource::none ? scheduling_access_written : step.shown;
        const auto held = index == 0 ? scheduling_access_written : step.held;
        const auto end = std::ranges::transform(present, targets.begin(), [&](const Target& into) { return target(into.picture, into.held ? held : visible); });
        const auto tested = target(depth, visible, model.section.camera.depth.empty);
        const scheduling_draw draw{
            .vertex = step.vertex,
            .object = nullptr,
            .targets = targets.data(),
            .target_count = static_cast<std::size_t>(end.out - targets.begin()),
            .depth = depth == Resource::none ? nullptr : &tested,
            .primitive = scheduling_primitive_triangle,
            .comparison = step.comparison
        };
        plan.add({.function = step.fragment, .draw = &draw, .grid = {step.grid[0], step.grid[1], 1U}, .origin = {0U, step.first, 0U}}, arguments, reads);
    });
    return plan;
}

auto surfaced(const viewport_model& model, const scheduling_request& request) -> Plan {
    Plan plan{request, viewport_surface_role_positions};
    const auto planes = model.section.cut.count;
    const auto [positions, normals, identities] = surface_pictures(plan);
    auto outputs = std::to_array<Target>(
        {{.picture = plan.result(positions)},
            {.picture = plan.result(normals)},
            {.picture = plan.result(identities)},
            {.picture = plan.scratch(plan.picture(scheduling_format_rgba32_uint)), .held = true},
            {}});
    const auto depth = plan.result(viewport_surface_role_depths, plan.picture(scheduling_format_depth32_float));
    outputs.back().picture = plan.wanted(viewport_model_role_colors, plan.picture(scheduling_format_rgba16_float));

    auto faces = batched(model,
        {.vertex = "viewport_surface_vertex",
            .fragment = "viewport_surface_fragment",
            .shown = scheduling_access_updated,
            .comparison = std::is_eq(model.section.camera.depth.empty <=> 0.0F) ? scheduling_comparison_greater : scheduling_comparison_less},
        viewport_batch_flags_faces,
        3U);
    const auto cleared = planes > 0U || faces.empty();
    const auto once = [cleared](Drawn step) { return std::views::repeat(step, cleared ? 1U : 0U); };
    const auto steps = std::views::concat(once({.fragment = "viewport_section_open"}),
        batched(model, {.vertex = "viewport_section_count_vertex", .fragment = "viewport_section_count", .held = scheduling_access_updated}, viewport_batch_flags_solids, 3U, std::min(planes, 1U)),
        batched(model,
            {.vertex = "viewport_section_curve_vertex", .fragment = "viewport_section_curve", .held = scheduling_access_updated},
            viewport_batch_flags_curves,
            viewport_section_curve_vertices,
            planes),
        once({.fragment = "viewport_section_fill", .shown = scheduling_access_updated}),
        faces);
    return rendered(std::move(plan), model, outputs, steps, depth);
}

auto layered(const viewport_model& model, const viewport_layers& layers, const scheduling_request& request) -> Plan {
    Plan plan{request, viewport_model_role_picture};
    const auto picture = plan.result(viewport_model_role_picture, plan.picture());
    Reads reads{
        .resources = {plan.supplied(viewport_model_role_scene), plan.supplied(viewport_model_role_nearest)},
        .records = {Record{layers}, listed(borrowed(model.colors, layers.colors), packed_float4{1.0F, 1.0F, 1.0F, 1.0F})}
    };
    const auto held = [&](scheduling_format format) { return Target{.picture = plan.scratch(plan.picture(format)), .held = true}; };
    const std::array outputs{
        Target{.picture = picture},
        held(scheduling_format_rgba32_uint),
        held(scheduling_format_rgba32_uint),
        held(scheduling_format_rgba32_float),
        held(scheduling_format_rgba32_float),
        held(scheduling_format_r32_float)
    };
    auto faces = batched(model, {.vertex = "viewport_surface_vertex", .fragment = "viewport_layers_gather", .held = scheduling_access_updated}, viewport_batch_flags_faces, 3U);
    const auto steps = std::views::concat(faces, std::views::repeat(Drawn{.fragment = "viewport_layers_resolve", .shown = scheduling_access_updated}, faces.empty() ? 0U : 1U));
    return rendered(std::move(plan), model, outputs, steps, Resource::none, std::move(reads));
}

auto planned(const viewport_model& model, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto shown = borrowed(model.shown, model.shown_count);
    const auto count = shown.empty() ? model.bodies : model.shown_count;
    const auto layers = borrowed(model.layers, 1UZ);
    const auto& camera = model.section.camera;
    const auto divides = camera.camera.lens.kind == shading_camera_projection_rectilinear ? 1.0 : 0.0;
    return every(flat("section.camera.camera.lens", camera),
        within("section.camera.depth.reciprocal", camera.depth.reciprocal, divides, divides),
        within("section.camera.depth.empty", camera.depth.empty, 0.0, 1.0),
        counted("batch_count", model.batch_count, model.batches != nullptr, std::numeric_limits<std::uint32_t>::max()),
        counted("layers.colors", layers.empty() ? 0U : layers.front().colors, model.colors != nullptr, 0xFFFFFFFU),
        each_row(layers, [](const viewport_layers& stated, std::uint32_t) static { return entry_within_limits<&viewport_model::layers>(stated, 0U); }),
        within_limits(model))
        .and_then([&] { return within("shown", shown.empty() ? 0U : std::ranges::max(shown), 0.0, model.bodies - 1.0); })
        .and_then([&] {
            return each_row(borrowed(model.batches, model.batch_count), [=](const viewport_batch& batch, std::uint32_t row) {
                return every(within("batches.first", batch.first, 0.0, count - 1.0, row),
                    within("batches.count", batch.count, 1.0, static_cast<double>(count) - batch.first, row),
                    entry_within_limits<&viewport_model::batches>(batch, row));
            });
        })
        .transform([&] { return model.layers != nullptr ? layered(model, *model.layers, request) : surfaced(model, request); });
}

// --- [ANALYSIS]

auto planned(const viewport_measuring& measuring, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto around = 9.0F;
    const auto& measure = measuring.measure;
    return every(flat("measure.camera.camera.lens", measure.camera),
        within("measure.reading", measure.reading, viewport_reading_angle, viewport_reading_light),
        counted("measure.lamps", measure.lamps, measuring.lamps != nullptr, shading_most_lamps),
        within_limits(measuring))
        .transform([&] {
            const auto lit = measure.reading == viewport_reading_light ? static_cast<float>(measure.lamps) : 0.0F;
            return drawn(request,
                viewport_measure_role_picture,
                {.function = "viewport_measured", .weight = measure.reading == viewport_reading_curvature ? around : 1.0F + lit},
                {{.role = viewport_measure_role_scene}, {.role = viewport_measure_role_scene_depths}},
                {Record{measure}, listed(borrowed(measuring.lamps, measure.lamps), shading_light{})});
        });
}

auto planned(const viewport_normal_fit& fit, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return drawn(fit, request, viewport_normal_role_picture, {.function = "viewport_normals_fitted", .weight = 1.0F + static_cast<float>(fit.samples)});
}

// --- [TONES]

auto planned(const viewport_toning& toning, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& table = toning.table;
    return every(flat("table.camera.camera.lens", table.camera),
        within("table.across.tone", table.across.tone, viewport_tone_right, viewport_tone_measure),
        within("table.down.tone", table.down.tone, viewport_tone_right, viewport_tone_measure),
        counted("table.colors", table.colors, toning.colors != nullptr, 0xFFFFFFFU),
        within_limits(toning))
        .transform([&] {
            return drawn(request,
                viewport_tone_role_picture,
                {.function = "viewport_toned", .weight = 1.0F},
                {{.role = viewport_tone_role_table, .any_size = true}, {.role = viewport_tone_role_color}, {.role = viewport_tone_role_measure}, {.role = viewport_tone_role_tint}},
                {Record{table}, listed(borrowed(toning.colors, table.colors), packed_float4{1.0F, 1.0F, 1.0F, 1.0F})});
        });
}

auto planned(const viewport_lighting& lighting, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto taps = 4.0F;
    return drawn(lighting,
        request,
        viewport_lit_role_picture,
        {.function = "viewport_lit", .weight = 1.0F + (2.0F * taps)},
        {{.role = viewport_lit_role_light, .required = true, .any_size = true},
            {.role = viewport_lit_role_light_depths, .required = true, .any_size = true},
            {.role = viewport_lit_role_light_identities, .any_size = true, .format = scheduling_format_rg32_uint},
            {.role = viewport_lit_role_tint},
            {.role = viewport_lit_role_scene}});
}

auto planned(const viewport_relief& relief, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto around = 8.0F;
    const auto rings = std::is_eq(relief.near_radius <=> relief.far_radius) || relief.far_share <= 0.0F || relief.far_share >= 1.0F ? 1.0F : 2.0F;
    return accepted(relief).transform([&] {
        auto shaded = relief;
        shaded.whole = entire(relief.whole, relief.camera);
        return drawn(
            request, viewport_relief_role_picture, {.function = "viewport_relieved", .weight = 1.0F + (around * rings)}, {{.role = viewport_relief_role_color, .required = true}}, {Record{shaded}});
    });
}

// --- [MARKS]

auto place_of(std::span<const double, 3> place) -> Vector3 { return {.x = place[0], .y = place[1], .z = place[2]}; }

auto numbered(double count) -> std::int32_t {
    constexpr auto turn = 0x1p32;
    return static_cast<std::int32_t>(static_cast<std::uint32_t>(count - (std::floor(count / turn) * turn)));
}

auto seated(const viewport_sheet& sheet, Vector3 scene, bool solid) -> Seat {
    const auto across = place_of(sheet.across);
    const auto up = place_of(sheet.up);
    const auto normal = across.cross(up);
    const auto start = place_of(sheet.origin) - scene;
    const auto away = start.dot(normal);
    const auto right = start.dot(across);
    const auto top = start.dot(up);
    return {
        .frame = {.origin = ((solid ? 0.0 : away) * normal).packed(), .across = across.packed(), .up = up.packed()},
        .starts = {solid ? simd_double2{top, away} : simd_double2{}, solid ? simd_double2{right, away} : simd_double2{}, simd_double2{right, top}}
    };
}

auto seated(const viewport_marking& marking) -> Seat {
    const auto corner = [](const shading_camera_lens& lens) static { return simd_double2{double{lens.center.x} - (0.5 * double{lens.size.x}), double{lens.center.y} + (0.5 * double{lens.size.y})}; };
    const auto& marks = marking.marks;
    const auto& lens = marks.camera.camera.lens;
    const simd_double2 density{lens.width / double{lens.size.x}, lens.height / double{lens.size.y}};
    return {.frame = marks.frame, .starts = {simd_double2{}, simd_double2{}, double{marks.pixel} * density * (corner(entire(marking.whole, marks.camera).camera.lens) - corner(lens))}};
}

auto start_of(const shading_hatch_family& family, double period, simd_double2 from, double largest) -> shading_hatch_start {
    constexpr auto turn = 0x1p32;
    const auto angle = double{family.angle};
    const simd_double2 heading{std::cos(angle), std::sin(angle)};
    const simd_double2 side{-heading.y, heading.x};
    const auto row = double{family.spacing} * largest;
    const auto run = period * largest;
    const auto beside_line = simd_dot(from, side);
    const auto line = -std::round(beside_line / row);
    const auto along = simd_dot(from, heading) + (line * largest * double{family.shift});
    const auto repeat = -std::round(along / run);
    const auto travel = (repeat * run) + (line * largest * double{family.shift});
    const auto wave = travel / (row * std::max(double{family.wave}, double{std::numeric_limits<float>::epsilon()}));
    const auto offset = ((beside_line + (line * row)) * side) + ((along + (repeat * run)) * heading);
    return {
        .offset = {static_cast<float>(offset.x), static_cast<float>(offset.y)},
        .line = numbered(line),
        .repeat = numbered(repeat),
        .wave = numbered(std::floor(wave)),
        .share = static_cast<std::uint32_t>(std::min((wave - std::floor(wave)) * turn, turn - 1))
    };
}

auto steps_of(const viewport_marking& marking, std::span<const viewport_mark> entries, std::span<const double> periods) -> double {
    constexpr auto most = 100.0;
    constexpr auto views = 256.0;
    const auto& marks = marking.marks;
    const auto& camera = entire(marking.whole, marks.camera).camera;
    const auto eye = camera.view_to_world.rows[3];
    const auto away = camera.lens.kind == shading_camera_projection_orthographic ? 1.0 : std::hypot(double{eye.x}, double{eye.y}, double{eye.z});
    const auto wide = marks.paper == viewport_paper_screen ? 0.0 : views * (marking.visible > 0.0 ? marking.visible : double{camera.lens.size.y} * away);
    const auto rate = std::log2(double{marks.growth});
    const auto bounded = std::ranges::fold_left(std::views::zip(entries, periods), std::min(std::floor(double{marks.steps}), std::floor(most / rate)), [&](double held, const auto& entry) {
        const auto& [mark, repeat] = entry;
        const auto period = double{marks.unit} * std::max(double{mark.family.spacing}, repeat);
        return period < wide ? std::min(held, std::floor(std::log2(wide / period) / rate)) : held;
    });
    return marks.least > 0.0F ? bounded : 0.0;
}

auto curved(Plan& plan, const scheduling_request& request, const viewport_marks& marks, const shading_hatch_family& family, float period, Resource form) -> imaging::Solved_stripes {
    const auto spacing = std::max(1.0F, marks.least / marks.pixel) * family.spacing;
    const imaging_stripes settings{
        .spacing = spacing,
        .pitch = period / family.spacing,
        .angle = family.angle,
        .crowding = {1.0F, 1.0F},
        .middle = 1.0F,
        .reach = std::max(1.0F, static_cast<float>(std::max(request.width, request.height)) / spacing),
        .tone = {0.0F, 0.0F, 0.0F, 1.0F},
        .course = {.following = 1.0F}
    };
    return imaging::stripes(plan, settings, imaging::Stripe_grid::over(request.width, request.height, std::max(spacing, 4.0F)), {.directions = form}, form);
}

auto planned(const viewport_marking& marking, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& stated = marking.marks;
    const auto entries = borrowed(marking.rows, stated.count);
    const auto sheets = borrowed(marking.sheets, marking.sheet_count);
    const auto fewest = stated.paper == viewport_paper_screen ? 0.0 : 1.0 + (stated.paper == viewport_paper_cut ? 1.0 : 0.0);
    return every(
        flat("marks.camera.camera.lens", stated.camera), within_limits(marking), within("sheet_count", sheets.size(), fewest, 1.0 + double{viewport_section_most_planes} + double{viewport_most_marks}))
        .and_then([&] {
            return data::outcomes::traverse(std::views::zip(std::views::iota(1U, stated.count + 1U), entries), [&](const auto& entry) {
                const auto& [row, mark] = entry;
                const auto period = shading::Hatch_pattern{mark.family}.period;
                return every(entry_within_limits<&viewport_marking::rows>(mark, row),
                    within("rows.sheet", mark.sheet, 0.0, sheets.empty() ? 0.0 : static_cast<double>(sheets.size() - 1U), row),
                    within("rows.family.spacing", mark.family.spacing, least_normal, greatest_finite, row),
                    within("rows.family.lengths", period, least_normal, greatest_finite, row))
                    .transform([period] { return period; });
            });
        })
        .transform([&](const std::vector<double>& periods) {
            const auto steps = steps_of(marking, entries, periods);
            const auto largest = std::pow(double{stated.growth}, steps);
            const auto scene = place_of(marking.scene);
            const bool solid = stated.paper == viewport_paper_model || stated.paper == viewport_paper_cut;
            const auto seat = stated.paper == viewport_paper_screen ? seated(marking) : seated(sheets.front(), scene, solid);
            const auto cuts = sheets | std::views::drop(1) | std::views::transform([&](const viewport_sheet& sheet) { return seated(sheet, scene, false); }) | std::ranges::to<std::vector>();
            const auto sections = cuts | std::views::take(viewport_section_most_planes);
            const auto froms = std::views::concat(seat.starts, sections | std::views::transform([](const Seat& cut) static { return cut.starts.back(); }));
            const auto starts = froms
                                | std::views::transform([&](simd_double2 from) {
                                      return std::views::zip_transform(
                                          [&, from](const viewport_mark& mark, double period) {
                                              const auto origin = mark.sheet > 0U ? cuts[mark.sheet - 1U].starts.back() : from;
                                              return start_of(mark.family, period, origin / double{stated.unit}, largest);
                                          },
                                          entries,
                                          periods);
                                  })
                                | std::views::join
                                | std::ranges::to<std::vector>();
            const auto planes = cuts | std::views::transform(&Seat::frame) | std::ranges::to<std::vector>();
            auto marks = stated;
            marks.frame = seat.frame;
            marks.steps = static_cast<float>(steps);
            Plan plan{request, viewport_mark_role_picture};
            const auto surface = surface_of(plan);
            const auto tone = plan.supplied(viewport_mark_role_tone);
            const bool follows = marks.paper == viewport_paper_surface;
            const auto layer = scheduling::standing_whole(plan.picture(scheduling_format_rgba16_float));
            const auto form = follows ? plan.run({.function = "viewport_bending"}, layer, {.resources = beside(surface), .records = {Record{marks}}}) : Resource::none;
            const auto result = std::ranges::fold_left(std::views::indices(follows ? marks.count : 1U), Resource::none, [&](Resource prior, std::uint32_t index) {
                const auto& mark = entries[index];
                const auto period = static_cast<float>(periods[index]);
                const auto ruled = follows && mark.sheet == 0U ? curved(plan, request, marks, mark.family, period, form) : imaging::Solved_stripes{};
                const auto last = !follows || index + 1U == marks.count;
                return plan.run({.function = "viewport_marked", .weight = follows ? 2.0F : 1.0F + static_cast<float>(marks.count)},
                    last ? plan.picture() : layer,
                    {.resources = beside(surface, {tone, ruled.stripes, ruled.waves, prior}),
                        .records = {Record{marks}, Record{entries}, listed(planes, marks.frame), Record{starts}, Record{index, static_cast<std::uint32_t>(sections.size())}, Record{period}}});
            });
            plan.deliver(viewport_mark_role_picture, result);
            return plan;
        });
}

// --- [TEXTURES]

auto levels_of(Plan& plan, const viewport_texturing& texturing, bool plain) -> imaging::Scored_picture {
    const auto map = texturing.texture.map;
    const auto stored = plane(scheduling_format_any, texturing.columns, texturing.rows);
    const auto whole = plane(scheduling_format_rgba16_float, texturing.columns, texturing.rows);
    const auto levels = leveled_picture(viewport_texture_role_levels, whole);
    const auto read = [=](Plan& made) {
        return made.run({.function = "viewport_texture_read"}, whole, {.resources = {made.required(viewport_texture_role_picture, stored)}, .records = {Record{map}}});
    };
    const bool colored = map == viewport_texture_map_color || map == viewport_texture_map_opaque;
    return colored && !plain ? imaging::kept_scores(plan, read, levels, as_role(viewport_texture_role_table, imaging::score_table(levels)))
                             : imaging::Scored_picture{.scores = prepared_levels(plan, levels, imaging_pyramid_reduction_mean, read), .table = Resource::none};
}

auto starts_of(const viewport_texturing& texturing) -> std::array<viewport_texture_start, 6> {
    const auto& sheet = texturing.sheet;
    const auto across = place_of(sheet.across);
    const auto up = place_of(sheet.up);
    const auto normal = across.cross(up);
    const auto offset = (place_of(texturing.scene) - place_of(sheet.origin)) / double{texturing.texture.tile};
    const std::array<std::array<Vector3, 2>, 6> planes{{{-normal, up}, {normal, up}, {across, -normal}, {across, normal}, {across, up}, {-across, up}}};
    const auto cosine = std::cos(double{texturing.texture.turn});
    const auto sine = std::sin(double{texturing.texture.turn});
    std::array<viewport_texture_start, planes.size()> starts{};
    std::ranges::transform(planes, starts.begin(), [&](const std::array<Vector3, 2>& axes) {
        const auto right = offset.dot(axes[0]);
        const auto top = offset.dot(axes[1]);
        const simd_double2 turned{(cosine * right) + (sine * top), (cosine * top) - (sine * right)};
        const simd_double2 skewed{right - (top / std::numbers::sqrt3), 2 * top / std::numbers::sqrt3};
        const auto rest = [](double place) static { return static_cast<float>(place - std::floor(place)); };
        return viewport_texture_start{.turned = {rest(turned.x), rest(turned.y)}, .ahead = {rest(skewed.x), rest(skewed.y)}, .cell = {numbered(std::floor(skewed.x)), numbered(std::floor(skewed.y))}};
    });
    return starts;
}

auto planned(const viewport_texturing& texturing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto copies = 3.0F;
    const auto& texture = texturing.texture;
    return every(flat("texture.camera.camera.lens", texture.camera), within_limits(texturing), within("texture.map", texture.map, viewport_texture_map_color, viewport_texture_map_signed_normal))
        .transform([&] {
            const auto plain = texture.shifting <= 0.0F && texture.turning <= 0.0F;
            auto laid = texture;
            laid.frame = {.origin = {}, .across = place_of(texturing.sheet.across).packed(), .up = place_of(texturing.sheet.up).packed()};
            Plan plan{request, viewport_texture_role_result};
            const auto [levels, table] = levels_of(plan, texturing, plain);
            plan.output({.function = "viewport_textured", .weight = 1.0F + (plain ? 1.0F : copies)},
                as_role(viewport_texture_role_result, plan.picture()),
                {.resources = beside(surface_of(plan), {levels, table, plan.supplied(viewport_texture_role_under)}), .records = {Record{laid}, Record{starts_of(texturing)}}});
            return plan;
        });
}

auto planned(const viewport_board& board, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return drawn(board,
        request,
        viewport_board_role_result,
        {.function = "viewport_boarded", .weight = 1.0F},
        {{.role = viewport_board_role_picture, .required = true, .any_size = true}, {.role = viewport_board_role_scene}, {.role = viewport_board_role_nearest}});
}

// --- [VISIBILITY]

auto rounds_of(shading_visibility_filter filter, const scheduling_request& request) {
    constexpr auto widest = 2.0;
    const auto stride = std::min(double{filter.stride}, double{filter.pixel} * std::max(request.width, request.height));
    const auto wide = stride / (widest * double{filter.pixel});
    const auto count = std::max(std::ceil(0.5 * std::log2(1.0 + (3.0 * wide * wide))), 1.0);
    const auto finest = std::sqrt(3.0 / (std::exp2(2.0 * count) - 1.0));
    return std::views::indices(static_cast<std::uint32_t>(count)) | std::views::transform([=](std::uint32_t round) {
        const auto share = finest * std::exp2(round);
        return shading_visibility_filter{
            .smoothing = static_cast<float>(double{filter.smoothing} * share),
            .normal_power = static_cast<float>(double{filter.normal_power} / (share * share)),
            .stride = static_cast<float>(stride * share),
            .pixel = filter.pixel
        };
    });
}

auto planned(const viewport_occlusion& occlusion, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return accepted(occlusion).transform([&] {
        Plan plan{request, viewport_occlusion_role_picture};
        const auto surface = surface_of(plan);
        const auto light = plan.wants(viewport_occlusion_role_bounced) ? plan.supplied(viewport_occlusion_role_light) : Resource::none;
        const auto searched = plan.run({.function = "viewport_occluded", .weight = static_cast<float>(occlusion.occlusion.slices) * static_cast<float>(occlusion.occlusion.steps)},
            std::array{
                as_role(viewport_occlusion_role_shares, plan.picture(scheduling_format_rgba16_float)),
                wanted_picture(plan, viewport_occlusion_role_open, scheduling_format_rgba16_float),
                wanted_picture(plan, viewport_occlusion_role_bounced, scheduling_format_rgba16_float)
            },
            {.resources = beside(surface, {light}), .records = {Record{occlusion}}});
        const auto rounds = rounds_of(occlusion.filter, request);
        const auto last = static_cast<std::uint32_t>(rounds.size() - 1UZ);
        const auto settings = [&](std::uint32_t round) {
            auto smoothed = occlusion;
            smoothed.filter = rounds[round];
            return std::vector{Record{smoothed}, Record{last - round}};
        };
        const auto shares = std::ranges::fold_left(std::views::indices(last), searched.front(), [&](Resource before, std::uint32_t round) {
            return plan.run(
                {.function = "viewport_occlusion_filtered"}, plan.picture(scheduling_format_rgba16_float), {.resources = beside(surface, {before, Resource::none}), .records = settings(round)});
        });
        plan.output({.function = "viewport_occlusion_filtered"},
            as_role(viewport_occlusion_role_picture, plan.picture()),
            {.resources = beside(surface, {shares, plan.supplied(viewport_occlusion_role_scene)}), .records = settings(last)});
        return plan;
    });
}

auto planned(const viewport_shadow& shadow, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return drawn(shadow,
        request,
        viewport_shadow_role_picture,
        {.function = "viewport_shadowed", .weight = static_cast<float>(shadow.samples) * static_cast<float>(shadow.contact.steps)},
        {{.role = viewport_shadow_role_scene}});
}

auto planned(const viewport_reflection& reflection, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return accepted(reflection).transform([&] {
        Plan plan{request, viewport_reflection_role_picture};
        const auto surface = surface_of(plan);
        const auto meters = plan.picture(scheduling_format_r32_float);
        const auto distances = plan.run({.function = "viewport_distances"}, meters, {.resources = beside(surface), .records = {Record{reflection.camera}}});
        const auto nearest = imaging::leveled(plan, distances, meters, imaging_pyramid_level_slots, {.reduction = imaging_pyramid_reduction_least});
        const auto blurred = imaging::leveled(plan,
            plan.required(viewport_reflection_role_scene, plan.picture()),
            plan.picture(scheduling_format_rgba16_float),
            reflection.roughness > 0.0F ? std::uint32_t{imaging_pyramid_level_slots} : 1U,
            {.reduction = imaging_pyramid_reduction_mean});
        plan.output({.function = "viewport_reflected", .weight = reflection.steps},
            as_role(viewport_reflection_role_picture, plan.picture()),
            {.resources = beside(surface, {nearest, blurred}), .records = {Record{reflection}}});
        return plan;
    });
}

// --- [TERRAIN]

auto overhead(const viewport_plane& frame) -> shading_camera_view {
    const auto& [origin, across, up] = frame;
    const auto normal = simd_cross(simd_float3{across.x, across.y, across.z}, simd_float3{up.x, up.y, up.z});
    return {
        .camera =
            {.view_to_world = {.rows = {{across.x, across.y, across.z, 0}, {up.x, up.y, up.z, 0}, {normal.x, normal.y, normal.z, 0}, {origin.x, origin.y, origin.z, 1}}},
                .lens = {.kind = shading_camera_projection_orthographic, .width = 1, .height = 1, .size = {1, 1}}},
        .depth = {.scale = 1}
    };
}

auto planned(const viewport_water_lines& water, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(within_limits(water), scheduling::sized(request, std::numeric_limits<std::int16_t>::max())).transform([&] {
        Plan plan{request, viewport_water_role_field};
        const auto heights = plan.required(viewport_water_role_heights, plan.picture());
        auto land = imaging::texels_above(0U, water.shore);
        land.second = land.first;
        land.complement = 1U;
        land.texel_size = water.cell;
        const auto distance = imaging::Nearest_sites::of(plan, land, heights, request.width, request.height).field(plan, plan.picture(scheduling_format_rgba32_float));
        plan.output({.function = "viewport_water_lines_numbered"},
            as_role(viewport_water_role_field, plan.picture(scheduling_format_r32_float)),
            {.resources = {distance, heights}, .records = {Record{water}}, .reached = scheduling::everywhere});
        return plan;
    });
}

auto planned(const viewport_hachures& strokes, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto room = std::uint64_t{strokes.steps} + 1U;
    const auto capacity = std::numeric_limits<std::uint32_t>::max() / room;
    Plan plan{request, viewport_hachure_role_paths};
    const auto draw = [&] {
        const auto heights = plan.required(viewport_hachure_role_heights, plan.picture());
        const auto starts = plan.required(viewport_hachure_role_starts, buffer<viewport_hachure>(strokes.count));
        const std::array written{as_role(viewport_hachure_role_paths, buffer<vector_ribbon_path>(strokes.count)), as_role(viewport_hachure_role_joints, buffer<vector_joint>(strokes.count * room))};
        plan.output({.function = "viewport_terrain_hachures", .grid = {strokes.count, 1U, 1U}, .weight = static_cast<float>(strokes.steps)},
            written,
            {.resources = {heights, starts}, .records = {Record{strokes}}, .reached = scheduling::everywhere});
        return std::move(plan);
    };
    return every(within_limits(strokes), within("count", strokes.count, 0U, capacity)).transform([&] { return strokes.count != 0U ? draw() : std::move(plan); });
}

auto planned(const viewport_terrain_view& view, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(counted("exposure.suns", view.exposure.suns, view.suns != nullptr, viewport_exposure_most_total),
        within("exposure.rays", view.exposure.rays, 0.0, viewport_exposure_most_total),
        within_limits(view, view.terrain, view.columns, view.rows))
        .transform([&] {
            Plan plan{request, viewport_terrain_role_positions};
            const auto stored = plane(scheduling_format_any, view.columns, view.rows);
            const auto heights = plan.required(viewport_terrain_role_heights, stored);
            const auto peaks = plane(scheduling_format_r32_float, view.columns, view.rows);
            const auto ceilings = prepared_levels(plan, leveled_picture(viewport_terrain_role_ceilings, peaks), imaging_pyramid_reduction_greatest, [=](Plan& made) {
                return made.run({.function = "viewport_terrain_ceiling"}, peaks, {.resources = {made.required(viewport_terrain_role_heights, stored)}});
            });
            const Record ground{view.terrain};

            // --- [SURFACES]

            const bool mapped = view.mapped != 0U;
            const auto surface = plan.run({.function = "viewport_terrain_drawn", .weight = mapped ? 1.0F : static_cast<float>(view.terrain.steps)},
                surface_pictures(plan, true),
                {.resources = {heights, mapped ? Resource::none : ceilings}, .records = {ground}});

            // --- [EXPOSURE]

            const bool stands = plan.holds(viewport_terrain_role_positions) && !plan.holds(viewport_terrain_role_normals);
            const auto normals = stands ? Resource::none : surface[1];
            const auto suns = borrowed(view.suns, view.exposure.suns);
            const auto whole = suns.empty() ? view.exposure.rays : view.exposure.suns;
            const auto rounds = std::max((whole + viewport_exposure_most_rays - 1U) / viewport_exposure_most_rays, 1U);
            const auto camera = mapped ? overhead(view.terrain.plane) : view.exposure.camera;
            const auto sum = plan.picture(scheduling_format_rg32_float);
            const auto total = std::ranges::fold_left(std::views::indices(rounds), plan.supplied(viewport_terrain_role_before), [&](Resource before, std::uint32_t round) {
                const auto first = round * viewport_exposure_most_rays;
                const auto count = std::min(whole - first, std::uint32_t{viewport_exposure_most_rays});
                auto pass = view.exposure;
                pass.camera = camera;
                pass.suns = suns.empty() ? 0U : count;
                pass.rays = count;
                pass.sequence += first;
                const auto exposure = round + 1U == rounds ? as_role(viewport_terrain_role_exposure, sum) : scheduling_resource{};
                return plan.run({.function = "viewport_terrain_exposed", .weight = static_cast<float>(count) * static_cast<float>(view.terrain.steps)},
                    std::array{exposure, sum},
                    {.resources = {surface[0], normals, Resource::none, Resource::none, before, heights, ceilings},
                        .records = {Record{pass}, ground, listed(suns | std::views::drop(first) | std::views::take(count), viewport_sun{})}})[1];
            });
            plan.deliver(viewport_terrain_role_total, total);
            return plan;
        });
}

// --- [LINES]

auto planned(const viewport_drawing& drawing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto most = std::numeric_limits<std::uint32_t>::max() - 1.0;
    const auto& lines = drawing.lines;
    return every(flat("lines.section.camera.camera.lens", lines.section.camera),
        counted("lines.levels", lines.levels, drawing.levels != nullptr, viewport_most_levels),
        within("lines.edges", lines.edges, lines.triangles > 0U ? 0.0 : 1.0, most),
        within("lines.triangles", lines.triangles, 0.0, most - lines.edges),
        within("lines.vertices", static_cast<double>(lines.vertices) * lines.pens, 1.0, most),
        within_limits(drawing))
        .transform([&] {
            const auto entries = lines.edges + (lines.levels > 0U || lines.edges == 0U ? lines.triangles : 0U);
            Plan plan{request, viewport_drawing_role_ribbons};
            const Record settings{lines};
            const Record pens{borrowed(drawing.pens, lines.pens)};

            // --- [SEGMENTS]

            const auto bodies = plan.required(viewport_drawing_role_bodies, buffer<viewport_body>(lines.bodies));
            const auto topologies = plan.required(viewport_drawing_role_topologies, buffer<viewport_topology>(lines.bodies));
            const std::vector model{settings, pens, listed(borrowed(drawing.levels, lines.levels), viewport_level{})};
            const auto each_entry = [&](const char* function) { return scheduling_pass{.function = function, .grid = {entries, 1U, 1U}, .cut = scheduling_axis_flags_x}; };
            const auto counts = plan.run(each_entry("viewport_lines_counted"), scheduling::counts(entries), {.resources = {bodies, topologies}, .records = model});
            const auto segments = Rows{plan, entries}.summed(counts, lines.segments, std::max(3U, lines.levels * viewport_most_steps));
            const auto loose =
                plan.run(each_entry("viewport_lines_found"), buffer<viewport_segment>(lines.segments), {.resources = {segments.starts, segments.count, bodies, topologies}, .records = model});

            // --- [CHAINS]

            const auto table = 4U * std::bit_ceil(lines.segments);
            const Record last{table - 1U};
            const auto junctions = plan.scratch(buffer<viewport_junction>(table, true));
            segments.update({.function = "viewport_line_junctions"}, junctions, {.resources = {loose, topologies}, .records = {settings, last}});
            const auto links = segments.run(
                {.function = "viewport_line_links"}, buffer<Chain_link>(lines.segments), {.resources = {loose, junctions, segments.starts, bodies, topologies}, .records = {settings, last}});
            const auto chained = vector::chained(segments, links, lines.segments, true);
            const auto& contours = chained.rows;
            const auto ordered =
                segments.run({.function = "viewport_line_order"}, as_role(viewport_drawing_role_segments, buffer<viewport_segment>(lines.segments)), {.resources = {loose, chained.places}});

            // --- [SAMPLES]

            const auto lengths = segments.run({.function = "viewport_line_sample_counts"}, scheduling::counts(lines.segments), {.resources = {ordered}, .records = {settings}});
            const auto sampled = segments.summed(lengths, lines.samples, viewport_most_samples);
            const auto samples = sampled.run({.function = "viewport_line_samples"},
                buffer<viewport_line_sample>(lines.samples),
                {.resources =
                        {ordered,
                            sampled.starts,
                            segments.count,
                            bodies,
                            plan.supplied(viewport_surface_role_positions),
                            plan.supplied(viewport_surface_role_identities, plan.picture(scheduling_format_rg32_uint)),
                            plan.supplied(viewport_surface_role_depths)},
                    .records = {settings}});

            // --- [JOINTS]

            const auto pieces = segments.run(
                {.function = "viewport_line_joint_counts"}, scheduling::counts(lines.segments), {.resources = {ordered, sampled.starts, chained.contours, sampled.count}, .records = {settings}});
            const auto joined = segments.summed(pieces, lines.joints, viewport_most_samples + 1U);
            const auto joints = joined.run({.function = "viewport_line_joint_rows"},
                as_role(viewport_drawing_role_joints, buffer<vector_joint>(lines.joints)),
                {.resources = {ordered, sampled.starts, joined.starts, samples, segments.count}, .records = {settings}});
            const auto paths =
                contours.run({.function = "viewport_line_paths"}, as_role(viewport_drawing_role_paths, buffer<vector_ribbon_path>(lines.segments)), {.resources = {chained.contours, joined.starts}});
            const auto steps = joined.run({.function = "vector_length_steps", .cut = scheduling_axis_flags_x}, scheduling::counts(lines.joints), {.resources = {joints}});
            contours.update({.function = "vector_length_starts", .cut = scheduling_axis_flags_x}, steps, {.resources = {paths, joined.count}});
            plan.deliver(viewport_drawing_role_distances, vector::restarting_sums(plan, steps, lines.joints, joined.count, buffer<float>(lines.joints)));

            // --- [RUNS]

            const auto states = sampled.run({.function = "viewport_line_states"},
                std::array{scheduling::counts(lines.samples), scheduling::counts(lines.samples), buffer<std::uint32_t>(lines.segments, true)},
                {.resources = {samples, ordered, sampled.starts, chained.contours, segments.count, joined.count}, .records = {settings, pens}});
            contours.update({.function = "viewport_line_rounds"}, states[1], {.resources = {states[2], states[0], sampled.starts, chained.contours, joined.count}});
            const auto parted = sampled.summed(states[1], lines.ribbons, 2U, 2U);
            sampled.output({.function = "viewport_line_ribbons"},
                as_role(viewport_drawing_role_ribbons, buffer<vector_ribbon>(lines.ribbons)),
                {.resources = {states[0], parted.starts, samples, ordered, sampled.starts, joined.starts, chained.contours, segments.count, parted.count}, .records = {settings, pens}});
            plan.output({.function = "viewport_line_totals", .grid = {1U, 1U, 1U}},
                as_role(viewport_drawing_role_counts, buffer<viewport_line_counts>()),
                {.resources = {segments.count, contours.count, sampled.count, joined.count, parted.count}});
            return plan;
        });
}

}

// --- [INTERFACE]

SCHEDULING_PLAN(viewport_model, viewport_model, model)
SCHEDULING_PLAN(viewport_measure, viewport_measuring, measuring)
SCHEDULING_PLAN(viewport_normal, viewport_normal_fit, fit)
SCHEDULING_PLAN(viewport_tone, viewport_toning, toning)
SCHEDULING_PLAN(viewport_lit, viewport_lighting, lighting)
SCHEDULING_PLAN(viewport_texture, viewport_texturing, texturing)
SCHEDULING_PLAN(viewport_board, viewport_board, board)
SCHEDULING_PLAN(viewport_relief, viewport_relief, relief)
SCHEDULING_PLAN(viewport_mark, viewport_marking, marking)
SCHEDULING_PLAN(viewport_occlusion, viewport_occlusion, occlusion)
SCHEDULING_PLAN(viewport_shadow, viewport_shadow, shadow)
SCHEDULING_PLAN(viewport_reflection, viewport_reflection, reflection)
SCHEDULING_PLAN(viewport_water_lines, viewport_water_lines, water)
SCHEDULING_PLAN(viewport_hachures, viewport_hachures, strokes)
SCHEDULING_PLAN(viewport_terrain, viewport_terrain_view, view)
SCHEDULING_PLAN(viewport_drawing, viewport_drawing, drawing)

}
