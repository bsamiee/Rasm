#include "drawing.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <map>
#include <numbers>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "body.h"
#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "finishes.h"
#include "forms.h"
#include "graphics/effects/effect.h"
#include "graphics/effects/effect.hxx"
#include "graphics/imaging/filters/blur.h"
#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/imaging/filters/distance_transform.hxx"
#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/imaging/presentation.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/fields/visits.hxx"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/surfaces/tile.h"
#include "graphics/shading/textures.h"
#include "lines.h"
#include "regions.h"
#include "styles.h"

namespace graphics::effects {

namespace {

using data::outcomes::borrowed;
using scheduling::any_size;
using scheduling::each_row;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::standing_whole;
using scheduling::supplies;
using scheduling::within;
using scheduling::within_limits;

// --- [TYPES] ---------------------------------------------------------------------------

struct Rows {
    std::span<const effect_layer_region> regions;
    std::span<const effect_layer_style> styles;
    std::span<const effect_layer_line> lines;
    std::span<const shading_light> lamps;
    std::span<const field_knot> knots;
    std::span<const field_section_corner> front;
    std::span<const field_section_corner> back;
    std::span<const field_section_corner> rim;
    std::span<const effect_layer_side> sides;
    std::span<const simd_half4> colors;
    std::span<const std::byte> tile;

    static auto of(const effect_layer& layer) -> Rows {
        return {
            .regions = borrowed(layer.regions, layer.body.regions),
            .styles = borrowed(layer.styles, layer.body.styles),
            .lines = borrowed(layer.lines, layer.body.lines),
            .lamps = borrowed(layer.lamps, layer.body.light.lamps),
            .knots = borrowed(layer.knots, layer.knot_count),
            .front = borrowed(layer.body.front.pressing.corners.first, layer.body.front.pressing.corners.count),
            .back = borrowed(layer.body.back.pressing.corners.first, layer.body.back.pressing.corners.count),
            .rim = borrowed(layer.body.outline.corners.first, layer.body.outline.corners.count),
            .sides = borrowed(layer.sides, layer.side_count),
            .colors = borrowed(layer.colors, layer.color_count),
            .tile = borrowed(static_cast<const std::byte*>(__builtin_assume_aligned(layer.tile, alignof(std::byte))), layer.tile != nullptr ? size_of(*layer.tile) : 0UZ)
        };
    }

    static auto size_of(const shading_surface_tile& tile) -> std::size_t {
        return sizeof(shading_surface_tile) + (tile.lanes * (sizeof(std::uint32_t) + (sizeof(std::uint16_t) * std::size_t{tile.columns} * tile.rows)));
    }

    auto outlined_by(const effect_layer_region& region [[clang::lifetimebound]]) const -> Rows {
        auto laid = *this;
        laid.regions = {&region, 1UZ};
        return laid;
    }

    auto counted_by(effect_layer_body body) const -> effect_layer_body {
        const auto before = before_corners();
        const auto placed = [](std::span<const field_section_corner> corners, std::size_t offset) static {
            return field_section_corner_rows{.first = nullptr, .count = static_cast<std::uint32_t>(corners.size()), .offset = static_cast<std::uint32_t>(offset)};
        };
        body.front.pressing.corners = placed(front, before);
        body.back.pressing.corners = placed(back, before + front.size_bytes());
        body.outline.corners = placed(rim, before + front.size_bytes() + back.size_bytes());
        body.regions = static_cast<std::uint32_t>(regions.size());
        body.styles = static_cast<std::uint32_t>(styles.size());
        body.lines = static_cast<std::uint32_t>(lines.size());
        body.light.lamps = static_cast<std::uint32_t>(lamps.size());
        body.tile = tile.empty() ? 0U : static_cast<std::uint32_t>(before_tile()) + 1U;
        return body;
    }

    auto before_corners() const -> std::size_t { return regions.size_bytes() + styles.size_bytes() + lines.size_bytes() + lamps.size_bytes() + knots.size_bytes(); }

    auto before_sides() const -> std::size_t { return before_corners() + front.size_bytes() + back.size_bytes() + rim.size_bytes(); }

    auto before_tile() const -> std::size_t { return before_sides() + sides.size_bytes(); }

    auto size_bytes() const -> std::size_t { return before_tile() + tile.size(); }

    auto behind(const auto&... record) const -> Record {
        const auto counted = regions | std::views::transform([place = before_sides()](effect_layer_region region) {
            region.first_side = static_cast<std::uint32_t>(place + (region.first_side * sizeof(effect_layer_side)));
            return region;
        }) | std::ranges::to<std::vector>();
        return Record{record..., counted, styles, lines, lamps, knots, front, back, rim, sides, tile};
    }

    auto write(std::span<std::byte> room) const -> std::size_t {
        const auto size = size_bytes();
        std::ranges::copy(room.size() < size ? std::vector<std::byte>{} : behind().bytes, room.begin());
        return size;
    }

    auto shown() const {
        return styles | std::views::filter([](const effect_layer_style& style) static { return style.color.w > 0.0F; });
    }
};

struct Figure {
    float height;
    float slope;

    friend auto operator+(const Figure& first, const Figure& second) -> Figure { return {.height = first.height + second.height, .slope = first.slope + second.slope}; }
};

struct Bend {
    float inside;
    float beyond;
};

struct Crossing {
    float straight{};
    float farthest{};
    float figured{};
    float blurred{};
    bool bounded{true};

    auto deviation() const -> float { return blurred + (std::sqrt(4.0F / 3.0F) * figured); }

    auto reach() const -> float {
        constexpr auto at_a_ridge = 3.5F;
        return (bounded ? straight + (at_a_ridge * figured) : farthest) + (effect_layer_style_deviations * blurred);
    }
};

struct Page {
    std::map<const effect_layer*, effect_layer_group> places;
    std::vector<effect_layer_group> groups;
    std::vector<std::byte> bodies;
    std::vector<simd_half4> colors;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIGURES]

constexpr auto unbounded = std::numeric_limits<float>::infinity();
constexpr auto steepest_noise = 2.85F;

auto steepest_rib(std::span<const field_section_corner> corners) -> float {
    return std::ranges::fold_left(std::views::indices(corners.size()), 0.0F, [&](float held, std::size_t index) {
        const bool last = index + 1U == corners.size();
        const auto run = (last ? 1.0F : corners[index + 1U].place) - (index == 0U ? 0.0F : corners[index].place);
        const auto rise = std::abs(corners[last ? 0U : index + 1U].height - corners[index].height);
        return std::max(held, rise > 0.0F ? rise / std::max(run, 0.0F) : 0.0F);
    });
}

auto steepened(const shading_octaves& octaves) -> float {
    const auto finest = octaves.roughness > 0.0F ? std::min(octaves.detail, static_cast<float>(shading_octaves_limit_count - 1U)) : 0.0F;
    const auto shares = std::views::indices(static_cast<std::size_t>(std::ceil(finest)) + 1U) | std::views::transform([&](std::size_t index) {
        const auto octave = static_cast<float>(index);
        const auto share = std::pow(octaves.roughness, octave) * std::min(finest - octave + 1.0F, 1.0F);
        return Figure{.height = share, .slope = share * std::pow(octaves.lacunarity, octave)};
    });
    const auto sum = std::ranges::fold_left(shares, Figure{}, std::plus{});
    return octaves.damping != 0.0F || octaves.advection != 0.0F ? unbounded : sum.slope / sum.height;
}

auto figure_of(const field_pressing& pressing) -> Figure {
    constexpr auto deepest_round = 0.4F;
    const auto corners = borrowed(pressing.corners.first, pressing.corners.count);
    const auto depth = pressing.pitch.x > 0.0F ? std::abs(pressing.depth) : 0.0F;
    const auto rise = std::min(depth / std::max(pressing.pitch.x, std::numeric_limits<float>::min()), deepest_round);
    const auto steepness = pressing.corners.count < 2U ? 4.0F / (1.0F - (4.0F * rise * rise)) : corners.empty() ? unbounded : steepest_rib(corners);
    const auto heights = corners | std::views::transform([](const field_section_corner& corner) static { return std::abs(corner.height); });
    const auto tallest = depth * std::ranges::fold_left(heights, 1.0F, std::ranges::max);
    const auto crossed = pressing.pitch.y > 0.0F ? std::hypot(1.0F, pressing.pitch.x / pressing.pitch.y) * std::sqrt(1.0F + std::abs(std::sin(pressing.skew))) : 1.0F;
    return depth > 0.0F ? Figure{.height = tallest, .slope = tallest * steepness * crossed / pressing.pitch.x} : Figure{};
}

auto figure_of(const effect_layer_swell& swell) -> Figure {
    const auto rate = [](float length) static { return length > 0.0F ? 1.0F / length : 0.0F; };
    const auto shifted = [&](const effect_layer_bend& bend) { return std::abs(bend.depth) * steepest_noise * rate(bend.reach); };
    const auto depth = swell.pitch.x > 0.0F ? std::abs(swell.depth) : 0.0F;
    return {.height = depth, .slope = std::numbers::pi_v<float> * depth * (rate(swell.pitch.x) + rate(swell.pitch.y) + shifted(swell.wide) + shifted(swell.narrow))};
}

auto figure_of(const effect_layer_brushing& brushing) -> Figure {
    const auto narrowest = std::min(brushing.pitch.x, brushing.pitch.y);
    const auto depth = narrowest > 0.0F ? std::abs(brushing.depth) : 0.0F;
    return depth > 0.0F ? Figure{.height = depth, .slope = depth * steepest_noise * steepened(brushing.octaves) / narrowest} : Figure{};
}

auto figure_of(const effect_layer_relief& relief) -> Figure {
    const bool raised = relief.source != effect_layer_relief_source_none && relief.depth != 0.0F;
    return raised ? Figure{.height = std::abs(relief.depth), .slope = unbounded} : Figure{};
}

auto figure_of(const effect_layer_beading& beading) -> Figure {
    const bool strewn = beading.size > 0.0F && beading.share > 0.0F;
    return strewn ? Figure{.height = (0.5F * beading.size * std::tan(0.5F * beading.contact)) + (0.25F * beading.flow), .slope = std::tan(beading.contact)} : Figure{};
}

auto figure_of(const effect_layer_face& face) -> Figure { return figure_of(face.pressing) + figure_of(face.swell) + figure_of(face.brushing) + figure_of(face.relief) + figure_of(face.beading); }

// --- [BENDS]

auto bent(float front, float back, float index) -> Bend {
    const auto inside = std::atan(front) - std::asin(std::sin(std::atan(front)) / index);
    const auto leaving = index * std::sin(inside + std::atan(back));
    const auto beyond = std::abs(leaving) < 1.0F ? std::abs(std::asin(leaving) - std::atan(back)) : std::numbers::pi_v<float>;
    return {.inside = std::abs(std::tan(inside)), .beyond = beyond < std::atan(effect_layer_farthest_exit) ? std::tan(beyond) : effect_layer_farthest_exit};
}

auto crossed(const effect_layer& layer) -> Crossing {
    constexpr auto violet_over_abbe = 1.76F;
    const auto& body = layer.body;
    const auto& material = body.material;
    const auto& backing = body.backing;
    const auto& outline = body.outline;
    const auto ior = std::max(material.ior, 1.0F);
    const auto index = ior + (violet_over_abbe * (ior - 1.0F) * std::max(material.dispersion, 0.0F));
    const auto front = figure_of(body.front) + Figure{.height = 0.0F, .slope = layer.tile != nullptr ? layer.tile->steepest : 0.0F};
    const auto back = figure_of(body.back);
    const auto lean = std::hypot(body.lean.x, body.lean.y);
    const auto depth = backing.thickness + std::abs(outline.dome) + std::max(-outline.rise, 0.0F) + front.height + back.height;
    const auto way = (depth / ior) + backing.distance;
    const auto moved = [&](const Bend& bend) { return (depth * bend.inside) + (backing.distance * bend.beyond); };
    const auto with_the_lean = bent(lean + front.slope, back.slope - lean, index);
    const auto against_it = bent(lean - front.slope, -lean - back.slope, index);
    const Bend steepest{.inside = std::max(with_the_lean.inside, against_it.inside), .beyond = std::max(with_the_lean.beyond, against_it.beyond)};
    const Bend most{.inside = std::sqrt((index * index) - 1.0F), .beyond = effect_layer_farthest_exit};
    const bool rimmed = outline.rise != 0.0F && (outline.bezel.x > 0.0F || outline.bezel.y > 0.0F);
    const bool bounded = !rimmed && outline.dome == 0.0F && std::isfinite(front.slope + back.slope);
    const auto stretched = std::sqrt(1.0F + std::hypot(material.anisotropy.x, material.anisotropy.y));
    const auto frosted = effect_layer_frosted(backing, ior);
    const auto scattered = [&](float roughness, float distance) { return std::pow(std::max(roughness, frosted), 2.0F) * distance; };
    const auto rough = effect_layer_face_spread * (index - 1.0F) * std::hypot(scattered(material.roughness, stretched * way), scattered(backing.roughness, backing.distance));
    const bool clouded = material.haze.w + material.subsurface.w + material.scattering.x + material.scattering.y + material.scattering.z > 0.0F;
    const auto straight = moved(bent(lean, -lean, index));
    const auto farthest = moved(bounded ? steepest : most);
    const auto sloped = bounded ? (index - 1.0F) * ((front.slope * way) + (back.slope * backing.distance)) : 0.0F;
    return {
        .straight = straight,
        .farthest = farthest,
        .figured = std::max(farthest - straight, sloped),
        .blurred = std::max(rough, clouded ? way / std::numbers::sqrt2_v<float> : 0.0F),
        .bounded = bounded
    };
}

auto crossing_of(const effect_layer& layer) -> Crossing { return layer.body.backing.opacity > 0.0F && effect_layer_passes(layer.body.material, layer.body.content) ? crossed(layer) : Crossing{}; }

auto mirrored(const effect_layer_body& body) -> float { return body.backing.opacity > 0.0F && body.light.surroundings.x > 0.0F ? body.light.surroundings.y : 0.0F; }

auto mirrored_deviation(const effect_layer_body& body) -> float {
    const auto rough = std::max({body.material.roughness, body.material.coat_roughness, effect_layer_frosted(body.backing, body.material.ior)});
    return std::numbers::sqrt2_v<float> * rough * rough * mirrored(body);
}

auto softened_reach(const effect_layer& layer) -> float { return std::max(crossing_of(layer).reach(), mirrored(layer.body) + (effect_layer_style_deviations * mirrored_deviation(layer.body))); }

auto body_reach(const effect_layer& layer) -> float { return std::max({softened_reach(layer), layer.body.front.relief.softness, layer.body.back.relief.softness}); }

// --- [READS]

auto finished(const effect_layer_drawing& drawing) -> bool {
    const auto lit = drawing.finish != nullptr && drawing.layer.body.light.lamps > 0U;
    return lit && (drawing.finish->foil.strength > 0.0F || (drawing.finish->flake.strength > 0.0F && drawing.finish->flakes.levels > 0U));
}

auto covers(const effect_layer_drawing& drawing) -> bool { return drawing.layer.body.backing.opacity > 0.0F || finished(drawing); }

auto by_opacity(const effect_layer& layer) -> bool { return layer.body.outline.source == effect_layer_outline_source_alpha; }

auto reads_relief(const effect_layer_drawing& drawing) -> bool {
    const auto follows = [](const effect_layer_relief& relief) static { return relief.source == effect_layer_relief_source_picture && relief.depth != 0.0F; };
    return covers(drawing) && (follows(drawing.layer.body.front.relief) || follows(drawing.layer.body.back.relief));
}

auto reads_outline(const effect_layer_drawing& drawing, const Rows& rows) -> bool {
    return !by_opacity(drawing.layer) && std::ranges::any_of(rows.regions, [](const effect_layer_region& region) static { return region.sides == 0U && region.tracing != effect_layer_tracing_none; });
}

auto measures_opacity(const effect_layer_drawing& drawing, const Rows& rows) -> bool {
    const auto& outline = drawing.layer.body.outline;
    const auto measured = [](const effect_layer_style& style) static {
        return style.measure == effect_layer_style_measure_distance || style.line > 0U || style.facing.x != 0.0F || style.facing.y != 0.0F || style.copies == effect_layer_style_copies_swept;
    };
    const auto rises = covers(drawing) && outline.rise != 0.0F && outline.bezel.x > 0.0F;
    return by_opacity(drawing.layer) && rows.regions.empty() && (rises || std::ranges::any_of(rows.shown(), measured));
}

auto softens(const effect_layer_drawing& drawing, const Rows& rows) -> bool {
    const auto blurred = [](const effect_layer_style& style) static {
        return style.measure == effect_layer_style_measure_blurred && style.line == 0U && (style.radius > 0.0F || style.height > 0.0F || style.spread != 0.0F);
    };
    return softened_reach(drawing.layer) > 0.0F || (by_opacity(drawing.layer) && std::ranges::any_of(rows.shown(), blurred));
}

// --- [PICTURES]

auto measured(Plan& plan, Resource layer, const scheduling_request& request, float pixel) -> Resource {
    constexpr auto opacity = 1U << 3U;
    const imaging_distance_transform transform{
        .threshold = 0.5F,
        .first = opacity,
        .second = opacity,
        .complement = 1U,
        .across = shading_texture_wrap_clamp,
        .down = shading_texture_wrap_clamp,
        .texel_size = {pixel, pixel},
        .antialiased = 1U
    };
    return imaging::Nearest_sites::of(plan, transform, layer, request.width, request.height).field(plan, scheduling::as_role(effect_layer_role_beside, plan.picture(scheduling_format_rgba16_float)));
}

auto softened(Plan& plan, Resource layer, const effect_layer_drawing& drawing, float octave) -> Resource {
    const auto& encoding = drawing.encoding;
    const auto repeats = (drawing.across == shading_texture_wrap_periodic ? 1U : 0U) | (drawing.down == shading_texture_wrap_periodic ? 2U : 0U);
    const auto light = plan.picture(scheduling_format_rgba16_float);
    const auto linear = shading_color_encoding{.primaries = encoding.primaries, .transfer = shading_color_transfer_linear};
    const auto decoded = [&] {
        const imaging_present_color color{
            .source = {.encoding = encoding, .alpha = shading_color_alpha_premultiplied}, .destination = {.encoding = linear, .alpha = shading_color_alpha_premultiplied}, .source_peak = 1.0F
        };
        return plan.run({.function = "imaging_present_convert"}, light, {.resources = {layer}, .records = {Record{color}}, .reach = {Reach{}}});
    };
    const auto levels = std::max(static_cast<std::uint32_t>(std::ceil(octave)) + 1U, 2U);
    return imaging::downsampled(plan, encoding.transfer == shading_color_transfer_linear ? layer : decoded(), light, levels, 0U, 0.0F, repeats);
}

// --- [REFUSALS]

auto carried(const effect_layer& layer) -> std::expected<void, scheduling_refusal> {
    const auto rows = Rows::of(layer);
    const auto within_list = [](scheduling::Control_name control, std::uint32_t first, std::size_t count, std::size_t held, std::uint32_t row) static {
        return within(control, count > 0U ? static_cast<double>(first) + static_cast<double>(count) : 0.0, 0.0, static_cast<double>(held), row);
    };
    const auto styled = [&](const effect_layer_style& style, std::uint32_t row) {
        return within("styles.line", style.line, 0.0, static_cast<double>(rows.lines.size()), row)
            .and_then([&] { return within_list("styles.knot_count", style.first_knot, style.knot_count, rows.knots.size(), row); })
            .and_then([&] { return within_list("styles.first_color", style.first_color, style.ink == effect_layer_ink_regions ? rows.regions.size() : 0U, rows.colors.size(), row); });
    };
    const auto tiled = [&] {
        const auto& [origin, extent, columns, down, lanes, steepest] = *layer.tile;
        return every(within("tile.extent", std::min(extent.x, extent.y), least_normal, greatest_finite),
            within("tile.columns", columns, 1U, greatest_finite),
            within("tile.rows", down, 1U, greatest_finite),
            within("tile.lanes", lanes, 1U, shading_surface_tile_lanes));
    };
    const auto drawn = [&](const effect_layer_region& region, std::uint32_t row) { return within_list("regions.sides", region.first_side, region.sides, rows.sides.size(), row); };
    return within("side_count", layer.side_count, 0.0, effect_layer_most_sides)
        .and_then([&] { return within_limits(layer, layer.body.regions, layer.body.styles, layer.body.light.lamps); })
        .and_then([&] { return layer.tile != nullptr ? tiled() : std::expected<void, scheduling_refusal>{}; })
        .and_then([&] { return each_row(rows.regions, drawn); })
        .and_then([&] { return each_row(rows.styles, styled); })
        .and_then([&] {
            return each_row(
                rows.lines, [&](const effect_layer_line& line, std::uint32_t row) { return within_list("lines.color_count", line.first_color, line.color_count, rows.colors.size(), row); });
        });
}

auto flaked(const effect_layer_finish& finish, float side, scheduling::Control_name layers, scheduling::Control_name spacing) -> std::expected<void, scheduling_refusal> {
    const auto& flakes = finish.flakes;
    const auto pixel = 1.0F / std::max(side, 1.0F);
    const auto walked = [&] {
        const auto reach = [&finish, pixel](const graphics::shading::Element_seen& flake) {
            return graphics::shading::Element_reach{.radius = effect_layer_flake_reach(finish.flake, std::max(flake.size, std::numbers::sqrt2_v<float> * pixel), flake.cell, pixel), .swept = 0.0F};
        };
        return every(within(layers, flakes.layers, 0.0, graphics::shading::most_layers(flakes)), within(spacing, flakes.spacing, graphics::shading::least_spacing(flakes, reach), greatest_finite));
    };
    return finish.flake.strength > 0.0F ? walked() : std::expected<void, scheduling_refusal>{};
}

auto carried(const effect_layer_drawing& drawing, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto rows = Rows::of(drawing.layer);
    const auto measures = measures_opacity(drawing, rows);
    const auto& margin = drawing.margin;
    const auto side = [&] {
        return std::min(static_cast<float>(request.width) - ((margin.x + margin.z) / drawing.pixel), static_cast<float>(request.height) - ((margin.y + margin.w) / drawing.pixel));
    };
    return carried(drawing.layer)
        .and_then([&] { return within_limits(drawing, drawing.pixel, drawing.reads); })
        .and_then([&] { return finished(drawing) ? flaked(*drawing.finish, side(), "finish.flakes.layers", "finish.flakes.spacing") : std::expected<void, scheduling_refusal>{}; })
        .and_then([&] { return supplies(request, effect_layer_role_layer, "layer", measures); })
        .and_then([&] { return supplies(request, effect_layer_role_beside, "beside", reads_outline(drawing, rows) || reads_relief(drawing)); })
        .and_then(
            [&] { return within("body.front.relief.source", measures && reads_relief(drawing) ? std::to_underlying(effect_layer_relief_source_picture) : 0U, 0.0, effect_layer_relief_source_light); });
}

auto carried(const effect_layer_sheet& sheet, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto placed = [&](const effect_layer_placed& group, std::uint32_t row) {
        const auto named = [&](scheduling::Control_name control, std::uint32_t number) {
            return within(control, number, 0.0, effect_layer_most_pictures, row).and_then([&] {
                return supplies(request, effect_layer_sheet_role_pictures + std::max(number, 1U) - 1U, control, number > 0U, row);
            });
        };
        return named("groups.picture", group.picture).and_then([&] { return named("groups.beside", group.beside); }).and_then([&] { return carried(*group.layer); });
    };
    return within_limits(sheet, sheet.pixel).and_then([&] { return each_row(borrowed(sheet.groups, sheet.group_count), placed); });
}

// --- [REACH]

auto opening_of(const effect_layer& layer, const Rows& rows, float width, float height) -> float {
    constexpr auto filled = -1.0F;
    const auto& outline = layer.body.outline;
    const auto inward = [&](const effect_layer_style& style) {
        const auto lined = [&] { return effect_layer_line_reach(rows.lines[style.line - 1U], -1.0F) + std::max(std::abs(style.offset.x), std::abs(style.offset.y)) + std::max(-style.spread, 0.0F); };
        return style.line > 0U ? lined() : style.side == effect_layer_style_side_around ? 0.0F : unbounded;
    };
    const auto depth = std::ranges::fold_left(rows.styles | std::views::transform(inward), 0.0F, std::ranges::max);
    const auto cleared = [&](float inset, float corner) { return inset + std::max(depth, std::lerp(depth, corner, 1.0F - (0.5F * std::numbers::sqrt2_v<float>))); };
    const auto framed = [&](const effect_layer_region& region) {
        const auto& [left, top, across, down] = std::array{region.rectangle.x, region.rectangle.y, region.rectangle.z, region.rectangle.w};
        const bool plain = region.sides == 0U && region.tracing == effect_layer_tracing_none && region.growth == 0.0F && region.hole <= 0.0F && (region.arc.y <= 0.0F || region.arc.y >= 1.0F);
        return plain ? cleared(std::max({left, top, width - left - across, height - top - down}), std::max({region.radii.x, region.radii.y, region.radii.z, region.radii.w})) : filled;
    };
    const bool bare = layer.body.backing.opacity <= 0.0F && outline.growth == 0.0F && outline.stretch.x == 1.0F && outline.stretch.y == 1.0F && std::isfinite(depth);
    return !bare                                                                                ? filled
           : outline.source == effect_layer_outline_source_bounds                               ? cleared(0.0F, 0.0F)
           : outline.source == effect_layer_outline_source_regions && rows.regions.size() == 1U ? framed(rows.regions.front())
                                                                                                : filled;
}

auto styles_reach(const effect_layer& layer, const Rows& rows, float width, float height) -> effect_layer_reach {
    const auto& outline = layer.body.outline;
    const auto& origin = layer.body.light.origin;
    const simd_float4 bounds{origin.x, origin.y, width, height};
    const auto lean = std::ranges::fold_left(rows.lamps | std::views::transform([&](const shading_light& lamp) { return effect_layer_lamp_lean(lamp, bounds); }), 0.0F, std::ranges::max);
    const auto farthest = [&](auto counted) {
        return std::ranges::fold_left(rows.shown() | std::views::transform([&](const effect_layer_style& style) {
            return counted(style, effect_layer_style_reach(style, style.line > 0U ? rows.lines[style.line - 1U] : effect_layer_line{}, lean));
        }),
            0.0F,
            std::ranges::max);
    };
    const auto swollen = [](float side, float center, float stretch) static { return std::max(stretch - 1.0F, 0.0F) * side * std::max(center, 1.0F - center); };
    return {
        .read = farthest([&](const effect_layer_style& style, float reach) {
            const auto carried = style.ink == effect_layer_ink_content ? style.pull : 0.0F;
            return std::max(by_opacity(layer) ? reach + (0.5F * effect_layer_style_deviations * std::abs(style.spread)) : 0.0F, carried);
        }),
        .thrown = farthest([](const effect_layer_style& style, float reach) static { return style.side == effect_layer_style_side_within ? 0.0F : reach; })
                  + std::max(swollen(width, outline.center.x, outline.stretch.x), swollen(height, outline.center.y, outline.stretch.y)),
        .opening = opening_of(layer, rows, width, height)
    };
}

auto octave_of(const effect_layer_drawing& drawing, float styles) -> float {
    constexpr auto reads_of_a_deviation = 13.5F;
    const auto& body = drawing.layer.body;
    const auto pixels = (std::max({crossing_of(drawing.layer).deviation(), mirrored_deviation(body), styles / effect_layer_style_deviations}) / drawing.pixel) + 1.0F;
    const auto lanes = body.material.dispersion > 0.0F ? static_cast<float>(shading_spectral_visible_wavelengths) : 1.0F;
    return imaging_blur_octave(pixels * pixels, reads_of_a_deviation * pixels * pixels, std::max(static_cast<float>(drawing.reads) / lanes, 1.0F));
}

auto reach_of(const effect_layer_drawing& drawing, const scheduling_request& request, float styles, float octave) -> Reach {
    constexpr auto whole = std::numeric_limits<std::uint16_t>::max();
    constexpr auto step = 32.0F;
    const auto farthest = std::max(body_reach(drawing.layer), styles);
    const auto pixels = std::ceil(((farthest / drawing.pixel) + std::exp2(1.0F + std::ceil(octave)) + 2.0F) / step) * step;
    const bool bounded = crossing_of(drawing.layer).bounded;
    const auto along = [&](shading_texture_wrap beyond, std::uint32_t extent) {
        const bool read_whole = beyond == shading_texture_wrap_periodic || !bounded || pixels >= static_cast<float>(extent);
        return farthest <= 0.0F ? std::uint16_t{} : read_whole ? whole : static_cast<std::uint16_t>(pixels);
    };
    return {.across = along(drawing.across, request.width), .down = along(drawing.down, request.height)};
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
    const auto reach = styles_reach(*group.layer, rows, group.rectangle.z, group.rectangle.w);
    laid.reach = reach.thrown;
    laid.opening = group.picture > 0U ? -1.0F : reach.opening;
    laid.opacity = group.opacity;
    laid.across = group.across;
    laid.down = group.down;
    page.groups.push_back(laid);
    return page;
}

// --- [PLANS]

auto planned(const effect_layer_drawing& drawing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, effect_layer_role_picture};
    return carried(drawing, request).transform([&] {
        const auto whole = plan.picture(scheduling_format_any);
        const auto layer = plan.supplied(effect_layer_role_layer, whole);
        const auto width = static_cast<float>(request.width) * drawing.pixel;
        const auto height = static_cast<float>(request.height) * drawing.pixel;
        const auto& margin = drawing.margin;
        const effect_layer_region traced{.rectangle = {-margin.x, -margin.y, width, height}, .range = 1.0F, .tracing = effect_layer_tracing_distance};
        const auto stated = Rows::of(drawing.layer);
        const auto measures = measures_opacity(drawing, stated);
        const auto rows = measures ? stated.outlined_by(traced) : stated;
        const auto styles = styles_reach(drawing.layer, stated, width - margin.x - margin.z, height - margin.y - margin.w);
        const auto octave = octave_of(drawing, styles.read);
        const auto reach = reach_of(drawing, request, styles.read, octave);
        const auto levels = !softens(drawing, stated) || !plan.holds(effect_layer_role_layer) ? Resource::none
                            : plan.holds(effect_layer_role_levels)                            ? plan.supplied(effect_layer_role_levels, any_size(whole))
                                                                                              : softened(plan, layer, drawing, octave);
        const auto beside = measures && !plan.holds(effect_layer_role_beside) ? measured(plan, layer, request, drawing.pixel) : plan.supplied(effect_layer_role_beside, any_size(whole));
        const auto body = rows.counted_by(drawing.layer.body);
        const auto finishing = [&] {
            auto finish = *drawing.finish;
            finish.body = body;
            return rows.behind(finish);
        };
        const auto kernels = finished(drawing) ? Effect_kernels{.even = "effect_layer_finish", .varied = "effect_layer_finish_varied"}
                             : covers(drawing) ? Effect_kernels{.even = "effect_layer_body", .varied = "effect_layer_body_varied"}
                                               : Effect_kernels{.even = "effect_layer_styles", .varied = "effect_layer_styles_varied"};
        const effect_placement placement{
            .mix = 1.0F,
            .reads = drawing.reads,
            .blending = {.white = 1.0F},
            .margin = margin,
            .spread = {styles.thrown, styles.thrown},
            .pixel = drawing.pixel,
            .encoding = drawing.encoding,
            .across = drawing.across,
            .down = drawing.down
        };
        draw(plan,
            effect_layer_role_picture,
            {.kernels = kernels,
                .placement = placement,
                .record = finished(drawing) ? finishing() : rows.behind(body),
                .colors = rows.colors,
                .beneath = layer,
                .levels = levels,
                .own = beside,
                .reach = reach,
                .weight = 1.0F + static_cast<float>(rows.styles.size())});
        return std::move(plan);
    });
}

auto planned(const effect_layer_sheet& sheet, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, effect_layer_sheet_role_target};
    return carried(sheet, request).transform([&] {
        const auto whole = plan.picture(scheduling_format_any);
        const auto target = plan.result(effect_layer_sheet_role_target, whole);
        const auto pictures = std::views::indices(std::uint32_t{effect_layer_most_pictures})
                              | std::views::transform([&](std::uint32_t place) { return plan.supplied(effect_layer_sheet_role_pictures + place, standing_whole(any_size(whole))); })
                              | std::ranges::to<std::vector>();
        const auto picture = [&](std::uint32_t slot, std::uint32_t number) {
            return scheduling_argument{.kind = scheduling_argument_kind_texture, .slot = slot, .resource = number > 0U ? std::to_underlying(pictures[number - 1U]) : 0U};
        };
        const effect_layer_canvas canvas{.size = {static_cast<float>(request.width) * sheet.pixel, static_cast<float>(request.height) * sheet.pixel}, .pixel = sheet.pixel, .encoding = sheet.encoding};
        const auto alike = [](const effect_layer_placed& lower, const effect_layer_placed& upper) static { return lower.picture == upper.picture && lower.beside == upper.beside; };
        std::ranges::for_each(borrowed(sheet.groups, sheet.group_count) | std::views::chunk_by(alike), [&](const auto& groups) {
            const auto page = std::ranges::fold_left(groups, Page{}, laid_on);
            const scheduling_target into{
                .resource = std::to_underlying(target),
                .access = &groups.front() == sheet.groups && sheet.cleared != 0U ? scheduling_access_written : scheduling_access_updated,
                .blend = scheduling_blend_over
            };
            const scheduling_draw draw{
                .vertex = "effect_layer_vertex", .targets = &into, .target_count = 1U, .primitive = scheduling_primitive_triangle_strip, .comparison = scheduling_comparison_always
            };
            const auto bodied = std::ranges::any_of(groups, [](const effect_layer_placed& group) static { return group.layer->body.backing.opacity > 0.0F; });
            plan.add({.function = bodied ? "effect_layer_fragment" : "effect_layer_styles_fragment",
                         .draw = &draw,
                         .grid = {effect_layer_group_corners, static_cast<std::uint32_t>(page.groups.size()), 1U}},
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

extern "C" auto effect_layer_reach_of(const effect_layer* layer, float width, float height) noexcept -> effect_layer_reach {
    auto reach = styles_reach(*layer, Rows::of(*layer), width, height);
    reach.read = std::max(body_reach(*layer), reach.read);
    return reach;
}

extern "C" auto effect_layer_rows(const effect_layer* layer, effect_layer_body* counted, void* rows, std::size_t size) noexcept -> std::size_t {
    return scheduling::stated(
        [&] -> std::expected<Rows, scheduling_refusal> {
            const auto held = Rows::of(*layer);
            *counted = held.counted_by(layer->body);
            return held;
        },
        rows,
        size,
        nullptr);
}

extern "C" auto effect_layer_finish_fits(const effect_layer_finish* finish, std::uint32_t width, std::uint32_t height, scheduling_refusal* refusal) noexcept -> bool {
    const auto side = static_cast<float>(std::min(width, height));
    return scheduling::answered(
        scheduling::sized({.width = width, .height = height}).and_then([&] { return flaked(*finish, side, "flakes.layers", "flakes.spacing"); }), data::outcomes::borrowed(refusal));
}

extern "C" auto effect_layer_plan(const effect_layer_drawing* drawing, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*drawing, *request); }, storage, size, refusal);
}

extern "C" auto effect_layer_sheet_plan(const effect_layer_sheet* sheet, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*sheet, *request); }, storage, size, refusal);
}

}
