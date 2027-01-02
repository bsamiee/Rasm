#include "relighting.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <iterator>
#include <numbers>
#include <optional>
#include <ranges>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/light/rigs.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/vectors.hxx"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::every;
using scheduling::includes;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::sized;
using scheduling::supplies;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RELIGHTING]

auto estimated(Plan& plan, const imaging_relit_scene& scene, Resource picture, Resource depth) -> Resource {
    constexpr std::array spacings{0U, 1U, 2U, 4U};
    const auto finished = as_role(imaging_relighting_role_light, plan.picture(scheduling_format_rgba16_float));
    return std::ranges::fold_left(spacings, picture, [&](Resource before, std::uint32_t spacing) {
        return plan.run({.function = "imaging_present_light"},
            spacing == spacings.back() ? finished : plan.picture(scheduling_format_r16_float),
            {.resources = {before, depth},
                .records = {Record{Light_estimate{.depth = scene.relighting.view.depth, .comparison = scene.present, .spacing = spacing, .discontinuity = scene.relighting.discontinuity}}}});
    });
}

auto planned(const imaging_relit_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const bool given = includes(request.held, imaging_relighting_role_light);
    const bool asked = includes(request.wanted, imaging_relighting_role_light) && !given;
    return every(sized(request),
        supplies(request, imaging_relighting_role_scene, "scene"),
        supplies(request, imaging_relighting_role_depth, "depth"),
        scheduling::within_limits(scene, scene.relighting),
        scene.present.taps > 0U ? scheduling::within_limits(scene, scene.present) : std::expected<void, scheduling_refusal>{},
        within("present.taps", scene.present.taps, asked ? 1.0 : 0.0, imaging_relighting_most_taps),
        scheduling::direct_lamps("relighting.lamps", scene, scene.relighting.lamps, shading_most_lamps, &imaging_relighting_lamp::light))
        .and_then([&] {
            return scheduling::each_row(data::outcomes::borrowed(scene.lamps, scene.relighting.lamps),
                [](const imaging_relighting_lamp& lamp, std::uint32_t row) static { return scheduling::entry_within_limits<&imaging_relit_scene::lamps>(lamp, row); });
        })
        .transform([&] {
            Plan plan{request, imaging_relighting_role_picture};
            const auto picture = plan.supplied(imaging_relighting_role_scene);
            const auto depth = plan.supplied(imaging_relighting_role_depth);
            const auto albedo = plan.supplied(imaging_relighting_role_albedo);
            const auto bounced = plan.supplied(imaging_relighting_role_bounced);
            const auto shines = [](const imaging_relighting_lamp& lamp) static { return simd_any(shading::unpacked(lamp.light.radiance) > 0.0F); };
            auto lamps = data::outcomes::borrowed(scene.lamps, scene.relighting.lamps) | std::views::filter(shines);
            auto lighting = scene.relighting;
            lighting.lamps = static_cast<std::uint32_t>(std::ranges::distance(lamps));
            const bool illuminates = lighting.lamps != 0U || (lighting.bounce > 0.0F && bounced != Resource::none);
            const bool reads = lighting.retained < 1.0F || (illuminates && albedo == Resource::none);
            const bool estimates = (asked || reads) && scene.present.taps > 0U && !given;
            const auto light = estimates ? estimated(plan, scene, picture, depth) : plan.supplied(imaging_relighting_role_light);
            plan.output({.function = "imaging_relight"},
                as_role(imaging_relighting_role_picture, plan.picture()),
                {.resources =
                        {picture,
                            depth,
                            plan.supplied(imaging_relighting_role_normals),
                            albedo,
                            light,
                            plan.supplied(imaging_relighting_role_hidden),
                            plan.supplied(imaging_relighting_role_open),
                            bounced},
                    .records = {Record{lighting, std::views::counted(lamps.begin(), lighting.lamps)}}});
            return plan;
        });
}

// --- [PICTURES]

auto glow_of(const auto& source, packed_float3 light, float focus = 0.0F) -> imaging_rig_glow {
    const auto level = std::cos(source.elevation);
    const packed_float2 way{level * std::sin(source.azimuth), std::sin(source.elevation)};
    const auto side = std::hypot(way.x, way.y);
    const auto reach = 2.0F * std::numbers::inv_pi_v<float> * std::acos(std::clamp(level * std::cos(source.azimuth), -1.0F, 1.0F));
    const auto size = std::numbers::inv_pi_v<float> * source.size;
    return {
        .center = side > 1.0e-6F ? reach / side * way : packed_float2{0.0F, reach},
        .sharpness = shading_light_matte / (1.0F + 0.5F * shading_light_matte * size * size) + shading_light_matte * focus,
        .light = light
    };
}

auto planned(const imaging_rig_picture& picture, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& setup = *picture.rig;
    const auto own = setup.lamps.count;
    auto active = std::views::concat(std::views::indices(own), std::views::single(own))
                  | std::views::transform([&](std::uint32_t index) { return shading_light_rig_lamp_at(picture.rig, picture.daylight, index); })
                  | std::views::filter([](const shading_light_rig_lamp& lamp) static { return std::isfinite(lamp.stops); });
    const auto direct = [](const shading_light_rig_lamp& lamp) static {
        return glow_of(lamp, shading::packed(std::exp2(lamp.stops) * shading::unpacked(shading_gel_color(lamp.temperature, lamp.gel))), lamp.focus);
    };
    const auto returned = [&](shading_light_rig_card card) -> std::optional<imaging_rig_glow> {
        const auto light = shading::card_light(setup, *picture.daylight, card);
        card.azimuth = setup.mirrored != 0U ? -card.azimuth : card.azimuth;
        return simd_reduce_max(shading::unpacked(light)) > 0.0F ? std::optional{glow_of(card, light)} : std::nullopt;
    };
    return every(
        sized(request), scheduling::counted("rig.lamps", own, setup.lamps.first != nullptr, own), scheduling::counted("rig.cards", setup.cards.count, setup.cards.first != nullptr, setup.cards.count))
        .and_then([&] {
            const auto cards = data::outcomes::borrowed(setup.cards) | std::views::transform(returned) | std::views::join | std::ranges::to<std::vector>();
            const auto lamps = std::ranges::distance(active);
            const auto count = static_cast<std::size_t>(lamps) + cards.size();
            return within("rig.lamps", count, 0U, imaging_rig_most_glows).transform([&] {
                auto rig = setup;
                rig.lamps = {.count = static_cast<std::uint32_t>(count)};
                rig.cards = {};
                rig.gradient.x = rig.mirrored != 0U ? -rig.gradient.x : rig.gradient.x;
                rig.sky = shading_light_rig_sky(picture.rig, picture.daylight);
                rig.sky.gel.color = shading_gel_color(rig.sky.temperature, rig.sky.gel);
                rig.rim.gel.color = shading_gel_color(0.0F, rig.rim.gel);
                Plan plan{request, imaging_relighting_role_picture};
                const auto glows = std::views::counted(active.begin(), lamps) | std::views::transform(direct);
                plan.output({.function = "imaging_rig_picture"}, as_role(imaging_relighting_role_picture, plan.picture()), {.records = {Record{rig, glows, cards}}});
                return plan;
            });
        });
}

}

SCHEDULING_PLAN(imaging_relight, imaging_relit_scene, scene)
SCHEDULING_PLAN(imaging_rig_picture, imaging_rig_picture, picture)

}
