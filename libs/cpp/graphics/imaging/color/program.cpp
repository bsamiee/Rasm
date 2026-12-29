#include "program.h"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <iterator>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "aces.h"
#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/parameter.h"
#include "grading.h"
#include "graphics/imaging/presentation.h"
#include "graphics/imaging/records.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"
#include "step_arguments.h"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

namespace {

using data::outcomes::borrowed;
using scheduling::as_role;
using scheduling::each_row;
using scheduling::every;
using scheduling::Handle;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reads;
using scheduling::Record;
using scheduling::sized;
using scheduling::standing_whole;
using scheduling::supplies;
using scheduling::within;
using scheduling::within_limits;

// --- [TYPES] ---------------------------------------------------------------------------

struct Forms {
    shading_color_alpha takes MEANING("Opaque where the step takes either form");
    shading_color_alpha leaves;
};

struct Step {
    std::optional<scheduling_function> function MEANING("A change of alpha has no function of its own, as the incoming color may already have that form");
    std::optional<scheduling_constant> kinds;
    Forms forms;
    std::span<const std::byte> bytes;
    bool presents MEANING("Leaves the form of its destination");
    bool lacks_table MEANING("Reads a table of ACES that neither its record nor a texture gives it");
    std::size_t start MEANING("Byte of the step in the stitched program"){};
};

struct Program {
    std::vector<Step> steps;
    std::vector<scheduling_function> functions{};
    Record record{};
    std::vector<Handle> handles{};

    auto insert(const scheduling_function& function, bool wanted) -> void {
        constexpr std::array bare{imaging_color_step{.stride = sizeof(imaging_color_step)}};
        const auto count = static_cast<std::size_t>(wanted);
        functions.insert(functions.end(), count, function);
        record.bytes.append_range(std::as_bytes(std::span{bare}.first(count)));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STEPS]

auto step_of(std::span<const std::byte> bytes, std::size_t start, const imaging_color_function& function, std::span<const imaging_color_texture> textures, std::uint32_t row)
    -> std::expected<Step, scheduling_refusal> {
    const auto [stride, code, space, kept] = loaded<imaging_color_step>(bytes);
    const auto record = bytes.subspan(sizeof(imaging_color_step));
    const auto name = borrowed(function.name);
    const bool aces = !name && code == imaging_color_step_code_aces;
    const bool presents = !name && code == imaging_color_step_code_present_step;
    const bool grades = !name && code == imaging_color_step_code_selective_grade;
    const auto body = aces ? sizeof(imaging_aces) : presents ? sizeof(imaging_present_color) : grades ? sizeof(imaging_selective_grade) : 0UZ;
    const bool follows = grades && loaded<imaging_selective_grade>(record).fields != 0U;
    const auto payload = record.subspan(std::min(record.size(), body));
    const auto chain = follows ? loaded<field_chain_header>(payload) : field_chain_header{};
    const auto trailing = follows ? std::max(sizeof(chain), std::size_t{chain.bytes}) + chain.pictures * sizeof(shading_texture_table) : 0UZ;
    return every(within("steps.stride", stride, sizeof(imaging_color_step) + body + trailing, bytes.size(), row),
        within("steps.code", name ? 0U : std::to_underlying(code), 0.0, imaging_color_step_code_present_step, row),
        within("functions.constants", name && function.constants == nullptr ? function.constant_count : 0UZ, 0UZ, 0UZ, row))
        .transform([&] {
            const auto table = start + sizeof(imaging_color_step) + offsetof(imaging_aces, tables);
            const bool turns = !name && (code == imaging_color_step_code_premultiplied || code == imaging_color_step_code_unpremultiplied);
            const auto operation = name ? imaging_color_operation{.name = &*name, .alpha = function.alpha} : imaging_color_operation_of(code);
            const auto shown = [&] {
                const auto color = loaded<imaging_present_color>(record);
                return Forms{.takes = color.source.alpha, .leaves = color.destination.alpha};
            };
            const scheduling_function called{.name = operation.name, .constants = name ? function.constants : nullptr, .constant_count = name ? function.constant_count : 0UZ};
            return Step{
                .function = turns ? std::nullopt : std::optional{called},
                .kinds = grades ? std::optional{scheduling::Field_view{.header = chain, .bytes = payload.first(chain.bytes)}.kinds()} : std::nullopt,
                .forms = presents ? shown() : Forms{.takes = operation.alpha, .leaves = operation.alpha},
                .bytes = bytes,
                .presents = presents,
                .lacks_table = aces && record.size() < sizeof(imaging_aces) + sizeof(imaging_step_table) && loaded<imaging_aces>(record).tables.handle == 0U
                               && !std::ranges::contains(textures, table, &imaging_color_texture::offset)
            };
        });
}

auto joined(const imaging_color_work& work, std::vector<Step> steps, std::size_t bytes) -> Program {
    Program program{.steps = std::move(steps)};
    program.record.bytes.reserve(bytes);
    program.functions.reserve(program.steps.size());
    const auto turned = [&](shading_color_alpha held, shading_color_alpha wanted) {
        const auto code = wanted == shading_color_alpha_straight ? imaging_color_step_code_unpremultiplied : imaging_color_step_code_premultiplied;
        program.insert({.name = imaging_color_operation_of(code).name}, held != wanted && held != shading_color_alpha_opaque && wanted != shading_color_alpha_opaque);
    };
    const scheduling_function opaque{.name = imaging_color_operation_of(imaging_color_step_code_opaque).name};
    const auto first = program.steps.empty() ? work.taken : program.steps.front().forms.takes;
    program.insert(opaque, work.given == shading_color_alpha_opaque && first != shading_color_alpha_opaque);
    const auto preceding = [&](std::size_t index) { return index == 0UZ ? work.given : program.steps[index - 1UZ].forms.leaves; };
    std::ranges::for_each(std::views::indices(program.steps.size()), [&](std::size_t index) {
        auto& step = program.steps[index];
        turned(preceding(index), step.forms.takes);
        step.start = program.record.bytes.size();
        std::ranges::for_each(step.function, [&](const scheduling_function& function) {
            program.functions.push_back(step.kinds ? scheduling_function{.name = function.name, .constants = &*step.kinds, .constant_count = 1UZ} : function);
            program.record.bytes.append_range(step.bytes);
        });
    });
    const auto left = preceding(program.steps.size());
    const auto taken = !program.steps.empty() && program.steps.back().presents ? left : work.taken;
    turned(left, taken == shading_color_alpha_opaque ? shading_color_alpha_premultiplied : taken);
    program.insert(opaque, taken == shading_color_alpha_opaque && left != shading_color_alpha_opaque);
    program.insert({.name = "imaging_unchanged"}, program.functions.empty());
    return program;
}

// --- [TEXTURES]

auto table_of(std::uint32_t role) -> scheduling_resource { return as_role(role, standing_whole(plane(scheduling_format_rgba32_float, imaging_aces_table_width, imaging_aces_table_rows))); }

// --- [REFUSALS]

auto carried(Plan& plan, const imaging_color_work& work, const scheduling_request& request, std::uint32_t across, std::uint32_t down) -> std::expected<Program, scheduling_refusal> {
    const auto records = borrowed(static_cast<const std::byte*>(work.steps), work.bytes);
    const auto starts = step_starts(records, std::min(work.step_count, std::uint32_t{imaging_color_program_limit_steps}));
    const auto functions = borrowed(work.functions, work.step_count);
    const auto textures = borrowed(work.textures, work.texture_count);
    const auto stepped = [&](std::uint32_t index) {
        const auto start = starts[index];
        const auto bytes = records.subspan(start, starts[index + 1UZ] - start);
        return step_of(bytes, start, functions.empty() ? imaging_color_function{} : functions[index], textures, index + 1U);
    };
    const auto tabled = [&](std::vector<Step> steps) {
        auto program = joined(work, std::move(steps), starts.back());
        const auto placed = [&](const imaging_color_texture& texture, std::uint32_t row) {
            const auto after = std::ranges::upper_bound(starts, texture.offset);
            const auto index = static_cast<std::size_t>(std::ranges::distance(starts.begin(), after)) - 1UZ;
            const auto end = index < program.steps.size() && program.steps[index].function ? *after : starts[index];
            const auto role = imaging_color_role_textures + row - 1U;
            return every(within("textures.offset", texture.offset, starts[index] + sizeof(imaging_color_step), static_cast<double>(end) - sizeof(shading_texture_table), row),
                supplies(request, role, "textures", true, row))
                .transform([&] {
                    const scheduling_resource content{.kind = texture.solid != 0U ? scheduling_resource_kind_volume : scheduling_resource_kind_plane, .format = scheduling_format_any};
                    program.handles.push_back({.offset = program.steps[index].start + texture.offset - starts[index], .texture = plan.supplied(role, standing_whole(content))});
                });
        };
        const auto count = work.texture_count + static_cast<std::size_t>(std::ranges::count(program.steps, true, &Step::lacks_table));
        return every(each_row(textures, placed), within("texture_count", count, 0.0, imaging_color_program_limit_textures)).transform([&] {
            std::ranges::for_each(program.steps | std::views::filter(&Step::lacks_table), [&](const Step& step) {
                const auto role = imaging_color_role_textures + static_cast<std::uint32_t>(program.handles.size());
                const auto content = table_of(role);
                const auto table = plan.prepared(role, content, [&](Plan& apart) {
                    const auto rendering = loaded<imaging_aces>(step.bytes.subspan(sizeof(imaging_color_step))).rendering;
                    return apart.run({.function = "imaging_aces_table"}, content, {.records = {Record{rendering}}});
                });
                program.handles.push_back({.offset = step.start + sizeof(imaging_color_step) + offsetof(imaging_aces, tables), .texture = table});
            });
            return std::move(program);
        });
    };
    return every(sized(request),
        supplies(request, imaging_color_role_picture, "picture"),
        within_limits(work, work.step_count, work.texture_count, work.slices),
        within("steps", starts.size() - 1UZ, work.step_count, work.step_count),
        within("textures", textures.size(), work.texture_count, work.texture_count),
        within("left", work.left, 0.0, across - 1.0),
        within("top", work.top, 0.0, down - 1.0),
        within("width", work.width, 0.0, across - std::min(work.left, across)),
        within("height", work.height, 0.0, down - std::min(work.top, down)))
        .and_then([&] { return data::outcomes::traverse(std::views::indices(work.step_count), stepped); })
        .and_then(tabled);
}

// --- [PLANS]

auto planned(const imaging_color_work& work, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_color_role_shown};
    const auto shared = [](std::uint32_t extent, std::uint32_t shown) static { return extent != 0U ? std::min(extent, shown) : shown; };
    const auto across = shared(work.extent[0], request.width);
    const auto down = shared(work.extent[1], request.height);
    const auto slices = shared(work.extent[2], work.slices);
    return carried(plan, work, request, across, down).transform([&](Program program) {
        const imaging_color_area area{
            .left = work.left,
            .top = work.top,
            .width = work.width != 0U ? work.width : across - work.left,
            .height = work.height != 0U ? work.height : down - work.top,
            .across = request.width,
            .down = request.height
        };
        const auto access = area.width == request.width && area.height == request.height ? scheduling_access_written : scheduling_access_updated;
        const scheduling_chain chain{.name = "imaging_color_steps", .steps = program.functions.data(), .step_count = program.functions.size(), .advance = "imaging_next_step", .inputs = 4U};
        auto content = plan.picture(scheduling_format_any);
        content.kind = work.slices != 0U ? scheduling_resource_kind_planes : scheduling_resource_kind_plane;
        content.extent[2] = std::max(work.slices, 1U);
        const auto picture = plan.supplied(imaging_color_role_picture, scheduling::any_size(content));
        const auto shown = plan.result(imaging_color_role_shown, content);
        Reads reads{.handles = std::move(program.handles)};
        reads.records.push_back(std::move(program.record));
        reads.records.emplace_back(work.part);
        const auto weight = static_cast<float>(program.functions.size());
        const auto draw = [&](const scheduling_target& target, const scheduling_argument& read) {
            const scheduling_draw strip{
                .vertex = "imaging_color_corners", .targets = &target, .target_count = 1U, .primitive = scheduling_primitive_triangle_strip, .comparison = scheduling_comparison_always
            };
            plan.add({.function = "imaging_color_program_drawn", .chain = &chain, .draw = &strip, .grid = {4U, 1U, 1U}, .weight = weight}, {read}, reads);
        };
        const auto write = [&](const scheduling_argument& read) {
            auto written = scheduling::texture(0U, shown, access);
            written.plane = read.plane;
            plan.add(
                {.function = "imaging_color_program", .chain = &chain, .grid = {area.width, area.height, 1U}, .origin = {area.left, area.top, 0U}, .cut = scheduling_axis_flags_all, .weight = weight},
                {written, read},
                reads);
        };
        const auto corners = work.drawn != 0U ? std::optional{area} : std::nullopt;
        std::ranges::for_each(corners, [&](const imaging_color_area& bounds) { reads.records.push_back(Record{bounds}.read_by(scheduling_stage_vertex)); });
        std::ranges::for_each(std::views::indices(std::max(slices, 1U)), [&](std::uint32_t slice) {
            auto read = scheduling::texture(1U, picture);
            read.plane = slices != 0U ? slice + 1U : 0U;
            std::ranges::fill(read.reach, std::uint16_t{1U});
            corners ? draw({.resource = std::to_underlying(shown), .plane = read.plane, .access = access}, read) : write(read);
        });
        return std::move(plan);
    });
}

auto planned(const imaging_aces_rendering& rendering, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_aces_table_role_table};
    plan.output({.function = "imaging_aces_table"}, table_of(imaging_aces_table_role_table), {.records = {Record{rendering}}});
    return plan;
}

}

#pragma clang assume_nonnull end

// --- [INTERFACE]

extern "C" auto imaging_color_operation_of(imaging_color_step_code code) noexcept -> imaging_color_operation {
#define IMAGING_RUN_STEP(step, alpha, ...) {IMAGING_STEP_NAME(step), shading_color_alpha_##alpha, true},
#define IMAGING_STITCH_STEP(step, alpha, ...) {IMAGING_STEP_NAME(step), shading_color_alpha_##alpha, false},
    static constexpr auto operations =
        std::to_array<imaging_color_operation>({IMAGING_COLOR_STEPS(IMAGING_RUN_STEP) IMAGING_PICTURE_STEPS(IMAGING_STITCH_STEP) IMAGING_STITCHED_STEPS(IMAGING_STITCH_STEP)});
#undef IMAGING_STITCH_STEP
#undef IMAGING_RUN_STEP
    return data::outcomes::at(std::span{operations}, code).value_or(imaging_color_operation{.name = "", .alpha = shading_color_alpha_straight});
}

SCHEDULING_PLAN(imaging_color, imaging_color_work, work)
SCHEDULING_PLAN(imaging_aces_table, imaging_aces_rendering, rendering)

}
