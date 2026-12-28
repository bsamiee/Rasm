#include "glare.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <span>
#include <utility>

#include "graphics/imaging/filters/downsampling.h"
#include "graphics/imaging/filters/downsampling.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::each_row;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto lobes(const imaging_glare& glare) -> std::span<const imaging_glare_lobe> { return std::span{glare.spread.lobes}.first(glare.spread.count); }

auto scatters_in_air(const imaging_glare& glare) -> bool { return std::max({glare.air.extinction.x, glare.air.extinction.y, glare.air.extinction.z}) > 0.0F; }

// --- [REFUSALS]

auto carried(const imaging_glare_lobe& lobe, std::uint32_t row) -> std::expected<void, scheduling_refusal> {
    return every(within("spread.lobes.core", lobe.core, least_normal, greatest_finite, row), within("spread.lobes.reach", lobe.reach, lobe.slope > 2.0F ? 0.0 : least_normal, greatest_finite, row));
}

auto carried(const imaging_glare& glare) -> std::expected<void, scheduling_refusal> {
    return every(within("spread.count", glare.spread.count, scatters_in_air(glare) ? 0.0 : 1.0, imaging_glare_lobe_limit),
        within("spread.scale", glare.spread.scale, glare.spread.count > 0U ? least_normal : 0.0, greatest_finite))
        .and_then([&] { return within("air.scale", glare.air.scale, scatters_in_air(glare) ? least_normal : 0.0, greatest_finite); })
        .and_then([&] { return each_row(lobes(glare), [](const imaging_glare_lobe& lobe, std::uint32_t row) static { return carried(lobe, row); }); });
}

// --- [SPREADING]

auto farthest(const imaging_glare& glare) -> double {
    return std::ranges::fold_left(lobes(glare), scatters_in_air(glare) ? greatest_finite : 0.0, [&](double held, const imaging_glare_lobe& lobe) {
        return std::max(held, lobe.reach > 0.0F ? double{lobe.reach} * double{glare.spread.scale} : greatest_finite);
    });
}

auto halvings(const imaging_glare& glare, const scheduling_resource& image) -> std::uint32_t {
    const auto reached = std::ceil(std::log2(farthest(glare) / double{imaging_glare_kept_radius}));
    return static_cast<std::uint32_t>(std::clamp(reached, 1.0, static_cast<double>(std::max(most_levels(image) - 1U, 1U))));
}

auto gathered(Plan& plan, const imaging_glare& glare, Resource finer, const scheduling_resource& image, std::uint32_t level, std::uint32_t last) -> Resource {
    const imaging_glare_level step{.texel = std::exp2(static_cast<float>(level)), .widest = level + 1U == last ? 1U : 0U};
    const auto half = level_of(image, 1U);
    const auto reduced = plan.run({.function = "imaging_downsample"}, half, {.resources = {finer}, .records = {Record{Imaging_downsample{.restraint = level < glare.restraint ? 1.0F : 0.0F}}}});
    const auto wider = step.widest != 0U ? reduced : gathered(plan, glare, reduced, half, level + 1U, last);
    return plan.run({.function = "imaging_glare_gather"},
        level == 0U ? as_role(imaging_glare_role_spread, image) : image,
        {.resources = {level == 0U ? Resource::none : finer, wider}, .records = {Record{glare}, Record{step}}});
}

auto planned(const imaging_glare& glare, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_glare_role_picture};
    const auto spreads = !plan.holds(imaging_glare_role_spread) && (plan.wants(imaging_glare_role_spread) || plan.wants(imaging_glare_role_picture));
    return (spreads ? carried(glare) : within("spread.count", glare.spread.count, 0.0, imaging_glare_lobe_limit)).transform([&] {
        const auto light = plan.picture(scheduling_format_rgba16_float);
        const auto scene = plan.supplied(imaging_glare_role_scene);
        const auto distance = plan.supplied(imaging_glare_role_distance);
        const auto moves = plan.wants(imaging_glare_role_source) || glare.spread.count > 0U || scatters_in_air(glare);
        const auto source = moves ? plan.run({.function = "imaging_glare_source"},
                                        as_role(imaging_glare_role_source, light),
                                        {.resources = {scene, plan.supplied(imaging_glare_role_coverage), distance}, .records = {Record{glare}}})
                                  : Resource::none;
        const auto arriving = spreads ? gathered(plan, glare, source, light, 0U, halvings(glare, light)) : plan.supplied(imaging_glare_role_spread);
        plan.output({.function = "imaging_glare_join"},
            as_role(imaging_glare_role_picture, plan.picture(scheduling_format_any)),
            {.resources = {scene, arriving, source, distance, plan.supplied(imaging_glare_role_dirt)}, .records = {Record{glare}}});
        return std::move(plan);
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_glare_plan(const imaging_glare* glare, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*glare, *request); }, storage, size, refusal);
}
