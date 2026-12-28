#include "local_tone.h"

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <iterator>
#include <limits>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::halved;
using scheduling::listed;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto smallest = double{std::numeric_limits<float>::min()};
constexpr auto greatest = double{std::numeric_limits<float>::max()};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SETTINGS]

auto clears(const Local_tone& tone) -> bool { return std::abs(tone.haze.strength) > 0.0F; }

auto equalizes(const Local_tone& tone) -> bool { return std::abs(tone.equalization.amount) > 0.0F; }

auto shapes(const Local_tone& tone) -> bool {
    return equalizes(tone) || std::max({std::abs(tone.contrast.x - 1.0F), std::abs(tone.contrast.y - 1.0F), std::abs(tone.lift.x), std::abs(tone.lift.y)}) > 0.0F;
}

auto reference_count(const Local_tone& tone) -> std::uint32_t {
    const auto apart = static_cast<std::uint32_t>(std::ceil((tone.brightest - tone.darkest) / tone.edge));
    return std::clamp<std::uint32_t>(apart + 1U, 2U, local_tone_references);
}

// --- [REFUSALS]

auto widening(std::span<const Detail_gain> gains) -> std::expected<void, scheduling_refusal> {
    return std::ranges::fold_left(std::views::indices(gains.size()), std::expected<void, scheduling_refusal>{}, [gains](const auto& held, std::size_t row) {
        const float least = row == 0U ? std::numeric_limits<float>::min() : gains[row - 1U].width;
        return held.and_then([&] { return within("gains.width", double{gains[row].width}, double{least}, greatest, static_cast<std::uint32_t>(row) + 1U); });
    });
}

auto tiled(const Tone_equalization& equalization, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr auto most = 64U;
    return within("tone.equalization.columns", equalization.columns, 1.0, std::min(request.width, most))
        .and_then([&] { return within("tone.equalization.rows", equalization.rows, 1.0, std::min(request.height, most)); })
        .and_then([&] { return within("tone.equalization.range", double{equalization.range}, smallest, greatest); });
}

auto carried(const Tone_by_area& settings, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr double longest_side = 16384.0;
    const auto& tone = settings.tone;
    const auto asks = [](std::uint64_t among, local_tone_role role) static { return (among >> std::uint32_t{role} & 1U) != 0U; };
    const bool reads_scene = request.wanted != std::uint64_t{1} << local_tone_role_veil;
    return within("width", request.width, 1.0, longest_side)
        .and_then([&] { return within("height", request.height, 1.0, longest_side); })
        .and_then([&] { return within("scene", asks(request.held, local_tone_role_scene) ? 1.0 : 0.0, reads_scene ? 1.0 : 0.0, 1.0); })
        .and_then([&] { return within("tone.edge", double{tone.edge}, smallest, greatest); })
        .and_then([&] {
            const auto darker = double{std::nextafter(tone.darkest, std::numeric_limits<float>::max())};
            return within("tone.brightest", double{tone.brightest}, darker, double{tone.darkest} + double{tone.edge} * static_cast<double>(local_tone_references - 1U));
        })
        .and_then([&] { return within("area", double{settings.area}, 0.0, 1.0); })
        .and_then([&] { return within("veil", double{settings.veil}, 0.0, 1.0); })
        .and_then([&] { return widening(listed(settings.gains, settings.gain_count)); })
        .and_then([&] { return equalizes(tone) || asks(request.wanted, local_tone_role_curves) ? tiled(tone.equalization, request) : std::expected<void, scheduling_refusal>{}; });
}

// --- [SIZES]

auto level_across(float share, std::uint32_t side) -> std::uint32_t { return static_cast<std::uint32_t>(std::max(std::ilogb(share * static_cast<float>(side)), 0)); }

auto gain_over(std::span<const Detail_gain> gains, float width) -> float {
    const auto above = std::ranges::upper_bound(gains, width, {}, &Detail_gain::width);
    const auto& wider = above == gains.end() ? gains.back() : *above;
    const auto& narrower = above == gains.begin() ? gains.front() : *std::prev(above);
    const float apart = std::log2(wider.width / narrower.width);
    return apart > 0.0F ? std::lerp(narrower.gain, wider.gain, std::log2(width / narrower.width) / apart) : narrower.gain;
}

auto band_gains(std::span<const Detail_gain> gains, std::uint32_t side, std::uint32_t levels) -> std::vector<float> {
    auto held = std::views::indices(gains.empty() ? 0U : levels)
                | std::views::transform([&](std::uint32_t band) { return gain_over(gains, std::ldexp(1.0F, static_cast<int>(band)) / static_cast<float>(side)); })
                | std::ranges::to<std::vector>();
    const auto last = std::ranges::find_last_if(held, [](float gain) static { return std::abs(gain) > 0.0F; });
    held.erase(last.empty() ? held.begin() : std::next(last.begin()), held.end());
    return held;
}

// --- [LEVELS]

auto averaged(Plan& plan, const Local_tone_pass& pass, const scheduling_resource& picture, const std::vector<Resource>& reads) -> std::vector<Resource> {
    const auto planes = [&](std::uint32_t level) {
        auto content = std::ranges::fold_left(std::views::indices(level), picture, [](const scheduling_resource& finer, std::uint32_t) static { return halved(finer); });
        content.kind = scheduling_resource_kind_planes;
        content.extent[2] = pass.references / 4U + 1U + (level <= pass.veil ? (pass.references + 1U) / 2U : 0U);
        return content;
    };
    std::vector<Resource> levels{};
    std::ranges::for_each(std::views::iota(1U, std::max(pass.levels, pass.veil) + 1U), [&](std::uint32_t level) {
        const auto content = planes(level);
        const auto count = content.extent[2];
        levels.push_back(level == 1U ? plan.run({.function = "imaging_tone_levels", .weight = static_cast<float>(count)}, content, {.resources = reads, .records = {Record{pass}}})
                                     : plan.run({.function = "imaging_tone_reduced", .grid = {0U, 0U, count}}, content, {.resources = {levels.back()}}));
    });
    return levels;
}

// --- [PICTURE]

auto planned(const Tone_by_area& settings, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return carried(settings, request).transform([&] {
        Plan plan{request, local_tone_role_picture};
        const auto& tone = settings.tone;
        const Record controls{tone};
        const auto image = [&](scheduling_format format) { return plane(format, request.width, request.height); };
        const auto supplied = [&](local_tone_role role) { return plan.supplied(role, image(scheduling_format_any)); };
        const auto scene = supplied(local_tone_role_scene);

        // --- [HAZE]

        const auto veiled = [&] {
            const bool measured = plan.holds(local_tone_role_depth) && !plan.holds(local_tone_role_veil);
            return measured ? plan.run({.function = "imaging_depth_veil"},
                                  as_role(local_tone_role_veil, image(scheduling_format_r16_float)),
                                  {.resources = {supplied(local_tone_role_depth)}, .records = {Record{Depth_veil{.density = settings.density}}}})
                            : supplied(local_tone_role_veil);
        };
        const auto lit = [&] {
            return settings.measures_air != 0U ? plan.run({.function = "imaging_airlight", .grid = {1U, 1U, 1U}, .unit = scheduling_unit_groups, .group = {airlight_side, airlight_side, 1U}},
                                                     as_role(local_tone_role_air, plane(scheduling_format_rgba16_float, airlight_side, airlight_side)),
                                                     {.resources = {scene}, .records = {controls}})
                                               : supplied(local_tone_role_air);
        };
        const auto veil = clears(tone) || plan.wants(local_tone_role_veil) ? veiled() : Resource::none;
        const auto air = clears(tone) || plan.wants(local_tone_role_air) ? lit() : Resource::none;

        // --- [CURVES]

        const auto measured = [&] {
            const auto areas = tone.equalization.columns * tone.equalization.rows;
            return plan.run({.function = "imaging_tone_curves", .grid = {1U, areas, 1U}, .unit = scheduling_unit_groups, .cut = scheduling_axis_flags_y},
                as_role(local_tone_role_curves, plane(scheduling_format_r16_unorm, tone_curve_bins, areas)),
                {.resources = {scene}, .records = {controls}});
        };
        const auto curves = equalizes(tone) || plan.wants(local_tone_role_curves) ? measured() : Resource::none;

        // --- [AREAS]

        const auto side = std::min(request.width, request.height);
        const auto last = std::min(static_cast<std::uint32_t>(std::bit_width(std::max(request.width, request.height) - 1U)), std::uint32_t{local_tone_levels});
        const auto gains = band_gains(listed(settings.gains, settings.gain_count), side, last);
        const auto base = shapes(tone) ? std::min(level_across(settings.area, side), last) : 0U;
        const auto shared = std::max(level_across(settings.veil, side), veil == Resource::none ? 1U : 0U);
        const Local_tone_pass pass{
            .tone = tone, .references = reference_count(tone), .levels = std::max(base, static_cast<std::uint32_t>(gains.size())), .base = base, .veil = clears(tone) ? std::min(shared, last) : 0U
        };
        const auto levels = averaged(plan, pass, image(scheduling_format_rgba16_float), pass.veil > 0U ? std::vector{scene, air, veil} : std::vector{scene});
        auto reads = std::vector{scene, curves, air, veil};
        reads.append_range(levels);
        auto weights = gains;
        weights.resize(std::max(pass.levels, 1U));
        plan.run({.function = "imaging_local_tone", .weight = 1.0F + static_cast<float>(pass.levels)},
            as_role(local_tone_role_picture, image(scheduling_format_any)),
            {.resources = std::move(reads), .records = {Record{pass}, Record{}, Record{weights}}});
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_local_tone_plan(const Tone_by_area* tone, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*tone, *request); }, storage, size, refusal);
}
