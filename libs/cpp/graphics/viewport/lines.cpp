#include "lines.h"

#include <algorithm>
#include <array>
#include <bit>
#include <compare>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <new>
#include <numbers>
#include <numeric>
#include <ranges>
#include <span>
#include <string_view>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/ordering.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/camera.h"
#include "graphics/vector/chains.hpp"
#include "graphics/vector/paths.h"
#include "graphics/vector/ribbons.h"
#include "model.h"
#include "plans.h"
#include "view.h"

namespace graphics::viewport {

namespace {

using data::outcomes::borrowed;
using scheduling::as_role;
using scheduling::constant;
using scheduling::every;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::unlimited;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Counted {
    Resource starts;
    Resource used;
};

struct Edge_use {
    std::uint32_t high;
    std::uint32_t place;

    auto operator<=>(const Edge_use&) const = default;
};

struct Found {
    Resource bodies;
    Counted entries;
    Resource segments;
    Resource chains;
    Resource chain_count;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EDGES]

auto welded(std::span<const packed_float3> positions) -> std::vector<std::uint32_t> {
    const auto place = [=](std::uint32_t at) { return std::bit_cast<std::array<std::uint32_t, 3>>(std::array{positions[at].x + 0.0F, positions[at].y + 0.0F, positions[at].z + 0.0F}); };
    const auto last = std::bit_ceil((2UZ * positions.size()) + 1U) - 1U;
    const auto scattered = [=](const std::array<std::uint32_t, 3>& bits) {
        constexpr auto spread = 0x9E3779B97F4A7C15UZ;
        const auto mixed = std::ranges::fold_left(bits, 0UZ, [](std::size_t held, std::uint32_t lane) static { return std::rotl((held ^ lane) * spread, 29); });
        return mixed ^ (mixed >> 32U);
    };
    std::vector<std::uint32_t> table(last + 1U, viewport_none);
    std::vector<std::uint32_t> first(positions.size());
    std::ranges::for_each(std::views::indices(static_cast<std::uint32_t>(positions.size())), [&](std::uint32_t at) {
        const auto mine = place(at);
        const auto start = scattered(mine);
        const auto slot = *std::ranges::find_if(std::views::iota(0UZ) | std::views::transform([=](std::size_t step) { return (start + step) & last; }),
            [&](std::size_t held) { return table[held] == viewport_none || place(table[held]) == mine; });
        table[slot] = std::min(table[slot], at);
        first[at] = table[slot];
    });
    return first;
}

auto edged(const viewport_mesh& mesh, viewport_edge* edges, std::uint32_t* sides, std::uint32_t* marks) -> std::uint32_t {
    const auto corners = 3U * mesh.triangle_count;
    const auto places = corners + mesh.line_count;
    const auto vertices = borrowed(mesh.triangles, corners);
    const auto authored = borrowed(mesh.lines, 2UZ * mesh.line_count);
    const auto written = borrowed(edges, places);
    const auto sided = borrowed(sides, corners);
    const auto marked = borrowed(marks, places);
    const auto first = welded(borrowed(mesh.positions, mesh.vertex_count));
    const auto ends = [&](std::uint32_t place) {
        const auto joined = [&](std::uint32_t from, std::uint32_t to) { return std::minmax({first[from], first[to]}); };
        const auto line = 2U * std::size_t{place - corners};
        return place < corners ? joined(vertices[place], vertices[(place / 3U * 3U) + ((place + 1U) % 3U)]) : joined(authored[line], authored[line + 1U]);
    };
    const auto spans = [&](std::uint32_t triangle) {
        const auto corner = [&](std::uint32_t at) { return first[vertices[(3U * triangle) + at]]; };
        return corner(0U) != corner(1U) && corner(1U) != corner(2U) && corner(2U) != corner(0U);
    };
    std::vector<std::uint32_t> starts(mesh.vertex_count + 1UZ);
    std::ranges::for_each(std::views::indices(places), [&](std::uint32_t place) { starts[ends(place).first + 1UZ] += 1U; });
    std::inclusive_scan(starts.begin(), starts.end(), starts.begin());
    auto next = starts;
    std::vector<Edge_use> uses(places);
    std::ranges::for_each(std::views::indices(places), [&](std::uint32_t place) {
        const auto [low, high] = ends(place);
        uses[next[low]] = {.high = high, .place = place};
        next[low] += 1U;
    });
    const auto around = [&](std::uint32_t low) { return std::span{uses}.subspan(starts[low], starts[low + 1UZ] - starts[low]); };
    const auto vertex_numbers = std::views::indices(mesh.vertex_count);
    std::ranges::for_each(vertex_numbers, [&](std::uint32_t low) { std::ranges::sort(around(low)); });
    const auto numbered = [&](std::uint32_t edge, std::uint32_t low, auto same) {
        const auto drawn = std::ranges::subrange{std::ranges::lower_bound(same, corners, {}, &Edge_use::place), same.end()};
        const auto faces = std::ranges::subrange{same.begin(), drawn.begin()};
        const auto triangles = faces | std::views::transform([](const Edge_use& use) static { return use.place / 3U; });
        std::array<std::uint32_t, 2> beside{};
        beside.fill(triangles.empty() || std::ranges::any_of(triangles, spans) ? std::uint32_t{viewport_none} : triangles.front());
        std::ranges::copy(triangles | std::views::filter(spans) | std::views::take(2), beside.begin());
        written[edge] = {.ends = {low, same.front().high}, .faces = {beside[0], beside[1]}};
        std::ranges::for_each(faces | std::views::take(sided.empty() ? 0 : std::ranges::distance(faces)), [&](const Edge_use& use) { sided[use.place] = edge; });
        std::ranges::fill(marked | std::views::drop(edge) | std::views::take(1), drawn.empty() ? 0U : 1U);
        return edge + 1U;
    };
    return std::ranges::fold_left(vertex_numbers, 0U, [&](std::uint32_t before, std::uint32_t low) {
        const auto pairs = around(low) | std::views::chunk_by([](const Edge_use& one, const Edge_use& other) static { return one.high == other.high; });
        return std::ranges::fold_left(pairs, before, [&](std::uint32_t edge, auto same) { return numbered(edge, low, same); });
    });
}

// --- [PASSES]

template <typename Row>
constexpr auto rows(std::uint64_t count, bool zeroed = false) -> scheduling_resource {
    return scheduling::buffer(count * sizeof(Row), zeroed);
}

constexpr auto entries_of(const viewport_lines& lines) -> std::uint64_t { return lines.edges + (std::uint64_t{lines.triangles} * lines.levels); }

auto accepted(const viewport_drawing& drawing) -> std::expected<void, scheduling_refusal> {
    constexpr auto most = std::numeric_limits<std::uint32_t>::max() - 1.0;
    const auto& lines = drawing.lines;
    return every(within("section.camera.camera.lens", shading_camera_matrices_of(drawing.section.camera).exact, 1.0, 1.0),
        within("lines.bodies", lines.bodies, 1.0, most),
        within("lines.edges", lines.edges, 1.0, most),
        within("lines.vertices", lines.vertices, 1.0, most),
        within("lines.pens", lines.pens, 1.0, viewport_most_pens),
        within("lines.levels", lines.levels, 0.0, drawing.levels != nullptr ? double{viewport_most_levels} : 0.0))
        .and_then([&] { return within("lines.triangles", static_cast<double>(entries_of(lines)), 0.0, most); })
        .and_then([&] { return within("lines.segments", lines.segments, 1.0, 1U << 30U); })
        .and_then([&] {
            return every(within("lines.samples", lines.samples, 1.0, most),
                within("lines.joints", lines.joints, 1.0, most),
                within("lines.ribbons", lines.ribbons, 1.0, most),
                within("lines.crease", lines.crease, 0.0, std::numbers::pi_v<float>),
                within("lines.spacing", double{lines.spacing}, 0.125, unlimited),
                within("lines.margin", double{lines.margin}, 0.0, unlimited),
                within("lines.bias", double{lines.bias}, 0.0, 1.0),
                within("lines.steadied", lines.steadied, 0.0, 16.0),
                within("lines.stations", lines.stations, 0.0, viewport_most_samples),
                within("lines.reach", double{lines.reach}, 0.0, unlimited),
                within("section.count", drawing.section.count, 0.0, viewport_section_most_planes));
        });
}

auto over(Plan& plan, std::string_view function, std::uint32_t capacity, Resource count) -> scheduling_pass {
    return scheduling::grouped(plan, capacity, scheduling_group_threads, count).over({.function = function.data()});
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
    const std::vector notched{constant(viewport_section_constant_notched, drawing.notched != 0U)};
    const auto pass = [&](const char* function, std::uint32_t across, std::uint32_t down) {
        return scheduling_pass{.function = function, .grid = {across, down, 1U}, .cut = static_cast<scheduling_axis_flags>(scheduling_axis_flags_x | scheduling_axis_flags_y)};
    };
    const Record section{drawing.section};
    const Record settings{lines};
    const Record pens{borrowed(drawing.pens, lines.pens)};
    const std::vector levels(lines.triangles > 0U && lines.levels > 0U ? 1U : 0U, Record{borrowed(drawing.levels, lines.levels)});

    const auto counts = plan.scratch(scheduling::counts(entries));
    plan.update(pass("viewport_edge_counts", lines.edges, 1U), counts, {.resources = {bodies, topologies}, .records = {section, settings, pens}, .constants = notched}, scheduling_access_written);
    std::ranges::for_each(levels, [&](const Record& given) {
        plan.update(pass("viewport_level_counts", lines.triangles, lines.levels), counts, {.resources = {bodies, topologies}, .records = {section, settings, pens, given}, .constants = notched});
    });
    const auto placed = roomed(plan, counts, entries, Resource::none, lines.segments);

    const auto loose = plan.scratch(rows<viewport_segment>(lines.segments));
    const std::vector reads{placed.starts, placed.used, bodies, topologies};
    plan.update(pass("viewport_edge_lines", lines.edges, 1U), loose, {.resources = reads, .records = {section, settings, pens}, .constants = notched}, scheduling_access_written);
    std::ranges::for_each(levels, [&](const Record& given) {
        plan.update(pass("viewport_level_lines", lines.triangles, lines.levels), loose, {.resources = reads, .records = {section, settings, pens, given}, .constants = notched});
    });

    const auto junctions = plan.scratch(rows<viewport_junction>(std::uint64_t{lines.pens} * lines.vertices, true));
    const auto counting = [&](std::vector<Resource> resources, std::vector<Record> records = {}) {
        return scheduling::counting({.resources = std::move(resources), .records = std::move(records)}, lines.segments, placed.used);
    };
    plan.update(over(plan, "viewport_line_joints", lines.segments, placed.used), junctions, counting({loose, topologies}, {settings}));
    const auto links =
        plan.run(over(plan, "viewport_line_links", lines.segments, placed.used), rows<Chain_link>(lines.segments), counting({loose, junctions, placed.starts, bodies, topologies}, {settings}));
    const auto chained = vector::chained(plan, {.links = links, .count = placed.used, .capacity = lines.segments, .contours = lines.segments, .undirected = true});
    const std::array ordered{as_role(viewport_drawing_role_segments, rows<viewport_segment>(lines.segments)), rows<vector_contour>(lines.segments)};
    const auto written = plan.run(over(plan, "viewport_line_order", lines.segments, placed.used), ordered, counting({loose, chained.places, chained.contours}));
    return {.bodies = bodies, .entries = placed, .segments = written[0], .chains = written[1], .chain_count = chained.count};
}

auto planned(const viewport_drawing& drawing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return accepted(drawing).transform([&] {
        const auto& lines = drawing.lines;
        Plan plan{request, viewport_drawing_role_ribbons};
        const Record section{drawing.section};
        const Record settings{lines};
        const Record pens{borrowed(drawing.pens, lines.pens)};
        const auto model = found(plan, drawing);
        const auto segments = model.entries.used;
        const auto counting = [](std::uint32_t capacity, Resource count, std::vector<Resource> resources, std::vector<Record> records = {}) static {
            return scheduling::counting({.resources = std::move(resources), .records = std::move(records)}, capacity, count);
        };

        // --- [SAMPLES]

        const auto surface = [&](viewport_surface_role role, scheduling_format format) { return plan.supplied(role, plan.picture(format)); };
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
                    model.bodies,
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
        plan.output(over(plan, "viewport_line_ribbons", lines.samples, sampled.used),
            as_role(viewport_drawing_role_ribbons, rows<vector_ribbon>(lines.ribbons)),
            counting(lines.samples, sampled.used, {states[0], parted.starts, samples, model.segments, sampled.starts, joined.starts, model.chains, segments, parted.used}, {section, settings, pens}));
        plan.output({.function = "viewport_line_totals", .grid = {1U, 1U, 1U}},
            as_role(viewport_drawing_role_counts, rows<viewport_line_counts>(1U)),
            {.resources = {model.entries.starts, sampled.starts, joined.starts, parted.starts, model.chain_count, segments, sampled.used, parted.used},
                .records = {Record{static_cast<std::uint32_t>(entries_of(lines))}}});
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto viewport_edges_write(const viewport_mesh* mesh, viewport_edge* edges, std::uint32_t* sides, std::uint32_t* marks) noexcept -> std::uint32_t try {
    return graphics::viewport::edged(*mesh, edges, sides, marks);
} catch (const std::bad_alloc&) {
    return 0U;
}

extern "C" auto viewport_drawing_plan(const viewport_drawing* drawing, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::planned(*drawing, *request); }, storage, size, refusal);
}
