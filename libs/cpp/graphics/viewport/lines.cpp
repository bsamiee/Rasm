#include "lines.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <iterator>
#include <numeric>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/errors.hxx"

#include "model.h"

namespace graphics::viewport {

namespace {

using data::outcomes::borrowed;

// --- [TYPES] ---------------------------------------------------------------------------

struct Edge_use {
    std::uint32_t high;
    std::uint32_t place;

    auto operator<=>(const Edge_use&) const = default;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto welded(std::span<const packed_float3> positions) -> std::vector<std::uint32_t> {
    const auto place = [=](std::uint32_t at) { return std::bit_cast<std::array<std::uint32_t, 3>>(std::array{positions[at].x + 0.0F, positions[at].y + 0.0F, positions[at].z + 0.0F}); };
    const auto last = std::bit_ceil(2UZ * positions.size()) - 1UZ;
    constexpr auto scattered = [](const std::array<std::uint32_t, 3>& bits) static {
        constexpr auto spread = 0x9E3779B97F4A7C15UZ;
        const auto mixed = std::ranges::fold_left(bits, 0UZ, [](std::size_t held, std::uint32_t lane) static { return std::rotl((held ^ lane) * spread, 29); });
        return mixed ^ (mixed >> 32U);
    };
    std::vector<std::uint32_t> table(last + 1U, viewport_none);
    std::vector<std::uint32_t> first(positions.size());
    std::ranges::for_each(std::views::indices(static_cast<std::uint32_t>(positions.size())), [&](std::uint32_t at) {
        const auto mine = place(at);
        const auto slots = std::views::iota(scattered(mine)) | std::views::transform([&](std::size_t step) -> std::uint32_t& { return table[step & last]; });
        auto& slot = *std::ranges::find_if(slots, [&](std::uint32_t held) { return held == viewport_none || place(held) == mine; });
        slot = std::min(slot, at);
        first[at] = slot;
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
    const auto normals = borrowed(mesh.normals, shared ? positions.size() : corners);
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

    const auto normal = [&](std::uint32_t corner) {
        const auto vector = [](const packed_float3& held) static { return simd_double(simd_make_float3(held.x, held.y, held.z)); };
        const auto place = [&](std::uint32_t at) { return vector(positions[vertices[at]]); };
        const auto flat = [&] { return simd_cross(place(after(corner)) - place(corner), place(after(after(corner))) - place(corner)); };
        const auto stored = normals.empty() ? simd_double3{} : vector(normals[shared ? vertices[corner] : corner]);
        const auto leaning = simd_length_squared(stored) > 0.0 ? stored : flat();
        const auto length = simd_length(leaning);
        return length > 0.0 ? leaning / length : simd_double3{};
    };
    const auto alike = [&](std::uint32_t one, std::uint32_t other) {
        const auto level = normal(one);
        const auto beside = normal(other);
        return simd_length_squared(simd_cross(level, beside)) <= 0x1p-36 && simd_dot(level, beside) > 0.0;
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

    std::vector<std::uint32_t> starts(positions.size() + 1UZ);
    std::ranges::for_each(std::views::indices(places), [&](std::uint32_t place) { starts[ends(place).first + 1UZ] += 1U; });
    std::exclusive_scan(starts.begin(), starts.end(), starts.begin(), 0U);
    std::vector<Edge_use> uses(places);
    std::ranges::for_each(std::views::indices(places), [&](std::uint32_t place) {
        const auto [low, high] = ends(place);
        uses[starts[low + 1UZ]++] = {.high = high, .place = place};
    });
    const auto buckets = starts | std::views::pairwise_transform([&](std::uint32_t from, std::uint32_t to) { return std::span{uses}.subspan(from, to - from); });
    std::ranges::for_each(buckets, [](auto bucket) static { std::ranges::sort(bucket); });
    const auto groups = [](auto bucket) static { return bucket | std::views::chunk_by([](Edge_use one, Edge_use other) static { return one.high == other.high; }); };
    const auto edges = [&] { return buckets | std::views::transform(groups) | std::views::join; };
    std::vector<std::uint32_t> drawn{0U};
    std::ranges::for_each(edges(), [&](auto same) { drawn.push_back(drawn.back() + (is_smooth(same) ? 0U : 1U)); });
    std::ranges::for_each(std::views::zip(std::views::iota(0U), edges()), [&](const auto& row) {
        const auto& [at, same] = row;
        const auto before = drawn[at];
        const auto edge = drawn[at + 1UZ] > before ? before : drawn.back() + (at - before);
        const auto faces = std::ranges::subrange{same.begin(), std::ranges::lower_bound(same, corners, {}, &Edge_use::place)};
        const auto triangles = faces | std::views::transform([](const Edge_use& use) static { return use.place / 3U; });
        auto spanning = triangles | std::views::filter(spans) | std::views::take(2);
        std::array<std::uint32_t, 2> beside{};
        beside.fill(!triangles.empty() && spanning.empty() ? triangles.front() : std::uint32_t{viewport_none});
        std::ranges::copy(spanning, beside.begin());
        written[edge] = {.ends = {ends(same.front().place).first, same.front().high}, .faces = {beside[0], beside[1]}};
        std::ranges::for_each(faces | std::views::take(sided.empty() ? 0 : std::ranges::distance(faces)), [&](const Edge_use& use) { sided[use.place] = edge; });
        std::ranges::fill(marked | std::views::drop(edge) | std::views::take(1), faces.end() == same.end() ? 0U : 1U);
    });
    return {.written = static_cast<std::uint32_t>(drawn.size() - 1UZ), .drawn = drawn.back()};
}

}

extern "C" auto viewport_edges_write(const viewport_mesh* mesh [[clang::noescape]],
    viewport_edge* _Nullable edges [[clang::noescape]],
    std::uint32_t* _Nullable sides [[clang::noescape]],
    std::uint32_t* _Nullable marks [[clang::noescape]]) noexcept -> viewport_edge_counts {
    return scheduling::contain([&] -> std::expected<viewport_edge_counts, scheduling::Failure> {
        const auto corners = 3UZ * mesh->triangle_count;
        const auto places = corners + mesh->line_count;
        const auto indexed = [&](const std::uint32_t* _Nullable indices, std::size_t count) {
            const auto vertices = borrowed(indices, count);
            return vertices.size() == count && std::ranges::all_of(vertices, [&](std::uint32_t index) { return index < mesh->vertex_count; });
        };
        const bool readable = places != 0UZ && std::in_range<std::uint32_t>(places) && edges != nullptr && mesh->positions != nullptr && mesh->vertex_count <= viewport_turning
                              && indexed(mesh->triangles, corners) && indexed(mesh->lines, 2UZ * mesh->line_count);
        return readable ? edged(*mesh, borrowed(edges, places), borrowed(sides, corners), borrowed(marks, places)) : viewport_edge_counts{};
    }).value_or(viewport_edge_counts{});
}

}
