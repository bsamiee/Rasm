#include "local_tone.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <initializer_list>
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
using scheduling::each_row;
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

// --- [TYPES] ---------------------------------------------------------------------------

struct Bounded {
    const char* control;
    float value;
    double least;
    double most;
};

struct Averaged {
    std::uint32_t planes;
    std::uint32_t first;
    std::uint32_t last;
};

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
    return each_row(gains, [gains](const Detail_gain& gain, std::uint32_t row) {
        const float least = row == 1U ? std::numeric_limits<float>::min() : gains[row - 2U].width;
        return within("gains.width", gain.width, double{least}, greatest, row);
    });
}

auto tiled(const Tone_equalization& equalization, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr auto most = 64U;
    return within("tone.equalization.columns", equalization.columns, 1.0, std::min(request.width, most))
        .and_then([&] { return within("tone.equalization.rows", equalization.rows, 1.0, std::min(request.height, most)); })
        .and_then([&] { return within("tone.equalization.range", equalization.range, smallest, greatest); });
}

auto bounded(std::initializer_list<Bounded> controls) -> std::expected<void, scheduling_refusal> {
    return each_row(controls, [](const Bounded& control, std::uint32_t) static { return within(control.control, control.value, control.least, control.most); });
}

auto toned(const Local_tone& tone) -> std::expected<void, scheduling_refusal> {
    const auto finite = [](const char* control, float value) static { return Bounded{.control = control, .value = value, .least = -greatest, .most = greatest}; };
    return bounded(
        {finite("tone.pivot", tone.pivot),
            finite("tone.contrast.x", tone.contrast.x),
            finite("tone.contrast.y", tone.contrast.y),
            finite("tone.lift.x", tone.lift.x),
            finite("tone.lift.y", tone.lift.y),
            finite("tone.detail.x", tone.detail.x),
            finite("tone.detail.y", tone.detail.y),
            finite("tone.haze.strength", tone.haze.strength),
            {.control = "tone.reach", .value = tone.reach, .least = smallest, .most = greatest},
            {.control = "tone.noise", .value = tone.noise, .least = 0.0, .most = greatest}});
}

auto cleared(const Haze& haze) -> std::expected<void, scheduling_refusal> {
    return bounded(
        {{.control = "tone.haze.minimum_transmission", .value = haze.minimum_transmission, .least = smallest, .most = 1.0},
            {.control = "tone.haze.veil_power", .value = haze.veil_power, .least = smallest, .most = greatest}});
}

auto carried(const Tone_by_area& settings, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr double longest_side = 16384.0;
    const auto& tone = settings.tone;
    const auto asks = [](std::uint64_t among, local_tone_role role) static { return (among >> std::uint32_t{role} & 1U) != 0U; };
    const bool reads_scene = request.wanted != std::uint64_t{1} << local_tone_role_veil;
    return within("width", request.width, 1.0, longest_side)
        .and_then([&] { return within("height", request.height, 1.0, longest_side); })
        .and_then([&] { return within("scene", asks(request.held, local_tone_role_scene) ? 1.0 : 0.0, reads_scene ? 1.0 : 0.0, 1.0); })
        .and_then([&] { return within("tone.edge", tone.edge, smallest, greatest); })
        .and_then([&] {
            const auto darker = double{std::nextafter(tone.darkest, std::numeric_limits<float>::max())};
            return within("tone.brightest", tone.brightest, darker, double{tone.darkest} + double{tone.edge} * static_cast<double>(local_tone_references - 1U));
        })
        .and_then([&] { return toned(tone); })
        .and_then([&] { return clears(tone) ? cleared(tone.haze) : std::expected<void, scheduling_refusal>{}; })
        .and_then([&] { return within("density", settings.density, 0.0, greatest); })
        .and_then([&] { return within("area", settings.area, 0.0, 1.0); })
        .and_then([&] { return within("veil", settings.veil, 0.0, 1.0); })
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

auto halved_often(scheduling_resource content, std::uint32_t halvings) -> scheduling_resource {
    return std::ranges::fold_left(std::views::indices(halvings), content, [](const scheduling_resource& finer, std::uint32_t) static { return halved(finer); });
}

auto level_content(const Averaged& averages, const scheduling_resource& picture, std::uint32_t level) -> scheduling_resource {
    auto content = halved_often(picture, level);
    content.kind = scheduling_resource_kind_planes;
    content.extent[2] = averages.planes;
    return averages.last == 0U ? scheduling_resource{} : content;
}

auto begun(Plan& plan, const Local_tone_pass& pass, const scheduling_resource& picture, const Averaged& bases, const Averaged& hazes, const std::vector<Resource>& reads) -> std::array<Resource, 2> {
    const auto built = [&](const Averaged& base, const Averaged& haze, std::uint32_t level) {
        const auto taps = static_cast<float>(1U << (2U * level));
        const auto texels = halved_often(picture, level);
        return plan.run(
            {.function = "imaging_tone_averages", .grid = {texels.extent[0], texels.extent[1], 1U}, .cut = scheduling_axis_flags_all, .weight = taps * static_cast<float>(base.planes + haze.planes)},
            std::array{level_content(base, picture, level), level_content(haze, picture, level)},
            {.resources = haze.last == 0U ? std::vector{reads.front()} : reads, .records = {Record{pass}, Record{level}}});
    };
    const Averaged none{};
    const auto together = [&] {
        const auto both = built(bases, hazes, bases.first);
        return std::array{both[0], both[1]};
    };
    const auto apart = [&] {
        const auto base = bases.last > 0U ? built(bases, none, bases.first)[0] : Resource::none;
        const auto haze = hazes.last > 0U ? built(none, hazes, hazes.first)[1] : Resource::none;
        return std::array{base, haze};
    };
    return bases.last > 0U && bases.first == hazes.first ? together() : apart();
}

auto widened(Plan& plan, const scheduling_resource& picture, const Averaged& averages, Resource finest) -> std::vector<Resource> {
    std::vector<Resource> levels(averages.last, Resource::none);
    std::ranges::for_each(std::views::iota(averages.first, averages.last + 1U) | std::views::filter([](std::uint32_t level) static { return level > 0U; }), [&](std::uint32_t level) {
        const auto reduced = [&] {
            return plan.run({.function = "imaging_tone_reduced", .grid = {0U, 0U, averages.planes}}, level_content(averages, picture, level), {.resources = {levels[level - 2U]}});
        };
        levels[level - 1U] = level == averages.first ? finest : reduced();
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
        const auto gain = [&](std::uint32_t band) { return band < gains.size() && std::abs(gains[band]) > 0.0F; };
        const auto is_read = [&](std::uint32_t level) { return gain(level - 1U) || gain(level) || level == pass.base; };
        const auto stored = std::views::iota(2U, std::max(pass.levels, 1U) + 1U) | std::views::filter(is_read) | std::ranges::to<std::vector>();
        const auto averages = [](std::uint32_t planes, std::uint32_t finest, std::uint32_t widest) static {
            return Averaged{.planes = planes, .first = std::min(finest, std::uint32_t{local_tone_direct_level}), .last = widest};
        };
        const auto bases = stored.empty() ? Averaged{} : averages(pass.references / 4U + 1U, stored.front(), stored.back());
        const auto hazes = pass.veil == 0U ? Averaged{} : averages((pass.references + 1U) / 2U, pass.veil, pass.veil);
        const auto content = image(scheduling_format_rgba16_float);
        const auto [base_finest, haze_finest] = begun(plan, pass, content, bases, hazes, {scene, air, veil});
        const auto levels = widened(plan, content, bases, base_finest);
        const auto haze = widened(plan, content, hazes, haze_finest);
        auto reads = std::vector{scene, curves, air, veil, haze.empty() ? Resource::none : haze.back()};
        reads.append_range(
            std::views::indices(static_cast<std::uint32_t>(levels.size())) | std::views::transform([&](std::uint32_t index) { return is_read(index + 1U) ? levels[index] : Resource::none; }));
        auto weights = gains;
        weights.resize(std::max(pass.levels, 1U));
        plan.output({.function = "imaging_tone_by_area", .weight = 1.0F + static_cast<float>(pass.levels) + (pass.levels > 0U && is_read(1U) ? 6.0F : 0.0F)},
            as_role(local_tone_role_picture, image(scheduling_format_any)),
            {.resources = std::move(reads), .records = {Record{pass}, Record{weights}}});
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_local_tone_plan(const Tone_by_area* tone, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*tone, *request); }, storage, size, refusal);
}
