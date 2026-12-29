#include "relighting.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <expected>
#include <numbers>
#include <optional>
#include <ranges>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/light/rigs.h"
#include "graphics/shading/light/sources.h"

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
        within("present.taps", scene.present.taps, asked ? 1.0 : 0.0, double{imaging_relighting_most_taps}),
        within("relighting.lamps", scene.relighting.lamps, 0.0, scene.lamps != nullptr ? double{shading_most_lamps} : 0.0))
        .transform([&] {
            Plan plan{request, imaging_relighting_role_picture};
            const auto picture = plan.supplied(imaging_relighting_role_scene);
            const auto depth = plan.supplied(imaging_relighting_role_depth);
            const auto albedo = plan.supplied(imaging_relighting_role_albedo);
            const auto bounced = plan.supplied(imaging_relighting_role_bounced);
            const auto shines = [](const imaging_relighting_lamp& lamp) static {
                const auto [red, green, blue] = lamp.light.radiance;
                return red > 0.0F || green > 0.0F || blue > 0.0F;
            };
            const auto lamps = data::outcomes::borrowed(scene.lamps, scene.relighting.lamps) | std::views::filter(shines) | std::ranges::to<std::vector>();
            auto lighting = scene.relighting;
            lighting.lamps = static_cast<std::uint32_t>(lamps.size());
            const bool illuminates = !lamps.empty() || (lighting.bounce > 0.0F && bounced != Resource::none);
            const bool reads = lighting.retained < 1.0F || (illuminates && albedo == Resource::none);
            const bool estimates = (asked || reads) && scene.present.taps > 0U && !given;
            const auto light = estimates ? estimated(plan, scene, picture, depth) : plan.supplied(imaging_relighting_role_light);
            plan.output({.function = "imaging_relight"},
                as_role(imaging_relighting_role_picture, plan.picture(scheduling_format_any)),
                {.resources =
                        {picture,
                            depth,
                            plan.supplied(imaging_relighting_role_normals),
                            albedo,
                            light,
                            plan.supplied(imaging_relighting_role_hidden),
                            plan.supplied(imaging_relighting_role_open),
                            bounced},
                    .records = {Record{lighting, lamps}}});
            return plan;
        });
}

// --- [PICTURES]

auto glow_of(const shading_light_rig_lamp& lamp) -> imaging_rig_glow {
    const auto level = std::cos(lamp.elevation);
    const auto across = level * std::sin(lamp.azimuth);
    const auto up = std::sin(lamp.elevation);
    const auto side = std::hypot(across, up);
    const auto reach = 2.0F * std::numbers::inv_pi_v<float> * std::acos(std::clamp(level * std::cos(lamp.azimuth), -1.0F, 1.0F));
    const bool aside = side > 1.0e-6F;
    const auto size = std::numbers::inv_pi_v<float> * lamp.size;
    const auto light = std::exp2(lamp.stops);
    const auto [red, green, blue] = shading_gel_color(lamp.temperature, lamp.gel);
    return {
        .center = {aside ? reach / side * across : 0.0F, aside ? reach / side * up : reach},
        .sharpness = shading_light_matte / (1.0F + 0.5F * shading_light_matte * size * size) + shading_light_matte * lamp.focus,
        .light = {.x = light * red, .y = light * green, .z = light * blue}
    };
}

auto planned(const imaging_rig_picture& picture, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return sized(request).transform([&] {
        const auto glows = std::views::indices(picture.rig->lamps.count + 1U)
                           | std::views::transform([&](std::uint32_t index) {
                                 const auto lamp = shading_light_rig_lamp_at(picture.rig, picture.daylight, index);
                                 return std::isfinite(lamp.stops) ? std::optional{glow_of(lamp)} : std::nullopt;
                             })
                           | std::views::join
                           | std::ranges::to<std::vector>();
        auto rig = *picture.rig;
        rig.lamps = {.count = static_cast<std::uint32_t>(glows.size())};
        rig.cards = {};
        rig.gradient.x = rig.mirrored != 0U ? -rig.gradient.x : rig.gradient.x;
        rig.sky = shading_light_rig_sky(picture.rig, picture.daylight);
        rig.sky.gel.color = shading_gel_color(rig.sky.temperature, rig.sky.gel);
        rig.rim.gel.color = shading_gel_color(0.0F, rig.rim.gel);
        Plan plan{request, imaging_relighting_role_picture};
        plan.output({.function = "imaging_rig_picture"}, as_role(imaging_relighting_role_picture, plan.picture(scheduling_format_any)), {.records = {Record{rig, glows}}});
        return plan;
    });
}

}

SCHEDULING_PLAN(imaging_relight, imaging_relit_scene, scene)
SCHEDULING_PLAN(imaging_rig_picture, imaging_rig_picture, picture)

}
