#include "relighting.h"

#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>

#include "data/outcomes/borrowed.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/light/sources.h"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::every;
using scheduling::includes;
using scheduling::listed;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::sized;
using scheduling::supplies;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto estimated(Plan& plan, const Relit_scene& scene, Resource picture, Resource depth) -> Resource {
    constexpr std::array spacings{0U, 1U, 2U, 4U};
    const auto finished = as_role(relighting_role_light, plan.picture(plan.wants(relighting_role_light) ? scheduling_format_any : scheduling_format_rgba16_float));
    return std::ranges::fold_left(spacings, picture, [&](Resource before, std::uint32_t spacing) {
        return plan.run({.function = "imaging_present_light"},
            spacing == spacings.back() ? finished : plan.picture(scheduling_format_r16_float),
            {.resources = {before, depth}, .records = {Record{scene.relighting}, Record{scene.present}, Record{spacing}}});
    });
}

auto planned(const Relit_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const bool given = includes(request.held, relighting_role_light);
    const bool asked = includes(request.wanted, relighting_role_light) && !given;
    return every(sized(request),
        supplies(request, relighting_role_scene, "scene"),
        supplies(request, relighting_role_depth, "depth"),
        within("present.taps", scene.present.taps, asked ? 1.0 : 0.0, double{relighting_most_taps}),
        within("relighting.lamps", scene.relighting.lamps, 0.0, scene.lamps != nullptr ? double{metal_most_lamps} : 0.0))
        .transform([&] {
            Plan plan{request, relighting_role_picture};
            const auto picture = plan.supplied(relighting_role_scene);
            const auto depth = plan.supplied(relighting_role_depth);
            const auto albedo = plan.supplied(relighting_role_albedo);
            const bool reads = scene.relighting.retained < 1.0F || albedo == Resource::none;
            const bool estimates = (asked || reads) && scene.present.taps > 0U && !given;
            const auto light = estimates ? estimated(plan, scene, picture, depth) : plan.supplied(relighting_role_light);
            const auto lamps = data::outcomes::borrowed(scene.lamps, scene.relighting.lamps);
            plan.output({.function = "imaging_relight"},
                as_role(relighting_role_picture, plan.picture(scheduling_format_any)),
                {.resources =
                        {picture,
                            depth,
                            plan.supplied(relighting_role_normals),
                            albedo,
                            light,
                            plan.supplied(relighting_role_hidden),
                            plan.supplied(relighting_role_open),
                            plan.supplied(relighting_role_bounced)},
                    .records = {Record{scene.relighting}, listed(lamps, Relighting_lamp{})}});
            return plan;
        });
}

}

extern "C" auto imaging_relight_plan(const Relit_scene* scene, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*scene, *request); }, storage, size, refusal);
}

}
