#include "program.h"

#include <algorithm>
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
    std::size_t start;
    std::span<const std::byte> bytes;
    bool presents MEANING("Leaves the form of its destination");
    bool lacks_table MEANING("Reads a table of ACES that neither its record nor a texture gives it");
};

struct Covered {
    std::uint32_t across;
    std::uint32_t down;
    std::uint32_t slices MEANING("0 for flat textures");
};

struct Program {
    std::vector<scheduling_function> functions{};
    std::vector<std::byte> bytes{};
    std::vector<std::size_t> starts MEANING("Where each step of the work lies in them"){};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STEPS]

auto forms_of(imaging_color_step_code code, std::span<const std::byte> record) -> Forms {
    const auto alpha = imaging_color_step_alpha(code);
    const auto shown = [&] {
        const auto color = loaded<imaging_present_color>(record);
        return Forms{.takes = color.source.alpha, .leaves = color.destination.alpha};
    };
    return code == imaging_color_step_code_present_step ? shown() : Forms{.takes = alpha, .leaves = alpha};
}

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
            const auto operation =
                name ? scheduling_function{.name = &*name, .constants = function.constants, .constant_count = function.constant_count} : scheduling_function{.name = imaging_color_step_name(code)};
            return Step{
                .function = turns ? std::nullopt : std::optional{operation},
                .kinds = grades ? std::optional{scheduling::chain_of(follows ? payload.data() : nullptr).kinds} : std::nullopt,
                .forms = name ? Forms{.takes = function.alpha, .leaves = function.alpha} : forms_of(code, record),
                .start = start,
                .bytes = bytes,
                .presents = presents,
                .lacks_table = aces && record.size() < sizeof(imaging_aces) + sizeof(imaging_step_table) && loaded<imaging_aces>(record).tables.handle == 0U
                               && !std::ranges::contains(textures, table, &imaging_color_texture::offset)
            };
        });
}

auto joined(const imaging_color_work& work, const std::vector<Step>& steps) -> Program {
    constexpr imaging_color_step bare{.stride = sizeof(imaging_color_step)};
    Program program{};
    const auto laid = [&](const std::optional<scheduling_function>& function, std::span<const std::byte> bytes) {
        program.functions.append_range(function);
        program.bytes.append_range(function ? bytes : std::span<const std::byte>{});
    };
    const auto added = [&](const char* function, bool wanted) { laid(wanted ? std::optional{scheduling_function{.name = function}} : std::nullopt, std::as_bytes(std::span{&bare, 1UZ})); };
    const auto turned = [&](shading_color_alpha held, shading_color_alpha wanted) {
        const auto code = wanted == shading_color_alpha_straight ? imaging_color_step_code_unpremultiplied : imaging_color_step_code_premultiplied;
        added(imaging_color_step_name(code), held != wanted && held != shading_color_alpha_opaque && wanted != shading_color_alpha_opaque);
    };
    const auto covered = [&](bool wanted) { added(imaging_color_step_name(imaging_color_step_code_opaque), wanted); };
    covered(work.given == shading_color_alpha_opaque && (steps.empty() ? work.taken : steps.front().forms.takes) != shading_color_alpha_opaque);
    const auto leaves = steps | std::views::transform([](const Step& step) static { return step.forms.leaves; });
    std::ranges::for_each(std::views::zip(std::views::concat(std::views::single(work.given), leaves), steps), [&](const auto& pair) {
        const auto& [held, step] = pair;
        turned(held, step.forms.takes);
        program.starts.push_back(program.bytes.size());
        const auto specialized = [&](const scheduling_function& function) {
            return step.kinds ? scheduling_function{.name = function.name, .constants = &*step.kinds, .constant_count = 1UZ} : function;
        };
        laid(step.function.transform(specialized), step.bytes);
    });
    const auto left = steps.empty() ? work.given : steps.back().forms.leaves;
    const auto taken = !steps.empty() && steps.back().presents ? left : work.taken;
    turned(left, taken == shading_color_alpha_opaque ? shading_color_alpha_premultiplied : taken);
    covered(taken == shading_color_alpha_opaque && left != shading_color_alpha_opaque);
    added("imaging_unchanged", program.functions.empty());
    return program;
}

// --- [REACH]

auto covered(const imaging_color_work& work, const scheduling_request& request) -> Covered {
    const auto shared = [](std::uint32_t extent, std::uint32_t shown) static { return extent != 0U ? std::min(extent, shown) : shown; };
    const auto& [width, height, slices] = work.extent;
    return {.across = shared(width, request.width), .down = shared(height, request.height), .slices = shared(slices, work.slices)};
}

// --- [REFUSALS]

auto carried(const imaging_color_work& work, const scheduling_request& request) -> std::expected<std::vector<Step>, scheduling_refusal> {
    const auto records = borrowed(static_cast<const std::byte*>(work.steps), work.bytes);
    const auto starts = step_starts(records, std::min(work.step_count, std::uint32_t{imaging_color_program_limit_steps}));
    const auto functions = borrowed(work.functions, work.step_count);
    const auto textures = borrowed(work.textures, work.texture_count);
    const auto stepped = [&](std::uint32_t index) {
        const auto start = starts[index];
        const auto bytes = records.subspan(start, starts[index + 1UZ] - start);
        return step_of(bytes, start, functions.empty() ? imaging_color_function{} : functions[index], textures, index + 1U);
    };
    const auto [across, down, slices] = covered(work, request);
    const auto tabled = [&](std::vector<Step> steps) {
        const auto placed = [&](const imaging_color_texture& texture, std::uint32_t row) {
            const auto after = std::ranges::upper_bound(starts, texture.offset);
            const auto index = static_cast<std::size_t>(std::ranges::distance(starts.begin(), after)) - 1UZ;
            const auto end = index < steps.size() && steps[index].function ? *after : starts[index];
            return every(within("textures.offset", texture.offset, starts[index] + sizeof(imaging_color_step), static_cast<double>(end) - sizeof(shading_texture_table), row),
                supplies(request, imaging_color_role_textures + row - 1U, "textures", true, row));
        };
        const auto count = work.texture_count + static_cast<std::size_t>(std::ranges::count(steps, true, &Step::lacks_table));
        return every(each_row(textures, placed), within("texture_count", count, 0.0, imaging_color_program_limit_textures)).transform([&] { return std::move(steps); });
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

// --- [TEXTURES]

auto table_of(std::uint32_t role) -> scheduling_resource { return as_role(role, standing_whole(plane(scheduling_format_rgba32_float, imaging_aces_table_width, imaging_aces_table_rows))); }

auto handles_of(Plan& plan, const imaging_color_work& work, const std::vector<Step>& steps, const Program& program) -> std::vector<Handle> {
    const auto stated = [&](std::uint32_t role, const imaging_color_texture& texture) {
        const auto after = std::ranges::upper_bound(steps, std::size_t{texture.offset}, {}, &Step::start);
        const auto index = static_cast<std::size_t>(std::ranges::distance(steps.begin(), after)) - 1UZ;
        const scheduling_resource content{.kind = texture.solid != 0U ? scheduling_resource_kind_volume : scheduling_resource_kind_plane, .format = scheduling_format_any};
        return Handle{.record = 0UZ, .offset = program.starts[index] + texture.offset - steps[index].start, .texture = plan.supplied(role, standing_whole(content))};
    };
    const auto made = [&](std::uint32_t role, std::size_t index) {
        const auto rendering = loaded<imaging_aces>(steps[index].bytes.subspan(sizeof(imaging_color_step))).rendering;
        const auto content = table_of(role);
        const auto table = plan.prepared(role, content, [&](Plan& apart) { return apart.run({.function = "imaging_aces_table"}, content, {.records = {Record{rendering}}}); });
        return Handle{.record = 0UZ, .offset = program.starts[index] + sizeof(imaging_color_step) + offsetof(imaging_aces, tables), .texture = table};
    };
    auto handles = std::views::zip_transform(stated, std::views::iota(std::uint32_t{imaging_color_role_textures}), borrowed(work.textures, work.texture_count)) | std::ranges::to<std::vector>();
    const auto lacking = std::views::indices(steps.size()) | std::views::filter([&](std::size_t index) { return steps[index].lacks_table; });
    handles.append_range(std::views::zip_transform(made, std::views::iota(imaging_color_role_textures + work.texture_count), lacking));
    return handles;
}

// --- [PLANS]

auto planned(const imaging_color_work& work, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return carried(work, request).transform([&](const std::vector<Step>& steps) {
        const auto program = joined(work, steps);
        const auto [across, down, slices] = covered(work, request);
        const bool draws = work.drawn != 0U;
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
        Plan plan{request, imaging_color_role_shown};
        auto content = plan.picture(scheduling_format_any);
        content.kind = work.slices != 0U ? scheduling_resource_kind_planes : scheduling_resource_kind_plane;
        content.extent[2] = std::max(work.slices, 1U);
        const auto picture = plan.supplied(imaging_color_role_picture, scheduling::any_size(content));
        const auto shown = plan.result(imaging_color_role_shown, content);
        Reads reads{.records = {Record{program.bytes}, Record{work.part}}, .handles = handles_of(plan, work, steps, program)};
        reads.records.append_range(std::views::repeat(Record{area}.read_by(scheduling_stage_vertex), draws ? 1 : 0));
        std::ranges::for_each(std::views::indices(std::max(slices, 1U)), [&](std::uint32_t slice) {
            const auto number = slices != 0U ? slice + 1U : 0U;
            const scheduling_target target{.resource = std::to_underlying(shown), .plane = number, .access = access};
            const scheduling_draw draw{
                .vertex = "imaging_color_corners", .targets = &target, .target_count = 1U, .primitive = scheduling_primitive_triangle_strip, .comparison = scheduling_comparison_always
            };
            auto written = scheduling::texture(0U, shown, access);
            auto read = scheduling::texture(1U, picture);
            written.plane = number;
            read.plane = number;
            std::ranges::fill(read.reach, std::uint16_t{1U});
            plan.add({.function = draws ? "imaging_color_program_drawn" : "imaging_color_program",
                         .chain = &chain,
                         .draw = draws ? &draw : nullptr,
                         .grid = {draws ? 4U : area.width, draws ? 1U : area.height, 1U},
                         .origin = {draws ? 0U : area.left, draws ? 0U : area.top, 0U},
                         .cut = draws ? scheduling_axis_flags_none : scheduling_axis_flags_all,
                         .weight = static_cast<float>(program.functions.size())},
                draws ? std::vector<scheduling_argument>{read} : std::vector<scheduling_argument>{written, read},
                reads);
        });
        return plan;
    });
}

auto planned(const imaging_aces_rendering& rendering, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_aces_table_role_table};
    plan.output({.function = "imaging_aces_table"}, table_of(imaging_aces_table_role_table), {.records = {Record{rendering}}});
    return plan;
}

}

// --- [INTERFACE]

extern "C" auto imaging_color_plan(const imaging_color_work* work, const scheduling_request* request, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    return scheduling::stated([&] { return planned(*work, *request); }, storage, size, refusal);
}

extern "C" auto imaging_aces_table_plan(
    const imaging_aces_rendering* rendering, const scheduling_request* request, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*rendering, *request); }, storage, size, refusal);
}

}

#pragma clang assume_nonnull end
