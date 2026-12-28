#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <compare>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <initializer_list>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/imaging/analysis/pyramids.hpp"
#include "graphics/imaging/analysis/scores.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/camera.h"
#include "graphics/shading/fields/strokes.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/vectors.h"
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

using data::outcomes::borrowed;
using scheduling::as_role;
using scheduling::each_row;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

constexpr auto endless = std::numeric_limits<double>::infinity();

// --- [OPERATIONS] ----------------------------------------------------------------------

auto picture(const scheduling_request& request, scheduling_format format = scheduling_format_any) -> scheduling_resource { return scheduling::plane(format, request.width, request.height); }

auto flat(scheduling::Control_name control, const shading_camera_view& camera) -> std::expected<void, scheduling_refusal> {
    return within(control, shading_camera_matrices_of(camera).exact, 1.0, 1.0);
}

auto surface_of(Plan& plan, const scheduling_request& request) -> std::vector<Resource> {
    const auto supplied = [&](viewport_surface_role role, scheduling_format format) { return plan.supplied(role, picture(request, format)); };
    return {
        plan.holds(viewport_surface_role_depths) ? supplied(viewport_surface_role_positions, scheduling_format_any) : plan.required(viewport_surface_role_positions, picture(request)),
        supplied(viewport_surface_role_normals, scheduling_format_any),
        supplied(viewport_surface_role_identities, scheduling_format_rg32_uint),
        supplied(viewport_surface_role_depths, scheduling_format_any)
    };
}

auto beside(std::vector<Resource> surface, std::initializer_list<Resource> pictures) -> std::vector<Resource> {
    surface.append_range(pictures);
    return surface;
}

// --- [ANALYSIS]

auto planned(const viewport_measuring& measuring, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto around = 9.0F;
    const auto& measure = measuring.measure;
    const auto lamps = borrowed(measuring.lamps, measure.lamps);
    return flat("measure.camera.camera.lens", measure.camera)
        .and_then([&] { return within("measure.reading", measure.reading, viewport_reading_angle, viewport_reading_light); })
        .and_then([&] { return within("measure.tolerance", measure.tolerance, 0.0, endless); })
        .and_then([&] { return within("measure.reach", measure.reach, 0.0, endless); })
        .and_then([&] { return within("measure.ambient", measure.ambient, 0.0, endless); })
        .and_then([&] { return within("measure.aspect", measure.aspect, 0.0, 1.0); })
        .and_then([&] { return within("measure.lamps", measure.lamps, 0.0, measuring.lamps != nullptr ? double{metal_most_lamps} : 0.0); })
        .transform([&] {
            const auto lit = measure.reading == viewport_reading_light;
            Plan plan{request, viewport_measure_role_picture};
            plan.output({.function = "viewport_measured", .weight = measure.reading == viewport_reading_curvature ? around : 1.0F + (lit ? static_cast<float>(measure.lamps) : 0.0F)},
                as_role(viewport_measure_role_picture, picture(request)),
                {.resources = beside(surface_of(plan, request), {plan.supplied(viewport_measure_role_scene, picture(request))}),
                    .records = {Record{measure}, lamps.empty() ? Record{metal_light{}} : Record{lamps}}});
            return plan;
        });
}

auto planned(const viewport_normal_fit& fit, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return flat("camera.camera.lens", fit.camera)
        .and_then([&] { return within("reach", fit.reach, 0.0, endless); })
        .and_then([&] { return within("samples", fit.samples, 1.0, viewport_normal_most_samples); })
        .transform([&] {
            Plan plan{request, viewport_normal_role_picture};
            plan.output({.function = "viewport_normals_fitted", .weight = 1.0F + static_cast<float>(fit.samples)},
                as_role(viewport_normal_role_picture, picture(request)),
                {.resources = surface_of(plan, request), .records = {Record{fit}}});
            return plan;
        });
}

// --- [TONES]

auto planned(const viewport_toning& toning, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& table = toning.table;
    return flat("table.camera.camera.lens", table.camera)
        .and_then([&] { return within("table.across.tone", table.across.tone, viewport_tone_right, viewport_tone_measure); })
        .and_then([&] { return within("table.down.tone", table.down.tone, viewport_tone_right, viewport_tone_measure); })
        .and_then([&] { return within("table.material", table.material, 0.0, 1.0); })
        .and_then([&] { return within("table.highlight", table.highlight, 0.0, endless); })
        .and_then([&] { return within("table.shininess", table.shininess, 1.0, endless); })
        .and_then([&] { return within("table.colors", table.colors, 0.0, toning.colors != nullptr ? 0xFFFFFFF : 0.0); })
        .transform([&] {
            const auto colors = borrowed(static_cast<const float*>(static_cast<const void*>(toning.colors)), 4UZ * table.colors);
            Plan plan{request, viewport_tone_role_picture};
            plan.output({.function = "viewport_toned"},
                as_role(viewport_tone_role_picture, picture(request)),
                {.resources = beside(surface_of(plan, request),
                     {plan.supplied(viewport_tone_role_table, scheduling::any_size(picture(request))),
                         plan.supplied(viewport_tone_role_color, picture(request)),
                         plan.supplied(viewport_tone_role_measure, picture(request)),
                         plan.supplied(viewport_tone_role_tint, picture(request))}),
                    .records = {Record{table}, colors.empty() ? Record{std::array{1.0F, 1.0F, 1.0F, 1.0F}} : Record{colors}}});
            return plan;
        });
}

auto planned(const viewport_lighting& lighting, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto taps = 4.0F;
    return flat("camera.camera.lens", lighting.camera)
        .and_then([&] { return within("gain", lighting.gain, 0.0, endless); })
        .and_then([&] { return within("tolerance", lighting.tolerance, 0.0, 1.0); })
        .and_then([&] { return within("surroundings", lighting.surroundings, 0.0, 1.0); })
        .transform([&] {
            const auto drawn = scheduling::any_size(picture(request));
            Plan plan{request, viewport_lit_role_picture};
            plan.output({.function = "viewport_lit", .weight = 1.0F + (2.0F * taps)},
                as_role(viewport_lit_role_picture, picture(request)),
                {.resources = beside(surface_of(plan, request),
                     {plan.required(viewport_lit_role_light, drawn),
                         plan.required(viewport_lit_role_light_depths, drawn),
                         plan.supplied(viewport_lit_role_light_identities, scheduling::any_size(picture(request, scheduling_format_rg32_uint))),
                         plan.supplied(viewport_lit_role_tint, picture(request)),
                         plan.supplied(viewport_lit_role_scene, picture(request))}),
                    .records = {Record{lighting}}});
            return plan;
        });
}

auto planned(const viewport_relief& relief, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto around = 8.0F;
    const auto rings = std::is_eq(relief.near_radius <=> relief.far_radius) || relief.far_share <= 0.0F || relief.far_share >= 1.0F ? 1.0F : 2.0F;
    return flat("camera.camera.lens", relief.camera)
        .and_then([&] { return within("pixel", relief.pixel, 0x1p-10, 1024.0); })
        .and_then([&] { return within("ridge", relief.ridge, 0.0, endless); })
        .and_then([&] { return within("valley", relief.valley, 0.0, endless); })
        .and_then([&] { return within("edge", relief.edge, 0.0, endless); })
        .and_then([&] { return within("reach", relief.reach, 0.0, endless); })
        .and_then([&] { return within("near_radius", relief.near_radius, 0.0, endless); })
        .and_then([&] { return within("far_radius", relief.far_radius, 0.0, endless); })
        .and_then([&] { return within("far_share", relief.far_share, 0.0, 1.0); })
        .transform([&] {
            Plan plan{request, viewport_relief_role_picture};
            plan.output({.function = "viewport_relieved", .weight = 1.0F + (around * rings)},
                as_role(viewport_relief_role_picture, picture(request)),
                {.resources = beside(surface_of(plan, request), {plan.required(viewport_relief_role_color, picture(request))}), .records = {Record{relief}}});
            return plan;
        });
}

// --- [MARKS]

struct Seat {
    viewport_plane plane{};
    std::vector<simd_double2> starts{std::vector<simd_double2>(3U)};
};

auto place_of(std::span<const double, 3> place) -> simd_double3 { return {place[0], place[1], place[2]}; }

auto numbered(double count) -> std::int32_t {
    constexpr auto turn = 0x1p32;
    return static_cast<std::int32_t>(static_cast<std::uint32_t>(count - (std::floor(count / turn) * turn)));
}

auto nearest(simd_double3 place) -> packed_float3 { return {static_cast<float>(place.x), static_cast<float>(place.y), static_cast<float>(place.z)}; }

auto seated(const viewport_sheet& sheet, simd_double3 scene, bool solid) -> Seat {
    const auto across = place_of(sheet.across);
    const auto up = place_of(sheet.up);
    const auto normal = simd_cross(across, up);
    const auto start = place_of(sheet.origin) - scene;
    const auto away = simd_dot(start, normal);
    const auto right = simd_dot(start, across);
    const auto top = simd_dot(start, up);
    const viewport_plane plane{.origin = nearest((solid ? 0.0 : away) * normal), .across = nearest(across), .up = nearest(up)};
    return {.plane = plane, .starts = solid ? std::vector{simd_double2{top, away}, simd_double2{right, away}, simd_double2{right, top}} : std::vector{simd_double2{right, top}}};
}

auto repeat_of(const hatch_family& family) -> double {
    const auto lengths = std::span{family.lengths}.first(std::min(family.dashes, std::uint32_t{hatch_most_dashes}));
    const auto dashed = std::ranges::fold_left(lengths, 0.0, [](double sum, float length) static { return sum + std::abs(double{length}); });
    return family.dashes > 0U ? dashed : double{hatch_pitch(family.marks)} * double{family.spacing};
}

auto start_of(const hatch_family& family, simd_double2 from, double largest) -> hatch_start {
    constexpr auto turn = 0x1p32;
    const auto angle = double{family.angle};
    const simd_double2 heading{std::cos(angle), std::sin(angle)};
    const simd_double2 side{-heading.y, heading.x};
    const auto row = double{family.spacing} * largest;
    const auto run = repeat_of(family) * largest;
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
    const auto& camera = marking.marks.camera.camera;
    const auto eye = camera.view_to_world.rows[3];
    const auto away = camera.lens.kind == shading_camera_projection_orthographic ? 1.0 : std::hypot(double{eye.x}, double{eye.y}, double{eye.z});
    return marking.visible > 0 ? marking.visible : double{camera.lens.size.y} * away;
}

auto steps_of(const viewport_marking& marking) -> double {
    constexpr auto most = 100.0;
    constexpr auto views = 256.0;
    const auto& marks = marking.marks;
    const auto rate = std::log2(double{marks.growth});
    const auto wide = marks.paper == viewport_paper_screen ? 0.0 : views * height_of(marking);
    const auto bounded = std::ranges::fold_left(borrowed(marking.rows, marks.count), std::min(std::floor(double{marks.steps}), std::floor(most / rate)), [&](double held, const viewport_mark& mark) {
        const auto period = double{marks.unit} * std::max(double{mark.family.spacing}, repeat_of(mark.family));
        return period < wide ? std::min(held, std::floor(std::log2(wide / period) / rate)) : held;
    });
    return marks.least > 0.0F ? bounded : 0.0;
}

auto planned(const viewport_marking& marking, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto least = std::numeric_limits<float>::min();
    const auto& stated = marking.marks;
    const auto rows = borrowed(marking.rows, stated.count);
    const auto sheets = borrowed(marking.sheets, marking.sheet_count);
    const auto fewest = stated.paper == viewport_paper_screen ? 0.0 : stated.paper == viewport_paper_cut ? 2.0 : 1.0;
    return flat("marks.camera.camera.lens", stated.camera)
        .and_then([&] { return within("marks.count", stated.count, 1.0, viewport_most_marks); })
        .and_then([&] { return within("marks.pixel", stated.pixel, 0x1p-10, 1024.0); })
        .and_then([&] { return within("marks.unit", stated.unit, least, endless); })
        .and_then([&] { return within("marks.least", stated.least, 0.0, endless); })
        .and_then([&] { return within("marks.growth", stated.growth, 2.0, endless); })
        .and_then([&] { return within("marks.steps", stated.steps, 0.0, endless); })
        .and_then([&] { return within("marks.aspect", stated.aspect, 0.0, 1.0); })
        .and_then([&] { return within("marks.gamma", stated.gamma, least, endless); })
        .and_then([&] { return within("marks.outline_width", stated.outline_width, 0.0, endless); })
        .and_then([&] { return within("visible", marking.visible, 0.0, std::numeric_limits<double>::max()); })
        .and_then([&] { return within("sheet_count", sheets.size(), fewest, 1.0 + double{viewport_section_most_planes}); })
        .and_then([&] {
            return each_row(rows, [](const viewport_mark& mark, std::uint32_t row) static {
                return within("rows.family.spacing", mark.family.spacing, least, std::numeric_limits<float>::max(), row)
                    .and_then([&] { return within("rows.family.dashes", mark.family.dashes, 0.0, hatch_most_dashes, row); })
                    .and_then([&] { return within("rows.family.lengths", repeat_of(mark.family), least, std::numeric_limits<float>::max(), row); });
            });
        })
        .transform([&] {
            const auto steps = steps_of(marking);
            const auto largest = std::pow(double{stated.growth}, steps);
            const auto scene = place_of(marking.scene);
            const bool solid = stated.paper == viewport_paper_model || stated.paper == viewport_paper_cut;
            const auto frame = sheets.empty() ? Seat{.plane = stated.frame} : seated(sheets.front(), scene, solid);
            const auto cuts = sheets | std::views::drop(1) | std::views::transform([&](const viewport_sheet& sheet) { return seated(sheet, scene, false); }) | std::ranges::to<std::vector>();
            const auto padding = std::vector<simd_double2>(3U - frame.starts.size());
            const auto froms = std::views::concat(padding, frame.starts, cuts | std::views::transform(&Seat::starts) | std::views::join);
            const auto starts =
                froms
                | std::views::transform([&](simd_double2 from) {
                      return rows | std::views::transform([&, from](const viewport_mark& mark) { return start_of(mark.family, from / double{stated.unit}, largest); }) | std::ranges::to<std::vector>();
                  })
                | std::views::join
                | std::ranges::to<std::vector>();
            const auto planes = cuts | std::views::transform(&Seat::plane) | std::ranges::to<std::vector>();
            auto marks = stated;
            marks.frame = frame.plane;
            marks.steps = static_cast<float>(steps);
            Plan plan{request, viewport_mark_role_picture};
            plan.output({.function = "viewport_marked", .weight = 1.0F + static_cast<float>(marks.count)},
                as_role(viewport_mark_role_picture, picture(request)),
                {.resources = beside(surface_of(plan, request), {plan.supplied(viewport_mark_role_tone, picture(request))}),
                    .records = {Record{marks}, Record{rows}, planes.empty() ? Record{marks.frame} : Record{planes}, Record{starts}}});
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
        const auto made = [=](Plan& apart) { return imaging::leveled(apart, read(apart), levels, levels.levels, {.reduction = pyramid_reduction_mean}); };
        return imaging::Scored_picture{.scores = plan.prepared(viewport_texture_role_levels, levels, made), .table = Resource::none};
    };
    const bool colored = map == viewport_texture_map_color || map == viewport_texture_map_opaque;
    return colored && !plain ? imaging::kept_scores(plan, read, levels, as_role(viewport_texture_role_table, imaging::score_table(levels))) : mixed();
}

auto starts_of(const viewport_texturing& texturing) -> std::vector<viewport_texture_start> {
    const auto& sheet = texturing.sheet;
    const auto across = place_of(sheet.across);
    const auto up = place_of(sheet.up);
    const auto normal = simd_cross(across, up);
    const auto offset = (place_of(texturing.scene) - place_of(sheet.origin)) / double{texturing.texture.tile};
    const std::array<std::array<simd_double3, 2>, 6> planes{{{-normal, up}, {normal, up}, {across, -normal}, {across, normal}, {across, up}, {-across, up}}};
    const auto cosine = std::cos(double{texturing.texture.turn});
    const auto sine = std::sin(double{texturing.texture.turn});
    return planes | std::views::transform([&](const std::array<simd_double3, 2>& plane) {
        const auto right = simd_dot(offset, plane[0]);
        const auto top = simd_dot(offset, plane[1]);
        const simd_double2 turned{(cosine * right) + (sine * top), (cosine * top) - (sine * right)};
        const simd_double2 skewed{right - (top / std::numbers::sqrt3), 2 * top / std::numbers::sqrt3};
        const auto rest = [](double place) static { return static_cast<float>(place - std::floor(place)); };
        return viewport_texture_start{.turned = {rest(turned.x), rest(turned.y)}, .ahead = {rest(skewed.x), rest(skewed.y)}, .cell = {numbered(std::floor(skewed.x)), numbered(std::floor(skewed.y))}};
    }) | std::ranges::to<std::vector>();
}

auto planned(const viewport_texturing& texturing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto copies = 3.0F;
    const auto& texture = texturing.texture;
    return flat("texture.camera.camera.lens", texture.camera)
        .and_then([&] { return within("columns", texturing.columns, 1.0, grid_longest_side); })
        .and_then([&] { return within("rows", texturing.rows, 1.0, grid_longest_side); })
        .and_then([&] { return within("texture.tile", texture.tile, 0x1p-20, endless); })
        .and_then([&] { return within("texture.sharpness", texture.sharpness, 1.0, 32.0); })
        .and_then([&] { return within("texture.shifting", texture.shifting, 0.0, 1.0); })
        .and_then([&] { return within("texture.turning", texture.turning, 0.0, 1.0); })
        .and_then([&] { return within("texture.blend", texture.blend, 1.0, 16.0); })
        .and_then([&] { return within("texture.relief", texture.relief, 0.0, endless); })
        .and_then([&] { return within("texture.map", texture.map, viewport_texture_map_color, viewport_texture_map_signed_normal); })
        .transform([&] {
            const auto plain = texture.shifting <= 0.0F && texture.turning <= 0.0F;
            auto laid = texture;
            laid.frame = {.origin = {}, .across = nearest(place_of(texturing.sheet.across)), .up = nearest(place_of(texturing.sheet.up))};
            Plan plan{request, viewport_texture_role_result};
            const auto [levels, table] = levels_of(plan, texturing, plain);
            plan.output({.function = "viewport_textured", .weight = 1.0F + (plain ? 1.0F : copies)},
                as_role(viewport_texture_role_result, picture(request)),
                {.resources = beside(surface_of(plan, request), {levels, table, plan.supplied(viewport_texture_role_under, picture(request))}),
                    .records = {Record{laid}, Record{starts_of(texturing)}}});
            return plan;
        });
}

auto planned(const viewport_board& board, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto least = std::numeric_limits<float>::min();
    return flat("camera.camera.lens", board.camera)
        .and_then([&] { return within("size.x", board.size.x, least, std::numeric_limits<float>::max()); })
        .and_then([&] { return within("size.y", board.size.y, least, std::numeric_limits<float>::max()); })
        .and_then([&] { return within("opacity", board.opacity, 0.0, 1.0); })
        .and_then([&] { return within("hidden", board.hidden, 0.0, 1.0); })
        .and_then([&] { return within("back", board.back, 0.0, 1.0); })
        .and_then([&] { return within("bias", board.bias, 0.0, 1.0); })
        .transform([&] {
            Plan plan{request, viewport_board_role_result};
            plan.output({.function = "viewport_boarded"},
                as_role(viewport_board_role_result, picture(request)),
                {.resources = beside(surface_of(plan, request),
                     {plan.required(viewport_board_role_picture, scheduling::any_size(picture(request))),
                         plan.supplied(viewport_board_role_scene, picture(request)),
                         plan.supplied(viewport_board_role_nearest, picture(request))}),
                    .records = {Record{board}}});
            return plan;
        });
}

// --- [VISIBILITY]

auto planned(const viewport_occlusion& occlusion, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return flat("camera.camera.lens", occlusion.camera).transform([&] {
        Plan plan{request, viewport_occlusion_role_picture};
        const auto surface = surface_of(plan, request);
        const Record settings{occlusion};
        const auto asked = [&](viewport_occlusion_role role) { return plan.wants(role) ? as_role(role, picture(request, scheduling_format_rgba16_float)) : scheduling_resource{}; };
        const std::array written{
            as_role(viewport_occlusion_role_shares, picture(request, scheduling_format_rgba16_float)), asked(viewport_occlusion_role_open), asked(viewport_occlusion_role_bounced)
        };
        const auto searched = plan.run({.function = "viewport_occluded", .weight = static_cast<float>(occlusion.occlusion.slices) * static_cast<float>(occlusion.occlusion.steps)},
            written,
            {.resources = beside(surface, {plan.wants(viewport_occlusion_role_bounced) ? plan.supplied(viewport_occlusion_role_light, picture(request)) : Resource::none}), .records = {settings}})[0];
        const auto shares = plan.holds(viewport_occlusion_role_shares) ? plan.supplied(viewport_occlusion_role_shares, picture(request)) : searched;
        plan.output({.function = "viewport_occlusion_filtered"},
            as_role(viewport_occlusion_role_picture, picture(request)),
            {.resources = beside(surface, {shares, plan.supplied(viewport_occlusion_role_scene, picture(request))}), .records = {settings}});
        return plan;
    });
}

auto planned(const viewport_shadow& shadow, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return flat("camera.camera.lens", shadow.camera).transform([&] {
        Plan plan{request, viewport_shadow_role_picture};
        plan.output({.function = "viewport_shadowed", .weight = static_cast<float>(shadow.samples) * static_cast<float>(shadow.contact.steps)},
            as_role(viewport_shadow_role_picture, picture(request)),
            {.resources = beside(surface_of(plan, request), {plan.supplied(viewport_shadow_role_scene, picture(request))}), .records = {Record{shadow}}});
        return plan;
    });
}

auto planned(const viewport_reflection& reflection, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return flat("camera.camera.lens", reflection.camera).transform([&] {
        Plan plan{request, viewport_reflection_role_picture};
        const auto surface = surface_of(plan, request);
        const auto meters = picture(request, scheduling_format_r32_float);
        const auto distances = plan.run({.function = "viewport_distances"}, meters, {.resources = surface, .records = {Record{reflection.camera}}});
        const auto nearest = imaging::leveled(plan, distances, meters, pyramid_level_slots, {.reduction = pyramid_reduction_least});
        const auto blurred = imaging::leveled(plan,
            plan.required(viewport_reflection_role_scene, picture(request)),
            picture(request, scheduling_format_rgba16_float),
            reflection.roughness > 0.0F ? std::uint32_t{pyramid_level_slots} : 1U,
            {.reduction = pyramid_reduction_mean});
        plan.output({.function = "viewport_reflected", .weight = reflection.steps},
            as_role(viewport_reflection_role_picture, picture(request)),
            {.resources = beside(surface, {nearest, blurred}), .records = {Record{reflection}}});
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto viewport_measure_plan(const viewport_measuring* measuring, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::planned(*measuring, *request); }, storage, size, refusal);
}

extern "C" auto viewport_normal_plan(const viewport_normal_fit* fit, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::planned(*fit, *request); }, storage, size, refusal);
}

extern "C" auto viewport_tone_plan(const viewport_toning* toning, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::planned(*toning, *request); }, storage, size, refusal);
}

extern "C" auto viewport_lit_plan(const viewport_lighting* lighting, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::planned(*lighting, *request); }, storage, size, refusal);
}

extern "C" auto viewport_texture_plan(const viewport_texturing* texturing, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::planned(*texturing, *request); }, storage, size, refusal);
}

extern "C" auto viewport_board_plan(const viewport_board* board, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::planned(*board, *request); }, storage, size, refusal);
}

extern "C" auto viewport_relief_plan(const viewport_relief* relief, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::planned(*relief, *request); }, storage, size, refusal);
}

extern "C" auto viewport_mark_plan(const viewport_marking* marking, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::planned(*marking, *request); }, storage, size, refusal);
}

extern "C" auto viewport_occlusion_plan(const viewport_occlusion* occlusion, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::planned(*occlusion, *request); }, storage, size, refusal);
}

extern "C" auto viewport_shadow_plan(const viewport_shadow* shadow, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::planned(*shadow, *request); }, storage, size, refusal);
}

extern "C" auto viewport_reflection_plan(const viewport_reflection* reflection, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::planned(*reflection, *request); }, storage, size, refusal);
}
