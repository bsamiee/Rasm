#include "glare.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <span>
#include <utility>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "graphics/imaging/filters/downsampling.h"
#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/kernel.h"

namespace graphics::imaging {

namespace {

using data::outcomes::borrowed;
using scheduling::as_role;
using scheduling::each_row;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::inside_whole;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::whole_of;
using scheduling::within;
using scheduling::within_limits;

// --- [TYPES] ---------------------------------------------------------------------------

struct Gathering {
    scheduling_resource output;
    imaging_glare glare;
    Resource far;
    shading_kernel_origin origin;
    shading_kernel_origin whole;
    std::uint32_t first;
    std::uint32_t joined;
    std::uint32_t reached;
    std::uint32_t last;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto lobes(const imaging_glare_spread& spread [[clang::lifetimebound]]) -> std::span<const imaging_glare_lobe> {
    const auto all = std::span{spread.lobes};
    return all.first(std::min<std::size_t>(all.size(), spread.count));
}

auto causes_of(const imaging_glare_scene& scene) { return borrowed(scene.causes.first, scene.causes.count); }

auto scatters_in_air(const imaging_glare& glare) -> bool { return std::max({glare.air.extinction.x, glare.air.extinction.y, glare.air.extinction.z}) > 0.0F; }

auto caused(const imaging_glare_scene& scene, const imaging_glare_cause& cause, float side) -> imaging_glare_spread {
    auto spread = imaging_glare_caused(cause, scene.size * side, scene.size * scene.glare.radian);
    std::ranges::for_each(std::span{spread.lobes}.first(spread.count), [strength = scene.strength](imaging_glare_lobe& lobe) {
        lobe.share = {.x = std::min(strength * lobe.share.x, 1.0F), .y = std::min(strength * lobe.share.y, 1.0F), .z = std::min(strength * lobe.share.z, 1.0F)};
    });
    return spread;
}

auto spread_by(const imaging_glare_scene& scene, float side) -> imaging_glare {
    auto glare = scene.glare;
    const auto extinction = glare.air.extinction;
    glare.air.extinction = {.x = scene.strength * extinction.x, .y = scene.strength * extinction.y, .z = scene.strength * extinction.z};
    glare.spread = std::ranges::fold_left(
        causes_of(scene), imaging_glare_spread{}, [&](const imaging_glare_spread& held, const imaging_glare_cause& cause) { return imaging_glare_with(held, caused(scene, cause, side)); });
    return glare;
}

// --- [REFUSALS]

auto accepted(const imaging_glare_scene& scene, const scheduling_request& request, float side, bool asked, bool afar) -> std::expected<void, scheduling_refusal> {
    const auto causes = causes_of(scene);
    const auto scattered = [&](const imaging_glare_cause& cause, std::uint32_t row) {
        const auto own = caused(scene, cause, side);
        return each_row(lobes(own), [row](const imaging_glare_lobe& lobe, std::uint32_t) {
            return every(within("causes.core", lobe.core, least_normal, greatest_finite, row), within("causes.reach", lobe.reach, lobe.slope > 2.0F ? 0.0 : least_normal, greatest_finite, row));
        });
    };
    const auto turned = scatters_in_air(scene.glare) || std::ranges::contains(causes, imaging_glare_kind_eye, &imaging_glare_cause::kind);
    const auto held = std::ranges::fold_left(causes, 0U, [&](std::uint32_t count, const imaging_glare_cause& cause) { return count + caused(scene, cause, side).count; });
    return every(within("causes.count", causes.size(), !asked || scatters_in_air(scene.glare) ? 0.0 : 1.0, imaging_glare_cause_limit),
        within("causes.lobes", held, 0.0, imaging_glare_lobe_limit),
        within_limits(scene, scene.strength, scene.size),
        within("halvings", scene.halvings, afar ? 1.0 : 0.0, imaging_glare_halving_limit),
        inside_whole(scene, request))
        .and_then([&] { return within("glare.radian", scene.glare.radian, turned ? least_normal : 0.0, greatest_finite); })
        .and_then([&] { return each_row(causes, scattered); });
}

// --- [SPREADING]

auto farthest(const imaging_glare& glare) -> double {
    return std::ranges::fold_left(lobes(glare.spread), scatters_in_air(glare) ? greatest_finite : 0.0, [](double held, const imaging_glare_lobe& lobe) {
        return std::max(held, lobe.reach > 0.0F ? double{lobe.reach} : greatest_finite);
    });
}

auto halvings(const imaging_glare& glare, const scheduling_resource& image) -> std::uint32_t {
    const auto reached = std::ceil(std::log2(farthest(glare) / double{imaging_glare_kept_radius}));
    return static_cast<std::uint32_t>(std::clamp(reached, 1.0, static_cast<double>(std::max(most_levels(image) - 1U, 1U))));
}

auto gathered(Plan& plan, const Gathering& way, Resource finer, const scheduling_resource& image, std::uint32_t level) -> Resource {
    constexpr Reach halving{.across = 3U, .down = 3U};
    constexpr Reach enlarging{.across = 2U, .down = 2U};
    const auto half = level_of(image, 1U);
    const auto texel = std::exp2(static_cast<float>(level));
    const auto afar = way.far != Resource::none && level + 1U == way.reached;
    const auto widest = level + 1U == way.last;
    const auto joins = level >= way.joined;
    const auto reduced = [&] {
        return plan.run(
            {.function = "imaging_downsample"}, half, {.resources = {finer}, .records = {Record{imaging_downsample{.restraint = level < way.glare.restraint ? 1.0F : 0.0F}}}, .reach = {halving}});
    };
    const auto wider = afar ? way.far : widest ? reduced() : gathered(plan, way, reduced(), half, level + 1U);
    const auto in_texels = [texel](const shading_kernel_origin& pixels) { return packed_float2{static_cast<float>(pixels.x) / texel, static_cast<float>(pixels.y) / texel}; };
    const imaging_glare_level step{
        .texel = texel,
        .widest = widest && !afar ? 1U : 0U,
        .joins = joins ? 1U : 0U,
        .origin = afar ? in_texels(way.origin) : packed_float2{},
        .whole = afar ? in_texels(way.whole) : packed_float2{static_cast<float>(image.extent[0]), static_cast<float>(image.extent[1])}
    };
    return plan.run({.function = "imaging_glare_gather"},
        level == way.first ? way.output : image,
        {.resources = {joins ? finer : Resource::none, wider}, .records = {Record{way.glare}, Record{step}}, .reach = {Reach{}, afar ? Reach{} : enlarging}});
}

auto planned(const imaging_glare_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_glare_role_picture};
    const auto afar = plan.wants(imaging_glare_role_far);
    const auto held = plan.holds(imaging_glare_role_spread);
    const auto asked = afar || (!held && plan.wants(imaging_glare_role_spread));
    const auto spreads = asked || (!held && plan.wants(imaging_glare_role_picture) && (scene.causes.count > 0U || scatters_in_air(scene.glare)));
    const auto whole = whole_of(scene, request);
    const auto side = static_cast<float>(std::min(whole.x, whole.y));
    return accepted(scene, request, side, asked, afar).transform([&] {
        const auto glare = spread_by(scene, side);
        const auto light = plan.picture(scheduling_format_rgba16_float);
        const auto picture = plan.supplied(imaging_glare_role_scene);
        const auto distance = plan.supplied(imaging_glare_role_distance);
        const auto moves = afar || plan.wants(imaging_glare_role_source) || glare.spread.count > 0U || scatters_in_air(glare);
        const auto source = moves ? plan.run({.function = "imaging_glare_source"},
                                        as_role(imaging_glare_role_source, light),
                                        {.resources = {picture, plan.supplied(imaging_glare_role_coverage), distance}, .records = {Record{glare}}, .reach = {Reach{}}})
                                  : Resource::none;
        const auto last = halvings(glare, plane(scheduling_format_any, whole.x, whole.y));
        const auto reached = scene.halvings + std::uint32_t{imaging_glare_far_overlap};
        const Gathering way{
            .output = as_role(afar ? imaging_glare_role_far : imaging_glare_role_spread, light),
            .glare = glare,
            .far = !afar && last > reached ? plan.supplied(imaging_glare_role_far, plane(scheduling_format_any, 0U, 0U)) : Resource::none,
            .origin = scene.origin,
            .whole = whole,
            .first = afar ? scene.halvings : 0U,
            .joined = afar ? reached : 1U,
            .reached = reached,
            .last = afar ? std::max(last, reached + 1U) : last
        };
        const auto arriving = spreads ? gathered(plan, way, source, light, way.first) : plan.supplied(imaging_glare_role_spread);
        plan.output({.function = "imaging_glare_join"},
            as_role(imaging_glare_role_picture, plan.picture(scheduling_format_any)),
            {.resources = {picture, arriving, source, distance, plan.supplied(imaging_glare_role_dirt)}, .records = {Record{glare}}, .reach = {Reach{}}});
        return std::move(plan);
    });
}

}

// --- [INTERFACE]

extern "C" auto imaging_glare_share(imaging_glare_spread spread) noexcept -> packed_float3 {
    return std::ranges::fold_left(lobes(spread), packed_float3{}, [](packed_float3 sum, const imaging_glare_lobe& lobe) static {
        return packed_float3{.x = sum.x + lobe.share.x, .y = sum.y + lobe.share.y, .z = sum.z + lobe.share.z};
    });
}

extern "C" auto imaging_glare_with(imaging_glare_spread held, imaging_glare_spread added) noexcept -> imaging_glare_spread {
    const auto taken = imaging_glare_share(held);
    const auto asked = imaging_glare_share(added);
    const auto room = std::span{held.lobes}.subspan(lobes(held).size());
    const auto source = lobes(added);
    const auto next = source.first(std::min(room.size(), source.size()));
    const packed_float3 part{.x = (1.0F - taken.x) / std::max(asked.x, 1.0F), .y = (1.0F - taken.y) / std::max(asked.y, 1.0F), .z = (1.0F - taken.z) / std::max(asked.z, 1.0F)};
    std::ranges::transform(next, room.begin(), [part](imaging_glare_lobe lobe) {
        lobe.share = {.x = lobe.share.x * part.x, .y = lobe.share.y * part.y, .z = lobe.share.z * part.z};
        return lobe;
    });
    held.count = static_cast<std::uint32_t>(lobes(held).size() + next.size());
    return held;
}

extern "C" auto imaging_glare_plan(const imaging_glare_scene* scene, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*scene, *request); }, storage, size, refusal);
}

}
