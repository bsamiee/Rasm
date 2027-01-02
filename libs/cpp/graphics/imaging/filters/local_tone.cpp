#include "local_tone.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstdint>
#include <expected>
#include <iterator>
#include <limits>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

namespace graphics::imaging {

namespace {

using data::outcomes::borrowed;
using scheduling::around;
using scheduling::as_role;
using scheduling::each_row;
using scheduling::every;
using scheduling::halved;
using scheduling::includes;
using scheduling::inside_whole;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::sized;
using scheduling::standing_whole;
using scheduling::supplies;
using scheduling::whole_of;
using scheduling::within;
using scheduling::within_limits;

// --- [TYPES] ---------------------------------------------------------------------------

struct Averaged {
    scheduling_resource layers;
    std::uint32_t first;
    std::uint32_t last;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SETTINGS]

auto clears(const imaging_local_tone& tone) -> bool { return std::abs(tone.haze.strength) > 0.0F; }

auto equalizes(const imaging_local_tone& tone) -> bool { return std::abs(tone.equalization.amount) > 0.0F; }

auto shapes(const imaging_local_tone& tone) -> bool {
    return equalizes(tone) || std::max({std::abs(tone.contrast.x - 1.0F), std::abs(tone.contrast.y - 1.0F), std::abs(tone.lift.x), std::abs(tone.lift.y)}) > 0.0F;
}

auto reference_count(const imaging_local_tone& tone) -> std::uint32_t {
    const auto apart = static_cast<std::uint32_t>(std::ceil((double{tone.brightest} - double{tone.darkest}) / double{tone.edge}));
    return std::clamp<std::uint32_t>(apart + 1U, 2U, imaging_local_tone_references);
}

auto is_part(const imaging_tone_by_area& settings) -> bool { return settings.whole.x != 0U && settings.whole.y != 0U; }

// --- [REFUSALS]

auto carried(const imaging_tone_by_area& settings, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto& tone = settings.tone;
    const auto& areas = tone.equalization;
    const auto& haze = tone.haze;
    const bool measures_air = settings.measures_air != 0U && !includes(request.held, imaging_local_tone_role_air) && (clears(tone) || includes(request.wanted, imaging_local_tone_role_air));
    const auto gains = borrowed(settings.gains, settings.gain_count);
    const bool reads_scene = request.wanted != std::uint64_t{1} << imaging_local_tone_role_veil;
    const auto whole = whole_of(settings, request);
    const std::expected<void, scheduling_refusal> unread{};
    const auto wider = [gains](const imaging_detail_gain& gain, std::uint32_t row) {
        return every(scheduling::entry_within_limits<&imaging_tone_by_area::gains>(gain, row), within("gains.width", gain.width, row == 1U ? 0.0F : gains[row - 2U].width, 1.0, row));
    };
    return every(sized(request),
        inside_whole(settings, request),
        supplies(request, imaging_local_tone_role_scene, "scene", reads_scene),
        supplies(request, imaging_local_tone_role_curves, "curves", is_part(settings) && equalizes(tone)),
        supplies(request, imaging_local_tone_role_air, "air", is_part(settings) && clears(tone) && settings.measures_air != 0U),
        within_limits(settings, tone.pivot, tone.contrast, tone.lift, tone.reach, tone.detail, tone.edge, tone.noise, tone.haze.strength, settings.area, settings.veil, settings.density),
        within("tone.brightest",
            tone.brightest,
            std::nextafter(tone.darkest, std::numeric_limits<float>::max()),
            double{tone.darkest} + double{tone.edge} * static_cast<double>(imaging_local_tone_references - 1U)),
        clears(tone) ? within_limits(settings, haze.minimum_transmission, haze.veil_power, haze.air_tolerance) : unread,
        measures_air ? within_limits(settings, haze.spread, haze.selectivity, haze.smoothness, haze.clipping) : unread,
        each_row(gains, wider),
        equalizes(tone) || includes(request.wanted, imaging_local_tone_role_curves)
            ? every(within_limits(settings, areas), within("tone.equalization.columns", areas.columns, 1.0, whole.x), within("tone.equalization.rows", areas.rows, 1.0, whole.y))
            : unread);
}

// --- [SIZES]

auto level_across(float share, std::uint32_t side) -> std::uint32_t { return static_cast<std::uint32_t>(std::max(std::ilogb(share * static_cast<float>(side)), 0)); }

auto gain_over(std::span<const imaging_detail_gain> gains, float width) -> float {
    const auto above = std::ranges::upper_bound(gains, width, {}, &imaging_detail_gain::width);
    const auto& wider = above == gains.end() ? gains.back() : *above;
    const auto& narrower = above == gains.begin() ? gains.front() : *std::prev(above);
    const float apart = std::log2(wider.width / narrower.width);
    return apart > 0.0F ? std::lerp(narrower.gain, wider.gain, std::log2(width / narrower.width) / apart) : narrower.gain;
}

// --- [LEVELS]

auto begun(Plan& plan, const imaging_local_tone_pass& pass, const Averaged& bases, const Averaged& hazes, const std::vector<Resource>& reads) -> std::array<Resource, 2> {
    const auto built = [&](std::uint32_t level) {
        const auto base = level == bases.first ? halved(bases.layers, level) : scheduling_resource{};
        const auto haze = level == hazes.first ? halved(hazes.layers, level) : scheduling_resource{};
        const auto taps = static_cast<float>(1U << (2U * level));
        const auto beside = around(static_cast<std::uint16_t>((1U << level) / 2U));
        const auto& texels = level == bases.first ? base : haze;
        const auto pair = plan.run({.function = "imaging_tone_averages",
                                       .grid = {texels.extent[0], texels.extent[1], 1U},
                                       .cut = scheduling_axis_flags_all,
                                       .weight = taps * static_cast<float>(base.extent[2] + haze.extent[2])},
            std::array{base, haze},
            {.resources = level == hazes.first ? reads : std::vector{reads.front()}, .records = {Record{pass}, Record{level}}, .reach = {beside, Reach{}, beside}});
        return std::array{pair[0], pair[1]};
    };
    const auto pair = bases.first > 0U ? built(bases.first) : std::array<Resource, 2>{};
    return {pair[0], hazes.first > 0U && hazes.first != bases.first ? built(hazes.first)[1] : pair[1]};
}

auto widened(Plan& plan, const Averaged& averages, Resource finest) -> std::vector<Resource> {
    std::vector<Resource> levels(averages.last, Resource::none);
    std::ranges::for_each(std::views::iota(std::max(averages.first, 1U), averages.last + 1U), [&](std::uint32_t level) {
        levels[level - 1U] = level == averages.first ? finest
                                                     : plan.run({.function = "imaging_tone_reduced", .grid = {0U, 0U, averages.layers.extent[2]}},
                                                           halved(averages.layers, level),
                                                           {.resources = {levels[level - 2U]}, .reach = {around(1U)}});
    });
    return levels;
}

// --- [PICTURE]

auto planned(const imaging_tone_by_area& settings, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return carried(settings, request).transform([&] {
        Plan plan{request, imaging_local_tone_role_picture};
        const auto& tone = settings.tone;
        const Record controls{tone};
        const auto scene = plan.supplied(imaging_local_tone_role_scene);

        const auto veiled = [&] {
            const bool measured = plan.holds(imaging_local_tone_role_depth) && !plan.holds(imaging_local_tone_role_veil);
            return measured ? plan.run({.function = "imaging_depth_veil"},
                                  as_role(imaging_local_tone_role_veil, plan.picture(scheduling_format_r16_float)),
                                  {.resources = {plan.supplied(imaging_local_tone_role_depth)}, .records = {Record{imaging_depth_veil{.density = settings.density}}}, .reach = {Reach{}}})
                            : plan.supplied(imaging_local_tone_role_veil);
        };
        const auto any_air = standing_whole(plane(scheduling_format_rgba16_float, imaging_airlight_side, imaging_airlight_side));
        const auto lit = [&] {
            return settings.measures_air != 0U
                       ? plan.run({.function = "imaging_airlight", .grid = {1U, 1U, 1U}, .unit = scheduling_unit_groups, .group = {imaging_airlight_side, imaging_airlight_side, 1U}},
                             as_role(imaging_local_tone_role_air, any_air),
                             {.resources = {scene}, .records = {controls}})
                       : plan.supplied(imaging_local_tone_role_air, any_air);
        };
        const auto veil = clears(tone) || plan.wants(imaging_local_tone_role_veil) ? veiled() : Resource::none;
        const auto air = clears(tone) || plan.wants(imaging_local_tone_role_air) ? lit() : Resource::none;

        const auto measured = [&] {
            const auto areas = tone.equalization.columns * tone.equalization.rows;
            return plan.run({.function = "imaging_tone_curves", .grid = {1U, areas, 1U}, .unit = scheduling_unit_groups, .cut = scheduling_axis_flags_y},
                as_role(imaging_local_tone_role_curves, standing_whole(plane(scheduling_format_r16_unorm, imaging_tone_curve_bins, areas))),
                {.resources = {scene}, .records = {controls}});
        };
        const auto curves = equalizes(tone) || plan.wants(imaging_local_tone_role_curves) ? measured() : Resource::none;

        const auto whole = whole_of(settings, request);
        const auto side = std::min(whole.x, whole.y);
        const auto last = std::min(static_cast<std::uint32_t>(std::bit_width(std::max(whole.x, whole.y) - 1U)), std::uint32_t{imaging_local_tone_levels});
        const auto curve = borrowed(settings.gains, settings.gain_count);
        std::array<float, imaging_local_tone_levels + 1U> gains{};
        std::ranges::transform(
            std::views::indices(curve.empty() ? 0U : last), gains.begin(), [&](std::uint32_t band) { return gain_over(curve, std::ldexp(1.0F, static_cast<int>(band)) / static_cast<float>(side)); });
        const auto bands = std::ranges::find_if(gains | std::views::reverse, [](float gain) static { return gain != 0.0F; }).base() - gains.begin();
        const auto base = shapes(tone) ? std::min(level_across(settings.area, side), last) : 0U;
        const auto shared = std::max(level_across(settings.veil, side), veil == Resource::none ? 1U : 0U);
        const imaging_local_tone_pass pass{
            .tone = tone,
            .references = reference_count(tone),
            .levels = std::max(base, static_cast<std::uint32_t>(bands)),
            .base = base,
            .veil = clears(tone) ? std::min(shared, last) : 0U,
            .origin = settings.origin,
            .whole = whole
        };
        const auto is_read = [&](std::uint32_t level) { return gains[level - 1U] != 0.0F || gains[level] != 0.0F || level == pass.base; };
        auto stored = std::views::iota(2U, std::max(pass.levels, 1U) + 1U) | std::views::filter(is_read);
        const auto averages = [&](std::uint32_t planes, std::uint32_t finest, std::uint32_t widest) {
            return Averaged{
                .layers = scheduling::planes(scheduling_format_rgba16_float, request.width, request.height, planes),
                .first = std::min(finest, std::uint32_t{imaging_local_tone_direct_level}),
                .last = widest
            };
        };
        const auto bases = stored.empty() ? Averaged{} : averages(pass.references / 4U + 1U, stored.front(), pass.levels);
        const auto hazes = pass.veil == 0U ? Averaged{} : averages((pass.references + 1U) / 2U, pass.veil, pass.veil);
        const auto [base_finest, haze_finest] = begun(plan, pass, bases, hazes, {scene, air, veil});
        const auto levels = widened(plan, bases, base_finest);
        const auto haze = widened(plan, hazes, haze_finest);
        auto reads = std::vector{scene, curves, air, veil, haze.empty() ? Resource::none : haze.back()};
        reads.append_range(
            std::views::indices(static_cast<std::uint32_t>(levels.size())) | std::views::transform([&](std::uint32_t index) { return is_read(index + 1U) ? levels[index] : Resource::none; }));
        const bool reads_near = pass.levels > 0U && is_read(1U);
        std::vector reach{around(reads_near ? 3U : 0U), Reach{}, Reach{}, Reach{}, around(1U)};
        reach.resize(reads.size(), around(2U));
        plan.output({.function = "imaging_tone_by_area", .weight = 1.0F + static_cast<float>(pass.levels) + (reads_near ? 6.0F : 0.0F)},
            as_role(imaging_local_tone_role_picture, plan.picture()),
            {.resources = std::move(reads), .records = {Record{pass}, Record{std::span{gains}.first(pass.levels + 1U)}}, .reach = std::move(reach)});
        return plan;
    });
}

}

// --- [INTERFACE]

SCHEDULING_PLAN(imaging_local_tone, imaging_tone_by_area, tone)

}
