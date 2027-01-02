#include "glare.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <ranges>
#include <span>
#include <utility>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "graphics/imaging/filters/downsampling.h"
#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"
#include "graphics/shading/vectors.hxx"

namespace graphics::imaging {

namespace {

using data::outcomes::borrowed;
using scheduling::around;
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
using shading::packed;
using shading::unpacked;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CAUSES]

auto lobes(const imaging_glare_spread& spread [[clang::lifetimebound]]) -> std::span<const imaging_glare_lobe> {
    const auto all = std::span{spread.lobes};
    return all.first(std::min<std::size_t>(all.size(), spread.count));
}

auto scatters_in_air(const imaging_glare& glare) -> bool { return simd_any(unpacked(glare.air.extinction) > 0.0F); }

auto caused(const imaging_glare_scene& scene, const imaging_glare_cause& cause, float side) -> imaging_glare_spread {
    auto spread = imaging_glare_caused(cause, scene.size * side, scene.size * scene.glare.radian);
    std::ranges::for_each(
        std::span{spread.lobes}.first(spread.count), [strength = scene.strength](imaging_glare_lobe& lobe) { lobe.share = packed(simd_min(strength * unpacked(lobe.share), simd_float3(1.0F))); });
    return spread;
}

auto spread_by(const imaging_glare_scene& scene, const scheduling_request& request, float side, bool asked, bool afar) -> std::expected<imaging_glare, scheduling_refusal> {
    const auto causes = borrowed(scene.causes);
    const bool air = scatters_in_air(scene.glare);
    return within("causes.count", causes.size(), asked && !air ? 1.0 : 0.0, imaging_glare_cause_limit).and_then([&] {
        std::array<imaging_glare_spread, imaging_glare_cause_limit> rows{};
        const auto spreads = std::span{rows}.first(causes.size());
        std::ranges::transform(causes, spreads.begin(), [&](const imaging_glare_cause& cause) { return caused(scene, cause, side); });
        const auto count = std::ranges::fold_left(spreads | std::views::transform(&imaging_glare_spread::count), 0U, std::plus{});
        const bool turned = air || std::ranges::contains(causes, imaging_glare_kind_eye, &imaging_glare_cause::kind);
        const auto scattered = [](const imaging_glare_spread& spread, std::uint32_t row) static {
            return each_row(lobes(spread), [row](const imaging_glare_lobe& lobe, std::uint32_t) {
                return every(within("causes.core", lobe.core, least_normal, greatest_finite, row), within("causes.reach", lobe.reach, lobe.slope > 2.0F ? 0.0 : least_normal, greatest_finite, row));
            });
        };
        return every(within("causes.lobes", count, 0.0, imaging_glare_lobe_limit),
            within_limits(scene, scene.strength, scene.size),
            within("halvings", scene.halvings, afar ? 1.0 : 0.0, imaging_glare_halving_limit),
            inside_whole(scene, request),
            within("glare.radian", scene.glare.radian, turned ? least_normal : 0.0, greatest_finite))
            .and_then([&] { return each_row(spreads, scattered); })
            .transform([&] {
                auto glare = scene.glare;
                glare.air.extinction = packed(scene.strength * unpacked(glare.air.extinction));
                glare.spread = std::ranges::fold_left(spreads, imaging_glare_spread{}, imaging_glare_with);
                return glare;
            });
    });
}

// --- [PLANS]

auto planned(const imaging_glare_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_glare_role_picture};
    const auto afar = plan.wants(imaging_glare_role_far);
    const auto held = plan.holds(imaging_glare_role_spread);
    const auto asked = afar || (!held && plan.wants(imaging_glare_role_spread));
    const auto spreads = asked || (!held && plan.wants(imaging_glare_role_picture) && (scene.causes.count > 0U || scatters_in_air(scene.glare)));
    const auto whole = whole_of(scene, request);
    const auto side = static_cast<float>(std::min(whole.x, whole.y));
    return spread_by(scene, request, side, asked, afar).transform([&](const imaging_glare& glare) {
        const Record record{glare};
        const auto light = plan.picture(scheduling_format_rgba16_float);
        const auto picture = plan.supplied(imaging_glare_role_scene);
        const auto distance = plan.supplied(imaging_glare_role_distance);
        const bool air = scatters_in_air(glare);
        const auto moves = afar || plan.wants(imaging_glare_role_source) || glare.spread.count > 0U || air;
        const auto source = moves ? plan.run({.function = "imaging_glare_source"},
                                        as_role(imaging_glare_role_source, light),
                                        {.resources = {picture, plan.supplied(imaging_glare_role_coverage), distance}, .records = {record}, .reach = {Reach{}}})
                                  : Resource::none;
        const auto gathered = [&] {
            const auto farthest = std::ranges::fold_left(lobes(glare.spread), air ? greatest_finite : 0.0, [](double limit, const imaging_glare_lobe& lobe) static {
                return std::max(limit, lobe.reach > 0.0F ? double{lobe.reach} : greatest_finite);
            });
            const auto last = static_cast<std::uint32_t>(std::clamp(
                std::ceil(std::log2(farthest / double{imaging_glare_kept_radius})), 1.0, static_cast<double>(std::max(most_levels(plane(scheduling_format_any, whole.x, whole.y)) - 1U, 1U))));
            const auto reached = scene.halvings + std::uint32_t{imaging_glare_far_overlap};
            const auto far = !afar && last > reached ? plan.supplied(imaging_glare_role_far, plane(scheduling_format_any, 0U, 0U)) : Resource::none;
            const auto first = afar ? scene.halvings : 0U;
            const auto joined = afar ? reached : 1U;
            const auto stop = far != Resource::none ? reached : afar ? std::max(last, reached + 1U) : last;
            const auto output = as_role(afar ? imaging_glare_role_far : imaging_glare_role_spread, light);
            const auto gather = [&](std::uint32_t step, Resource fine) {
                return plan.run({.function = "imaging_downsample"},
                    level_of(light, step),
                    {.resources = {fine},
                        .records = {Record{
                            imaging_downsample{.restraint = first + step - 1U < glare.restraint ? 1.0F : 0.0F, .across = shading_texture_wrap_mirror, .down = shading_texture_wrap_mirror}
                        }},
                        .reach = {around(3U)}});
            };
            const auto join = [&](std::uint32_t step, Resource fine, Resource coarse) {
                const auto level = first + step;
                const auto image = step == 0U ? output : level_of(light, step);
                const bool uses_far = far != Resource::none && coarse == far;
                const auto wider = coarse == Resource::none ? gather(step + 1U, fine) : coarse;
                const auto texel = std::exp2(static_cast<float>(level));
                const bool adds = level >= joined;
                const auto in_texels = [texel](const shading_kernel_origin& pixels) { return packed_float2{static_cast<float>(pixels.x) / texel, static_cast<float>(pixels.y) / texel}; };
                const imaging_glare_level pass{
                    .texel = texel,
                    .widest = coarse == Resource::none ? 1U : 0U,
                    .joins = adds ? 1U : 0U,
                    .origin = uses_far ? in_texels(scene.origin) : packed_float2{},
                    .whole = uses_far ? in_texels(whole) : packed_float2{static_cast<float>(image.extent[0]), static_cast<float>(image.extent[1])}
                };
                return plan.run({.function = "imaging_glare_gather"},
                    image,
                    {.resources = {adds ? fine : Resource::none, wider}, .records = {record, Record{pass}}, .reach = {Reach{}, uses_far ? Reach{} : around(2U)}});
            };
            return spread_levels(source, stop - first, gather, join, far);
        };
        const auto arriving = spreads ? gathered() : plan.supplied(imaging_glare_role_spread);
        plan.output({.function = "imaging_glare_join"},
            as_role(imaging_glare_role_picture, plan.picture()),
            {.resources = {picture, arriving, source, distance, plan.supplied(imaging_glare_role_dirt)}, .records = {record}, .reach = {Reach{}}});
        return std::move(plan);
    });
}

}

// --- [INTERFACE]

extern "C" auto imaging_glare_share(imaging_glare_spread spread) noexcept -> packed_float3 {
    return packed(std::ranges::fold_left(lobes(spread), simd_float3{}, [](simd_float3 sum, const imaging_glare_lobe& lobe) static { return sum + unpacked(lobe.share); }));
}

extern "C" auto imaging_glare_with(imaging_glare_spread held, imaging_glare_spread added) noexcept -> imaging_glare_spread {
    const auto part = (1.0F - unpacked(imaging_glare_share(held))) / simd_max(unpacked(imaging_glare_share(added)), simd_float3(1.0F));
    const auto count = lobes(held).size();
    const auto room = std::span{held.lobes}.subspan(count);
    const auto source = lobes(added);
    const auto next = source.first(std::min(room.size(), source.size()));
    std::ranges::transform(next, room.begin(), [part](imaging_glare_lobe lobe) {
        lobe.share = packed(unpacked(lobe.share) * part);
        return lobe;
    });
    held.count = static_cast<std::uint32_t>(count + next.size());
    return held;
}

SCHEDULING_PLAN(imaging_glare, imaging_glare_scene, scene)

}
