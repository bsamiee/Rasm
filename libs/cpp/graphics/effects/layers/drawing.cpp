#include "drawing.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <map>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "body.h"
#include "forms.h"
#include "graphics/effects/coverage.h"
#include "graphics/effects/effect.h"
#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/imaging/filters/distance_transform.hpp"
#include "graphics/imaging/filters/downsampling.hpp"
#include "graphics/imaging/presentation.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/response.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/textures.h"
#include "graphics/shading/vectors.h"
#include "groups.h"
#include "lines.h"
#include "regions.h"
#include "styles.h"

namespace graphics::effects {

namespace {

using scheduling::any_size;
using scheduling::as_role;
using scheduling::listed;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Rows {
    std::span<const effect_layer_region> regions;
    std::span<const effect_layer_style> styles;
    std::span<const effect_layer_line> lines;
    std::span<const metal_light> lamps;
    std::span<const field_knot> knots;
    std::span<const field_section_corner> front;
    std::span<const field_section_corner> back;
    std::span<const simd_half4> colors;

    static auto of(const effect_layer& layer) -> Rows {
        return {
            .regions = listed(layer.regions, layer.body.regions),
            .styles = listed(layer.styles, layer.body.styles),
            .lines = listed(layer.lines, layer.body.lines),
            .lamps = listed(layer.lamps, layer.body.light.lamps),
            .knots = listed(layer.knots, layer.knot_count),
            .front = listed(layer.body.front.pressing.corners.first, layer.body.front.pressing.corners.count),
            .back = listed(layer.body.back.pressing.corners.first, layer.body.back.pressing.corners.count),
            .colors = listed(layer.colors, layer.color_count)
        };
    }

    auto outlined_by(const effect_layer_region& region [[clang::lifetimebound]]) const -> Rows {
        auto laid = *this;
        laid.regions = {&region, 1UZ};
        return laid;
    }

    auto counted_by(effect_layer_body body) const -> effect_layer_body {
        const auto before = regions.size_bytes() + styles.size_bytes() + lines.size_bytes() + lamps.size_bytes() + knots.size_bytes();
        const auto placed = [](std::span<const field_section_corner> corners, std::size_t offset) static {
            return field_section_corner_rows{.first = nullptr, .count = static_cast<std::uint32_t>(corners.size()), .offset = static_cast<std::uint32_t>(offset)};
        };
        body.front.pressing.corners = placed(front, before);
        body.back.pressing.corners = placed(back, before + front.size_bytes());
        body.regions = static_cast<std::uint32_t>(regions.size());
        body.styles = static_cast<std::uint32_t>(styles.size());
        body.lines = static_cast<std::uint32_t>(lines.size());
        body.light.lamps = static_cast<std::uint32_t>(lamps.size());
        return body;
    }

    auto behind(const auto& record) const -> Record { return Record{record, regions, styles, lines, lamps, knots, front, back}; }

    auto shown() const {
        return styles | std::views::filter([](const effect_layer_style& style) static { return style.color.w > 0.0F; });
    }
};

struct Page {
    std::map<const effect_layer*, effect_layer_group> places;
    std::vector<effect_layer_group> groups;
    std::vector<std::byte> bodies;
    std::vector<simd_half4> colors;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READS]

auto covers(const effect_layer_drawing& drawing) -> bool { return drawing.layer.body.backing.opacity > 0.0F; }

auto by_opacity(const effect_layer_drawing& drawing) -> bool { return drawing.layer.body.outline.source == effect_layer_outline_source_alpha; }

auto reads_relief(const effect_layer_drawing& drawing) -> bool {
    const auto follows = [](const effect_layer_relief& relief) static { return relief.source == effect_layer_relief_source_picture && relief.depth != 0.0F; };
    return covers(drawing) && (follows(drawing.layer.body.front.relief) || follows(drawing.layer.body.back.relief));
}

auto reads_outline(const effect_layer_drawing& drawing, const Rows& rows) -> bool {
    return drawing.layer.body.outline.source == effect_layer_outline_source_shape || std::ranges::contains(rows.regions, 1U, &effect_layer_region::drawn);
}

auto measures_opacity(const effect_layer_drawing& drawing, const Rows& rows) -> bool {
    const auto& outline = drawing.layer.body.outline;
    const auto measured = [](const effect_layer_style& style) static {
        return style.measure == effect_layer_style_measure_distance || style.line > 0U || style.facing.x != 0.0F || style.facing.y != 0.0F;
    };
    const auto rises = covers(drawing) && outline.rise != 0.0F && outline.bezel.x > 0.0F;
    return by_opacity(drawing) && rows.regions.empty() && (rises || std::ranges::any_of(rows.shown(), measured));
}

auto softens(const effect_layer_drawing& drawing, const Rows& rows) -> bool {
    const auto blurred = [](const effect_layer_style& style) static {
        return style.measure == effect_layer_style_measure_blurred && style.line == 0U && (style.radius > 0.0F || style.height > 0.0F || style.spread != 0.0F);
    };
    const auto& body = drawing.layer.body;
    const auto seen = covers(drawing) && (effect_layer_body_passes(&body) || body.light.surroundings.x > 0.0F) && effect_layer_body_reach(&body) > 0.0F;
    return seen || (by_opacity(drawing) && std::ranges::any_of(rows.shown(), blurred));
}

// --- [PICTURES]

auto measured(Plan& plan, Resource layer, const scheduling_request& request, float pixel) -> Resource {
    constexpr auto opacity = 1U << 3U;
    const imaging_distance_transform transform{
        .threshold = 0.5F, .first = opacity, .second = opacity, .complement = 1U, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp, .texel_size = {.x = pixel, .y = pixel}
    };
    return imaging::Nearest_sites::of(plan, transform, layer, request.width, request.height)
        .field(plan, as_role(effect_layer_role_beside, plane(scheduling_format_rgba16_float, request.width, request.height)));
}

auto softened(Plan& plan, Resource layer, const scheduling_request& request, shading_color_encoding encoding) -> Resource {
    const auto light = plane(scheduling_format_rgba16_float, request.width, request.height);
    const auto linear = shading_color_encoding{.primaries = encoding.primaries, .transfer = shading_color_transfer_linear};
    const auto decoded = [&] {
        const Present_color color{
            .source = {.encoding = encoding, .alpha = metal_pixel_alpha_premultiplied}, .destination = {.encoding = linear, .alpha = metal_pixel_alpha_premultiplied}, .source_peak = 1.0F
        };
        return plan.run({.function = "present_convert"}, light, {.resources = {layer}, .records = {Record{color}}});
    };
    return imaging::downsampled(plan, encoding.transfer == shading_color_transfer_linear ? layer : decoded(), light, imaging::most_levels(light));
}

// --- [REFUSALS]

auto holding(const Plan& plan, bool needed, std::uint32_t role, const char* control, std::uint32_t row = 0U) -> std::expected<void, scheduling_refusal> {
    return within(control, plan.holds(role) ? 1.0 : 0.0, needed ? 1.0 : 0.0, 1.0, row);
}

auto each(const std::ranges::range auto& rows, const auto& check) -> std::expected<void, scheduling_refusal> {
    return std::ranges::fold_left(std::views::enumerate(rows), std::expected<void, scheduling_refusal>{}, [&](const std::expected<void, scheduling_refusal>& held, const auto& row) {
        const auto& [index, item] = row;
        return held.and_then([&] { return check(item, static_cast<std::uint32_t>(index) + 1U); });
    });
}

auto carried(const effect_layer& layer) -> std::expected<void, scheduling_refusal> {
    const auto rows = Rows::of(layer);
    const auto within_list = [](const char* control, std::uint32_t first, std::size_t count, std::size_t held, std::uint32_t row) static {
        return within(control, count > 0U ? static_cast<double>(first) + static_cast<double>(count) : 0.0, 0.0, static_cast<double>(held), row);
    };
    const auto styled = [&](const effect_layer_style& style, std::uint32_t row) {
        return within("styles.line", style.line, 0.0, static_cast<double>(rows.lines.size()), row)
            .and_then([&] { return within_list("styles.knot_count", style.first_knot, style.knot_count, rows.knots.size(), row); })
            .and_then([&] { return within_list("styles.first_color", style.first_color, style.ink == effect_layer_ink_regions ? rows.regions.size() : 0U, rows.colors.size(), row); });
    };
    return within("body.regions", layer.body.regions, 0.0, effect_layer_most_regions)
        .and_then([&] { return within("body.styles", layer.body.styles, 0.0, effect_layer_most_styles); })
        .and_then([&] { return within("body.light.lamps", layer.body.light.lamps, 0.0, effect_layer_most_lamps); })
        .and_then([&] { return each(rows.styles, styled); })
        .and_then([&] {
            return each(rows.lines, [&](const effect_layer_line& line, std::uint32_t row) { return within_list("lines.color_count", line.first_color, line.color_count, rows.colors.size(), row); });
        });
}

auto carried(const effect_layer_drawing& drawing, const Plan& plan) -> std::expected<void, scheduling_refusal> {
    const auto rows = Rows::of(drawing.layer);
    const auto measures = measures_opacity(drawing, rows);
    return carried(drawing.layer)
        .and_then([&] { return within("pixel", drawing.pixel, 0x1p-10, 1024.0); })
        .and_then([&] { return within("reads", drawing.reads, 1.0, effect_most_reads); })
        .and_then([&] { return holding(plan, measures, effect_layer_role_layer, "layer"); })
        .and_then([&] { return holding(plan, reads_outline(drawing, rows) || reads_relief(drawing), effect_layer_role_beside, "beside"); })
        .and_then(
            [&] { return within("body.front.relief.source", measures && reads_relief(drawing) ? std::to_underlying(effect_layer_relief_source_picture) : 0U, 0.0, effect_layer_relief_source_light); });
}

auto carried(const effect_layer_sheet& sheet, const Plan& plan) -> std::expected<void, scheduling_refusal> {
    const auto placed = [&](const effect_layer_placed& group, std::uint32_t row) {
        const auto named = [&](const char* control, std::uint32_t number) {
            return within(control, number, 0.0, effect_layer_most_pictures, row).and_then([&] {
                return holding(plan, number > 0U, effect_layer_sheet_role_pictures + std::max(number, 1U) - 1U, control, row);
            });
        };
        return named("groups.picture", group.picture).and_then([&] { return named("groups.beside", group.beside); }).and_then([&] { return carried(*group.layer); });
    };
    return within("pixel", sheet.pixel, 0x1p-10, 1024.0).and_then([&] { return each(listed(sheet.groups, sheet.group_count), placed); });
}

// --- [REACH]

auto thrown(const effect_layer& layer, const Rows& rows, float width, float height) -> float {
    const auto& outline = layer.body.outline;
    const auto& origin = layer.body.light.origin;
    const simd_float4 bounds{origin.x, origin.y, width, height};
    const auto lean = std::ranges::fold_left(rows.lamps | std::views::transform([&](const metal_light& lamp) { return effect_layer_lamp_lean(lamp, bounds); }), 0.0F, std::ranges::max);
    const auto reached = [&](const effect_layer_style& style) {
        return style.side == effect_layer_style_side_within ? 0.0F : effect_layer_style_reach(style, style.line > 0U ? rows.lines[style.line - 1U] : effect_layer_line{}, lean);
    };
    const auto swollen = [](float side, float center, float stretch) static { return std::max(stretch - 1.0F, 0.0F) * side * std::max(center, 1.0F - center); };
    return std::ranges::fold_left(rows.shown() | std::views::transform(reached), 0.0F, std::ranges::max)
           + std::max(swollen(width, outline.center.x, outline.stretch.x), swollen(height, outline.center.y, outline.stretch.y));
}

// --- [GROUPS]

auto laid_on(Page page, const effect_layer_placed& group) -> Page {
    const auto rows = Rows::of(*group.layer);
    const auto [place, added] =
        page.places.try_emplace(group.layer, effect_layer_group{.body = static_cast<std::uint32_t>(page.bodies.size()), .first_color = static_cast<std::uint32_t>(page.colors.size())});
    page.bodies.append_range(added ? rows.behind(rows.counted_by(group.layer->body)).bytes : std::vector<std::byte>{});
    page.bodies.resize((page.bodies.size() + alignof(effect_layer_body) - 1U) / alignof(effect_layer_body) * alignof(effect_layer_body));
    page.colors.append_range(added ? rows.colors : std::span<const simd_half4>{});
    auto laid = place->second;
    laid.rectangle = group.rectangle;
    laid.reach = thrown(*group.layer, rows, group.rectangle.z, group.rectangle.w);
    laid.opening = group.opening;
    laid.opacity = group.opacity;
    page.groups.push_back(laid);
    return page;
}

// --- [PLANS]

auto planned(const effect_layer_drawing& drawing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, effect_layer_role_picture};
    return carried(drawing, plan).transform([&] {
        const auto whole = plane(scheduling_format_any, request.width, request.height);
        const auto layer = plan.supplied(effect_layer_role_layer, whole);
        const auto width = static_cast<float>(request.width) * drawing.pixel;
        const auto height = static_cast<float>(request.height) * drawing.pixel;
        const auto& margin = drawing.margin;
        const effect_layer_region traced{.rectangle = {-margin.x, -margin.y, width, height}, .drawn = 1U};
        const auto stated = Rows::of(drawing.layer);
        const auto measures = measures_opacity(drawing, stated);
        const auto rows = measures ? stated.outlined_by(traced) : stated;
        const auto levels = !softens(drawing, stated) || !plan.holds(effect_layer_role_layer) ? Resource::none
                            : plan.holds(effect_layer_role_levels)                            ? plan.supplied(effect_layer_role_levels, any_size(whole))
                                                                                              : softened(plan, layer, request, drawing.encoding);
        const auto beside = measures && !plan.holds(effect_layer_role_beside) ? measured(plan, layer, request, drawing.pixel) : plan.supplied(effect_layer_role_beside, any_size(whole));
        const auto record = rows.behind(rows.counted_by(drawing.layer.body));
        const auto spread = thrown(drawing.layer, stated, width - margin.x - margin.z, height - margin.y - margin.w);
        const shader_effect_frame frame{.pixel = drawing.pixel, .encoding = drawing.encoding, .size = static_cast<std::int32_t>(record.bytes.size())};
        const effect_placement placement{
            .limit = {.mix = 1.0F, .blending = {.white = 1.0F}, .least = 1.0F},
            .margin = margin,
            .picture = {.x = 0.0F, .y = 0.0F, .z = 1.0F, .w = 1.0F},
            .mask = {.x = 0.0F, .y = 0.0F, .z = 1.0F, .w = 1.0F},
            .spread = {.x = spread, .y = spread},
            .reads = drawing.reads
        };
        plan.run({.function = covers(drawing) ? "effect_layer_body" : "effect_layer_styles", .weight = 1.0F + static_cast<float>(rows.styles.size())},
            as_role(effect_layer_role_picture, whole),
            {.resources = {layer, beside, Resource::none, levels}, .records = {Record{frame}, record, Record{rows.colors}, Record{placement}}});
        return std::move(plan);
    });
}

auto planned(const effect_layer_sheet& sheet, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, effect_layer_sheet_role_target};
    return carried(sheet, plan).transform([&] {
        const auto whole = plane(scheduling_format_any, request.width, request.height);
        const auto target = plan.result(effect_layer_sheet_role_target, whole);
        const auto pictures = std::views::indices(std::uint32_t{effect_layer_most_pictures})
                              | std::views::transform([&](std::uint32_t place) { return plan.supplied(effect_layer_sheet_role_pictures + place, any_size(whole)); })
                              | std::ranges::to<std::vector>();
        const auto picture = [&](std::uint32_t slot, std::uint32_t number) {
            return scheduling_argument{.kind = scheduling_argument_kind_texture, .slot = slot, .resource = number > 0U ? std::to_underlying(pictures[number - 1U]) : 0U};
        };
        const effect_layer_canvas canvas{
            .size = {.x = static_cast<float>(request.width) * sheet.pixel, .y = static_cast<float>(request.height) * sheet.pixel}, .pixel = sheet.pixel, .encoding = sheet.encoding
        };
        const auto alike = [](const effect_layer_placed& lower, const effect_layer_placed& upper) static { return lower.picture == upper.picture && lower.beside == upper.beside; };
        std::ranges::for_each(std::views::enumerate(listed(sheet.groups, sheet.group_count) | std::views::chunk_by(alike)), [&](const auto& row) {
            const auto& [index, groups] = row;
            const auto page = std::ranges::fold_left(groups, Page{}, laid_on);
            const scheduling_target into{
                .resource = std::to_underlying(target), .access = index == 0 && sheet.cleared != 0U ? scheduling_access_written : scheduling_access_updated, .blend = scheduling_blend_over
            };
            const scheduling_draw draw{
                .vertex = "effect_layer_vertex", .targets = &into, .target_count = 1U, .primitive = scheduling_primitive_triangle_strip, .comparison = scheduling_comparison_always
            };
            plan.add({.function = "effect_layer_fragment", .draw = &draw, .grid = {effect_layer_group_corners, static_cast<std::uint32_t>(page.groups.size()), 1U}},
                {picture(0U, groups.front().beside), picture(1U, groups.front().picture)},
                {.records = {
                     Record{canvas}.read_by(scheduling_stage_vertex, scheduling_stage_main),
                     Record{page.groups}.read_by(scheduling_stage_vertex, scheduling_stage_main),
                     Record{page.bodies},
                     Record{page.colors}
                 }});
        });
        return std::move(plan);
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto effect_layer_plan(const effect_layer_drawing* drawing, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::effects::planned(*drawing, *request); }, storage, size, refusal);
}

extern "C" auto effect_layer_sheet_plan(const effect_layer_sheet* sheet, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::effects::planned(*sheet, *request); }, storage, size, refusal);
}
