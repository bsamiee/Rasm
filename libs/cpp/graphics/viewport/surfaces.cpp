#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <compare>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <initializer_list>
#include <iterator>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/imaging/analysis/pyramids.hxx"
#include "graphics/imaging/analysis/scores.hxx"
#include "graphics/imaging/analysis/stripes.h"
#include "graphics/imaging/analysis/stripes.hxx"
#include "graphics/scheduling/limits.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/camera.h"
#include "graphics/shading/fields/strokes.h"
#include "graphics/shading/fields/strokes.hxx"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/vectors.hxx"
#include "graphics/shading/visibility.h"
#include "marks.h"
#include "measures.h"
#include "model.h"
#include "plans.h"
#include "textures.h"
#include "tones.h"
#include "view.h"
#include "visibility.h"

namespace graphics::viewport {

namespace {

using graphics::shading::Vector3;

using data::outcomes::borrowed;
using scheduling::as_role;
using scheduling::each_row;
using scheduling::entry_within_limits;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::listed;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;
using scheduling::within_limits;

// --- [TYPES] ---------------------------------------------------------------------------

struct Kernel {
    const char* function{};
    std::uint32_t result{};
    float weight{1};
};

struct Picture {
    std::uint32_t role{};
    bool required{};
    bool any_size{};
    scheduling_format format{scheduling_format_any};
};

struct Seat {
    viewport_plane plane{};
    std::vector<simd_double2> starts{std::vector<simd_double2>(3U)};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto flat(scheduling::Control_name control, const shading_camera_view& camera) -> std::expected<void, scheduling_refusal> {
    return within(control, shading_camera_matrices_of(camera).exact, 1.0, 1.0);
}

auto entire(const shading_camera_view& whole, const shading_camera_view& camera) -> shading_camera_view { return whole.camera.lens.width != 0U ? whole : camera; }

auto surface_of(Plan& plan) -> std::vector<Resource> {
    const auto depths = plan.supplied(viewport_surface_role_depths);
    return {
        depths != Resource::none ? plan.supplied(viewport_surface_role_positions) : plan.required(viewport_surface_role_positions, plan.picture(scheduling_format_any)),
        plan.supplied(viewport_surface_role_normals),
        plan.supplied(viewport_surface_role_identities, plan.picture(scheduling_format_rg32_uint)),
        depths
    };
}

auto beside(std::vector<Resource> surface, std::initializer_list<Resource> pictures) -> std::vector<Resource> {
    surface.append_range(pictures);
    return surface;
}

auto drawn(const scheduling_request& request, const Kernel& kernel, std::initializer_list<Picture> pictures, std::vector<Record> records) -> Plan {
    Plan plan{request, kernel.result};
    auto resources = surface_of(plan);
    std::ranges::transform(pictures, std::back_inserter(resources), [&](const Picture& picture) {
        const auto content = picture.any_size ? scheduling::any_size(plan.picture(picture.format)) : plan.picture(picture.format);
        return picture.required ? plan.required(picture.role, content) : plan.supplied(picture.role, content);
    });
    plan.output(
        {.function = kernel.function, .weight = kernel.weight}, as_role(kernel.result, plan.picture(scheduling_format_any)), {.resources = std::move(resources), .records = std::move(records)});
    return plan;
}

// --- [ANALYSIS]

auto planned(const viewport_measuring& measuring, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto around = 9.0F;
    const auto& measure = measuring.measure;
    return every(flat("measure.camera.camera.lens", measure.camera),
        within("measure.reading", measure.reading, viewport_reading_angle, viewport_reading_light),
        within("measure.lamps", measure.lamps, 0.0, measuring.lamps != nullptr ? double{shading_most_lamps} : 0.0),
        within_limits(measuring))
        .transform([&] {
            const auto lit = measure.reading == viewport_reading_light ? static_cast<float>(measure.lamps) : 0.0F;
            return drawn(request,
                {.function = "viewport_measured", .result = viewport_measure_role_picture, .weight = measure.reading == viewport_reading_curvature ? around : 1.0F + lit},
                {{.role = viewport_measure_role_scene}, {.role = viewport_measure_role_scene_depths}},
                {Record{measure}, listed(borrowed(measuring.lamps, measure.lamps), shading_light{})});
        });
}

auto planned(const viewport_normal_fit& fit, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(flat("camera.camera.lens", fit.camera), within_limits(fit)).transform([&] {
        return drawn(request, {.function = "viewport_normals_fitted", .result = viewport_normal_role_picture, .weight = 1.0F + static_cast<float>(fit.samples)}, {}, {Record{fit}});
    });
}

// --- [TONES]

auto planned(const viewport_toning& toning, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& table = toning.table;
    return every(flat("table.camera.camera.lens", table.camera),
        within("table.across.tone", table.across.tone, viewport_tone_right, viewport_tone_measure),
        within("table.down.tone", table.down.tone, viewport_tone_right, viewport_tone_measure),
        within("table.colors", table.colors, 0.0, toning.colors != nullptr ? 0xFFFFFFF : 0.0),
        within_limits(toning))
        .transform([&] {
            const auto colors = borrowed(static_cast<const float*>(__builtin_assume_aligned(toning.colors, alignof(float))), 4UZ * table.colors);
            return drawn(request,
                {.function = "viewport_toned", .result = viewport_tone_role_picture},
                {{.role = viewport_tone_role_table, .any_size = true}, {.role = viewport_tone_role_color}, {.role = viewport_tone_role_measure}, {.role = viewport_tone_role_tint}},
                {Record{table}, listed(colors, std::array{1.0F, 1.0F, 1.0F, 1.0F})});
        });
}

auto planned(const viewport_lighting& lighting, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto taps = 4.0F;
    return every(flat("camera.camera.lens", lighting.camera), within_limits(lighting)).transform([&] {
        return drawn(request,
            {.function = "viewport_lit", .result = viewport_lit_role_picture, .weight = 1.0F + (2.0F * taps)},
            {{.role = viewport_lit_role_light, .required = true, .any_size = true},
                {.role = viewport_lit_role_light_depths, .required = true, .any_size = true},
                {.role = viewport_lit_role_light_identities, .any_size = true, .format = scheduling_format_rg32_uint},
                {.role = viewport_lit_role_tint},
                {.role = viewport_lit_role_scene}},
            {Record{lighting}});
    });
}

auto planned(const viewport_relief& relief, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto around = 8.0F;
    const auto rings = std::is_eq(relief.near_radius <=> relief.far_radius) || relief.far_share <= 0.0F || relief.far_share >= 1.0F ? 1.0F : 2.0F;
    return every(flat("camera.camera.lens", relief.camera), within_limits(relief)).transform([&] {
        auto shaded = relief;
        shaded.whole = entire(relief.whole, relief.camera);
        return drawn(request,
            {.function = "viewport_relieved", .result = viewport_relief_role_picture, .weight = 1.0F + (around * rings)},
            {{.role = viewport_relief_role_color, .required = true}},
            {Record{shaded}});
    });
}

// --- [MARKS]

auto place_of(std::span<const double, 3> place) -> Vector3 { return {place[0], place[1], place[2]}; }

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
    const viewport_plane plane{.origin = ((solid ? 0.0 : away) * normal).packed(), .across = across.packed(), .up = up.packed()};
    return {.plane = plane, .starts = solid ? std::vector{simd_double2{top, away}, simd_double2{right, away}, simd_double2{right, top}} : std::vector{simd_double2{right, top}}};
}

auto seated(const viewport_marking& marking) -> Seat {
    const auto corner = [](const shading_camera_lens& lens) static { return simd_double2{double{lens.center.x} - (0.5 * double{lens.size.x}), double{lens.center.y} + (0.5 * double{lens.size.y})}; };
    const auto& marks = marking.marks;
    const auto& lens = marks.camera.camera.lens;
    const simd_double2 density{lens.width / double{lens.size.x}, lens.height / double{lens.size.y}};
    return {.plane = marks.frame, .starts = {double{marks.pixel} * density * (corner(entire(marking.whole, marks.camera).camera.lens) - corner(lens))}};
}

auto start_of(const shading_hatch_family& family, double period, simd_double2 from, double largest) -> shading_hatch_start {
    constexpr auto turn = 0x1p32;
    const auto angle = double{family.angle};
    const simd_double2 heading{std::cos(angle), std::sin(angle)};
    const simd_double2 side{-heading.y, heading.x};
    const auto row = double{family.spacing} * largest;
    const auto run = period * largest;
    const auto beside = simd_dot(from, side);
    const auto line = -std::round(beside / row);
    const auto along = simd_dot(from, heading) + (line * largest * double{family.shift});
    const auto repeat = -std::round(along / run);
    const auto travel = (repeat * run) + (line * largest * double{family.shift});
    const auto wave = travel / (row * std::max(double{family.wave}, double{std::numeric_limits<float>::epsilon()}));
    const auto offset = ((beside + (line * row)) * side) + ((along + (repeat * run)) * heading);
    return {
        .offset = {static_cast<float>(offset.x), static_cast<float>(offset.y)},
        .line = numbered(line),
        .repeat = numbered(repeat),
        .wave = numbered(std::floor(wave)),
        .share = static_cast<std::uint32_t>(std::min((wave - std::floor(wave)) * turn, turn - 1))
    };
}

auto height_of(const viewport_marking& marking) -> double {
    const auto camera = entire(marking.whole, marking.marks.camera).camera;
    const auto eye = camera.view_to_world.rows[3];
    const auto away = camera.lens.kind == shading_camera_projection_orthographic ? 1.0 : std::hypot(double{eye.x}, double{eye.y}, double{eye.z});
    return marking.visible > 0 ? marking.visible : double{camera.lens.size.y} * away;
}

auto steps_of(const viewport_marking& marking, std::span<const double> periods) -> double {
    constexpr auto most = 100.0;
    constexpr auto views = 256.0;
    const auto& marks = marking.marks;
    const auto rate = std::log2(double{marks.growth});
    const auto wide = marks.paper == viewport_paper_screen ? 0.0 : views * height_of(marking);
    const auto bounded =
        std::ranges::fold_left(std::views::zip(borrowed(marking.rows, marks.count), periods), std::min(std::floor(double{marks.steps}), std::floor(most / rate)), [&](double held, const auto& entry) {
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
    const auto rows = borrowed(marking.rows, stated.count);
    const auto sheets = borrowed(marking.sheets, marking.sheet_count);
    const auto fewest = stated.paper == viewport_paper_screen ? 0.0 : 1.0 + (stated.paper == viewport_paper_cut ? 1.0 : 0.0);
    return every(
        flat("marks.camera.camera.lens", stated.camera), within_limits(marking), within("sheet_count", sheets.size(), fewest, 1.0 + double{viewport_section_most_planes} + double{viewport_most_marks}))
        .and_then([&] {
            return each_row(rows, [&](const viewport_mark& mark, std::uint32_t row) {
                return every(entry_within_limits<&viewport_marking::rows>(mark, row),
                    within("rows.sheet", mark.sheet, 0.0, sheets.empty() ? 0.0 : static_cast<double>(sheets.size() - 1U), row),
                    within("rows.family.spacing", mark.family.spacing, least_normal, greatest_finite, row),
                    within("rows.family.lengths", shading::Hatch_pattern{mark.family}.period, least_normal, greatest_finite, row));
            });
        })
        .transform([&] {
            const auto periods = rows | std::views::transform([](const viewport_mark& mark) static { return shading::Hatch_pattern{mark.family}.period; }) | std::ranges::to<std::vector>();
            const auto steps = steps_of(marking, periods);
            const auto largest = std::pow(double{stated.growth}, steps);
            const auto scene = place_of(marking.scene);
            const bool solid = stated.paper == viewport_paper_model || stated.paper == viewport_paper_cut;
            const auto frame = stated.paper == viewport_paper_screen ? seated(marking) : seated(sheets.front(), scene, solid);
            const auto cuts = sheets | std::views::drop(1) | std::views::transform([&](const viewport_sheet& sheet) { return seated(sheet, scene, false); }) | std::ranges::to<std::vector>();
            const auto padding = std::vector<simd_double2>(3U - frame.starts.size());
            const auto sections = cuts | std::views::take(viewport_section_most_planes);
            const auto froms = std::views::concat(padding, frame.starts, sections | std::views::transform(&Seat::starts) | std::views::join);
            const auto starts = froms
                                | std::views::transform([&](simd_double2 from) {
                                      return std::views::zip_transform(
                                          [&, from](const viewport_mark& mark, double period) {
                                              const auto origin = mark.sheet > 0U ? cuts[mark.sheet - 1U].starts.front() : from;
                                              return start_of(mark.family, period, origin / double{stated.unit}, largest);
                                          },
                                          rows,
                                          periods);
                                  })
                                | std::views::join
                                | std::ranges::to<std::vector>();
            const auto planes = cuts | std::views::transform(&Seat::plane) | std::ranges::to<std::vector>();
            auto marks = stated;
            marks.frame = frame.plane;
            marks.steps = static_cast<float>(steps);
            Plan plan{request, viewport_mark_role_picture};
            const auto surface = surface_of(plan);
            const auto tone = plan.supplied(viewport_mark_role_tone);
            const bool follows = marks.paper == viewport_paper_surface;
            const auto layer = scheduling::standing_whole(plan.picture(scheduling_format_rgba16_float));
            const auto form = follows ? plan.run({.function = "viewport_bending"}, layer, {.resources = surface, .records = {Record{marks}}}) : Resource::none;
            const auto result = std::ranges::fold_left(std::views::indices(follows ? marks.count : 1U), Resource::none, [&](Resource prior, std::uint32_t index) {
                const auto& mark = rows[index];
                const auto period = static_cast<float>(periods[index]);
                const auto ruled = follows && mark.sheet == 0U ? curved(plan, request, marks, mark.family, period, form) : imaging::Solved_stripes{};
                const auto last = !follows || index + 1U == marks.count;
                return plan.run({.function = "viewport_marked", .weight = follows ? 2.0F : 1.0F + static_cast<float>(marks.count)},
                    last ? plan.picture(scheduling_format_any) : layer,
                    {.resources = beside(surface, {tone, ruled.stripes, ruled.waves, prior}),
                        .records = {Record{marks}, Record{rows}, listed(planes, marks.frame), Record{starts}, Record{index, static_cast<std::uint32_t>(sections.size())}, Record{period}}});
            });
            plan.deliver(viewport_mark_role_picture, result);
            return plan;
        });
}

// --- [TEXTURES]

auto levels_of(Plan& plan, const viewport_texturing& texturing, bool plain) -> imaging::Scored_picture {
    const auto map = texturing.texture.map;
    const auto stored = scheduling::plane(scheduling_format_any, texturing.columns, texturing.rows);
    const auto whole = scheduling::plane(scheduling_format_rgba16_float, texturing.columns, texturing.rows);
    auto levels = as_role(viewport_texture_role_levels, whole);
    levels.levels = static_cast<std::uint32_t>(std::bit_width(std::max(texturing.columns, texturing.rows)));
    const auto read = [=](Plan& made) {
        return made.run({.function = "viewport_texture_read"}, whole, {.resources = {made.required(viewport_texture_role_picture, stored)}, .records = {Record{map}}});
    };
    const auto mixed = [&] {
        const auto made = [=](Plan& apart) { return imaging::leveled(apart, read(apart), levels, levels.levels, {.reduction = imaging_pyramid_reduction_mean}); };
        return imaging::Scored_picture{.scores = plan.prepared(viewport_texture_role_levels, levels, made), .table = Resource::none};
    };
    const bool colored = map == viewport_texture_map_color || map == viewport_texture_map_opaque;
    return colored && !plain ? imaging::kept_scores(plan, read, levels, as_role(viewport_texture_role_table, imaging::score_table(levels))) : mixed();
}

auto starts_of(const viewport_texturing& texturing) -> std::vector<viewport_texture_start> {
    const auto& sheet = texturing.sheet;
    const auto across = place_of(sheet.across);
    const auto up = place_of(sheet.up);
    const auto normal = across.cross(up);
    const auto offset = (place_of(texturing.scene) - place_of(sheet.origin)) / double{texturing.texture.tile};
    const std::array<std::array<Vector3, 2>, 6> planes{{{-normal, up}, {normal, up}, {across, -normal}, {across, normal}, {across, up}, {-across, up}}};
    const auto cosine = std::cos(double{texturing.texture.turn});
    const auto sine = std::sin(double{texturing.texture.turn});
    return planes | std::views::transform([&](const std::array<Vector3, 2>& plane) {
        const auto right = offset.dot(plane[0]);
        const auto top = offset.dot(plane[1]);
        const simd_double2 turned{(cosine * right) + (sine * top), (cosine * top) - (sine * right)};
        const simd_double2 skewed{right - (top / std::numbers::sqrt3), 2 * top / std::numbers::sqrt3};
        const auto rest = [](double place) static { return static_cast<float>(place - std::floor(place)); };
        return viewport_texture_start{.turned = {rest(turned.x), rest(turned.y)}, .ahead = {rest(skewed.x), rest(skewed.y)}, .cell = {numbered(std::floor(skewed.x)), numbered(std::floor(skewed.y))}};
    }) | std::ranges::to<std::vector>();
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
                as_role(viewport_texture_role_result, plan.picture(scheduling_format_any)),
                {.resources = beside(surface_of(plan), {levels, table, plan.supplied(viewport_texture_role_under)}), .records = {Record{laid}, Record{starts_of(texturing)}}});
            return plan;
        });
}

auto planned(const viewport_board& board, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(flat("camera.camera.lens", board.camera), within_limits(board)).transform([&] {
        return drawn(request,
            {.function = "viewport_boarded", .result = viewport_board_role_result},
            {{.role = viewport_board_role_picture, .required = true, .any_size = true}, {.role = viewport_board_role_scene}, {.role = viewport_board_role_nearest}},
            {Record{board}});
    });
}

// --- [VISIBILITY]

auto rounds_of(const shading_visibility_filter& filter, const scheduling_request& request) -> std::vector<shading_visibility_filter> {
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
    }) | std::ranges::to<std::vector>();
}

auto planned(const viewport_occlusion& occlusion, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(flat("camera.camera.lens", occlusion.camera), within_limits(occlusion)).transform([&] {
        Plan plan{request, viewport_occlusion_role_picture};
        const auto surface = surface_of(plan);
        const auto plane = [&](viewport_occlusion_role role) { return as_role(role, plan.picture(scheduling_format_rgba16_float)); };
        const auto asked = [&](viewport_occlusion_role role) { return plan.wants(role) ? plane(role) : scheduling_resource{}; };
        const auto light = plan.wants(viewport_occlusion_role_bounced) ? plan.supplied(viewport_occlusion_role_light) : Resource::none;
        const auto searched = plan.run({.function = "viewport_occluded", .weight = static_cast<float>(occlusion.occlusion.slices) * static_cast<float>(occlusion.occlusion.steps)},
            std::array{plane(viewport_occlusion_role_shares), asked(viewport_occlusion_role_open), asked(viewport_occlusion_role_bounced)},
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
            as_role(viewport_occlusion_role_picture, plan.picture(scheduling_format_any)),
            {.resources = beside(surface, {shares, plan.supplied(viewport_occlusion_role_scene)}), .records = settings(last)});
        return plan;
    });
}

auto planned(const viewport_shadow& shadow, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(flat("camera.camera.lens", shadow.camera), within_limits(shadow)).transform([&] {
        return drawn(request,
            {.function = "viewport_shadowed", .result = viewport_shadow_role_picture, .weight = static_cast<float>(shadow.samples) * static_cast<float>(shadow.contact.steps)},
            {{.role = viewport_shadow_role_scene}},
            {Record{shadow}});
    });
}

auto planned(const viewport_reflection& reflection, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(flat("camera.camera.lens", reflection.camera), within_limits(reflection)).transform([&] {
        Plan plan{request, viewport_reflection_role_picture};
        const auto surface = surface_of(plan);
        const auto meters = plan.picture(scheduling_format_r32_float);
        const auto distances = plan.run({.function = "viewport_distances"}, meters, {.resources = surface, .records = {Record{reflection.camera}}});
        const auto nearest = imaging::leveled(plan, distances, meters, imaging_pyramid_level_slots, {.reduction = imaging_pyramid_reduction_least});
        const auto blurred = imaging::leveled(plan,
            plan.required(viewport_reflection_role_scene, plan.picture(scheduling_format_any)),
            plan.picture(scheduling_format_rgba16_float),
            reflection.roughness > 0.0F ? std::uint32_t{imaging_pyramid_level_slots} : 1U,
            {.reduction = imaging_pyramid_reduction_mean});
        plan.output({.function = "viewport_reflected", .weight = reflection.steps},
            as_role(viewport_reflection_role_picture, plan.picture(scheduling_format_any)),
            {.resources = beside(surface, {nearest, blurred}), .records = {Record{reflection}}});
        return plan;
    });
}

}

// --- [INTERFACE]

extern "C" auto viewport_measure_plan(const viewport_measuring* measuring, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*measuring, *request); }, storage, size, refusal);
}

extern "C" auto viewport_normal_plan(const viewport_normal_fit* fit, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*fit, *request); }, storage, size, refusal);
}

extern "C" auto viewport_tone_plan(const viewport_toning* toning, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*toning, *request); }, storage, size, refusal);
}

extern "C" auto viewport_lit_plan(const viewport_lighting* lighting, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*lighting, *request); }, storage, size, refusal);
}

extern "C" auto viewport_texture_plan(const viewport_texturing* texturing, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*texturing, *request); }, storage, size, refusal);
}

extern "C" auto viewport_board_plan(const viewport_board* board, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*board, *request); }, storage, size, refusal);
}

extern "C" auto viewport_relief_plan(const viewport_relief* relief, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*relief, *request); }, storage, size, refusal);
}

extern "C" auto viewport_mark_plan(const viewport_marking* marking, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*marking, *request); }, storage, size, refusal);
}

extern "C" auto viewport_occlusion_plan(const viewport_occlusion* occlusion, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*occlusion, *request); }, storage, size, refusal);
}

extern "C" auto viewport_shadow_plan(const viewport_shadow* shadow, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*shadow, *request); }, storage, size, refusal);
}

extern "C" auto viewport_reflection_plan(const viewport_reflection* reflection, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return scheduling::stated([&] { return planned(*reflection, *request); }, storage, size, refusal);
}

}
