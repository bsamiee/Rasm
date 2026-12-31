#include "relighting.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <expected>
#include <iterator>
#include <numbers>
#include <ranges>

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
    const auto finished = as_role(imaging_relighting_role_light, plan.picture(plan.wants(imaging_relighting_role_light) ? scheduling_format_any : scheduling_format_rgba16_float));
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
        within("present.taps", scene.present.taps, asked ? 1.0 : 0.0, imaging_relighting_most_taps),
        scheduling::direct_lamps("relighting.lamps", scene.lamps, scene.relighting.lamps, shading_most_lamps, &imaging_relighting_lamp::light))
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

auto glow_of(const shading_light_rig_lamp& lamp) -> imaging_rig_glow {
    const auto level = std::cos(lamp.elevation);
    const packed_float2 way{level * std::sin(lamp.azimuth), std::sin(lamp.elevation)};
    const auto side = std::hypot(way.x, way.y);
    const auto reach = 2.0F * std::numbers::inv_pi_v<float> * std::acos(std::clamp(level * std::cos(lamp.azimuth), -1.0F, 1.0F));
    const auto size = std::numbers::inv_pi_v<float> * lamp.size;
    const auto color = shading_gel_color(lamp.temperature, lamp.gel);
    return {
        .center = side > 1.0e-6F ? reach / side * way : packed_float2{0.0F, reach},
        .sharpness = shading_light_matte / (1.0F + 0.5F * shading_light_matte * size * size) + shading_light_matte * lamp.focus,
        .light = shading::packed(std::exp2(lamp.stops) * shading::unpacked(color))
    };
}

auto planned(const imaging_rig_picture& picture, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto own = picture.rig->lamps.count;
    auto active = std::views::concat(std::views::indices(own), std::views::single(own))
                  | std::views::transform([&](std::uint32_t index) { return shading_light_rig_lamp_at(picture.rig, picture.daylight, index); })
                  | std::views::filter([](const shading_light_rig_lamp& lamp) static { return std::isfinite(lamp.stops); });
    const auto measured = [&] {
        const auto count = std::ranges::distance(active);
        return within("rig.lamps", count, 0U, imaging_rig_most_glows).transform([&] { return static_cast<std::uint32_t>(count); });
    };
    return every(sized(request), scheduling::counted("rig.lamps", own, picture.rig->lamps.first != nullptr, own)).and_then(measured).transform([&](std::uint32_t count) {
        auto rig = *picture.rig;
        rig.lamps = {.count = count};
        rig.cards = {};
        rig.gradient.x = rig.mirrored != 0U ? -rig.gradient.x : rig.gradient.x;
        rig.sky = shading_light_rig_sky(picture.rig, picture.daylight);
        rig.sky.gel.color = shading_gel_color(rig.sky.temperature, rig.sky.gel);
        rig.rim.gel.color = shading_gel_color(0.0F, rig.rim.gel);
        Plan plan{request, imaging_relighting_role_picture};
        const auto glows = std::views::counted(active.begin(), count) | std::views::transform(glow_of);
        plan.output({.function = "imaging_rig_picture"}, as_role(imaging_relighting_role_picture, plan.picture()), {.records = {Record{rig, glows}}});
        return plan;
    });
}

}

SCHEDULING_PLAN(imaging_relight, imaging_relit_scene, scene)
SCHEDULING_PLAN(imaging_rig_picture, imaging_rig_picture, picture)

}
