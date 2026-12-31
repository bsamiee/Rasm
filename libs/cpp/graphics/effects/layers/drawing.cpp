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
#include <numeric>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/vectors.h"
#include "graphics/effects/effect.h"
#include "graphics/effects/effect.hxx"
#include "graphics/imaging/filters/blur.h"
#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/imaging/filters/distance_transform.hxx"
#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/imaging/presentation.h"
#include "graphics/scheduling/errors.hxx"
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

#include "body.h"
#include "finishes.h"
#include "forms.h"
#include "lines.h"
#include "regions.h"
#include "styles.h"

namespace graphics::effects {

namespace {

using data::outcomes::borrowed;
using scheduling::any_size;
using scheduling::counted;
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

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto unbounded = std::numeric_limits<float>::infinity();
constexpr auto steepest_noise = 2.85F;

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
            .front = borrowed(layer.body.front.pressing.corners),
            .back = borrowed(layer.body.back.pressing.corners),
            .rim = borrowed(layer.body.outline.corners),
            .sides = borrowed(layer.sides, layer.side_count),
            .colors = borrowed(layer.colors, layer.color_count),
            .tile = borrowed(static_cast<const std::byte*>(__builtin_assume_aligned(layer.tile, alignof(std::byte))), layer.tile != nullptr ? size_of(*layer.tile) : 0UZ)
        };
    }

    static auto size_of(const shading_surface_tile& tile) -> std::size_t {
        const auto cells = std::size_t{tile.columns} * tile.rows;
        const auto stride = std::saturating_add(sizeof(std::uint32_t), std::saturating_mul(sizeof(std::uint16_t), cells));
        const auto bytes = std::saturating_add(sizeof(shading_surface_tile), std::saturating_mul(std::size_t{tile.lanes}, stride));
        return bytes <= std::numeric_limits<std::uint32_t>::max() ? bytes : 0UZ;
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
        const auto placed = regions | std::views::transform([place = before_sides()](effect_layer_region region) {
            region.first_side = static_cast<std::uint32_t>(place + (region.first_side * sizeof(effect_layer_side)));
            return region;
        });
        return Record{record..., placed, styles, lines, lamps, knots, front, back, rim, sides, tile};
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
    float reach{};
    float deviation{};
    bool bounded{true};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIGURES]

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
    const auto corners = borrowed(pressing.corners);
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
    const auto entry = std::atan(front);
    const auto exit = std::atan(back);
    const auto inside = entry - std::asin(std::sin(entry) / index);
    const auto leaving = index * std::sin(inside + exit);
    const auto beyond = std::abs(leaving) < 1.0F ? std::abs(std::asin(leaving) - exit) : std::numbers::pi_v<float>;
    return {.inside = std::abs(std::tan(inside)), .beyond = beyond < std::atan(effect_layer_farthest_exit) ? std::tan(beyond) : effect_layer_farthest_exit};
}

auto crossed(const effect_layer& layer) -> Crossing {
    constexpr auto violet_over_abbe = 1.76F;
    constexpr auto at_a_ridge = 3.5F;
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
    const auto figured = std::max(farthest - straight, sloped);
    const auto blurred = std::max(rough, clouded ? way / std::numbers::sqrt2_v<float> : 0.0F);
    return {
        .reach = (bounded ? straight + (at_a_ridge * figured) : farthest) + (effect_layer_style_deviations * blurred), .deviation = blurred + (std::sqrt(4.0F / 3.0F) * figured), .bounded = bounded
    };
}

auto crossing_of(const effect_layer& layer) -> Crossing {
    const auto& body = layer.body;
    const auto through = body.backing.opacity > 0.0F && effect_layer_passes(body.material, body.content) ? crossed(layer) : Crossing{};
    const auto reflected = body.backing.opacity > 0.0F && body.light.surroundings.x > 0.0F ? body.light.surroundings.y : 0.0F;
    const auto rough = std::max({body.material.roughness, body.material.coat_roughness, effect_layer_frosted(body.backing, body.material.ior)});
    const auto deviation = std::numbers::sqrt2_v<float> * rough * rough * reflected;
    return {.reach = std::max(through.reach, reflected + (effect_layer_style_deviations * deviation)), .deviation = std::max(through.deviation, deviation), .bounded = through.bounded};
}

auto body_reach(const effect_layer_body& body, Crossing crossing) -> float { return std::max({crossing.reach, body.front.relief.softness, body.back.relief.softness}); }

// --- [READS]

auto by_opacity(const effect_layer& layer) -> bool { return layer.body.outline.source == effect_layer_outline_source_alpha; }

auto reads_beside(const effect_layer_body& body, const Rows& rows, bool covers) -> bool {
    const auto follows = [](const effect_layer_relief& relief) static { return relief.source == effect_layer_relief_source_picture && relief.depth != 0.0F; };
    const auto traced = [](const effect_layer_region& region) static { return region.sides == 0U && region.tracing != effect_layer_tracing_none; };
    return (covers && (follows(body.front.relief) || follows(body.back.relief))) || std::ranges::any_of(rows.regions, traced);
}

auto softens(const effect_layer_drawing& drawing, const Rows& rows, Crossing crossing) -> bool {
    const auto blurred = [](const effect_layer_style& style) static {
        return style.measure == effect_layer_style_measure_blurred && style.line == 0U && (style.radius > 0.0F || style.height > 0.0F || style.spread != 0.0F);
    };
    return crossing.reach > 0.0F || (by_opacity(drawing.layer) && std::ranges::any_of(rows.shown(), blurred));
}

// --- [PICTURES]

auto measured(Plan& plan, Resource layer, const scheduling_request& request, packed_float2 texel) -> Resource {
    constexpr auto opacity = 1U << 3U;
    const imaging_distance_transform transform{
        .threshold = 0.5F, .first = opacity, .second = opacity, .complement = 1U, .across = shading_texture_wrap_clamp, .down = shading_texture_wrap_clamp, .texel_size = texel, .antialiased = 1U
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

auto carried(const effect_layer& layer, const Rows& rows) -> std::expected<void, scheduling_refusal> {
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
        return every(within("tile.extent", extent.x, least_normal, greatest_finite),
            within("tile.extent", extent.y, least_normal, greatest_finite),
            within("tile.columns", columns, 1U, greatest_finite),
            within("tile.rows", down, 1U, greatest_finite),
            within("tile.lanes", lanes, 1U, shading_surface_tile_lanes),
            within("tile", rows.tile.size_bytes(), sizeof(shading_surface_tile), std::numeric_limits<std::uint32_t>::max()));
    };
    const auto drawn = [&](const effect_layer_region& region, std::uint32_t row) { return within_list("regions.sides", region.first_side, region.sides, rows.sides.size(), row); };
    const auto& body = layer.body;
    const auto corners = [](scheduling::Control_name name, const field_section_corner_rows& list) static { return counted(name, list.count, list.first != nullptr, list.count); };
    return every(counted("side_count", layer.side_count, layer.sides != nullptr, effect_layer_most_sides),
        counted("body.regions", body.regions, layer.regions != nullptr, effect_layer_most_regions),
        counted("body.styles", body.styles, layer.styles != nullptr, effect_layer_most_styles),
        counted("body.lines", body.lines, layer.lines != nullptr, body.lines),
        counted("knot_count", layer.knot_count, layer.knots != nullptr, layer.knot_count),
        counted("color_count", layer.color_count, layer.colors != nullptr, layer.color_count),
        corners("body.front.pressing.corners", body.front.pressing.corners),
        corners("body.back.pressing.corners", body.back.pressing.corners),
        corners("body.outline.corners", body.outline.corners),
        scheduling::direct_lamps("body.light.lamps", layer.lamps, body.light.lamps, effect_layer_most_lamps))
        .and_then([&] { return layer.tile != nullptr ? tiled() : std::expected<void, scheduling_refusal>{}; })
        .and_then([&] { return within("body", rows.size_bytes(), 0U, std::numeric_limits<std::uint32_t>::max() - sizeof(effect_layer_body)); })
        .and_then([&] { return each_row(rows.regions, drawn); })
        .and_then([&] { return each_row(rows.styles, styled); })
        .and_then([&] {
            return each_row(
                rows.lines, [&](const effect_layer_line& line, std::uint32_t row) { return within_list("lines.color_count", line.first_color, line.color_count, rows.colors.size(), row); });
        });
}

auto texel_of(packed_float2 size, const scheduling_request& request) -> std::expected<packed_float2, scheduling_refusal> {
    return scheduling::sized(request).and_then([&] {
        const packed_float2 texel{size.x / static_cast<float>(request.width), size.y / static_cast<float>(request.height)};
        return every(within("size", texel.x, 0x1p-10, 0x1p10), within("size", texel.y, 0x1p-10, 0x1p10)).transform([&] { return texel; });
    });
}

auto flaked(const effect_layer_finish& finish, float pixel, scheduling::Control_name layers, scheduling::Control_name spacing) -> std::expected<void, scheduling_refusal> {
    const auto& flakes = finish.flakes;
    const auto walked = [&] {
        const auto reach = [&finish, pixel](const graphics::shading::Element_seen& flake) {
            return graphics::shading::Element_reach{.radius = effect_layer_flake_reach(finish.flake, std::max(flake.size, std::numbers::sqrt2_v<float> * pixel), flake.cell, pixel), .swept = 0.0F};
        };
        return every(within(layers, flakes.layers, 0.0, graphics::shading::most_layers(flakes)), within(spacing, flakes.spacing, graphics::shading::least_spacing(flakes, reach), greatest_finite));
    };
    return finish.flake.strength > 0.0F ? walked() : std::expected<void, scheduling_refusal>{};
}

auto carried(const effect_layer_sheet& sheet, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto placed = [&](const effect_layer_placed& group, std::uint32_t row) {
        const auto named = [&](scheduling::Control_name control, std::uint32_t number) {
            return within(control, number, 0.0, effect_layer_most_pictures, row).and_then([&] {
                return supplies(request, effect_layer_sheet_role_pictures + std::max(number, 1U) - 1U, control, number > 0U, row);
            });
        };
        const auto& layer = *group.layer;
        const auto rows = Rows::of(layer);
        return every(named("groups.picture", group.picture), named("groups.beside", group.beside), within("groups.opacity", group.opacity, 0.0, 1.0, row), carried(layer, rows)).and_then([&] {
            return within("groups.beside", group.beside, reads_beside(layer.body, rows, layer.body.backing.opacity > 0.0F) ? 1U : 0U, effect_layer_most_pictures, row);
        });
    };
    return every(within_limits(sheet, sheet.size, sheet.cleared), within("group_count", sheet.group_count, 0U, sheet.groups != nullptr ? std::numeric_limits<std::uint32_t>::max() : 0U)).and_then([&] {
        return each_row(borrowed(sheet.groups, sheet.group_count), placed);
    });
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
        const auto inset = region.rectangle.xy;
        const auto opposite = simd_float2{width, height} - inset - region.rectangle.zw;
        const bool plain = region.sides == 0U && region.tracing == effect_layer_tracing_none && region.growth == 0.0F && region.hole <= 0.0F && (region.arc.y <= 0.0F || region.arc.y >= 1.0F);
        return plain ? cleared(simd_reduce_max(simd_max(inset, opposite)), simd_reduce_max(region.radii)) : filled;
    };
    const bool bare = layer.body.backing.opacity <= 0.0F && outline.growth == 0.0F && outline.stretch.x == 1.0F && outline.stretch.y == 1.0F && std::isfinite(depth);
    return !bare                                                                                ? filled
           : outline.source == effect_layer_outline_source_bounds                               ? cleared(0.0F, 0.0F)
           : outline.source == effect_layer_outline_source_regions && rows.regions.size() == 1U ? framed(rows.regions.front())
                                                                                                : filled;
}

auto styles_reach(const effect_layer& layer, const Rows& rows, float width, float height, bool open) -> effect_layer_reach {
    const auto& outline = layer.body.outline;
    const auto& origin = layer.body.light.origin;
    const simd_float4 bounds{origin.x, origin.y, width, height};
    const auto lean = std::ranges::fold_left(rows.lamps | std::views::transform([&](const shading_light& lamp) { return effect_layer_lamp_lean(lamp, bounds); }), 0.0F, std::ranges::max);
    const auto farthest = std::ranges::fold_left(rows.shown(), simd_float2{}, [&](simd_float2 held, const effect_layer_style& style) {
        const auto reach = effect_layer_style_reach(style, style.line > 0U ? rows.lines[style.line - 1U] : effect_layer_line{}, lean);
        const auto carried = style.ink == effect_layer_ink_content ? style.pull : 0.0F;
        const auto read = by_opacity(layer) ? reach + (0.5F * effect_layer_style_deviations * std::abs(style.spread)) : 0.0F;
        return simd_max(held, simd_float2{std::max(read, carried), style.side == effect_layer_style_side_within ? 0.0F : reach});
    });
    const auto swollen = [](float side, float center, float stretch) static { return std::max(stretch - 1.0F, 0.0F) * side * std::max(center, 1.0F - center); };
    return {
        .read = farthest.x,
        .thrown = farthest.y + std::max(swollen(width, outline.center.x, outline.stretch.x), swollen(height, outline.center.y, outline.stretch.y)),
        .opening = open ? opening_of(layer, rows, width, height) : -1.0F
    };
}

auto octave_of(const effect_layer_drawing& drawing, packed_float2 texel, Crossing crossing, float styles) -> float {
    constexpr auto reads_of_a_deviation = 13.5F;
    const auto& body = drawing.layer.body;
    const auto pixels = (std::max(crossing.deviation, styles / effect_layer_style_deviations) / std::min(texel.x, texel.y)) + 1.0F;
    const auto lanes = body.material.dispersion > 0.0F ? static_cast<float>(shading_spectral_visible_wavelengths) : 1.0F;
    return imaging_blur_octave(pixels * pixels, reads_of_a_deviation * pixels * pixels, std::max(static_cast<float>(drawing.reads) / lanes, 1.0F));
}

auto reach_of(const effect_layer_drawing& drawing, packed_float2 texel, const scheduling_request& request, Crossing crossing, float styles, float octave) -> Reach {
    constexpr auto whole = std::numeric_limits<std::uint16_t>::max();
    constexpr auto step = 32.0F;
    const auto farthest = std::max(body_reach(drawing.layer.body, crossing), styles);
    const auto along = [&](shading_texture_wrap beyond, float pitch, std::uint32_t extent) {
        const auto pixels = std::ceil(((farthest / pitch) + std::exp2(1.0F + std::ceil(octave)) + 2.0F) / step) * step;
        const bool read_whole = beyond == shading_texture_wrap_periodic || !crossing.bounded || pixels >= static_cast<float>(std::min(extent, std::uint32_t{whole}));
        return farthest <= 0.0F ? std::uint16_t{} : read_whole ? whole : static_cast<std::uint16_t>(pixels);
    };
    return {.across = along(drawing.across, texel.x, request.width), .down = along(drawing.down, texel.y, request.height)};
}

// --- [GROUPS]

auto page_of(const effect_layer_canvas& canvas, std::span<const effect_layer_placed> groups) -> std::expected<scheduling::Reads, scheduling_refusal> {
    std::map<const effect_layer*, std::pair<std::uint32_t, std::uint32_t>> places;
    Record bodies;
    auto& bytes = bodies.bytes;
    const auto placed = [&](const effect_layer_placed& group) {
        const auto rows = Rows::of(*group.layer);
        const auto place = places.lower_bound(group.layer);
        const bool known = place != places.end() && place->first == group.layer;
        const auto palette = scheduling::aligned(bytes.size() + sizeof(effect_layer_body) + rows.size_bytes(), alignof(simd_half4));
        const auto end = scheduling::aligned(palette + rows.colors.size_bytes(), alignof(effect_layer_body));
        const auto stored = [&] {
            const auto body = static_cast<std::uint32_t>(bytes.size());
            bytes.append_range(rows.behind(rows.counted_by(group.layer->body)).bytes);
            bytes.resize(palette);
            const auto colors = rows.colors.empty() ? 0U : static_cast<std::uint32_t>(palette);
            bytes.append_range(std::as_bytes(rows.colors));
            bytes.resize(end);
            return places.emplace_hint(place, group.layer, std::pair{body, colors});
        };
        return within("groups", known ? bytes.size() : end, 0UZ, std::numeric_limits<std::uint32_t>::max()).transform([&] {
            const auto& [body, colors] = (known ? place : stored())->second;
            const auto reach = styles_reach(*group.layer, rows, group.rectangle.z, group.rectangle.w, group.picture == 0U);
            return effect_layer_group{
                .rectangle = group.rectangle,
                .reach = reach.thrown,
                .opening = reach.opening,
                .opacity = group.opacity,
                .body = body,
                .colors = colors,
                .across = group.across,
                .down = group.down,
                .color_count = static_cast<std::uint32_t>(rows.colors.size())
            };
        });
    };
    return data::outcomes::traverse(groups, placed).transform([&](const auto& records) {
        scheduling::Reads reads;
        reads.records.reserve(3UZ);
        reads.records.push_back(Record{canvas}.read_by(scheduling_stage_vertex, scheduling_stage_main));
        reads.records.push_back(Record{records}.read_by(scheduling_stage_vertex, scheduling_stage_main));
        reads.records.push_back(std::move(bodies));
        return reads;
    });
}

// --- [PLANS]

auto planned(const effect_layer_drawing& drawing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& [layer_data, finish, margin, size, encoding, reads, across, down] = drawing;
    const auto& body = layer_data.body;
    const auto& outline = body.outline;
    const auto stated = Rows::of(layer_data);
    const bool finished = finish != nullptr && body.light.lamps > 0U && (finish->foil.strength > 0.0F || (finish->flake.strength > 0.0F && finish->flakes.levels > 0U));
    const bool covers = finished || body.backing.opacity > 0.0F;
    const bool rises = covers && outline.rise != 0.0F && outline.bezel.x > 0.0F;
    const auto measured_style = [](const effect_layer_style& style) static {
        return style.measure == effect_layer_style_measure_distance || style.line > 0U || style.facing.x != 0.0F || style.facing.y != 0.0F || style.copies == effect_layer_style_copies_swept;
    };
    const packed_float2 extent{size.x - margin.x - margin.z, size.y - margin.y - margin.w};
    const auto fitted = [&](packed_float2 texel) {
        const bool measures = by_opacity(layer_data) && stated.regions.empty() && (rises || std::ranges::any_of(stated.shown(), measured_style));
        const bool beside = reads_beside(body, stated, covers);
        const auto flakes = [&] {
            return scheduling::sized(extent, texel).and_then([&] { return flaked(*finish, effect_pixel_share(extent, texel), "finish.flakes.layers", "finish.flakes.spacing"); });
        };
        return every(finished ? flakes() : std::expected<void, scheduling_refusal>{},
            supplies(request, effect_layer_role_layer, "layer", measures),
            supplies(request, effect_layer_role_beside, "beside", beside),
            within("body.front.relief.source", measures && beside ? std::to_underlying(effect_layer_relief_source_picture) : 0U, 0.0, effect_layer_relief_source_light))
            .transform([&] { return std::pair{texel, measures}; });
    };
    const auto accepted = every(carried(layer_data, stated), within_limits(drawing, drawing.size, drawing.reads)).and_then([&] { return texel_of(size, request); }).and_then(fitted);
    return accepted.transform([&](std::pair<packed_float2, bool> fitted_layer) {
        const auto& [texel, measures] = fitted_layer;
        Plan plan{request, effect_layer_role_picture};
        const auto whole = plan.picture();
        const auto layer = plan.supplied(effect_layer_role_layer, whole);
        const effect_layer_region traced{.rectangle = {-margin.x, -margin.y, size.x, size.y}, .range = 1.0F, .tracing = effect_layer_tracing_distance};
        const auto rows = measures ? stated.outlined_by(traced) : stated;
        const auto styles = styles_reach(layer_data, stated, extent.x, extent.y, false);
        const auto crossing = crossing_of(layer_data);
        const auto octave = octave_of(drawing, texel, crossing, styles.read);
        const auto reach = reach_of(drawing, texel, request, crossing, styles.read, octave);
        const auto levels = !softens(drawing, stated, crossing) || !plan.holds(effect_layer_role_layer) ? Resource::none
                            : plan.holds(effect_layer_role_levels)                                      ? plan.required(effect_layer_role_levels, any_size(whole))
                                                                                                        : softened(plan, layer, drawing, octave);
        const auto beside = measures && !plan.holds(effect_layer_role_beside) ? measured(plan, layer, request, texel) : plan.supplied(effect_layer_role_beside, any_size(whole));
        const auto laid = rows.counted_by(body);
        const auto finishing = [&] {
            auto coat = *finish;
            coat.body = laid;
            return rows.behind(coat);
        };
        const effect_placement placement{
            .mix = 1.0F, .reads = reads, .blending = {.white = 1.0F}, .margin = margin, .spread = {styles.thrown, styles.thrown}, .texel = texel, .encoding = encoding, .across = across, .down = down
        };
        draw(plan,
            effect_layer_role_picture,
            {.function = finished ? "effect_layer_finish"
                         : covers ? "effect_layer_body"
                                  : "effect_layer_styles",
                .placement = placement,
                .record = finished ? finishing() : rows.behind(laid),
                .colors = rows.colors,
                .beneath = layer,
                .levels = levels,
                .own = beside,
                .reach = reach,
                .weight = 1.0F + static_cast<float>(rows.styles.size())});
        return plan;
    });
}

auto planned(const effect_layer_sheet& sheet, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return carried(sheet, request).and_then([&] { return texel_of(sheet.size, request); }).and_then([&](packed_float2 texel) {
        Plan plan{request, effect_layer_sheet_role_target};
        const auto whole = plan.picture();
        const auto target = plan.result(effect_layer_sheet_role_target, whole);
        const auto clear = [&] {
            plan.update(Plan::spread_over({.function = "effect_layer_clear"}, whole), target, {}, scheduling_access_written);
            return std::expected<Plan, scheduling_refusal>{std::move(plan)};
        };
        std::array<Resource, effect_layer_most_pictures> pictures{};
        std::ranges::transform(std::views::indices(std::uint32_t{effect_layer_most_pictures}), pictures.begin(), [&](std::uint32_t place) {
            return plan.supplied(effect_layer_sheet_role_pictures + place, standing_whole(any_size(whole)));
        });
        const auto picture = [&](std::uint32_t slot, std::uint32_t number) { return scheduling::texture(slot, number > 0U ? pictures[number - 1U] : Resource::none); };
        const effect_layer_canvas canvas{.size = sheet.size, .texel = texel, .encoding = sheet.encoding};
        const auto alike = [](const effect_layer_placed& lower, const effect_layer_placed& upper) static { return lower.picture == upper.picture && lower.beside == upper.beside; };
        const auto draw_page = [&](const auto& groups) {
            const scheduling_target into{
                .resource = std::to_underlying(target),
                .access = &groups.front() == sheet.groups && sheet.cleared != 0U ? scheduling_access_written : scheduling_access_updated,
                .blend = scheduling_blend_over
            };
            const scheduling_draw draw{
                .vertex = "effect_layer_vertex", .targets = &into, .target_count = 1U, .primitive = scheduling_primitive_triangle_strip, .comparison = scheduling_comparison_always
            };
            const auto bodied = std::ranges::any_of(groups, [](const effect_layer_placed& group) static { return group.layer->body.backing.opacity > 0.0F; });
            return page_of(canvas, groups).transform([&](const scheduling::Reads& reads) {
                plan.add(
                    {.function = bodied ? "effect_layer_fragment" : "effect_layer_styles_fragment", .draw = &draw, .grid = {effect_layer_group_corners, static_cast<std::uint32_t>(groups.size()), 1U}},
                    {picture(0U, groups.front().beside), picture(1U, groups.front().picture)},
                    reads);
            });
        };
        return sheet.group_count == 0U && sheet.cleared != 0U
                   ? clear()
                   : data::outcomes::each(borrowed(sheet.groups, sheet.group_count) | std::views::chunk_by(alike), draw_page).transform([&] { return std::move(plan); });
    });
}

}

// --- [INTERFACE]

extern "C" auto effect_layer_reach_of(const effect_layer* layer, float width, float height) noexcept -> effect_layer_reach {
    const auto rows = Rows::of(*layer);
    return carried(*layer, rows)
        .transform([&] {
            auto reach = styles_reach(*layer, rows, width, height, true);
            reach.read = std::max(body_reach(layer->body, crossing_of(*layer)), reach.read);
            return reach;
        })
        .value_or(effect_layer_reach{});
}

extern "C" auto effect_layer_rows(const effect_layer* layer, effect_layer_body* counted, void* rows __attribute__((noescape)), std::size_t size) noexcept -> std::size_t {
    return scheduling::stated(
        [&] -> std::expected<Rows, scheduling_refusal> {
            const auto held = Rows::of(*layer);
            const auto accepted = carried(*layer, held);
            *counted = accepted ? held.counted_by(layer->body) : effect_layer_body{};
            return accepted.transform([&] { return held; });
        },
        rows,
        size,
        nullptr);
}

extern "C" auto effect_layer_finish_fits(const effect_layer_finish* finish, packed_float2 extent, packed_float2 texel, scheduling_refusal* refusal) noexcept -> bool {
    return scheduling::answered(extent, texel, refusal, [&] { return flaked(*finish, effect_pixel_share(extent, texel), "flakes.layers", "flakes.spacing"); });
}

SCHEDULING_PLAN(effect_layer, effect_layer_drawing, drawing)

SCHEDULING_PLAN(effect_layer_sheet, effect_layer_sheet, sheet)

}
