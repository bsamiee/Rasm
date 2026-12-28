#include "model.h"

#include <algorithm>
#include <array>
#include <compare>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <string_view>
#include <utility>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/camera.h"
#include "plans.h"
#include "view.h"

namespace graphics::viewport {

namespace {

using scheduling::every;
using scheduling::listed;
using scheduling::Plan;
using scheduling::Reads;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Drawn {
    std::string_view vertex;
    std::string_view fragment;
    std::array<std::uint32_t, 2> grid{3U, 1U};
    std::uint32_t first{};
    scheduling_access surface{scheduling_access_read};
    scheduling_access counts{scheduling_access_read};
    scheduling_access depth{scheduling_access_read};
    scheduling_comparison comparison{scheduling_comparison_always};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto accepted(const viewport_model& model) -> std::expected<void, scheduling_refusal> {
    constexpr auto most = std::numeric_limits<std::uint32_t>::max();
    const auto shown = listed(model.shown, model.shown_count);
    const auto rows = shown.empty() ? model.bodies : model.shown_count;
    const auto& camera = model.section.camera;
    const auto divides = camera.camera.lens.kind == shading_camera_projection_rectilinear ? 1.0 : 0.0;
    return every(within("section.camera.camera.lens", shading_camera_matrices_of(camera).exact, 1.0, 1.0),
        within("section.camera.depth.reciprocal", camera.depth.reciprocal, divides, divides),
        within("section.camera.depth.empty", camera.depth.empty, 0.0, 1.0),
        within("section.count", model.section.count, 0.0, viewport_section_most_planes),
        within("bodies", model.bodies, 1.0, most))
        .and_then([&] { return within("shown", shown.empty() ? 0U : std::ranges::max(shown), 0.0, model.bodies - 1.0); })
        .and_then([&] {
            return scheduling::each_row(listed(model.batches, model.batch_count), [=](const viewport_batch& batch, std::uint32_t row) {
                return within("batches.first", batch.first, 0.0, rows - 1.0, row).and_then([&] { return within("batches.count", batch.count, 1.0, rows - batch.first, row); }).and_then([&] {
                    return within("batches.triangles", batch.triangles, 1.0, most / viewport_section_curve_vertices, row);
                });
            });
        });
}

auto drawn_by(const viewport_model& model) -> std::vector<Drawn> {
    const auto batches = listed(model.batches, model.batch_count);
    const auto planes = model.section.count;
    const auto with = [batches](viewport_batch_flags work, bool runs = true) { return batches | std::views::filter([=](const viewport_batch& batch) { return runs && (batch.work & work) != 0U; }); };
    const auto cleared = planes > 0U || with(viewport_batch_flags_faces).empty();
    const auto nearer = std::is_eq(model.section.camera.depth.empty <=> 0.0F) ? scheduling_comparison_greater : scheduling_comparison_less;
    constexpr std::string_view whole = "viewport_fullscreen_vertex";
    constexpr auto written = scheduling_access_written;
    constexpr auto updated = scheduling_access_updated;
    const auto counted = [](const viewport_batch& batch) static {
        return Drawn{
            .vertex = "viewport_section_count_vertex", .fragment = "viewport_section_count", .grid = {3U * batch.triangles, batch.count}, .first = batch.first, .counts = scheduling_access_updated
        };
    };
    const auto curved = [planes](const viewport_batch& batch) {
        return Drawn{
            .vertex = "viewport_section_curve_vertex",
            .fragment = "viewport_section_curve",
            .grid = {viewport_section_curve_vertices * batch.triangles, planes * batch.count},
            .first = planes * batch.first,
            .counts = scheduling_access_updated
        };
    };
    const auto faced = [=](const auto& numbered) {
        const auto& [number, batch] = numbered;
        const auto begins = number == 0 && !cleared;
        return Drawn{
            .vertex = "viewport_surface_vertex",
            .fragment = "viewport_surface_fragment",
            .grid = {3U * batch.triangles, batch.count},
            .first = batch.first,
            .surface = begins ? written : updated,
            .counts = begins ? written : scheduling_access_read,
            .depth = begins ? written : updated,
            .comparison = nearer
        };
    };
    std::vector draws(cleared ? 1U : 0U, Drawn{.vertex = whole, .fragment = "viewport_section_open", .surface = written, .counts = written, .depth = written});
    draws.append_range(with(viewport_batch_flags_solids, planes > 0U) | std::views::transform(counted));
    draws.append_range(with(viewport_batch_flags_curves, planes > 0U) | std::views::transform(curved));
    draws.append_range(std::vector(cleared ? 1U : 0U, Drawn{.vertex = whole, .fragment = "viewport_section_fill", .surface = updated, .depth = updated}));
    draws.append_range(with(viewport_batch_flags_faces) | std::views::enumerate | std::views::transform(faced));
    return draws;
}

auto planned(const viewport_model& model, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return accepted(model).transform([&] {
        constexpr auto counted = 3;
        Plan plan{request, viewport_surface_role_positions};
        const auto picture = [&](scheduling_format format) { return scheduling::plane(format, request.width, request.height); };
        const auto shown = listed(model.shown, model.shown_count);
        const auto bodies = plan.required(viewport_model_role_bodies, scheduling::buffer(model.bodies * sizeof(viewport_body)));
        const auto depth = plan.result(viewport_surface_role_depths, picture(scheduling_format_depth32_float));
        const std::vector colors(plan.wants(viewport_model_role_colors) ? 1U : 0U, plan.result(viewport_model_role_colors, picture(scheduling_format_rgba16_float)));
        std::vector pictures{
            plan.result(viewport_surface_role_positions, picture(scheduling_format_rgba32_float)),
            plan.result(viewport_surface_role_normals, picture(scheduling_format_rgba16_float)),
            plan.result(viewport_surface_role_identities, picture(scheduling_format_rg32_uint)),
            plan.scratch(picture(scheduling_format_rgba32_uint))
        };
        pictures.append_range(colors);
        const std::array constants{
            scheduling_constant{.index = viewport_section_constant_notched, .value = model.notched, .type = scheduling_constant_type_bool},
            scheduling_constant{.index = viewport_section_constant_colored, .value = colors.empty() ? 0U : 1U, .type = scheduling_constant_type_bool}
        };
        const auto read_by = [&](scheduling_stage stage) {
            return scheduling_argument{.kind = scheduling_argument_kind_buffer, .slot = 1U, .resource = std::to_underlying(bodies), .access = scheduling_access_read, .stage = stage};
        };
        const Reads reads{.records = {Record{model.section}.read_by(scheduling_stage_main, scheduling_stage_vertex), shown.empty() ? Record{} : Record{shown}.read_by(scheduling_stage_vertex)}};
        std::ranges::for_each(drawn_by(model), [&](const Drawn& step) {
            const auto target = [](Resource into, scheduling_access access, float clear = 0) static {
                return scheduling_target{.resource = std::to_underlying(into), .access = access, .blend = scheduling_blend_replaced, .clear = {clear, 0, 0, 0}};
            };
            const auto targets = std::views::enumerate(pictures) | std::views::transform([&](const auto& numbered) {
                const auto& [number, into] = numbered;
                return target(into, number == counted ? step.counts : step.surface);
            }) | std::ranges::to<std::vector>();
            const auto tested = target(depth, step.depth, model.section.camera.depth.empty);
            const scheduling_draw draw{
                .vertex = step.vertex.data(),
                .object = nullptr,
                .targets = targets.data(),
                .target_count = targets.size(),
                .depth = &tested,
                .primitive = scheduling_primitive_triangle,
                .comparison = step.comparison
            };
            plan.add({.function = step.fragment.data(),
                         .constants = constants.data(),
                         .constant_count = constants.size(),
                         .draw = &draw,
                         .grid = {step.grid[0], step.grid[1], 1U},
                         .origin = {0U, step.first, 0U}},
                {read_by(scheduling_stage_main), read_by(scheduling_stage_vertex)},
                reads);
        });
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto viewport_model_plan(const viewport_model* model, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::planned(*model, *request); }, storage, size, refusal);
}
