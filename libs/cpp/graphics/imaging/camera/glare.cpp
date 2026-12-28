#include "glare.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <span>
#include <utility>

#include "data/outcomes/borrowed.hpp"
#include "graphics/imaging/filters/downsampling.h"
#include "graphics/imaging/filters/downsampling.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::imaging {

namespace {

using data::outcomes::borrowed;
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

auto side_of(const scheduling_request& request) -> float { return static_cast<float>(std::min(request.width, request.height)); }

auto spread_by(const imaging_glare_scene& scene, float side) -> imaging_glare {
    auto glare = scene.glare;
    glare.spread =
        std::ranges::fold_left(borrowed(scene.causes.first, scene.causes.count), imaging_glare_spread{}, [side, radian = glare.radian](imaging_glare_spread held, const imaging_glare_cause& cause) {
            const auto own = imaging_glare_caused(cause, side, radian);
            std::ranges::copy(std::span{own.lobes}.first(own.count), std::span{held.lobes}.subspan(held.count).begin());
            held.count += own.count;
            return held;
        });
    return glare;
}

// --- [REFUSALS]

auto accepted(const imaging_glare_scene& scene, float side, bool spreads) -> std::expected<void, scheduling_refusal> {
    const auto causes = borrowed(scene.causes.first, scene.causes.count);
    const auto scattered = [&](const imaging_glare_cause& cause, std::uint32_t row) {
        const auto own = imaging_glare_caused(cause, side, scene.glare.radian);
        return each_row(std::span{own.lobes}.first(own.count), [row](const imaging_glare_lobe& lobe, std::uint32_t) {
            return every(within("causes.core", lobe.core, least_normal, greatest_finite, row), within("causes.reach", lobe.reach, lobe.slope > 2.0F ? 0.0 : least_normal, greatest_finite, row));
        });
    };
    const auto turned = scatters_in_air(scene.glare) || std::ranges::contains(causes, imaging_glare_kind_eye, &imaging_glare_cause::kind);
    const auto held = std::ranges::fold_left(causes, 0U, [&](std::uint32_t count, const imaging_glare_cause& cause) { return count + imaging_glare_caused(cause, side, scene.glare.radian).count; });
    return every(within("causes.count", causes.size(), !spreads || scatters_in_air(scene.glare) ? 0.0 : 1.0, imaging_glare_cause_limit), within("causes.lobes", held, 0.0, imaging_glare_lobe_limit))
        .and_then([&] { return within("glare.radian", scene.glare.radian, turned ? least_normal : 0.0, greatest_finite); })
        .and_then([&] { return each_row(causes, scattered); });
}

// --- [SPREADING]

auto farthest(const imaging_glare& glare) -> double {
    return std::ranges::fold_left(lobes(glare), scatters_in_air(glare) ? greatest_finite : 0.0, [](double held, const imaging_glare_lobe& lobe) {
        return std::max(held, lobe.reach > 0.0F ? double{lobe.reach} : greatest_finite);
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

auto planned(const imaging_glare_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_glare_role_picture};
    const auto spreads = !plan.holds(imaging_glare_role_spread) && (plan.wants(imaging_glare_role_spread) || plan.wants(imaging_glare_role_picture));
    const auto side = side_of(request);
    return accepted(scene, side, spreads).transform([&] {
        const auto glare = spread_by(scene, side);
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

extern "C" auto imaging_glare_plan(const imaging_glare_scene* scene, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*scene, *request); }, storage, size, refusal);
}
