#include "lines.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <iterator>
#include <limits>
#include <numeric>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/limits.hxx"
#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/ordering.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/camera.h"
#include "graphics/vector/chains.hxx"
#include "graphics/vector/paths.h"
#include "graphics/vector/ribbons.h"
#include "model.h"
#include "plans.h"
#include "view.h"

namespace graphics::viewport {

namespace {

using data::outcomes::borrowed;
using scheduling::as_role;
using scheduling::every;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;
using scheduling::within_limits;

// --- [TYPES] ---------------------------------------------------------------------------

struct Edge_use {
    std::uint32_t high;
    std::uint32_t place;

    auto operator<=>(const Edge_use&) const = default;
};

struct Rows {
    std::uint32_t most;
    Resource count;
    Resource starts;
    scheduling::Groups groups;

    static auto of(Plan& plan, std::uint32_t most, Resource count, Resource starts = Resource::none) -> Rows {
        return {.most = most, .count = count, .starts = starts, .groups = scheduling::grouped(plan, most, scheduling_group_threads, count)};
    }

    static auto summed(Plan& plan, Resource values, std::uint32_t entries, Resource entry_count, std::uint32_t room, std::uint32_t parts = 1U) -> Rows {
        const auto sums = scheduling::summed(plan, values, entries, entry_count);
        const auto used = plan.run({.function = "viewport_line_room", .grid = {1U, 1U, 1U}},
            scheduling::buffer(sizeof(std::uint32_t)),
            scheduling::counting({.resources = {sums}, .records = {Record{room}, Record{parts}}}, entries, entry_count));
        return of(plan, room, used, sums);
    }

    auto reads(std::vector<Resource> resources, std::vector<Record> records = {}) const -> scheduling::Reads {
        return scheduling::counting({.resources = std::move(resources), .records = std::move(records)}, most, count);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EDGES]

auto welded(std::span<const packed_float3> positions) -> std::vector<std::uint32_t> {
    const auto place = [=](std::uint32_t at) { return std::bit_cast<std::array<std::uint32_t, 3>>(std::array{positions[at].x + 0.0F, positions[at].y + 0.0F, positions[at].z + 0.0F}); };
    const auto last = std::bit_ceil(2UZ * positions.size()) - 1UZ;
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
        const auto slots = std::views::iota(0UZ) | std::views::transform([=](std::size_t step) { return (start + step) & last; });
        const auto slot = *std::ranges::find_if(slots, [&](std::size_t held) { return table[held] == viewport_none || place(table[held]) == mine; });
        table[slot] = std::min(table[slot], at);
        first[at] = table[slot];
    });
    return first;
}

auto edged(const viewport_mesh& mesh, std::span<viewport_edge> written, std::span<std::uint32_t> sided, std::span<std::uint32_t> marked) -> viewport_edge_counts {
    const auto places = static_cast<std::uint32_t>(written.size());
    const auto corners = places - mesh.line_count;
    const auto positions = borrowed(mesh.positions, mesh.vertex_count);
    const auto vertices = borrowed(mesh.triangles, corners);
    const auto authored = borrowed(mesh.lines, 2UZ * mesh.line_count);
    const bool shared = (mesh.by_vertex & viewport_vertex_flags_normals) != 0U;
    const auto normals = borrowed(mesh.normals, shared ? mesh.vertex_count : corners);
    const auto slots = borrowed(mesh.slots, mesh.triangle_count);
    const auto parts = borrowed(mesh.parts, mesh.triangle_count);
    const auto first = welded(positions);
    const auto after = [](std::uint32_t corner) static { return (corner / 3U * 3U) + ((corner + 1U) % 3U); };
    const auto ends = [&](std::uint32_t place) {
        const auto joined = [&](std::uint32_t from, std::uint32_t to) { return std::minmax({first[from], first[to]}); };
        const auto line = 2U * std::size_t{place - corners};
        return place < corners ? joined(vertices[place], vertices[after(place)]) : joined(authored[line], authored[line + 1U]);
    };
    const auto spans = [&](std::uint32_t triangle) {
        const auto corner = [&](std::uint32_t at) { return first[vertices[(3U * triangle) + at]]; };
        return corner(0U) != corner(1U) && corner(1U) != corner(2U) && corner(2U) != corner(0U);
    };

    // --- [SMOOTH]

    const auto normal = [&](std::uint32_t corner) {
        const auto vector = [](const packed_float3& held) static { return simd_make_float3(held.x, held.y, held.z); };
        const auto place = [&](std::uint32_t at) { return vector(positions[vertices[at]]); };
        const auto flat = [&] { return simd_cross(place(after(corner)) - place(corner), place(after(after(corner))) - place(corner)); };
        const auto stored = normals.empty() ? simd_float3{} : vector(normals[shared ? vertices[corner] : corner]);
        const auto leaning = simd_length_squared(stored) > 0.0F ? stored : flat();
        return leaning / simd_length(leaning);
    };
    const auto alike = [&](std::uint32_t one, std::uint32_t other) {
        const auto level = normal(one);
        const auto beside = normal(other);
        return simd_length(simd_cross(level, beside)) <= 0x1p-18F && simd_dot(level, beside) > 0.0F;
    };
    const auto is_smooth = [&](auto uses) {
        const auto one = uses.front().place;
        const auto other = uses.back().place;
        const auto same = [&](std::span<const std::uint32_t> column) { return column.empty() || column[one / 3U] == column[other / 3U]; };
        const auto joined = [&] {
            const bool ahead = first[vertices[one]] == first[vertices[other]];
            return spans(one / 3U) && spans(other / 3U) && same(slots) && same(parts) && alike(one, ahead ? other : after(other)) && alike(after(one), ahead ? after(other) : other);
        };
        return std::ranges::distance(uses) == 2 && other < corners && joined();
    };

    // --- [NUMBERS]

    std::vector<std::uint32_t> starts(mesh.vertex_count + 1UZ);
    std::ranges::for_each(std::views::indices(places), [&](std::uint32_t place) { starts[ends(place).first + 1UZ] += 1U; });
    std::exclusive_scan(starts.begin(), starts.end(), starts.begin(), 0U);
    std::vector<Edge_use> uses(places);
    std::ranges::for_each(std::views::indices(places), [&](std::uint32_t place) {
        const auto [low, high] = ends(place);
        uses[starts[low + 1UZ]++] = {.high = high, .place = place};
    });
    const auto around = [&](std::uint32_t low) { return std::span{uses}.subspan(starts[low], starts[low + 1UZ] - starts[low]); };
    const auto buckets = std::views::indices(mesh.vertex_count) | std::views::transform(around);
    std::ranges::for_each(buckets, [](auto bucket) static { std::ranges::sort(bucket); });
    const auto groups = [](auto bucket) static { return bucket | std::views::chunk_by([](Edge_use one, Edge_use other) static { return one.high == other.high; }); };
    const auto edges = [&] { return buckets | std::views::transform(groups) | std::views::join; };
    std::vector<std::uint32_t> drawn{0U};
    std::ranges::for_each(edges(), [&](auto same) { drawn.push_back(drawn.back() + (is_smooth(same) ? 0U : 1U)); });
    std::ranges::for_each(std::views::zip(std::views::iota(0U), edges()), [&](const auto& row) {
        const auto& [at, same] = row;
        const auto before = drawn[at];
        const auto edge = drawn[at + 1UZ] > before ? before : drawn.back() + at - before;
        const auto lines = std::ranges::subrange{std::ranges::lower_bound(same, corners, {}, &Edge_use::place), same.end()};
        const auto faces = std::ranges::subrange{same.begin(), lines.begin()};
        const auto triangles = faces | std::views::transform([](const Edge_use& use) static { return use.place / 3U; });
        std::array<std::uint32_t, 2> beside{};
        beside.fill(triangles.empty() || std::ranges::any_of(triangles, spans) ? std::uint32_t{viewport_none} : triangles.front());
        std::ranges::copy(triangles | std::views::filter(spans) | std::views::take(2), beside.begin());
        written[edge] = {.ends = {ends(same.front().place).first, same.front().high}, .faces = {beside[0], beside[1]}};
        std::ranges::for_each(faces | std::views::take(sided.empty() ? 0 : std::ranges::distance(faces)), [&](const Edge_use& use) { sided[use.place] = edge; });
        std::ranges::fill(marked | std::views::drop(edge) | std::views::take(1), lines.empty() ? 0U : 1U);
    });
    return {.written = static_cast<std::uint32_t>(drawn.size() - 1UZ), .drawn = drawn.back()};
}

// --- [PASSES]

template <typename Row>
constexpr auto rows(std::uint32_t count, bool zeroed = false) -> scheduling_resource {
    return scheduling::buffer(std::uint64_t{count} * sizeof(Row), zeroed);
}

auto accepted(const viewport_drawing& drawing) -> std::expected<void, scheduling_refusal> {
    constexpr auto most = std::numeric_limits<std::uint32_t>::max() - 1.0;
    const auto& lines = drawing.lines;
    return every(within("lines.section.camera.camera.lens", shading_camera_matrices_of(lines.section.camera).exact, 1.0, 1.0),
        within("lines.levels", lines.levels, 0.0, drawing.levels != nullptr ? double{viewport_most_levels} : 0.0),
        within("lines.edges", lines.edges, lines.triangles > 0U ? 0.0 : 1.0, most),
        within("lines.triangles", lines.triangles, 0.0, most - lines.edges),
        within("lines.vertices", static_cast<double>(lines.vertices) * lines.pens, 1.0, most),
        within_limits(drawing));
}

auto planned(const viewport_drawing& drawing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return accepted(drawing).transform([&] {
        const auto& lines = drawing.lines;
        const auto entries = lines.edges + (lines.levels > 0U || lines.edges == 0U ? lines.triangles : 0U);
        Plan plan{request, viewport_drawing_role_ribbons};
        const Record settings{lines};
        const Record pens{borrowed(drawing.pens, lines.pens)};

        // --- [SEGMENTS]

        const auto bodies = plan.required(viewport_drawing_role_bodies, rows<viewport_body>(lines.bodies));
        const auto topologies = plan.required(viewport_drawing_role_topologies, rows<viewport_topology>(lines.bodies));
        const std::vector model{settings, pens, scheduling::listed(borrowed(drawing.levels, lines.levels), viewport_level{})};
        const auto each_entry = [&](const char* function) { return scheduling_pass{.function = function, .grid = {entries, 1U, 1U}, .cut = scheduling_axis_flags_x}; };
        const auto counts = plan.run(each_entry("viewport_lines_counted"), scheduling::counts(entries), {.resources = {bodies, topologies}, .records = model});
        const auto segments = Rows::summed(plan, counts, entries, Resource::none, lines.segments);
        const auto loose = plan.run(each_entry("viewport_lines_found"), rows<viewport_segment>(lines.segments), {.resources = {segments.starts, segments.count, bodies, topologies}, .records = model});

        // --- [CHAINS]

        const auto table = 4U * std::bit_ceil(lines.segments);
        const Record last{table - 1U};
        const auto junctions = plan.scratch(rows<viewport_junction>(table, true));
        plan.update(segments.groups.over({.function = "viewport_line_junctions"}), junctions, segments.reads({loose, topologies}, {settings, last}));
        const auto links = plan.run(
            segments.groups.over({.function = "viewport_line_links"}), rows<Chain_link>(lines.segments), segments.reads({loose, junctions, segments.starts, bodies, topologies}, {settings, last}));
        const auto chained = vector::chained(plan, {.links = links, .count = segments.count, .capacity = lines.segments, .contours = lines.segments, .undirected = true});
        const auto ordered = plan.run(segments.groups.over({.function = "viewport_line_order"}),
            std::array{as_role(viewport_drawing_role_segments, rows<viewport_segment>(lines.segments)), rows<vector_contour>(lines.segments)},
            segments.reads({loose, chained.places, chained.contours}));
        const auto contours = Rows::of(plan, lines.segments, chained.count);

        // --- [SAMPLES]

        const auto lengths = plan.run(segments.groups.over({.function = "viewport_line_sample_counts"}), scheduling::counts(lines.segments), segments.reads({ordered[0]}, {settings}));
        const auto sampled = Rows::summed(plan, lengths, lines.segments, segments.count, lines.samples);
        const auto samples = plan.run(sampled.groups.over({.function = "viewport_line_samples"}),
            rows<viewport_line_sample>(lines.samples),
            sampled.reads({ordered[0],
                              sampled.starts,
                              segments.count,
                              bodies,
                              plan.supplied(viewport_surface_role_positions),
                              plan.supplied(viewport_surface_role_identities, plan.picture(scheduling_format_rg32_uint)),
                              plan.supplied(viewport_surface_role_depths)},
                {settings}));

        // --- [JOINTS]

        const auto pieces = plan.run(
            segments.groups.over({.function = "viewport_line_joint_counts"}), scheduling::counts(lines.segments), segments.reads({ordered[0], sampled.starts, ordered[1], sampled.count}, {settings}));
        const auto joined = Rows::summed(plan, pieces, lines.segments, segments.count, lines.joints);
        const auto joints = plan.run(joined.groups.over({.function = "viewport_line_joint_rows"}),
            as_role(viewport_drawing_role_joints, rows<vector_joint>(lines.joints)),
            joined.reads({ordered[0], sampled.starts, joined.starts, samples, segments.count}, {settings}));
        const auto paths = plan.run(
            contours.groups.over({.function = "viewport_line_paths"}), as_role(viewport_drawing_role_paths, rows<vector_ribbon_path>(lines.segments)), contours.reads({ordered[1], joined.starts}));
        plan.deliver(viewport_drawing_role_distances,
            vector::measured(plan,
                {.joints = joints, .paths = paths, .joint_count = joined.count, .path_count = contours.count, .joint_capacity = lines.joints, .path_capacity = lines.segments},
                rows<float>(lines.joints)));

        // --- [RUNS]

        const auto states = plan.run(sampled.groups.over({.function = "viewport_line_states"}),
            std::array{scheduling::counts(lines.samples), scheduling::counts(lines.samples), rows<std::uint32_t>(lines.segments, true)},
            sampled.reads({samples, ordered[0], sampled.starts, ordered[1], segments.count, joined.count}, {settings, pens}));
        plan.update(contours.groups.over({.function = "viewport_line_rounds"}), states[1], contours.reads({states[2], states[0], sampled.starts, ordered[1], joined.count}));
        const auto parted = Rows::summed(plan, states[1], lines.samples, sampled.count, lines.ribbons, 2U);
        plan.output(sampled.groups.over({.function = "viewport_line_ribbons"}),
            as_role(viewport_drawing_role_ribbons, rows<vector_ribbon>(lines.ribbons)),
            sampled.reads({states[0], parted.starts, samples, ordered[0], sampled.starts, joined.starts, ordered[1], segments.count, parted.count}, {settings, pens}));
        plan.output({.function = "viewport_line_totals", .grid = {1U, 1U, 1U}},
            as_role(viewport_drawing_role_counts, rows<viewport_line_counts>(1U)),
            {.resources = {segments.starts, sampled.starts, joined.starts, parted.starts, contours.count, segments.count, sampled.count, parted.count}, .records = {Record{entries}}});
        return plan;
    });
}

}

// --- [INTERFACE]

extern "C" auto viewport_edges_write(const viewport_mesh* mesh, viewport_edge* edges, std::uint32_t* sides, std::uint32_t* marks) noexcept -> viewport_edge_counts {
    return scheduling::contain([&] -> std::expected<viewport_edge_counts, scheduling::Failure> {
        const auto corners = 3UZ * mesh->triangle_count;
        const auto places = corners + mesh->line_count;
        return std::in_range<std::uint32_t>(places) ? edged(*mesh, borrowed(edges, places), borrowed(sides, corners), borrowed(marks, places)) : viewport_edge_counts{};
    }).value_or(viewport_edge_counts{});
}

extern "C" auto viewport_drawing_plan(const viewport_drawing* drawing, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*drawing, *request); }, storage, size, refusal);
}

}
