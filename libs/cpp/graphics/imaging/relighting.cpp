#include "relighting.h"

#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>

#include "data/outcomes/borrowed.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::every;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::sized;
using scheduling::supplies;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto estimated(Plan& plan, const Relit_scene& scene, Resource picture, Resource depth) -> Resource {
    constexpr std::array spacings{0U, 1U, 2U, 4U};
    return std::ranges::fold_left(spacings, picture, [&](Resource before, std::uint32_t spacing) {
        return plan.run({.function = "imaging_present_light"},
            plan.picture(scheduling_format_r16_float),
            {.resources = {before, depth}, .records = {Record{scene.relighting}, Record{scene.present}, Record{spacing}}});
    });
}

auto planned(const Relit_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(sized(request),
        supplies(request, relighting_role_scene, "scene"),
        supplies(request, relighting_role_depth, "depth"),
        within("relighting.lamps", scene.relighting.lamps, 0.0, scene.lamps != nullptr ? double{relighting_most_lamps} : 0.0))
        .transform([&] {
            Plan plan{request, relighting_role_picture};
            const auto picture = plan.supplied(relighting_role_scene);
            const auto depth = plan.supplied(relighting_role_depth);
            const auto albedo = plan.supplied(relighting_role_albedo);
            const bool reads = scene.relighting.retained < 1.0F || albedo == Resource::none;
            const bool estimates = reads && scene.present.taps > 0U && !plan.holds(relighting_role_light);
            const auto light = estimates ? estimated(plan, scene, picture, depth) : plan.supplied(relighting_role_light);
            const auto lamps = data::outcomes::borrowed(scene.lamps, scene.relighting.lamps);
            plan.output({.function = "imaging_relight"},
                as_role(relighting_role_picture, plan.picture(scheduling_format_any)),
                {.resources = {picture, depth, plan.supplied(relighting_role_normals), albedo, light},
                    .records = {Record{scene.relighting}, lamps.empty() ? Record{Relighting_lamp{}} : Record{lamps}}});
            return plan;
        });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_relight_plan(const Relit_scene* scene, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*scene, *request); }, storage, size, refusal);
}
