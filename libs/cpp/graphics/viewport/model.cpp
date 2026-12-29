#include "model.h"

#include <algorithm>
#include <array>
#include <compare>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/limits.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/camera.h"
#include "plans.h"
#include "view.h"

namespace graphics::viewport {

namespace {

using data::outcomes::borrowed;
using scheduling::constant;
using scheduling::each_row;
using scheduling::entry_within_limits;
using scheduling::every;
using scheduling::Plan;
using scheduling::Reads;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;
using scheduling::within_limits;

// --- [TYPES] ---------------------------------------------------------------------------

struct Drawn {
    const char* vertex{};
    const char* fragment{};
    std::array<std::uint32_t, 2> grid{3U, 1U};
    std::uint32_t first{};
    scheduling_access shown{scheduling_access_read};
    scheduling_access held{scheduling_access_read};
    scheduling_access depth{scheduling_access_read};
    scheduling_comparison comparison{scheduling_comparison_always};
};

struct Target {
    Resource picture{};
    bool held{};
};

struct Bound {
    std::vector<Target> targets;
    Resource depth{Resource::none};
    std::vector<Resource> textures{};
    std::vector<Record> records{};
};

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto whole = "viewport_fullscreen_vertex";

// --- [OPERATIONS] ----------------------------------------------------------------------

auto accepted(const viewport_model& model) -> std::expected<void, scheduling_refusal> {
    const auto shown = borrowed(model.shown, model.shown_count);
    const auto rows = shown.empty() ? model.bodies : model.shown_count;
    const auto layers = borrowed(model.layers, 1UZ);
    const auto& camera = model.section.camera;
    const auto divides = camera.camera.lens.kind == shading_camera_projection_rectilinear ? 1.0 : 0.0;
    return every(within("section.camera.camera.lens", shading_camera_matrices_of(camera).exact, 1.0, 1.0),
        within("section.camera.depth.reciprocal", camera.depth.reciprocal, divides, divides),
        within("section.camera.depth.empty", camera.depth.empty, 0.0, 1.0),
        within("batch_count", model.batch_count, 0.0, model.batches != nullptr ? double{std::numeric_limits<std::uint32_t>::max()} : 0.0),
        within("layers.colors", layers.empty() ? 0U : layers.front().colors, 0.0, model.colors != nullptr ? 0xFFFFFFF : 0.0),
        each_row(layers, [](const viewport_layers& stated, std::uint32_t) static { return entry_within_limits<&viewport_model::layers>(stated, 0U); }),
        within_limits(model))
        .and_then([&] { return within("shown", shown.empty() ? 0U : std::ranges::max(shown), 0.0, model.bodies - 1.0); })
        .and_then([&] {
            return each_row(borrowed(model.batches, model.batch_count), [=](const viewport_batch& batch, std::uint32_t row) {
                return every(within("batches.first", batch.first, 0.0, rows - 1.0, row),
                    within("batches.count", batch.count, 1.0, static_cast<double>(rows) - batch.first, row),
                    entry_within_limits<&viewport_model::batches>(batch, row));
            });
        });
}

auto batched(const viewport_model& model, Drawn step, viewport_batch_flags work, std::uint32_t vertices, std::uint32_t copies = 1U) {
    return borrowed(model.batches, copies > 0U ? model.batch_count : 0U)
           | std::views::filter([work](const viewport_batch& batch) { return (batch.work & work) != 0U; })
           | std::views::transform([=](const viewport_batch& batch) {
                 auto drawn = step;
                 drawn.grid = {vertices * batch.triangles, copies * batch.count};
                 drawn.first = copies * batch.first;
                 return drawn;
             });
}

auto drawn(Plan plan, const viewport_model& model, const Bound& bound, const std::vector<Drawn>& steps) -> Plan {
    const auto bodies = plan.required(viewport_model_role_bodies, scheduling::buffer(model.bodies * sizeof(viewport_body)));
    const auto target = [](Resource picture, scheduling_access access, float clear = 0) static {
        return scheduling_target{.resource = std::to_underlying(picture), .access = access, .blend = scheduling_blend_replaced, .clear = {clear, 0, 0, 0}};
    };
    std::vector arguments(2U, scheduling::storage(1U, bodies));
    arguments.back().stage = scheduling_stage_vertex;
    std::ranges::for_each(std::views::indices(static_cast<std::uint32_t>(bound.textures.size())), [&](std::uint32_t slot) { arguments.push_back(scheduling::texture(slot, bound.textures[slot])); });
    Reads reads{
        .records = {Record{model.section}.read_by(scheduling_stage_main, scheduling_stage_vertex), Record{borrowed(model.shown, model.shown_count)}.read_by(scheduling_stage_vertex)},
        .constants = {
            constant(viewport_section_constant_notched, model.section.cut.notched != 0U),
            constant(viewport_section_constant_colored, plan.wants(viewport_model_role_colors)),
            constant(viewport_section_constant_selected, model.shown_count != 0U)
        }
    };
    reads.records.append_range(bound.records);
    std::ranges::for_each(steps, [&](const Drawn& step) {
        const auto targets = bound.targets | std::views::transform([&](const Target& into) { return target(into.picture, into.held ? step.held : step.shown); }) | std::ranges::to<std::vector>();
        const auto tested = target(bound.depth, step.depth, model.section.camera.depth.empty);
        const scheduling_draw draw{
            .vertex = step.vertex,
            .object = nullptr,
            .targets = targets.data(),
            .target_count = targets.size(),
            .depth = bound.depth == Resource::none ? nullptr : &tested,
            .primitive = scheduling_primitive_triangle,
            .comparison = step.comparison
        };
        plan.add({.function = step.fragment, .draw = &draw, .grid = {step.grid[0], step.grid[1], 1U}, .origin = {0U, step.first, 0U}}, arguments, reads);
    });
    return plan;
}

auto surfaced(const viewport_model& model, const scheduling_request& request) -> Plan {
    Plan plan{request, viewport_surface_role_positions};
    const auto planes = model.section.cut.count;
    const auto result = [&](std::uint32_t role, scheduling_format format) { return plan.result(role, plan.picture(format)); };
    Bound bound{
        .targets =
            {{.picture = result(viewport_surface_role_positions, scheduling_format_rgba32_float)},
                {.picture = result(viewport_surface_role_normals, scheduling_format_rgba16_float)},
                {.picture = result(viewport_surface_role_identities, scheduling_format_rg32_uint)},
                {.picture = plan.scratch(plan.picture(scheduling_format_rgba32_uint)), .held = true}},
        .depth = result(viewport_surface_role_depths, scheduling_format_depth32_float)
    };
    const auto colors = plan.wants(viewport_model_role_colors) ? std::optional{Target{.picture = result(viewport_model_role_colors, scheduling_format_rgba16_float)}} : std::nullopt;
    bound.targets.append_range(colors);

    auto faces = batched(model,
                     {.vertex = "viewport_surface_vertex",
                         .fragment = "viewport_surface_fragment",
                         .shown = scheduling_access_updated,
                         .depth = scheduling_access_updated,
                         .comparison = std::is_eq(model.section.camera.depth.empty <=> 0.0F) ? scheduling_comparison_greater : scheduling_comparison_less},
                     viewport_batch_flags_faces,
                     3U)
                 | std::ranges::to<std::vector>();
    const auto cleared = planes > 0U || faces.empty();
    std::ranges::for_each(faces | std::views::take(cleared ? 0 : 1), [](Drawn& first) static { first.shown = first.held = first.depth = scheduling_access_written; });
    std::vector steps(
        cleared ? 1U : 0U, Drawn{.vertex = whole, .fragment = "viewport_section_open", .shown = scheduling_access_written, .held = scheduling_access_written, .depth = scheduling_access_written});
    steps.append_range(
        batched(model, {.vertex = "viewport_section_count_vertex", .fragment = "viewport_section_count", .held = scheduling_access_updated}, viewport_batch_flags_solids, 3U, std::min(planes, 1U)));
    steps.append_range(batched(model,
        {.vertex = "viewport_section_curve_vertex", .fragment = "viewport_section_curve", .held = scheduling_access_updated},
        viewport_batch_flags_curves,
        viewport_section_curve_vertices,
        planes));
    steps.append_range(std::views::repeat(Drawn{.vertex = whole, .fragment = "viewport_section_fill", .shown = scheduling_access_updated, .depth = scheduling_access_updated}, cleared ? 1U : 0U));
    steps.append_range(faces);
    return drawn(std::move(plan), model, bound, steps);
}

auto layered(const viewport_model& model, const viewport_layers& layers, const scheduling_request& request) -> Plan {
    constexpr std::array formats{scheduling_format_rgba32_uint, scheduling_format_rgba32_uint, scheduling_format_rgba32_float, scheduling_format_rgba32_float, scheduling_format_r32_float};
    Plan plan{request, viewport_model_role_picture};
    Bound bound{
        .targets = {{.picture = plan.result(viewport_model_role_picture, plan.picture(scheduling_format_any))}},
        .textures = {plan.supplied(viewport_model_role_scene), plan.supplied(viewport_model_role_nearest)},
        .records = {Record{layers}, scheduling::listed(borrowed(model.colors, layers.colors), packed_float4{1.0F, 1.0F, 1.0F, 1.0F})}
    };
    bound.targets.append_range(formats | std::views::transform([&](scheduling_format format) { return Target{.picture = plan.scratch(plan.picture(format)), .held = true}; }));

    auto steps =
        batched(model, {.vertex = "viewport_surface_vertex", .fragment = "viewport_layers_gather", .held = scheduling_access_updated}, viewport_batch_flags_faces, 3U) | std::ranges::to<std::vector>();
    std::ranges::for_each(steps | std::views::take(1), [](Drawn& first) static { first.held = scheduling_access_written; });
    steps.append_range(std::views::repeat(Drawn{.vertex = whole, .fragment = "viewport_layers_resolve", .shown = scheduling_access_updated}, steps.empty() ? 0U : 1U));
    return drawn(std::move(plan), model, bound, steps);
}

auto planned(const viewport_model& model, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return accepted(model).transform([&] { return model.layers != nullptr ? layered(model, *model.layers, request) : surfaced(model, request); });
}

}

extern "C" auto viewport_model_plan(const viewport_model* model, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*model, *request); }, storage, size, refusal);
}

}
