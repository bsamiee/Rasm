#include "lines.h"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "bodies.h"
#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/ordering.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/vector/chains.hpp"
#include "graphics/vector/paths.h"
#include "graphics/vector/ribbons.h"
#include "graphics/vector/ribbons.hpp"
#include "sections.h"
#include "view.h"

namespace graphics::viewport {

namespace {

using scheduling::as_role;
using scheduling::listed;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Counted {
    Resource starts;
    Resource used;
};

struct Found {
    Counted entries;
    Resource segments;
    Resource chains;
    Resource chain_count;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Row>
constexpr auto rows(std::uint64_t count, bool zeroed = false) -> scheduling_resource {
    return scheduling::buffer(count * sizeof(Row), zeroed);
}

constexpr auto entries_of(const viewport_lines& lines) -> std::uint64_t { return lines.edges + (std::uint64_t{lines.triangles} * lines.levels); }

auto accepted(const viewport_drawing& drawing) -> std::expected<void, scheduling_refusal> {
    constexpr auto most = std::numeric_limits<std::uint32_t>::max() - 1.0;
    constexpr auto endless = std::numeric_limits<double>::infinity();
    const auto& lines = drawing.lines;
    return within("lines.bodies", lines.bodies, 1.0, most)
        .and_then([&] { return within("lines.edges", lines.edges, 1.0, most); })
        .and_then([&] { return within("lines.vertices", lines.vertices, 1.0, most); })
        .and_then([&] { return within("lines.pens", lines.pens, 1.0, viewport_most_pens); })
        .and_then([&] { return within("lines.levels", lines.levels, 0.0, drawing.levels != nullptr ? double{viewport_most_levels} : 0.0); })
        .and_then([&] { return within("lines.triangles", static_cast<double>(entries_of(lines)), 0.0, most); })
        .and_then([&] { return within("lines.segments", lines.segments, 1.0, 1U << 30U); })
        .and_then([&] { return within("lines.samples", lines.samples, 1.0, most); })
        .and_then([&] { return within("lines.joints", lines.joints, 1.0, most); })
        .and_then([&] { return within("lines.ribbons", lines.ribbons, 1.0, most); })
        .and_then([&] { return within("lines.crease", double{lines.crease}, 0.0, 3.1415927410125732); })
        .and_then([&] { return within("lines.spacing", double{lines.spacing}, 0.125, endless); })
        .and_then([&] { return within("lines.margin", double{lines.margin}, 0.0, endless); })
        .and_then([&] { return within("lines.bias", double{lines.bias}, 0.0, 1.0); })
        .and_then([&] { return within("lines.steadied", lines.steadied, 0.0, 16.0); })
        .and_then([&] { return within("lines.stations", lines.stations, 0.0, viewport_most_samples); })
        .and_then([&] { return within("section.count", drawing.section.count, 0.0, viewport_section_most_planes); });
}

auto over(Plan& plan, const char* function, std::uint32_t capacity, Resource count) -> scheduling_pass {
    return scheduling::grouped(plan, capacity, scheduling_group_threads, count).over({.function = function});
}

auto roomed(Plan& plan, Resource counts, std::uint32_t capacity, Resource count, std::uint32_t room, std::uint32_t parts = 1U) -> Counted {
    const auto starts = scheduling::summed(plan, counts, capacity, count);
    return {
        .starts = starts,
        .used = plan.run(
            {.function = "viewport_line_room", .grid = {1U, 1U, 1U}}, rows<std::uint32_t>(1U), scheduling::counting({.resources = {starts}, .records = {Record{room}, Record{parts}}}, capacity, count))
    };
}

auto found(Plan& plan, const viewport_drawing& drawing) -> Found {
    const auto& lines = drawing.lines;
    const auto entries = static_cast<std::uint32_t>(entries_of(lines));
    const auto bodies = plan.required(viewport_drawing_role_bodies, rows<viewport_body>(lines.bodies));
    const auto topologies = plan.required(viewport_drawing_role_topologies, rows<viewport_topology>(lines.bodies));
    const std::array constants{scheduling_constant{.index = viewport_section_constant_notched, .value = drawing.notched, .type = scheduling_constant_type_bool}};
    const auto pass = [&](const char* function, std::uint32_t across, std::uint32_t down) {
        return scheduling_pass{
            .function = function,
            .constants = constants.data(),
            .constant_count = constants.size(),
            .grid = {across, down, 1U},
            .cut = static_cast<scheduling_axis_flags>(scheduling_axis_flags_x | scheduling_axis_flags_y)
        };
    };
    const Record section{drawing.section};
    const Record settings{lines};
    const Record pens{listed(drawing.pens, lines.pens)};
    const std::vector levels(lines.triangles > 0U && lines.levels > 0U ? 1U : 0U, Record{listed(drawing.levels, lines.levels)});

    const auto counts = plan.scratch(scheduling::counts(entries));
    plan.update(pass("viewport_edge_counts", lines.edges, 1U), counts, {.resources = {bodies, topologies}, .records = {section, settings, pens}}, scheduling_access_written);
    std::ranges::for_each(levels, [&](const Record& given) {
        plan.update(pass("viewport_level_counts", lines.triangles, lines.levels), counts, {.resources = {bodies, topologies}, .records = {section, settings, pens, given}});
    });
    const auto placed = roomed(plan, counts, entries, Resource::none, lines.segments);

    const auto loose = plan.scratch(rows<viewport_segment>(lines.segments));
    const std::vector reads{placed.starts, placed.used, bodies, topologies};
    plan.update(pass("viewport_edge_lines", lines.edges, 1U), loose, {.resources = reads, .records = {section, settings, pens}}, scheduling_access_written);
    std::ranges::for_each(
        levels, [&](const Record& given) { plan.update(pass("viewport_level_lines", lines.triangles, lines.levels), loose, {.resources = reads, .records = {section, settings, pens, given}}); });

    const auto junctions = plan.scratch(rows<viewport_junction>(std::uint64_t{lines.pens} * lines.vertices, true));
    const auto counting = [&](std::vector<Resource> resources, std::vector<Record> records = {}) {
        return scheduling::counting({.resources = std::move(resources), .records = std::move(records)}, lines.segments, placed.used);
    };
    plan.update(over(plan, "viewport_line_joints", lines.segments, placed.used), junctions, counting({loose, topologies}, {settings}));
    const auto links =
        plan.run(over(plan, "viewport_line_links", lines.segments, placed.used), rows<vector_link>(lines.segments), counting({loose, junctions, placed.starts, bodies, topologies}, {settings}));
    const auto chained = vector::chained(plan, {.links = links, .count = placed.used, .capacity = lines.segments, .contours = lines.segments, .undirected = true});
    const std::array ordered{as_role(viewport_drawing_role_segments, rows<viewport_segment>(lines.segments)), rows<vector_contour>(lines.segments)};
    const auto written = plan.run(over(plan, "viewport_line_order", lines.segments, placed.used), ordered, counting({loose, chained.places, chained.contours}));
    return {.entries = placed, .segments = written[0], .chains = written[1], .chain_count = chained.count};
}

auto planned(const viewport_drawing& drawing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return accepted(drawing).transform([&] {
        const auto& lines = drawing.lines;
        Plan plan{request, viewport_drawing_role_ribbons};
        const Record section{drawing.section};
        const Record settings{lines};
        const Record pens{listed(drawing.pens, lines.pens)};
        const auto model = found(plan, drawing);
        const auto segments = model.entries.used;
        const auto counting = [](std::uint32_t capacity, Resource count, std::vector<Resource> resources, std::vector<Record> records = {}) static {
            return scheduling::counting({.resources = std::move(resources), .records = std::move(records)}, capacity, count);
        };

        // --- [SAMPLES]

        const auto surface = [&](viewport_surface_role role, scheduling_format format) { return plan.supplied(role, scheduling::plane(format, request.width, request.height)); };
        const auto lengths = plan.run(
            over(plan, "viewport_line_sample_counts", lines.segments, segments), scheduling::counts(lines.segments), counting(lines.segments, segments, {model.segments}, {section, settings}));
        const auto sampled = roomed(plan, lengths, lines.segments, segments, lines.samples);
        const auto samples = plan.run(over(plan, "viewport_line_samples", lines.samples, sampled.used),
            rows<viewport_line_sample>(lines.samples),
            counting(lines.samples,
                sampled.used,
                {model.segments,
                    sampled.starts,
                    segments,
                    surface(viewport_surface_role_positions, scheduling_format_any),
                    surface(viewport_surface_role_identities, scheduling_format_rg32_uint),
                    surface(viewport_surface_role_depths, scheduling_format_any)},
                {section, settings}));

        // --- [JOINTS]

        const auto pieces = plan.run(over(plan, "viewport_line_joint_counts", lines.segments, segments),
            scheduling::counts(lines.segments),
            counting(lines.segments, segments, {model.segments, sampled.starts, model.chains, sampled.used}, {settings}));
        const auto joined = roomed(plan, pieces, lines.segments, segments, lines.joints);
        const auto joints = plan.run(over(plan, "viewport_line_joint_rows", lines.joints, joined.used),
            as_role(viewport_drawing_role_joints, rows<vector_joint>(lines.joints)),
            counting(lines.joints, joined.used, {model.segments, sampled.starts, joined.starts, samples, segments}, {section, settings}));
        const auto paths = plan.run(over(plan, "viewport_line_paths", lines.segments, model.chain_count),
            as_role(viewport_drawing_role_paths, rows<vector_ribbon_path>(lines.segments)),
            counting(lines.segments, model.chain_count, {model.chains, joined.starts}));

        vector::measured(plan,
            {.joints = joints, .paths = paths, .joint_count = joined.used, .path_count = model.chain_count, .joint_capacity = lines.joints, .path_capacity = lines.segments},
            as_role(viewport_drawing_role_distances, rows<float>(lines.joints)));

        // --- [RUNS]

        const std::array read{scheduling::counts(lines.samples), scheduling::counts(lines.samples), rows<std::uint32_t>(lines.segments, true)};
        const auto states = plan.run(over(plan, "viewport_line_states", lines.samples, sampled.used),
            read,
            counting(lines.samples, sampled.used, {samples, model.segments, sampled.starts, model.chains, segments, joined.used}, {settings, pens}));
        plan.update(over(plan, "viewport_line_rounds", lines.segments, model.chain_count),
            states[1],
            counting(lines.segments, model.chain_count, {states[2], states[0], sampled.starts, model.chains, joined.used}));
        const auto parted = roomed(plan, states[1], lines.samples, sampled.used, lines.ribbons, 2U);
        plan.run(over(plan, "viewport_line_ribbons", lines.samples, sampled.used),
            as_role(viewport_drawing_role_ribbons, rows<vector_ribbon>(lines.ribbons)),
            counting(lines.samples, sampled.used, {states[0], parted.starts, samples, model.segments, sampled.starts, joined.starts, model.chains, segments, parted.used}, {section, settings, pens}));
        plan.run({.function = "viewport_line_totals", .grid = {1U, 1U, 1U}},
            as_role(viewport_drawing_role_counts, rows<viewport_line_counts>(1U)),
            {.resources = {model.entries.starts, sampled.starts, joined.starts, parted.starts, model.chain_count, segments, sampled.used, parted.used},
                .records = {Record{static_cast<std::uint32_t>(entries_of(lines))}}});
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto viewport_drawing_plan(const viewport_drawing* drawing, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::planned(*drawing, *request); }, storage, size, refusal);
}
